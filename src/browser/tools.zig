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
const zenai = @import("zenai");

const NodeRegistry = @import("../NodeRegistry.zig");
const TelemetryTool = @import("../telemetry/telemetry.zig").Event.Tool;
const HttpClient = @import("../network/HttpClient.zig");

const DOMNode = @import("webapi/Node.zig");
const Selector = @import("webapi/selector/Selector.zig");
const Download = @import("Download.zig");
const SelectorPath = @import("SelectorPath.zig");
const Element = @import("webapi/Element.zig");
const ModelContext = @import("webapi/ModelContext.zig");
const AbortSignal = @import("webapi/AbortSignal.zig");
const prompts = @import("tools/prompts.zig");
const definitions = @import("tools/definitions.zig");
const marshal = @import("tools/marshal.zig");

/// The names callers outside this file already use; `tools/marshal.zig`
/// is where they live.
pub const parseArgs = marshal.parseArgs;
pub const parseValue = marshal.parseValue;
pub const lpEnvNames = marshal.lpEnvNames;
pub const normalizeArgs = marshal.normalizeArgs;
pub const substituteEnvVars = marshal.substituteEnvVars;
pub const reverseSubstituteEnvVars = marshal.reverseSubstituteEnvVars;
pub const restorePlaceholders = marshal.restorePlaceholders;
pub const collectSubstitutedNames = marshal.collectSubstitutedNames;

pub const parseArgsOrDefault = marshal.parseArgsOrDefault;
const substituteStringArgs = marshal.substituteStringArgs;
const diagnoseArgs = marshal.diagnoseArgs;
const diagnoseArgTypes = marshal.diagnoseArgTypes;
const diagnoseMissingRequired = marshal.diagnoseMissingRequired;
const lookupLpEnv = marshal.lookupLpEnv;
pub const search = @import("tools/search.zig");
pub const choose = @import("tools/choose.zig");
pub const classify = @import("tools/classify.zig");
pub const consent = @import("tools/consent.zig");
pub const decisions = @import("tools/decisions.zig");
pub const login = @import("tools/login.zig");

const log = lp.log;

pub const driver_guidance = prompts.driver_guidance;
pub const save_synthesis_prompt = prompts.save_synthesis_prompt;
pub const save_script_rules = prompts.save_script_rules;

/// Reject paths that an untrusted MCP client could use to escape the
/// working directory: empty paths, absolute paths, and any path with a
/// `..` segment. Operator-controlled symlinks already inside CWD are out
/// of scope — the threat we close here is "client supplies an arbitrary
/// path string".
pub fn isPathSafe(path: []const u8) bool {
    if (path.len == 0) return false;
    if (std.fs.path.isAbsolute(path)) return false;
    var it = std.mem.tokenizeAny(u8, path, "/\\");
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return false;
    }
    return true;
}

pub const unsafe_path_message = "path must be relative and must not contain '..' segments";

/// The cwd is the server's, not one the user picked, so report where a file
/// really went.
pub fn absolutePath(arena: std.mem.Allocator, path: []const u8) []const u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(lp.io, path, arena) catch path;
}

/// Hand-written so per-tool semantics (record/heal/locator/data) and
/// LLM-facing metadata (`definition`) live as exhaustive switches on the
/// tag — adding a new tool is a compile error until each predicate AND
/// `definition` make an explicit choice. `tool_defs` (below) materializes
/// `definition` over every tag for callers that iterate.
pub const Tool = enum {
    goto,
    search,
    markdown,
    html,
    screenshot,
    links,
    evaluate,
    extract,
    tree,
    nodeDetails,
    interactiveElements,
    structuredData,
    detectForms,
    click,
    fill,
    scroll,
    waitForSelector,
    waitForScript,
    waitForState,
    hover,
    press,
    selectOption,
    setChecked,
    findElement,
    consoleLogs,
    getUrl,
    getCookies,
    setCookies,
    getClipboard,
    getEnv,
    popups,
    download,
    pageTools,
    callPageTool,
    classify,
    acceptCookies,
    login,

    /// Telemetry wire id: append, never renumber. 0 is reserved for a name
    /// that matched no tool.
    pub fn telemetryId(self: Tool) u8 {
        return switch (self) {
            .goto => 1,
            .search => 2,
            .markdown => 3,
            .html => 4,
            .screenshot => 5,
            .links => 6,
            .evaluate => 7,
            .extract => 8,
            .tree => 9,
            .nodeDetails => 10,
            .interactiveElements => 11,
            .structuredData => 12,
            .detectForms => 13,
            .click => 14,
            .fill => 15,
            .scroll => 16,
            .waitForSelector => 17,
            .waitForScript => 18,
            .waitForState => 19,
            .hover => 20,
            .press => 21,
            .selectOption => 22,
            .setChecked => 23,
            .findElement => 24,
            .consoleLogs => 25,
            .getUrl => 26,
            .getCookies => 27,
            .getEnv => 28,
            .download => 29,
            .pageTools => 30,
            .callPageTool => 31,
            .classify => 32,
            .acceptCookies => 33,
            .login => 34,
            .popups => 35,
            .setCookies => 36,
            .getClipboard => 37,
        };
    }

    /// State-mutating: surfaces in JavaScript recordings. Read-only tools
    /// (queries, env probes) stay out so a replay doesn't bloat the script
    /// with noise.
    pub fn isRecorded(self: Tool) bool {
        return switch (self) {
            .goto, .screenshot, .evaluate, .extract, .click, .fill, .scroll, .waitForSelector, .waitForScript, .waitForState, .hover, .press, .selectOption, .setChecked, .download, .callPageTool, .classify, .acceptCookies, .login => true,
            .search, .markdown, .html, .links, .tree, .nodeDetails, .interactiveElements, .structuredData, .detectForms, .findElement, .consoleLogs, .getUrl, .getCookies, .setCookies, .getClipboard, .getEnv, .popups, .pageTools => false,
        };
    }

    /// Callable as `page.<tool>()` in a script: the recorded tools, plus the
    /// reads a script needs that a recording would only carry as noise.
    pub fn isScriptable(self: Tool) bool {
        return self.isRecorded() or self == .getCookies or self == .setCookies or self == .getClipboard;
    }

    /// Whether the tool's script form returns a Promise and so is recorded with
    /// `await`. `goto` (navigation) and `evaluate` (page code that may wait on
    /// fetches or timers) are async; every other page method is synchronous.
    /// Exhaustive like the sibling predicates so adding an async tool is a
    /// compile error until it makes an explicit choice here.
    pub fn isAsync(self: Tool) bool {
        return switch (self) {
            .goto, .evaluate => true,
            .extract, .click, .fill, .scroll, .waitForSelector, .waitForScript, .waitForState, .hover, .press, .selectOption, .setChecked, .search, .markdown, .html, .screenshot, .links, .tree, .nodeDetails, .interactiveElements, .structuredData, .detectForms, .findElement, .consoleLogs, .getUrl, .getCookies, .setCookies, .getClipboard, .getEnv, .popups, .download, .pageTools, .callPageTool, .classify, .acceptCookies, .login => false,
        };
    }

    /// Calling it again can't repeat an act on the world: no click or key
    /// press that may submit a form, no page-side JavaScript, no login, no
    /// file written. A `read_only` script Runtime refuses the rest.
    /// Exhaustive so a new tool must choose.
    pub fn replaySafe(self: Tool) bool {
        return switch (self) {
            .goto, .search, .markdown, .html, .links, .extract, .tree, .nodeDetails, .interactiveElements, .structuredData, .detectForms, .fill, .scroll, .waitForSelector, .waitForScript, .waitForState, .hover, .selectOption, .setChecked, .findElement, .consoleLogs, .getUrl, .getCookies, .setCookies, .getClipboard, .getEnv, .popups, .pageTools, .classify => true,
            .evaluate, .click, .press, .screenshot, .download, .callPageTool, .acceptCookies, .login => false,
        };
    }

    /// A tool that navigates when handed a `url`, which a recording replays as
    /// a `goto`. Excludes `evaluate` (its script form carries `url`), `search`
    /// (derived engine URL), and `getCookies` (`url` filters, not navigates).
    pub fn navigatesToUrl(self: Tool) bool {
        return switch (self) {
            .markdown, .html, .screenshot, .links, .tree, .interactiveElements, .structuredData, .detectForms, .extract => true,
            .goto, .search, .evaluate, .nodeDetails, .click, .fill, .scroll, .waitForSelector, .waitForScript, .waitForState, .hover, .press, .selectOption, .setChecked, .findElement, .consoleLogs, .getUrl, .getCookies, .setCookies, .getClipboard, .getEnv, .popups, .download, .pageTools, .callPageTool, .classify, .acceptCookies, .login => false,
        };
    }

    /// Args a replay needs even though the schema marks them optional; the
    /// recorder skips a line missing one. Exhaustive so a new tool must choose.
    pub fn replayRequires(self: Tool) []const []const u8 {
        return switch (self) {
            .click, .fill, .hover, .selectOption, .setChecked => &.{"selector"},
            .screenshot => &.{"path"},
            .goto, .search, .markdown, .html, .links, .evaluate, .extract, .tree, .nodeDetails, .interactiveElements, .structuredData, .detectForms, .scroll, .waitForSelector, .waitForScript, .waitForState, .press, .findElement, .consoleLogs, .getUrl, .getCookies, .setCookies, .getClipboard, .getEnv, .popups, .download, .pageTools, .callPageTool, .classify, .acceptCookies, .login => &.{},
        };
    }

    /// Result is data the caller probably wants on stdout (extracted JSON,
    /// markdown, evaluate return value) rather than a status line on stderr.
    pub fn producesData(self: Tool) bool {
        return switch (self) {
            .search, .markdown, .html, .links, .evaluate, .extract, .tree, .nodeDetails, .interactiveElements, .structuredData, .detectForms, .findElement, .consoleLogs, .getUrl, .getCookies, .getClipboard, .getEnv, .popups, .pageTools, .callPageTool, .classify, .acceptCookies, .login => true,
            .goto, .screenshot, .click, .fill, .scroll, .waitForSelector, .waitForScript, .waitForState, .hover, .press, .selectOption, .setChecked, .download, .setCookies => false,
        };
    }

    /// Result text is JSON, so a script gets the parsed value, not the string.
    pub fn returnsJson(self: Tool) bool {
        return switch (self) {
            .extract, .classify, .acceptCookies, .login, .getCookies => true,
            .goto, .search, .markdown, .html, .links, .evaluate, .tree, .nodeDetails, .interactiveElements, .structuredData, .detectForms, .findElement, .consoleLogs, .getUrl, .getClipboard, .getEnv, .popups, .screenshot, .click, .fill, .scroll, .waitForSelector, .waitForScript, .waitForState, .hover, .press, .selectOption, .setChecked, .pageTools, .callPageTool, .download, .setCookies => false,
        };
    }

    /// The result is a navigation outcome and nothing else, so `PageState` is
    /// a faithful machine-readable form of it. `evaluate` is excluded though
    /// it reports the same facts: there they are a suffix on the payload that
    /// is the real answer, and a client following the usual "prefer
    /// `structuredContent`" rule would keep the suffix and drop the payload.
    pub fn reportsPageState(self: Tool) bool {
        return switch (self) {
            .goto, .click, .fill, .scroll, .hover, .press, .selectOption, .setChecked => true,
            .search, .markdown, .html, .links, .evaluate, .extract, .tree, .nodeDetails, .interactiveElements, .structuredData, .detectForms, .findElement, .consoleLogs, .getUrl, .getCookies, .setCookies, .getClipboard, .getEnv, .popups, .screenshot, .waitForSelector, .waitForScript, .waitForState, .download, .pageTools, .callPageTool, .classify, .acceptCookies, .login => false,
        };
    }

    /// Reference-docs section (`zig build docs`). Exhaustive so a new tool
    /// can't ship undocumented.
    pub fn group(self: Tool) Group {
        return switch (self) {
            .goto, .search, .download => .navigation,
            .markdown, .html, .screenshot, .tree, .links, .nodeDetails, .findElement, .interactiveElements, .structuredData, .detectForms => .reading,
            .extract, .classify, .evaluate => .extraction,
            .click, .fill, .scroll, .hover, .press, .selectOption, .setChecked, .acceptCookies, .login => .interaction,
            .waitForSelector, .waitForScript, .waitForState => .waiting,
            .getUrl, .getCookies, .setCookies, .getClipboard, .getEnv, .consoleLogs, .popups => .state,
            .pageTools, .callPageTool => .page_tools,
        };
    }

    pub const Definition = definitions.Definition;

    pub const Group = enum {
        navigation,
        reading,
        extraction,
        interaction,
        waiting,
        state,
        page_tools,
    };
};

pub fn minify(comptime json: []const u8) []const u8 {
    // Cumulative: tool_defs evaluates every schema in one comptime scope.
    @setEvalBranchQuota(100_000);
    return comptime blk: {
        var buf: [json.len]u8 = undefined;
        var len: usize = 0;
        var in_string = false;
        var escaped = false;
        for (json) |c| {
            if (in_string) {
                if (escaped) {
                    escaped = false;
                } else if (c == '\\') {
                    escaped = true;
                } else if (c == '"') {
                    in_string = false;
                }
            } else switch (c) {
                ' ', '\n', '\r', '\t' => continue,
                '"' => in_string = true,
                else => {},
            }
            buf[len] = c;
            len += 1;
        }
        const final = buf[0..len].*;
        break :blk &final;
    };
}

/// Materialized form of `definitions.of` keyed by `@backingInt(Tool)`.
/// Built at comptime by iterating every `Tool` tag — order and count
/// can't drift because both come from the enum itself.
pub const tool_defs: [@typeInfo(Tool).@"enum".field_names.len]Tool.Definition = blk: {
    var arr: [@typeInfo(Tool).@"enum".field_names.len]Tool.Definition = undefined;
    for (std.enums.values(Tool), 0..) |t, i| arr[i] = definitions.of(t);
    break :blk arr;
};

/// Comptime-built flat array of tool names, in `Tool` declaration order.
/// Use this when callers only need the names (slash-command lookup, MCP
/// `tools/list`).
pub const names: [@typeInfo(Tool).@"enum".field_names.len][]const u8 = blk: {
    const field_names = @typeInfo(Tool).@"enum".field_names;
    var arr: [field_names.len][]const u8 = undefined;
    for (field_names, 0..) |field_name, i| arr[i] = field_name;
    break :blk arr;
};

pub const ToolError = error{
    FrameNotLoaded,
    InvalidParams,
    InvalidSelector,
    InvalidNodeType,
    ScriptError,
    ActionRefused,
    NodeNotFound,
    NavigationFailed,
    NavigationTimeout,
    Cancelled,
    Timeout,
    InternalError,
    OutOfMemory,
};

/// Every way a tool call can fail, named for clients that branch on it
/// rather than read the message. MCP reports the tag as
/// `_meta["io.lightpanda/errorCode"]`, so the tag names are a public
/// contract: add to the list, never rename.
pub const ErrorCode = enum {
    no_page,
    /// Telemetry counts it as `invalid_params`.
    invalid_params,
    invalid_selector,
    invalid_node_type,
    /// Page script threw or its promise rejected.
    script_error,
    action_refused,
    node_not_found,
    navigation_failed,
    navigation_timeout,
    cancelled,
    timeout,
    internal_error,
    out_of_memory,
    /// The REPL falls back to a chat model for the tools that have a prompt
    /// form; every other caller just reports it.
    missing_api_key,
    /// goto over MCP: the page answered 4xx/5xx.
    http_error,
    /// goto over MCP: a bot challenge answered instead of the page.
    blocked,
    /// An in-band failure nothing names more precisely.
    tool_error,
};

pub fn errorCode(err: ToolError) ErrorCode {
    return switch (err) {
        error.FrameNotLoaded => .no_page,
        error.InvalidParams => .invalid_params,
        error.InvalidSelector => .invalid_selector,
        error.InvalidNodeType => .invalid_node_type,
        error.ScriptError => .script_error,
        error.ActionRefused => .action_refused,
        error.NodeNotFound => .node_not_found,
        error.NavigationFailed => .navigation_failed,
        error.NavigationTimeout => .navigation_timeout,
        error.Cancelled => .cancelled,
        error.Timeout => .timeout,
        error.InternalError => .internal_error,
        error.OutOfMemory => .out_of_memory,
    };
}

/// LLM-facing message for a tool failure. Bare error names leave the model
/// retrying blind; spell out the recovery for errors it can act on.
pub fn errorMessage(err: ToolError) []const u8 {
    return switch (err) {
        error.NodeNotFound => "NodeNotFound: the selector or backendNodeId matched nothing on the current page. Re-inspect the page (tree/interactiveElements) for fresh node ids, or omit backendNodeId to target the document root.",
        error.FrameNotLoaded => "FrameNotLoaded: no page is loaded — call goto first, or pass `url` to a tool that takes one.",
        error.NavigationTimeout => "NavigationTimeout: no response arrived before the timeout, so the page is empty. Other sessions may be holding every connection (see --http-max-concurrent); retry goto or close idle sessions.",
        error.InvalidParams => "InvalidParams: the arguments don't fit this tool. Check names and types against the tool's input schema; `selector` parameters take plain CSS only.",
        error.InvalidSelector => "InvalidSelector: the selector argument is not a valid CSS selector. Only plain CSS is supported — playwright-style prefixes (text=, role=, xpath=) are not. Use findElement(role, name) for text/role lookup, or read tree/markdown to find a usable id/class.",
        error.InvalidNodeType => "InvalidNodeType: the matched element's type doesn't fit this action — fill needs an input, textarea or <select>, selectOption needs a <select>, setChecked needs a checkbox or radio, click/hover need an Element (or a text node inside one), press needs an Element. Check the tag with nodeDetails.",
        error.ScriptError => "ScriptError: the script didn't run — it has a syntax error or threw. waitForScript takes a JS expression with a truthy result (`window.ready === true`), not a function body: a top-level `return` is a syntax error here, though evaluate accepts one. Run the expression with evaluate to see what it throws.",
        error.ActionRefused => "ActionRefused: the element refused the action — it's disabled or read-only, there's no focused element for a press without a target, the page cancelled the edit (a beforeinput handler calling preventDefault), or the action is impossible here (a click can't uncheck a radio — check another radio in the group). Re-inspect with tree/interactiveElements.",
        error.Timeout => "Timeout: the waited-for condition never held within the timeout. Retry with a larger `timeout`, or check the page state first (tree/evaluate) — the condition may never become true.",
        error.NavigationFailed => "NavigationFailed: the page didn't settle after the navigation. Check the current URL with getUrl and retry.",
        error.Cancelled => "Cancelled: the call was aborted — the session was closed or another request interrupted it.",
        error.InternalError => "InternalError: an unexpected failure inside the browser, not an argument problem. Retry once; if it persists, it's a bug worth reporting.",
        error.OutOfMemory => "OutOfMemory: the browser ran out of memory. Close idle sessions or pages.",
    };
}

/// Outcome of running a tool against the page. A failure with a fixed message
/// (`errorMessage`) comes out as a Zig error on the enclosing `!ToolResult`;
/// `is_error = true` is the in-band signal for one whose text carries detail
/// the model needs.
pub const ToolResult = struct {
    text: []const u8,
    is_error: bool = false,
    /// The call left a different document current.
    navigated: bool = false,
    /// Only set when the caller passed `CallOpts.inline_image`.
    image: ?lp.screenshot.Prepared = null,
    /// Resolved before the action runs, because a navigation takes the node
    /// with it.
    selector: ?[]const u8 = null,
    /// Locators the tool resolved for itself, as a JSON object merged over the
    /// call's own args when `--save` records it. A tool that asks a model
    /// which element to act on writes the answer into the script this way, so
    /// the question is asked once instead of on every replay.
    replay_args: ?[]const u8 = null,
    /// An `extract` whose selectors matched elements with no data in them, so
    /// a recording shouldn't reuse its schema.
    no_data: bool = false,
    /// Set for the tools `Tool.reportsPageState` names.
    page_state: ?PageState = null,
    /// The engine that answered a `search`, or the last one that failed: with
    /// `.auto`, which keys are set doesn't say which one it was.
    search_engine: ?[]const u8 = null,
    /// Set when a JSON result was capped (e.g. `detectForms` `maxBytes`) so
    /// MCP can send a notice beside the valid JSON block.
    truncated_note: ?[]const u8 = null,
    /// What an in-band failure was, when something names it. Implies
    /// `is_error`; without it a client sees `tool_error`.
    failure: ?ErrorCode = null,
    /// Non-fatal diagnostic (e.g. partial `extract` misses). Currently only
    /// `Runtime.zig` reads it; MCP leaves `text` as pure JSON.
    warning: ?[]const u8 = null,

    pub fn errorCode(self: *const ToolResult) ?ErrorCode {
        if (!self.is_error) return null;
        return self.failure orelse .tool_error;
    }

    fn invalidParams(text: []const u8) ToolResult {
        return .{ .text = text, .is_error = true, .failure = .invalid_params };
    }
};

/// Where a call left the page. MCP serializes it as `structuredContent` so a
/// client reads the status without regexing `Navigated. HTTP 404
/// Not Found.` back apart. The transport drops null optionals rather than
/// writing them, so the matching `outputSchema` requires `url` alone.
pub const PageState = struct {
    url: []const u8,
    httpStatus: ?u16,
    title: ?[]const u8,
};

pub fn pageState(frame: *lp.Frame) PageState {
    return .{
        .url = frame.url,
        .httpStatus = frame._http_status,
        .title = frame.getTitle() catch null,
    };
}

const GotoParams = struct {
    url: [:0]const u8,
    timeout: ?u32 = null,
    waitUntil: lp.Config.WaitUntil = default_nav_wait,
    waitSelector: ?[:0]const u8 = null,
};

const UrlParams = struct {
    url: ?[:0]const u8 = null,
    timeout: ?u32 = null,
};

const ActionTarget = union(enum) {
    selector: []const u8,
    backend_node_id: NodeRegistry.Id,

    pub fn format(self: ActionTarget, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .selector => |sel| try writer.print("selector: {s}", .{sel}),
            .backend_node_id => |id| try writer.print("backendNodeId: {d}", .{id}),
        }
    }
};

const NodeAndPage = struct { node: *DOMNode, page: *lp.Frame, target: ActionTarget };

/// What the caller can do with a result beyond its text.
pub const CallOpts = struct {
    /// The caller can hand an image to a model.
    inline_image: bool = false,
    /// Fill in `ToolResult.selector`: a registry id means nothing in a later
    /// session, so `--save` cannot replay a call that used one.
    record: bool = false,
    /// Set to whether the call left another page loaded, or the same one at
    /// another fragment, so a replay has to `goto` there as well. Not in
    /// `ToolResult` because a call can move the page and then return an error.
    moved: ?*bool = null,
    /// Scripts parse the text, so only model-facing callers set it.
    nav_note: bool = false,
    /// Set by model-facing callers so results report the page's WebMCP
    /// tools whenever the set changes.
    page_tools_seen: ?*PageToolsSeen = null,
    /// Set by model-facing callers so `tree` can answer `delta`.
    tree_seen: ?*TreeSeen = null,
    /// The caller parses the result, so `evaluate` answers its value as JSON
    /// and `getCookies` fails rather than explain that no page is loaded.
    structured: bool = false,
    source: TelemetryTool.Source,
};

/// What a model last saw of the page's WebMCP tools. In the result rather
/// than spliced into the tool list, which would break the provider's prompt
/// cache, let a bad page schema fail the whole request, and lift page text
/// out of the untrusted position.
pub const PageToolsSeen = struct {
    // A root navigation keeps the frame id and a session restart reuses loader
    // ids, so it takes both to name a document.
    frame_id: ?u32 = null,
    loader_id: u32 = 0,
    generation: u32 = 0,
    any: bool = false,

    /// The frame's tools, if they changed since the last call; null when
    /// the set is the one last returned or has stayed empty.
    fn take(self: *PageToolsSeen, frame: *const lp.Frame) ?[]const *ModelContext.Tool {
        const mc = frame.window._model_context;
        const generation = if (mc) |m| m._generation else 0;
        const same_document = self.frame_id == frame._frame_id and self.loader_id == frame._loader_id;
        if (same_document and self.generation == generation) return null;

        const tools: []const *ModelContext.Tool = if (mc) |m| m.tools() else &.{};
        const had_any = same_document and self.any;
        self.* = .{ .frame_id = frame._frame_id, .loader_id = frame._loader_id, .generation = generation, .any = tools.len > 0 };
        if (!had_any and tools.len == 0) return null;
        return tools;
    }
};

/// The last tree a model was given whole, so a `delta` read can answer with
/// what changed since. Deltas leave it: each one tells everything since that
/// tree, and the model never has to fold one onto another.
pub const TreeSeen = struct {
    key: ?Key = null,
    text: std.ArrayList(u8) = .empty,

    /// What shapes the output besides the DOM. The frame and loader ids name
    /// the document, as in `PageToolsSeen`, and node ids are only stable
    /// within one.
    const Key = struct {
        frame_id: u32,
        loader_id: u32,
        root: NodeRegistry.Id,
        max_depth: ?u32,
        max_bytes: ?u32,
    };

    pub fn deinit(self: *TreeSeen, allocator: std.mem.Allocator) void {
        self.text.deinit(allocator);
    }

    /// Null when the model needs the full tree.
    fn delta(self: *const TreeSeen, arena: std.mem.Allocator, key: Key, text: []const u8) !?[]const u8 {
        const last = self.key orelse return null;
        if (!std.meta.eql(last, key)) return null;
        if (std.mem.eql(u8, self.text.items, text)) return "[unchanged since the last full tree]\n";
        return treeDelta(arena, self.text.items, text);
    }

    fn store(self: *TreeSeen, allocator: std.mem.Allocator, key: Key, text: []const u8) error{OutOfMemory}!void {
        self.key = null;
        self.text.clearRetainingCapacity();
        try self.text.appendSlice(allocator, text);
        self.key = key;
    }
};

/// Told about every call once it returns, failures included.
pub const Observer = struct {
    context: *anyopaque,
    onCall: *const fn (context: *anyopaque, tool_name: []const u8, arguments: ?std.json.Value, result: *const ToolResult, ms: u64, frame: ?*lp.Frame) void,
};

// An inline screenshot is re-sent on every turn; keep it within what models
// consume. Files written to `path` are full size.
pub const inline_image_max_width = 1280;
pub const inline_image_max_height = 4096;

pub fn call(
    arena: std.mem.Allocator,
    session: *lp.Session,
    registry: *NodeRegistry,
    tool_name: []const u8,
    arguments: ?std.json.Value,
    opts: CallOpts,
) ToolError!ToolResult {
    const start = lp.datetime.milliTimestamp(.awake);
    const maybe_tool = std.meta.stringToEnum(Tool, tool_name);
    var result = callInner(arena, session, registry, maybe_tool, tool_name, arguments, opts);
    if (opts.source != .script) {
        if (maybe_tool) |tool| result = restoreEchoedPlaceholders(arena, tool, arguments, result);
    }
    reportCall(session, maybe_tool, tool_name, arguments, opts.source, result, start);
    return result;
}

/// `$LP_*` placeholders are substituted into every string arg, so whatever a
/// tool echoes back from one (a redirected URL, a name in an error) carries
/// the secret. Only the values this call substituted are put back, so an
/// unrelated `LP_*` value that happens to show in the result stays as is.
/// Scripts treat page data as data and keep the value.
fn restoreEchoedPlaceholders(arena: std.mem.Allocator, tool: Tool, arguments: ?std.json.Value, result: ToolError!ToolResult) ToolError!ToolResult {
    var r = try result;
    var substituted: std.ArrayList([]const u8) = .empty;
    try collectSubstitutedNames(arena, tool, arguments, &substituted);
    if (substituted.items.len == 0) return r;
    r.text = try restorePlaceholders(arena, r.text, substituted.items);
    if (r.page_state) |*state| {
        state.url = try restorePlaceholders(arena, state.url, substituted.items);
        if (state.title) |title| state.title = try restorePlaceholders(arena, title, substituted.items);
    }
    return r;
}

/// Telemetry and the session's observer for one finished call. `call` does
/// this itself; a caller that settles a call outside it reports here.
pub fn reportCall(
    session: *lp.Session,
    maybe_tool: ?Tool,
    tool_name: []const u8,
    arguments: ?std.json.Value,
    source: TelemetryTool.Source,
    result: ToolError!ToolResult,
    start: u64,
) void {
    const id: u8 = if (maybe_tool) |t| t.telemetryId() else 0;
    session.browser.app.telemetry.recordTool(id, source, telemetryOutcome(result), start);
    if (session.tool_observer) |observer| {
        const reported: ToolResult = result catch |err| .{ .text = errorMessage(err), .is_error = true };
        observer.onCall(observer.context, tool_name, arguments, &reported, lp.datetime.milliTimestamp(.awake) -| start, session.currentFrame());
    }
}

fn telemetryOutcome(result: ToolError!ToolResult) TelemetryTool.Outcome {
    const r = result catch |err| return errorOutcome(err);
    if (r.failure == .invalid_params) return .invalid_params;
    return if (r.is_error) .is_error else .ok;
}

pub fn errorOutcome(err: ToolError) TelemetryTool.Outcome {
    return switch (err) {
        error.FrameNotLoaded => .frame_not_loaded,
        error.InvalidParams, error.InvalidSelector, error.InvalidNodeType, error.ScriptError => .invalid_params,
        error.ActionRefused => .action_refused,
        error.NodeNotFound => .node_not_found,
        error.NavigationFailed => .navigation_failed,
        error.NavigationTimeout => .navigation_timeout,
        error.Cancelled => .cancelled,
        error.Timeout => .timeout,
        error.InternalError, error.OutOfMemory => .internal,
    };
}

const PreparedArgs = union(enum) {
    ok: struct {
        /// Before `$LP_*` substitution, so a diagnostic can't echo a secret.
        normalized: ?std.json.Value,
        substituted: ?std.json.Value,
    },
    /// The in-band diagnostic to answer with.
    invalid: ToolResult,
};

/// What every call's arguments go through before dispatch.
fn prepareArgs(arena: std.mem.Allocator, tool: Tool, arguments: ?std.json.Value) ToolError!PreparedArgs {
    if (diagnoseArgs(arena, arguments)) |msg|
        return .{ .invalid = .invalidParams(msg) };
    // Must run before substituteStringArgs so the `key=="value"` secret-
    // redaction check there still triggers on PascalCase keys.
    const normalized = normalizeArgs(arena, tool, arguments) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.DuplicateField => return error.InvalidParams,
    };
    // After normalizeArgs so a PascalCase `Script` or a `null` isn't missed.
    if (diagnoseMissingRequired(arena, tool, normalized)) |msg|
        return .{ .invalid = .invalidParams(msg) };
    return .{ .ok = .{ .normalized = normalized, .substituted = try substituteStringArgs(arena, tool, normalized) } };
}

fn ParsedArgs(comptime T: type) type {
    return union(enum) {
        ok: T,
        /// The in-band diagnostic to answer with.
        invalid: ToolResult,
    };
}

/// `prepareArgs` then `parseArgs`, for the paths that bypass `call`.
fn parsePreparedArgs(comptime T: type, arena: std.mem.Allocator, tool: Tool, arguments: ?std.json.Value) ToolError!ParsedArgs(T) {
    const prepared = switch (try prepareArgs(arena, tool, arguments)) {
        .invalid => |result| return .{ .invalid = result },
        .ok => |args| args,
    };
    const parsed = parseArgs(T, arena, prepared.substituted) catch |err| {
        if (err == error.InvalidParams) {
            if (diagnoseArgTypes(arena, tool, prepared.normalized)) |msg|
                return .{ .invalid = .invalidParams(msg) };
        }
        return err;
    };
    return .{ .ok = parsed };
}

fn callInner(
    arena: std.mem.Allocator,
    session: *lp.Session,
    registry: *NodeRegistry,
    maybe_tool: ?Tool,
    tool_name: []const u8,
    arguments: ?std.json.Value,
    opts: CallOpts,
) ToolError!ToolResult {
    // In-band so an LLM that invented a tool name (e.g. OpenAI's internal
    // `multi_tool_use.parallel` wrapper) learns the name is wrong instead of
    // retrying it with different arguments.
    const tool = maybe_tool orelse return .{
        .text = try arena.print("Unknown tool: {s}", .{tool_name}),
        .is_error = true,
    };
    const prepared = switch (try prepareArgs(arena, tool, arguments)) {
        .invalid => |result| return result,
        .ok => |args| args,
    };
    const normalized = prepared.normalized;
    const substituted = prepared.substituted;

    // Before dispatch, because a navigation takes the node with it. Gated on
    // `isRecorded` because `SelectorPath.build` is the expensive part of a tool
    // call and the read-only tools that take a `backendNodeId` -- tree,
    // markdown, html, nodeDetails -- would only have it thrown away.
    const selector = if (opts.record and tool.isRecorded())
        selectorForArgs(arena, session, registry, substituted)
    else
        null;

    const loader_before = if (session.currentFrame()) |f| f._loader_id else null;
    // Before dispatch: once the jump lands, the frame is already at the url.
    const jumps_from: ?[]const u8 = if (tool.navigatesToUrl() and jumpsFragment(arena, session.currentFrame(), substituted))
        try arena.dupe(u8, session.currentFrame().?.url)
    else
        null;
    defer if (opts.moved) |moved| {
        moved.* = if (session.currentFrame()) |frame| isLoaded(frame) and
            (frame._loader_id != loader_before or
                (jumps_from != null and !std.mem.eql(u8, jumps_from.?, frame.url))) else false;
    };
    var result = dispatch(arena, session, registry, tool, substituted, opts) catch |err| {
        if (err == error.NavigationFailed) {
            if (formatNavigationError(arena, session)) |text|
                return .{ .text = text, .is_error = true, .failure = .navigation_failed };
        }
        if (err == error.InvalidParams) {
            if (diagnoseArgTypes(arena, tool, normalized)) |msg|
                return .invalidParams(msg);
        }
        return err;
    };
    result.selector = selector;
    if (session.currentFrame()) |frame| result.navigated = frame._loader_id != loader_before;
    if (opts.nav_note) {
        if (session.currentFrame()) |frame| {
            if (result.navigated) {
                if (try weaknessNote(arena, frame)) |n| result.text = try arena.print("{s}\n\n{s}", .{ n, result.text });
            }
            const note = if (result.navigated)
                try navErrorNote(arena, frame)
            else if (tool.navigatesToUrl())
                try movedNote(arena, substituted, frame)
            else
                null;
            if (note) |n| result.text = try arena.print("{s}\n\n{s}", .{ n, result.text });
        }
    }
    if (opts.page_tools_seen) |seen| {
        if (session.currentFrame()) |frame| {
            // pageTools has just listed them.
            const changed = seen.take(frame);
            if (tool != .pageTools) {
                if (try pageToolsNote(arena, changed)) |n| result.text = try arena.print("{s}\n\n{s}", .{ n, result.text });
            }
        }
    }
    if (tool.reportsPageState()) {
        if (session.currentFrame()) |frame| result.page_state = pageState(frame);
    }
    return result;
}

/// The CSS selector for a call's `backendNodeId`, so the call can be recorded
/// in a form that still resolves in a later session.
fn selectorForArgs(
    arena: std.mem.Allocator,
    session: *lp.Session,
    registry: *NodeRegistry,
    arguments: ?std.json.Value,
) ?[]const u8 {
    const args = arguments orelse return null;
    if (args != .object) return null;
    if (args.object.contains("selector")) return null;
    const id = args.object.get("backendNodeId") orelse return null;
    if (id != .integer) return null;

    const node = registry.lookup_by_id.get(std.math.cast(NodeRegistry.Id, id.integer) orelse return null) orelse return null;
    const el = node.dom.is(Element) orelse return null;
    const frame = session.currentFrame() orelse return null;
    return selectorFor(arena, frame, el);
}

/// The simplest selector that resolves to `el` again under the first-match
/// semantics the action tools use, or null when none could be built.
pub fn selectorFor(arena: std.mem.Allocator, frame: *lp.Frame, el: *Element) ?[]const u8 {
    return SelectorPath.init(arena, frame).build(el) catch null;
}

fn dispatch(
    arena: std.mem.Allocator,
    session: *lp.Session,
    registry: *NodeRegistry,
    tool: Tool,
    substituted: ?std.json.Value,
    opts: CallOpts,
) ToolError!ToolResult {
    return switch (tool) {
        .goto => try execGoto(arena, session, registry, substituted),
        .search => search.exec(arena, session, substituted),
        .markdown => .{ .text = try execMarkdown(arena, session, registry, substituted) },
        .html => .{ .text = try execHtml(arena, session, registry, substituted) },
        .screenshot => try execScreenshot(arena, session, registry, substituted, opts.inline_image),
        .links => .{ .text = try execLinks(arena, session, registry, substituted) },
        .tree => .{ .text = try execTree(arena, session, registry, substituted, opts.tree_seen) },
        .nodeDetails => .{ .text = try execNodeDetails(arena, session, registry, substituted) },
        .interactiveElements => .{ .text = try execInteractiveElements(arena, session, registry, substituted) },
        .structuredData => .{ .text = try execStructuredData(arena, session, registry, substituted) },
        .detectForms => try execDetectForms(arena, session, registry, substituted),
        .click => .{ .text = try execClick(arena, session, registry, substituted) },
        .fill => execFill(arena, session, registry, substituted),
        .scroll => .{ .text = try execScroll(arena, session, registry, substituted) },
        .waitForSelector => .{ .text = try execWaitForSelector(arena, session, registry, substituted) },
        .waitForScript => .{ .text = try execWaitForScript(arena, session, substituted) },
        .waitForState => .{ .text = try execWaitForState(arena, session, substituted) },
        .hover => .{ .text = try execHover(arena, session, registry, substituted) },
        .press => .{ .text = try execPress(arena, session, registry, substituted) },
        .selectOption => .{ .text = try execSelectOption(arena, session, registry, substituted) },
        .setChecked => .{ .text = try execSetChecked(arena, session, registry, substituted) },
        .findElement => execFindElement(arena, session, registry, substituted),
        .evaluate => execEvaluate(arena, session, registry, substituted, if (opts.structured) .json else .text),
        .extract => execExtract(arena, session, registry, substituted),
        .classify => classify.exec(arena, session, registry, substituted),
        .acceptCookies => consent.exec(arena, session, registry, substituted),
        .login => login.exec(arena, session, registry, substituted),
        .getEnv => .{ .text = try execGetEnv(arena, substituted) },
        .consoleLogs => .{ .text = try execConsoleLogs(arena, session) },
        .popups => execPopups(arena, session, registry, substituted),
        .getUrl => .{ .text = try execGetUrl(session) },
        .getCookies => .{ .text = try execGetCookies(arena, session, substituted, opts.structured) },
        .setCookies => .{ .text = try execSetCookies(arena, session, substituted) },
        .getClipboard => .{ .text = try execGetClipboard(arena, session) },
        .download => try execDownload(arena, session, substituted),
        .pageTools => .{ .text = try execPageTools(arena, session) },
        .callPageTool => execCallPageTool(arena, session, registry, substituted),
    };
}

fn formatNavigationError(arena: std.mem.Allocator, session: *lp.Session) ?[]const u8 {
    const frame = session.currentFrame() orelse return null;
    const err = frame._last_navigate_error orelse return null;
    return arena.print("navigation failed: {s}", .{@errorName(err)}) catch null;
}

/// Run JavaScript against the current page. The script need not be
/// 0-terminated; a copy is made internally.
pub fn evalScript(
    arena: std.mem.Allocator,
    session: *lp.Session,
    registry: *NodeRegistry,
    script: []const u8,
) ToolError!ToolResult {
    const z = try arena.dupeSentinel(u8, script, 0);
    const page = try ensurePage(arena, session, registry, null, null);
    return runEval(arena, page, z, null, .default, .text);
}

/// Schema-driven extraction. The schema is parsed in Zig so a syntax error
/// surfaces here instead of as a confusing V8 SyntaxError on the spliced
/// walker.
pub fn extract(
    arena: std.mem.Allocator,
    session: *lp.Session,
    registry: *NodeRegistry,
    schema_json: []const u8,
    url: ?[:0]const u8,
    timeout: ?u32,
) ToolError!ToolResult {
    const trimmed = std.mem.trim(u8, schema_json, &std.ascii.whitespace);
    if (trimmed.len == 0 or trimmed[0] != '{') return error.InvalidParams;
    const valid = try std.json.validate(arena, schema_json);
    if (!valid) return error.InvalidParams;

    const script = try std.mem.concatWithSentinel(arena, u8, &.{ schema_walker_prefix, schema_json, schema_walker_suffix }, 0);
    const page = try ensurePage(arena, session, registry, url, timeout);
    var result = try runEval(arena, page, script, null, .default, .text);
    if (!result.is_error) {
        // JSON.stringify escapes newlines, so a raw '\n' is always our delimiter.
        if (std.mem.findScalar(u8, result.text, '\n')) |nl| {
            const missed_json = result.text[0..nl];
            if (try formatMissedExtractFields(arena, missed_json)) |warning| {
                result.text = result.text[nl + 1 ..];
                result.warning = warning;
            }
        }
        // Checked here, on the full text: callers cap what they pass on.
        result.no_data = isEmptyJson(arena, result.text);
    }
    return result;
}

fn formatMissedExtractFields(arena: std.mem.Allocator, missed_json: []const u8) ToolError!?[]const u8 {
    const fields = std.json.parseFromSliceLeaky([]const []const u8, arena, missed_json, .{}) catch |err|
        return if (err == error.OutOfMemory) ToolError.OutOfMemory else null;
    if (fields.len == 0) return null;
    var aw: std.Io.Writer.Allocating = .init(arena);
    aw.writer.print("extract: selector matched no element for {s}: ", .{
        if (fields.len == 1) "field" else "fields",
    }) catch return ToolError.OutOfMemory;
    for (fields, 0..) |field, i| {
        if (i > 0) aw.writer.writeAll(", ") catch return ToolError.OutOfMemory;
        aw.writer.writeAll(field) catch return ToolError.OutOfMemory;
    }
    return aw.written();
}

/// JSON with no data in it: `null`, `""`, or arrays and objects made only of
/// those, like `[]` or `[{"title": null}]`. Empty text isn't JSON, so it is
/// not: a script that returns nothing prints nothing, and may only act.
pub fn isEmptyJson(arena: std.mem.Allocator, output: []const u8) bool {
    const trimmed = std.mem.trim(u8, output, &std.ascii.whitespace);
    if (trimmed.len == 0) return false;
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, trimmed, .{}) catch return false;
    return isEmptyValue(value);
}

fn isEmptyValue(value: std.json.Value) bool {
    return switch (value) {
        .null => true,
        .string => |s| s.len == 0,
        .array => |a| for (a.items) |item| {
            if (!isEmptyValue(item)) break false;
        } else true,
        .object => |o| for (o.values()) |item| {
            if (!isEmptyValue(item)) break false;
        } else true,
        .bool, .integer, .float, .number_string => false,
    };
}

// The schema literal is spliced between prefix and suffix verbatim — a format
// string here would collide with the `{`/`}` throughout the walker body.
const schema_walker_prefix =
    \\(function(schema){
    \\  // A bad selector otherwise surfaces as a bare SyntaxError naming neither
    \\  // the selector nor the field.
    \\  function query(el, sel, all, path){
    \\    try { return all ? el.querySelectorAll(sel) : el.querySelector(sel); }
    \\    catch (e) { throw new Error('extract: invalid CSS selector ' + JSON.stringify(sel) + ' at ' + path + (el === document ? ' (standard CSS only)' : ' (standard CSS only, matched inside the item)')); }
    \\  }
    \\  function valueOf(m, inner, path){
    \\    if (inner.fields) {
    \\      const r = {};
    \\      for (const k in inner.fields) r[k] = ext(m, inner.fields[k], path + '.' + k);
    \\      return r;
    \\    }
    \\    if (inner.attr) {
    \\      const raw = m.getAttribute(inner.attr);
    \\      // Resolve href/src like the DOM .href/.src properties do, so extracted
    \\      // URLs are usable by goto.
    \\      if (raw !== null && (inner.attr === 'href' || inner.attr === 'src')) {
    \\        try { return new URL(raw, document.baseURI).href; } catch (e) { return raw; }
    \\      }
    \\      return raw;
    \\    }
    \\    return m.textContent.trim();
    \\  }
    \\  function ext(el, v, path, missed, key){
    \\    if (typeof v === 'string') {
    \\      if (v === '') return el.textContent.trim();
    \\      const m = query(el, v, false, path);
    \\      if (!m) { if (missed) missed.push(key); return null; }
    \\      return m.textContent.trim();
    \\    }
    \\    if (Array.isArray(v)) {
    \\      const inner = typeof v[0] === 'string' ? { selector: v[0] } : v[0];
    \\      let matches = Array.from(query(el, inner.selector, true, path));
    \\      if (typeof inner.limit === 'number') matches = matches.slice(0, inner.limit);
    \\      const item = path + '[]';
    \\      return matches.map(function(m){ return valueOf(m, inner, item); });
    \\    }
    \\    const t = v.selector ? query(el, v.selector, false, path) : el;
    \\    if (!t) { if (missed) missed.push(key); return null; }
    \\    return valueOf(t, v, path);
    \\  }
    \\  const out = {};
    \\  let any = false;
    \\  const missed = [];
    \\  for (const k in schema) {
    \\    // Only top-level fields pass `missed`, so nested fields do not warn.
    \\    out[k] = ext(document, schema[k], k, missed, k);
    \\    const v = out[k];
    \\    // A resolved array — even empty — is a real result (e.g. a page with
    \\    // zero comments); only an all-null schema means every selector missed.
    \\    if (v !== null) any = true;
    \\  }
    \\  if (!any) throw new Error("extract: no schema selector matched any element — inspect the page with tree/markdown and retry with corrected selectors");
    \\  return missed.length ? JSON.stringify(missed) + '\n' + JSON.stringify(out) : JSON.stringify(out);
    \\})(
;
const schema_walker_suffix = ")";

/// The response status of the frame's own document, as `403 Forbidden`, or
/// "unknown" before any response has arrived. `Frame.httpMetadata` has carried
/// this all along and only the `fetch` CLI path ever read it, so an agent that
/// navigated into a 403 or a 404 had no way to tell and would read the error
/// page as content.
fn navStatus(arena: std.mem.Allocator, frame: *const lp.Frame) []const u8 {
    const status = frame._http_status orelse return "unknown";
    // `std.http.Status` is an enum(u10) and `_http_status` is only clamped to
    // u16 (`http.getResponseCode`), so a server answering with a 4-digit code
    // would make the cast illegal behaviour rather than an unknown phrase.
    const phrase = if (status > 599) "" else @as(std.http.Status, @fromBackingInt(@intCast(status))).phrase() orelse "";
    if (phrase.len == 0) return arena.print("{d}", .{status}) catch "unknown";
    return arena.print("{d} {s}", .{ status, phrase }) catch "unknown";
}

/// Otherwise the model takes the current page for the URL it asked for.
fn movedNote(arena: std.mem.Allocator, arguments: ?std.json.Value, frame: *const lp.Frame) !?[]const u8 {
    const args = arguments orelse return null;
    if (args != .object) return null;
    const url = switch (args.object.get("url") orelse return null) {
        .string => |s| s,
        else => return null,
    };
    if (url.len == 0 or std.mem.eql(u8, url, frame.url)) return null;
    return try arena.print("The page is at {s}, not {s}: a redirect or an in-page navigation moved it, and this reads it as it is. Use goto to reload {s}.", .{ frame.url, url, url });
}

fn pageToolsNote(arena: std.mem.Allocator, changed: ?[]const *ModelContext.Tool) ToolError!?[]const u8 {
    const tools = changed orelse return null;
    if (tools.len == 0) return "The page no longer registers WebMCP tools.";
    return try arena.print("The page registers WebMCP tools; callPageTool runs one:\n{s}", .{try pageToolsJson(arena, tools)});
}

/// What a full browser would have shown that this page's reads will lack.
/// Only the signals that change what the model should do; canvas 2D is left
/// out because fingerprinting scripts paint on most pages.
fn weaknessNote(arena: std.mem.Allocator, frame: *const lp.Frame) !?[]const u8 {
    const status = &frame.page.status;
    var notes: std.ArrayList([]const u8) = .empty;
    if (status.unsupported.get(.webgl) > 0) {
        try notes.append(arena, "The page asked for WebGL, which Lightpanda does not provide: anything it renders that way is missing.");
    }
    const iframes = status.skipped.get(.iframe);
    if (iframes > 0) {
        try notes.append(arena, try arena.print("{d} iframe(s) were not loaded: subframe loading is off.", .{iframes}));
    }
    if (status.resource_challenge) |challenge| {
        try notes.append(arena, try arena.print("A {s} bot challenge blocked some of the page's own requests: content they load is missing.", .{@tagName(challenge)}));
    } else {
        const blocked = status.blocked.total();
        if (blocked > 0) {
            try notes.append(arena, try arena.print("{d} of the page's own request(s) were refused with HTTP 403/429, likely bot detection or rate limiting: content they load is missing.", .{blocked}));
        }
    }
    if (notes.items.len == 0) {
        return null;
    }
    return try std.mem.join(arena, " ", notes.items);
}

/// A document arrived, but not the one asked for: an error page or a bot
/// challenge.
pub fn navError(frame: *const lp.Frame) ?enum { http_error, blocked } {
    if (frame._bot_challenge != null) return .blocked;
    const status = frame._http_status orelse return null;
    return if (status >= 400) .http_error else null;
}

/// Error and challenge pages would otherwise read as the requested content.
fn navErrorNote(arena: std.mem.Allocator, frame: *const lp.Frame) !?[]const u8 {
    return switch (navError(frame) orelse return null) {
        .blocked => try arena.print("Blocked by a {s} bot challenge (HTTP {s}): this is not the requested content.", .{ @tagName(frame._bot_challenge.?), navStatus(arena, frame) }),
        .http_error => try arena.print("HTTP {s}: this is likely an error or rate-limit page, not the requested content.", .{navStatus(arena, frame)}),
    };
}

fn parseGotoSelector(arena: std.mem.Allocator, raw: []const u8) ToolError!lp.Session.Runner.WaitSelector {
    return lp.Session.Runner.parseWaitSelector(arena, raw) catch |err| switch (err) {
        error.OutOfMemory => ToolError.OutOfMemory,
        else => ToolError.InvalidSelector,
    };
}

fn gotoSelectorResult(
    arena: std.mem.Allocator,
    result: lp.Session.Runner.WaitResult,
    sel: []const u8,
    status: []const u8,
    within_page: bool,
) ToolError!ToolResult {
    return switch (result) {
        .completed => .{
            .text = (if (within_page)
                arena.print("Navigated within the page (matched waitSelector {f}). HTTP {s}.", .{ std.json.fmt(sel, .{}), status })
            else
                arena.print("Navigated (matched waitSelector {f}). HTTP {s}.", .{ std.json.fmt(sel, .{}), status })) catch return ToolError.InternalError,
        },
        .timeout => .{
            .text = (if (within_page)
                arena.print("Navigated within the page (HTTP {s}) but waitSelector {f} did not match before the timeout.", .{ status, std.json.fmt(sel, .{}) })
            else
                arena.print("Navigation started (HTTP {s}) but waitSelector {f} did not match before the timeout.", .{ status, std.json.fmt(sel, .{}) })) catch return ToolError.InternalError,
            .is_error = true,
            .failure = .timeout,
        },
    };
}

fn execGoto(arena: std.mem.Allocator, session: *lp.Session, registry: *NodeRegistry, arguments: ?std.json.Value) ToolError!ToolResult {
    const args = try parseArgs(GotoParams, arena, arguments);
    const wait_selector = if (args.waitSelector) |raw| try parseGotoSelector(arena, raw) else null;
    const current = session.currentFrame();
    const url = try resolveNavigationUrl(arena, current, args.url);
    if (current) |frame| if (try navigateFragment(frame, url)) {
        if (wait_selector) |sel| {
            const frame_id = frame._frame_id;
            var runner = session.runner(.{});
            var conditions = [_]lp.Session.Runner.WaitCondition{.{
                .frame_id = frame_id,
                .until = args.waitUntil,
                .selector = sel,
            }};
            const result = runner.waitResult(args.timeout orelse default_nav_timeout_ms, &conditions) catch |err| {
                return if (err == error.Cancelled) ToolError.Cancelled else ToolError.NavigationFailed;
            };
            if (conditions[0].status == .err) return ToolError.NavigationFailed;
            // Re-fetch after waiting: a handler may have replaced or closed the page.
            const live = session.livePage(frame_id) orelse return ToolError.NavigationFailed;
            if (live.frame._last_navigate_error != null) return ToolError.NavigationFailed;
            const status = navStatus(arena, &live.frame);
            return gotoSelectorResult(arena, result, args.waitSelector.?, status, true);
        }
        return .{ .text = "Navigated within the page." };
    };
    const result = (try performGoto(session, registry, url, .{ .timeout = args.timeout, .wait_until = args.waitUntil, .wait_selector = wait_selector })).result;
    const status = if (session.currentFrame()) |frame| navStatus(arena, frame) else "unknown";
    if (args.waitSelector) |sel| {
        return gotoSelectorResult(arena, result, sel, status, false);
    }
    return switch (result) {
        .completed => .{
            .text = arena.print("Navigated. HTTP {s}.", .{status}) catch return ToolError.InternalError,
        },
        .timeout => .{
            .text = arena.print("Navigation started (HTTP {s}) but the page did not finish loading before the timeout.", .{status}) catch return ToolError.InternalError,
        },
    };
}

/// Duped out of the client before `deinit` takes it; otherwise the model sees
/// only the error name.
pub const Failure = zenai.http.ErrorDetail;

/// `subject` failed against a remote API, with the status and message it gave.
pub fn apiFailed(arena: std.mem.Allocator, subject: []const u8, err: anyerror, detail: Failure) ToolError!ToolResult {
    var aw: std.Io.Writer.Allocating = .init(arena);
    aw.writer.print("{s} ", .{subject}) catch return ToolError.OutOfMemory;
    writeFailure(&aw.writer, err, detail) catch return ToolError.OutOfMemory;
    return .{ .text = aw.written(), .is_error = true };
}

/// Newlines in API-provided text would break the numbered-list markdown.
pub fn writeSingleLine(w: *std.Io.Writer, text: []const u8) !void {
    var it = std.mem.tokenizeAny(u8, text, "\r\n");
    var first = true;
    while (it.next()) |chunk| {
        if (!first) {
            try w.writeByte(' ');
        }
        first = false;
        try w.writeAll(chunk);
    }
}

pub fn writeFailure(w: *std.Io.Writer, err: anyerror, detail: Failure) !void {
    try w.print("failed: {s}", .{@errorName(err)});
    if (detail.status) |status| try w.print(" (HTTP {d})", .{status});
    if (detail.message) |message| {
        try w.writeAll(": ");
        try writeSingleLine(w, message);
    }
}

fn renderFrameMarkdown(arena: std.mem.Allocator, frame: *lp.Frame) ToolError![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    lp.markdown.dump(.{ .root = frame.document.asNode() }, .{}, &aw.writer, frame) catch
        return ToolError.InternalError;
    return aw.written();
}

fn execMarkdown(arena: std.mem.Allocator, session: *lp.Session, registry: *NodeRegistry, arguments: ?std.json.Value) ToolError![]const u8 {
    const Params = struct {
        selector: ?[]const u8 = null,
        backendNodeId: ?NodeRegistry.Id = null,
        maxBytes: ?u32 = null,
        strip: lp.dump.Opts.Strip = .{},
        url: ?[:0]const u8 = null,
        alternate: bool = false,
        timeout: ?u32 = null,
    };
    const args = try parseArgsOrDefault(Params, arena, arguments);
    const timer: std.Io.Timestamp = .now(lp.io, .boot);
    const page = try ensurePage(arena, session, registry, args.url, args.timeout);
    // Resolved hrefs land in local_arena, and no JS call returns to reset it.
    defer page.resetLocalArena();

    if (args.alternate) {
        // The alternate stands for the whole page, like `fetch --markdown-alternate`.
        if (args.selector != null or args.backendNodeId != null) return ToolError.InvalidParams;
        const elapsed: u32 = @intCast(timer.untilNow(lp.io, .boot).toMilliseconds());
        const remaining = (args.timeout orelse default_nav_timeout_ms) -| elapsed;
        if (try readMarkdownAlternate(arena, session, page, args.maxBytes, remaining)) |text| return text;
    }

    const node = try resolveScope(session, registry, page, args.selector, args.backendNodeId);
    const state = lp.RenderTree.resolve(arena, node, args.strip, page) catch return ToolError.OutOfMemory;

    var aw: std.Io.Writer.Allocating = .init(arena);
    lp.markdown.dump(state, .{ .max_bytes = args.maxBytes }, &aw.writer, page) catch return ToolError.InternalError;
    return aw.written();
}

/// The page's `<link rel="alternate" type="text/markdown">`, loaded in a page
/// of its own so the current page stays where it is. Null when there is no
/// such link, the page failed, or the alternate doesn't load as markdown
/// within `timeout_ms`.
fn readMarkdownAlternate(arena: std.mem.Allocator, session: *lp.Session, frame: *lp.Frame, max_bytes: ?u32, timeout_ms: u32) ToolError!?[]const u8 {
    const page = (lp.markdown.openAlternate(arena, session, frame) catch |err| return switch (err) {
        error.OutOfMemory => ToolError.OutOfMemory,
        else => ToolError.InternalError,
    }) orelse return null;
    defer page.close();

    var runner = session.runner(.{});
    var conditions = [_]lp.Session.Runner.WaitCondition{.{ .frame_id = page.frame_id, .until = default_nav_wait }};
    // A timeout leaves the alternate unloaded, so the check below falls back
    // to the page; a failed wait is an error.
    _ = runner.waitResult(timeout_ms, &conditions) catch |err| return switch (err) {
        error.Cancelled => ToolError.Cancelled,
        error.OutOfMemory => ToolError.OutOfMemory,
        else => ToolError.InternalError,
    };

    const alternate = page.frame() orelse return null;
    if (!lp.markdown.isAlternateLoaded(alternate)) return null;
    // Say which source this is: the alternate can differ from the rendered page.
    var aw: std.Io.Writer.Allocating = .init(arena);
    aw.writer.print("<!-- markdown alternate: {s} -->\n", .{alternate.url}) catch return ToolError.OutOfMemory;
    lp.markdown.dumpAlternate(alternate, max_bytes, &aw.writer) catch return ToolError.InternalError;
    return aw.written();
}

/// The node a read tool works on: the selector match, the registry node, or
/// the whole document. All three live in the current frame.
pub fn resolveScope(session: *lp.Session, registry: *NodeRegistry, page: *lp.Frame, selector: ?[]const u8, node_id: ?NodeRegistry.Id) ToolError!*DOMNode {
    if (selector) |sel| return (try resolveBySelector(session, sel)).node;
    return (try resolveOptionalNode(registry, node_id)) orelse page.document.asNode();
}

const HtmlParams = struct {
    selector: ?[]const u8 = null,
    backendNodeId: ?NodeRegistry.Id = null,
    maxBytes: ?u32 = null,
    strip: lp.dump.Opts.Strip = .{},
    url: ?[:0]const u8 = null,
    timeout: ?u32 = null,
};

fn execHtml(arena: std.mem.Allocator, session: *lp.Session, registry: *NodeRegistry, arguments: ?std.json.Value) ToolError![]const u8 {
    const args = try parseArgsOrDefault(HtmlParams, arena, arguments);
    const page = try ensurePage(arena, session, registry, args.url, args.timeout);
    defer page.resetLocalArena();

    const target = try resolveScope(session, registry, page, args.selector, args.backendNodeId);
    const state = lp.RenderTree.resolve(arena, target, args.strip, page) catch return ToolError.OutOfMemory;
    var aw: std.Io.Writer.Allocating = .init(arena);
    lp.dump.render(state, .{ .max_bytes = args.maxBytes }, &aw.writer, page) catch return ToolError.InternalError;
    return aw.written();
}

fn execScreenshot(arena: std.mem.Allocator, session: *lp.Session, registry: *NodeRegistry, arguments: ?std.json.Value, inline_image: bool) ToolError!ToolResult {
    const Params = struct {
        path: ?[]const u8 = null,
        selector: ?[]const u8 = null,
        backendNodeId: ?NodeRegistry.Id = null,
        fullPage: bool = false,
        mode: lp.screenshot.Mode = .reader,
        strip: lp.dump.Opts.Strip = .{},
        url: ?[:0]const u8 = null,
        timeout: ?u32 = null,
    };
    const args = try parseArgsOrDefault(Params, arena, arguments);
    if (args.path) |path| {
        if (!isPathSafe(path)) return .{ .text = unsafe_path_message, .is_error = true };
    } else if (!inline_image) {
        return .{ .text = "pass `path`: this client cannot display an inline image", .is_error = true };
    }
    const page = try ensurePage(arena, session, registry, args.url, args.timeout);
    const scope = try resolveScope(session, registry, page, args.selector, args.backendNodeId);
    const state = lp.RenderTree.resolve(arena, scope, args.strip, page) catch return ToolError.OutOfMemory;
    var opts: lp.screenshot.Opts = .fromViewport(page.page.getViewport(), args.fullPage, args.mode);
    // The tool is for seeing where things are, not what the page looks like
    opts.outline = true;
    var prepared = lp.screenshot.preparePng(arena, state, opts, page) catch
        return ToolError.InternalError;

    if (args.path) |path| {
        const content_height = writePng(&prepared, path) catch |err| return writeError(arena, path, err);
        // The renderer reports the content height; a fixed strip is its own height.
        const height = if (prepared.opts.height == 0) content_height else prepared.opts.height;
        return .{ .text = arena.print("Saved {d}x{d} PNG to {s}", .{ prepared.opts.width, height, absolutePath(arena, path) }) catch return ToolError.OutOfMemory };
    }

    prepared.fit(inline_image_max_width, inline_image_max_height) catch return ToolError.InternalError;
    return .{
        .text = arena.print("PNG, {d}x{d}", .{ prepared.opts.width, prepared.opts.height }) catch return ToolError.OutOfMemory,
        .image = prepared,
    };
}

fn writePng(prepared: *const lp.screenshot.Prepared, path: []const u8) !u32 {
    const file = try std.Io.Dir.cwd().createFile(lp.io, path, .{ .truncate = true });
    defer file.close(lp.io);
    var buf: [8 * 1024]u8 = undefined;
    var writer = file.writer(lp.io, &buf);
    const height = try prepared.write(&writer.interface);
    try writer.interface.flush();
    return height;
}

fn execLinks(arena: std.mem.Allocator, session: *lp.Session, registry: *NodeRegistry, arguments: ?std.json.Value) ToolError![]const u8 {
    const Params = struct {
        limit: ?u32 = null,
        url: ?[:0]const u8 = null,
        timeout: ?u32 = null,
    };
    const args = try parseArgsOrDefault(Params, arena, arguments);
    const page = try ensurePage(arena, session, registry, args.url, args.timeout);

    var links_list = lp.links.collectLinks(arena, page.document.asNode(), page) catch
        return ToolError.InternalError;
    if (args.limit) |limit| {
        links_list = links_list[0..@min(limit, links_list.len)];
    }
    lp.links.registerNodes(links_list, registry) catch
        return ToolError.InternalError;
    return renderJson(arena, links_list, .{});
}

fn execTree(arena: std.mem.Allocator, session: *lp.Session, registry: *NodeRegistry, arguments: ?std.json.Value, seen: ?*TreeSeen) ToolError![]const u8 {
    const TreeParams = struct {
        url: ?[:0]const u8 = null,
        backendNodeId: ?u32 = null,
        maxDepth: ?u32 = null,
        maxBytes: ?u32 = null,
        timeout: ?u32 = null,
        delta: bool = false,
    };
    const args = try parseArgsOrDefault(TreeParams, arena, arguments);
    const page = try ensurePage(arena, session, registry, args.url, args.timeout);

    const root_node = (try resolveOptionalNode(registry, args.backendNodeId)) orelse page.document.asNode();
    const st = lp.SemanticTree.init(arena, root_node, .{ .persisted = registry }, page, .{
        .max_depth = args.maxDepth orelse std.math.maxInt(u32) - 1,
        .max_bytes = args.maxBytes,
    }) catch return ToolError.NodeNotFound;

    var aw: std.Io.Writer.Allocating = .init(arena);
    st.textStringify(&aw.writer) catch return ToolError.InternalError;
    const text = aw.written();

    const key: TreeSeen.Key = .{
        .frame_id = page._frame_id,
        .loader_id = page._loader_id,
        .root = args.backendNodeId orelse 0,
        .max_depth = args.maxDepth,
        .max_bytes = args.maxBytes,
    };
    // A caller that keeps no baseline gets the first-call answer.
    const none: TreeSeen = .{};
    const last: *const TreeSeen = seen orelse &none;
    if (args.delta) {
        if (last.delta(arena, key, text) catch return ToolError.OutOfMemory) |changes| return changes;
    }
    if (seen) |s| try s.store(session.browser.app.allocator, key, text);
    if (!args.delta) return text;
    return arena.print("[full tree]\n{s}", .{text}) catch return ToolError.OutOfMemory;
}

/// A `tree` line, split up for `treeDelta`.
const TreeLine = struct {
    id: NodeRegistry.Id,
    /// 0 for the walk root: registry ids start at 1.
    parent: NodeRegistry.Id,
    depth: usize,
    /// Without the indent.
    text: []const u8,
};

/// Null when a line doesn't lead with a backendNodeId, as `maxBytes`
/// markers don't, or an id repeats.
fn parseTreeLines(arena: std.mem.Allocator, text: []const u8, index: *std.AutoHashMapUnmanaged(NodeRegistry.Id, u32)) !?[]const TreeLine {
    var lines: std.ArrayList(TreeLine) = .empty;
    var open: std.ArrayList(u32) = .empty;
    var it = std.mem.tokenizeScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimStart(u8, raw, " ");
        const depth = raw.len - line.len;
        const digits = std.mem.findNone(u8, line, "0123456789") orelse line.len;
        const id = std.fmt.parseInt(NodeRegistry.Id, line[0..digits], 10) catch return null;
        while (open.getLastOrNull()) |p| {
            if (lines.items[p].depth < depth) break;
            _ = open.pop();
        }
        const gop = try index.getOrPut(arena, id);
        if (gop.found_existing) return null;
        gop.value_ptr.* = @intCast(lines.items.len);
        const parent = if (open.getLastOrNull()) |p| lines.items[p].id else 0;
        try open.append(arena, @intCast(lines.items.len));
        try lines.append(arena, .{ .id = id, .parent = parent, .depth = depth, .text = line });
    }
    return lines.items;
}

/// `new_text` as changes to `old_text`, two renderings of the same tree. Null
/// when that isn't shorter than half the tree, or can't be said exactly: kept
/// nodes that swapped places would need moves.
fn treeDelta(arena: std.mem.Allocator, old_text: []const u8, new_text: []const u8) !?[]const u8 {
    var old_index: std.AutoHashMapUnmanaged(NodeRegistry.Id, u32) = .empty;
    var new_index: std.AutoHashMapUnmanaged(NodeRegistry.Id, u32) = .empty;
    const old = (try parseTreeLines(arena, old_text, &old_index)) orelse return null;
    const new = (try parseTreeLines(arena, new_text, &new_index)) orelse return null;

    var o: usize = 0;
    for (new) |line| {
        if (!old_index.contains(line.id)) continue;
        while (!new_index.contains(old[o].id)) o += 1;
        if (old[o].id != line.id) return null;
        o += 1;
    }

    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.writeAll("[changes since the last full tree: - removed with its subtree, ~ changed, + added]\n");
    var changes: usize = 0;
    for (old) |line| {
        if (new_index.contains(line.id)) continue;
        if (line.parent != 0 and !new_index.contains(line.parent)) continue;
        try w.print("- {d}\n", .{line.id});
        changes += 1;
    }
    // Added lines that follow each other indent from the first, which alone
    // says where it goes.
    var run_depth: ?usize = null;
    for (new, 0..) |line, i| {
        const was = old_index.get(line.id) orelse {
            const first = if (run_depth) |d| line.depth < d else true;
            if (first) run_depth = line.depth;
            try w.writeAll("+ ");
            try w.splatByteAll(' ', line.depth - run_depth.?);
            try w.writeAll(line.text);
            if (first) try writePlacement(w, new, i);
            try w.writeByte('\n');
            changes += 1;
            continue;
        };
        run_depth = null;
        const moved = old[was].parent != line.parent;
        if (!moved and std.mem.eql(u8, old[was].text, line.text)) continue;
        try w.print("~ {s}", .{line.text});
        if (moved) try writePlacement(w, new, i);
        try w.writeByte('\n');
        changes += 1;
    }
    if (changes == 0 or aw.written().len * 2 > new_text.len) return null;
    return aw.written();
}

/// Where `lines[i]` sits: after the sibling before it, or first in its parent.
fn writePlacement(w: *std.Io.Writer, lines: []const TreeLine, i: usize) !void {
    var j = i;
    while (j > 0) {
        j -= 1;
        if (lines[j].depth == lines[i].depth) return w.print(" (after {d})", .{lines[j].id});
        if (lines[j].depth < lines[i].depth) return w.print(" (first in {d})", .{lines[j].id});
    }
}

fn execNodeDetails(arena: std.mem.Allocator, session: *lp.Session, registry: *NodeRegistry, arguments: ?std.json.Value) ToolError![]const u8 {
    const Params = struct { backendNodeId: NodeRegistry.Id };
    const args = try parseArgs(Params, arena, arguments);

    const page = try requireFrame(session);

    const node = registry.lookup_by_id.get(args.backendNodeId) orelse
        return ToolError.NodeNotFound;
    const st = lp.SemanticTree.init(arena, node.dom, .{ .persisted = registry }, page, .{}) catch return ToolError.NodeNotFound;
    const details = st.nodeDetails() catch return ToolError.InternalError;
    return renderJson(arena, &details, .{});
}

fn execInteractiveElements(arena: std.mem.Allocator, session: *lp.Session, registry: *NodeRegistry, arguments: ?std.json.Value) ToolError![]const u8 {
    const args = try parseArgsOrDefault(UrlParams, arena, arguments);
    const page = try ensurePage(arena, session, registry, args.url, args.timeout);

    const elements = lp.interactive.collectInteractiveElements(page.document.asNode(), arena, page) catch
        return ToolError.InternalError;
    lp.interactive.registerNodes(elements, registry) catch
        return ToolError.InternalError;
    return renderJson(arena, elements, .{});
}

fn execStructuredData(arena: std.mem.Allocator, session: *lp.Session, registry: *NodeRegistry, arguments: ?std.json.Value) ToolError![]const u8 {
    const args = try parseArgsOrDefault(UrlParams, arena, arguments);
    const page = try ensurePage(arena, session, registry, args.url, args.timeout);

    const data = lp.structured_data.collectStructuredData(page.document.asNode(), arena, page) catch
        return ToolError.InternalError;
    return renderJson(arena, data, .{});
}

const default_detect_forms_max_bytes: u32 = 64 * 1024;

fn execDetectForms(arena: std.mem.Allocator, session: *lp.Session, registry: *NodeRegistry, arguments: ?std.json.Value) ToolError!ToolResult {
    const Params = struct {
        url: ?[:0]const u8 = null,
        timeout: ?u32 = null,
        includeValidation: bool = false,
        maxBytes: ?u32 = null,
    };
    const args = try parseArgsOrDefault(Params, arena, arguments);
    const page = try ensurePage(arena, session, registry, args.url, args.timeout);
    const max_bytes = args.maxBytes orelse default_detect_forms_max_bytes;

    const forms_data = lp.forms.collectForms(arena, page.document.asNode(), page, args.includeValidation) catch |err|
        return if (err == error.OutOfMemory) ToolError.OutOfMemory else ToolError.InternalError;
    const bounded = lp.forms.renderJsonBounded(arena, forms_data, registry, max_bytes) catch |err|
        return if (err == error.OutOfMemory) ToolError.OutOfMemory else ToolError.InternalError;
    const note: ?[]const u8 = if (bounded.truncated)
        arena.print("[truncated: maxBytes={d} reached; returned {d}/{d} forms and {d}/{d} fields. Pass a larger maxBytes to see more.]", .{
            max_bytes,
            bounded.emitted_forms,
            bounded.total_forms,
            bounded.emitted_fields,
            bounded.total_fields,
        }) catch return ToolError.OutOfMemory
    else
        null;
    return .{ .text = bounded.text, .truncated_note = note };
}

const EvaluateParams = struct {
    script: [:0]const u8,
    url: ?[:0]const u8 = null,
    timeout: ?u32 = null,
    save: ?[]const u8 = null,
};

/// How a script's value becomes result text.
const ValueEncoding = enum {
    /// Objects as JSON, anything else as its string form, undefined as "".
    text,
    /// Always JSON; undefined as null.
    json,
};

fn execEvaluate(arena: std.mem.Allocator, session: *lp.Session, registry: *NodeRegistry, arguments: ?std.json.Value, encoding: ValueEncoding) ToolError!ToolResult {
    return (try beginEvaluate(arena, session, registry, try parseArgs(EvaluateParams, arena, arguments), .wait, encoding, .primary)).state.done;
}

/// A page promise `startEvaluate` left pending, for `pollEvaluate`.
pub const EvaluateHandle = struct {
    frame_id: u32,
    /// The document the promise belongs to. Once it is gone, so is `promise`.
    loader_id: u32,
    promise: lp.js.Promise.Global,
    save: ?[]const u8,
    /// How long the promise may stay pending.
    timeout_ms: u32,
};

pub const StartedEvaluate = struct {
    /// The frame `evaluate` ran in (may differ from the receiver after `url` navigates;
    /// null when argument validation failed on an unnavigated receiver).
    frame_id: ?u32,
    state: union(enum) {
        done: ToolResult,
        pending: EvaluateHandle,
    },
};

/// Run an `evaluate` without waiting on the promise it may return, so the
/// agent script Runtime can keep several in flight. `arena` must outlive the
/// pending handle. `receiver_frame_id` scopes `url` navigation to that `Page`
/// handle (null opens a fresh page without closing siblings).
pub fn startEvaluate(
    arena: std.mem.Allocator,
    session: *lp.Session,
    registry: *NodeRegistry,
    arguments: ?std.json.Value,
    receiver_frame_id: ?u32,
) ToolError!StartedEvaluate {
    var args = switch (try parsePreparedArgs(EvaluateParams, arena, .evaluate, arguments)) {
        .invalid => |result| return .{ .frame_id = receiver_frame_id, .state = .{ .done = result } },
        .ok => |args| args,
    };
    const has_url = if (args.url) |raw| std.mem.trim(u8, raw, &std.ascii.whitespace).len > 0 else false;
    if (!has_url) {
        args.url = null;
        const fid = receiver_frame_id orelse
            return .{ .frame_id = null, .state = .{ .done = .{ .text = "page is not navigated or has been closed; call page.goto(url) first", .is_error = true } } };
        if (session.findFrameByFrameId(fid) == null)
            return .{ .frame_id = fid, .state = .{ .done = .{ .text = "page handle is no longer valid; the page was closed", .is_error = true } } };
    }
    return beginEvaluate(arena, session, registry, args, .hand_back, .text, .{ .frame = receiver_frame_id });
}

/// The result once the promise settled or its document went away, null while
/// it is still pending. A non-null return has released the handle.
pub fn pollEvaluate(
    arena: std.mem.Allocator,
    session: *lp.Session,
    registry: *NodeRegistry,
    pending: *const EvaluateHandle,
) ToolError!?ToolResult {
    const page = session.findFrameByLoaderId(pending.loader_id) orelse
        return .{ .text = "promise: the page navigated or closed before it settled", .is_error = true };

    const result = blk: {
        var ls: lp.js.Local.Scope = undefined;
        page.js.localScope(&ls);
        defer ls.deinit();

        const promise = pending.promise.local(&ls.local);
        if (promise.state() == .pending) return null;
        // Before the result is read: finishing can navigate, and the page
        // takes its handles with it.
        defer pending.promise.release();

        var try_catch: lp.js.TryCatch = undefined;
        try_catch.init(&ls.local);
        defer try_catch.deinit();
        break :blk try settledResult(arena, promise, &try_catch, .text);
    };
    return try finishEvaluate(arena, session, registry, page, pending.save, result);
}

/// Drop a handle nothing will poll again.
pub fn abandonEvaluate(session: *lp.Session, pending: *const EvaluateHandle) void {
    if (session.findFrameByLoaderId(pending.loader_id) != null) pending.promise.release();
}

/// `.wait` always returns `.done`; `.hand_back` returns a promise that is
/// still pending as `.pending` instead of waiting on it.
fn beginEvaluate(
    arena: std.mem.Allocator,
    session: *lp.Session,
    registry: *NodeRegistry,
    args: EvaluateParams,
    on_pending: enum { wait, hand_back },
    encoding: ValueEncoding,
    replace: ReplacePage,
) ToolError!StartedEvaluate {
    const page = try ensurePageInner(arena, session, registry, args.url, args.timeout, replace);
    const prev_frame_id = switch (replace) {
        .frame => |fid| fid,
        .primary => null,
    };
    errdefer if (replace == .frame and (prev_frame_id == null or page._frame_id != prev_frame_id.?))
        closePage(session, registry, page._frame_id);
    const prev_override = session._tool_frame_override;
    if (replace == .frame) session.setToolFrameOverride(page._frame_id);
    defer if (replace == .frame) session.setToolFrameOverride(prev_override);

    const prelude = bridgePrelude(arena, &session.bridge_store) catch return ToolError.OutOfMemory;
    _ = try runEval(arena, page, prelude, null, .default, .text);
    const promise_timeout_ms = args.timeout orelse eval_promise_timeout_ms;

    // Block scope preserves a trailing expression's value and keeps top-level
    // `let`/`const` from leaking; top-level `await`/`return` need the async IIFE.
    const block_script = arena.printSentinel(
        "{{ {s}\n}}",
        .{args.script},
        0,
    ) catch return ToolError.OutOfMemory;
    const iife_script = arena.printSentinel(
        "(async function(){{ \"use strict\"; {s} }})()",
        .{args.script},
        0,
    ) catch return ToolError.OutOfMemory;

    var promise: ?lp.js.Promise.Global = null;
    const promise_wait: PromiseWait = if (on_pending == .hand_back) .{ .hand_back = &promise } else .{ .wait_ms = promise_timeout_ms };
    const result = try runEval(arena, page, block_script, iife_script, promise_wait, encoding);
    if (promise) |p| return .{ .frame_id = page._frame_id, .state = .{ .pending = .{ .frame_id = page._frame_id, .loader_id = page._loader_id, .promise = p, .save = args.save, .timeout_ms = promise_timeout_ms } } };
    return .{ .frame_id = page._frame_id, .state = .{ .done = try finishEvaluate(arena, session, registry, page, args.save, result) } };
}

/// What follows the script's own result: the `lp` bridge, `save=`, and any
/// navigation the script queued.
fn finishEvaluate(
    arena: std.mem.Allocator,
    session: *lp.Session,
    registry: *NodeRegistry,
    page: *lp.Frame,
    save: ?[]const u8,
    script_result: ToolResult,
) ToolError!ToolResult {
    var result = script_result;
    if (result.is_error) return result;
    const app_allocator = session.browser.app.allocator;

    // Sync lp.* before any queued navigation tears down this JS context.
    const postlude_result: ?ToolResult = runEval(arena, page, bridge_postlude, null, .default, .text) catch |err| switch (err) {
        error.OutOfMemory => return ToolError.OutOfMemory,
        else => null,
    };
    if (postlude_result) |pr| if (!pr.is_error) try bridgeSync(app_allocator, &session.bridge_store, pr.text);

    // Silence on save= success so stdout pipes stay clean. Objects/arrays
    // already render as JSON; a bare string (or other non-JSON text) is
    // JSON-encoded so it round-trips to `lp.<name>`.
    if (save) |name| {
        const json_value = if (std.json.validate(arena, result.text) catch false)
            result.text
        else
            std.json.Stringify.valueAlloc(arena, result.text, .{}) catch return ToolError.OutOfMemory;
        bridgeStoreSet(app_allocator, &session.bridge_store, name, json_value) catch |err| switch (err) {
            error.OutOfMemory => return ToolError.OutOfMemory,
            error.InvalidJson => unreachable,
        };
        result = .{ .text = "" };
    }

    return settleScriptNavigation(arena, session, registry, page, result);
}

/// Page script may have queued a navigation (e.g. `top.location = …`): wait
/// for it, and if it left `page`, drop the stale node ids and say where it
/// landed.
fn settleScriptNavigation(arena: std.mem.Allocator, session: *lp.Session, registry: *NodeRegistry, page: *lp.Frame, result: ToolResult) ToolError!ToolResult {
    try awaitQueuedNavigation(session);
    const after = session.currentFrame() orelse return result;
    if (after == page) return result;

    registry.reset();
    if (result.text.len == 0) return result; // silenced save=; don't re-emit via nav suffix

    const page_title = after.getTitle() catch null;
    const text = arena.print("{s}\n(Navigated to {s}, HTTP {s}, title: {s})", .{
        result.text, after.url, navStatus(arena, after), page_title orelse "(none)",
    }) catch return ToolError.InternalError;
    return .{ .text = text, .is_error = result.is_error };
}

fn execExtract(arena: std.mem.Allocator, session: *lp.Session, registry: *NodeRegistry, arguments: ?std.json.Value) ToolError!ToolResult {
    const Params = struct {
        schema: std.json.Value,
        save: ?[]const u8 = null,
        url: ?[:0]const u8 = null,
        timeout: ?u32 = null,
    };
    const args = try parseArgs(Params, arena, arguments);
    // The schema used to be declared as a JSON string; scripts and clients
    // written against that still send one.
    const schema = switch (args.schema) {
        .string => |s| s,
        .object => std.json.Stringify.valueAlloc(arena, args.schema, .{}) catch return ToolError.OutOfMemory,
        else => return ToolError.InvalidParams,
    };
    const result = try extract(arena, session, registry, schema, args.url, args.timeout);

    if (!result.is_error) if (args.save) |name| {
        bridgeStoreSet(session.browser.app.allocator, &session.bridge_store, name, result.text) catch |err| switch (err) {
            error.OutOfMemory => return ToolError.OutOfMemory,
            error.InvalidJson => return .{ .text = "extract: walker produced non-JSON output", .is_error = true },
        };
        return .{ .text = "", .no_data = result.no_data, .warning = result.warning };
    };

    return result;
}

/// How long an evaluate waits on the promise its script returns, unless the
/// call passes a `timeout`.
pub const eval_promise_timeout_ms: u32 = 30_000;

fn execPageTools(arena: std.mem.Allocator, session: *lp.Session) ToolError![]const u8 {
    const page = try requireFrame(session);
    const tools = if (page.window._model_context) |mc| mc.tools() else &.{};
    if (tools.len == 0) return "This page registers no WebMCP tools.";
    return pageToolsJson(arena, tools);
}

fn pageToolsJson(arena: std.mem.Allocator, tools: []const *const ModelContext.Tool) ToolError![]const u8 {
    const Hints = struct {
        readOnlyHint: ?bool = null,
        untrustedContentHint: ?bool = null,
    };
    const RawJson = struct {
        json: []const u8,

        pub fn jsonStringify(self: @This(), w: *std.json.Stringify) !void {
            try w.beginWriteRaw();
            try w.writer.writeAll(self.json);
            w.endWriteRaw();
        }
    };
    const Entry = struct {
        name: []const u8,
        title: ?[]const u8,
        description: []const u8,
        inputSchema: ?RawJson,
        annotations: ?Hints,
    };
    const entries = arena.alloc(Entry, tools.len) catch return ToolError.OutOfMemory;
    for (tools, entries) |t, *e| {
        const a: ModelContext.Annotations = t.annotations orelse .{};
        e.* = .{
            .name = t.name,
            .title = t.title,
            .description = t.description,
            .inputSchema = if (t.input_schema) |s| .{ .json = s } else null,
            .annotations = if (a.readOnlyHint or a.untrustedContentHint) .{
                .readOnlyHint = if (a.readOnlyHint) true else null,
                .untrustedContentHint = if (a.untrustedContentHint) true else null,
            } else null,
        };
    }
    return std.json.Stringify.valueAlloc(arena, entries, .{ .emit_null_optional_fields = false }) catch ToolError.InternalError;
}

fn execCallPageTool(arena: std.mem.Allocator, session: *lp.Session, registry: *NodeRegistry, arguments: ?std.json.Value) ToolError!ToolResult {
    const Params = struct {
        name: []const u8,
        arguments: ?std.json.Value = null,
    };
    const args = try parseArgs(Params, arena, arguments);
    const page = try requireFrame(session);
    const mc = page.window._model_context orelse return noPageTool(arena, args.name);
    const tool = mc.findTool(args.name) orelse return noPageTool(arena, args.name);
    const input_json = if (args.arguments) |a| blk: {
        if (a != .object) return .{ .text = "arguments: must be an object matching the tool's inputSchema", .is_error = true };
        break :blk std.json.Stringify.valueAlloc(arena, a, .{}) catch return ToolError.OutOfMemory;
    } else "{}";

    const result = try runPageTool(arena, session, page, tool, input_json);
    return settleScriptNavigation(arena, session, registry, page, result);
}

fn noPageTool(arena: std.mem.Allocator, name: []const u8) ToolError!ToolResult {
    return .{
        .text = arena.print("No WebMCP tool named \"{s}\" on this page; pageTools lists them.", .{name}) catch return ToolError.OutOfMemory,
        .is_error = true,
    };
}

fn runPageTool(arena: std.mem.Allocator, session: *lp.Session, page: *lp.Frame, tool: *const ModelContext.Tool, input_json: []const u8) ToolError!ToolResult {
    var ls: lp.js.Local.Scope = undefined;
    page.js.localScope(&ls);
    defer ls.deinit();

    // Reading the result runs page code too: getters, toString, toJSON.
    var try_catch: lp.js.TryCatch = undefined;
    try_catch.init(&ls.local);
    defer try_catch.deinit();

    const exec = &page.js.execution;
    const signal = AbortSignal.init(exec) catch return ToolError.OutOfMemory;
    var caught: lp.js.TryCatch.Caught = .{};
    var value = tool.invoke(exec, &ls.local, input_json, signal, &caught) catch |err| return .{
        .text = switch (err) {
            error.OutOfMemory => return ToolError.OutOfMemory,
            error.InvalidInput => "arguments: not valid JSON",
            error.ToolThrew => arena.dupe(u8, caught.exception orelse "tool threw") catch return ToolError.OutOfMemory,
        },
        .is_error = true,
    };
    if (value.isPromise()) {
        const promise = value.toPromise();
        const loader_id = page._loader_id;
        if (waitForPromise(page, promise, eval_promise_timeout_ms)) |failed| {
            // Nothing will read the result, so let the tool stop, unless a
            // navigation took the signal with the old document.
            if (session.findFrameByLoaderId(loader_id)) |frame| {
                signal.abort(null, &frame.js.execution) catch |err| {
                    log.debug(.browser, "page tool abort", .{ .err = err });
                };
            }
            return failed;
        }
        value = promise.result();
        if (promise.state() == .rejected) return .{
            .text = value.toStringSliceWithAlloc(arena) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => caughtMessage(arena, &try_catch, err),
            },
            .is_error = true,
        };
    }
    return pageToolResult(arena, value) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => .{ .text = caughtMessage(arena, &try_catch, err), .is_error = true },
    };
}

/// The thrown value's message, like a throwing tool reports.
fn caughtMessage(arena: std.mem.Allocator, try_catch: *const lp.js.TryCatch, err: anyerror) []const u8 {
    return try_catch.caughtOrError(arena, err).exception orelse @errorName(err);
}

/// Tools written for MCP return a `CallToolResult`; its text parts are the
/// answer. Anything else prints like an evaluate result.
fn pageToolResult(arena: std.mem.Allocator, value: lp.js.Value) !ToolResult {
    if (!value.isObject() or value.isArray()) return .{ .text = try evalResultText(arena, value, .text) };
    const obj = value.toObject();
    const content = try obj.get("content");
    if (!content.isArray()) return .{ .text = try evalResultText(arena, value, .text) };

    var text: std.Io.Writer.Allocating = .init(arena);
    const parts = content.toArray();
    for (0..parts.len()) |i| {
        const part = try parts.get(@intCast(i));
        if (!part.isObject()) continue;
        const part_text = try part.toObject().get("text");
        if (part_text.isString() == null) continue;
        if (text.written().len > 0) try text.writer.writeByte('\n');
        try text.writer.writeAll(try part_text.toStringSliceWithAlloc(arena));
    }
    // Text-less content (an image, a resource) still has an answer: the
    // structured part, or failing that the object itself.
    if (text.written().len == 0) {
        const structured = try obj.get("structuredContent");
        return .{ .text = try evalResultText(arena, if (structured.isObject()) structured else value, .text) };
    }
    return .{ .text = text.written(), .is_error = (try obj.get("isError")).isTrue() };
}

/// What runEval does with a promise the script returns.
const PromiseWait = union(enum) {
    /// Wait up to this long for it to settle.
    wait_ms: u32,
    /// Persist it here if still pending, and return a placeholder result.
    hand_back: *?lp.js.Promise.Global,

    const default: PromiseWait = .{ .wait_ms = eval_promise_timeout_ms };
};

/// Runs `fallback` only if `script` fails to *compile* — a compile failure ran
/// nothing, so retrying is safe; a runtime throw keeps `script`'s error.
fn runEval(
    arena: std.mem.Allocator,
    page: *lp.Frame,
    script: [:0]const u8,
    fallback: ?[:0]const u8,
    promise_wait: PromiseWait,
    encoding: ValueEncoding,
) ToolError!ToolResult {
    var ls: lp.js.Local.Scope = undefined;
    page.js.localScope(&ls);
    defer ls.deinit();

    var try_catch: lp.js.TryCatch = undefined;
    try_catch.init(&ls.local);
    defer try_catch.deinit();

    const js_result = ls.local.compileAndRun(script, null) catch |err| {
        if (err == error.CompilationError) if (fallback) |fb| return runEval(arena, page, fb, null, promise_wait, encoding);
        return .{ .text = try formatJsError(arena, &try_catch, err), .is_error = true, .failure = .script_error };
    };

    if (js_result.isPromise()) {
        const promise = js_result.toPromise();
        promise.markAsHandled();
        switch (promise_wait) {
            .wait_ms => |ms| if (waitForPromise(page, promise, ms)) |failed| return failed,
            .hand_back => |out| if (promise.state() == .pending) {
                out.* = promise.persist() catch return ToolError.OutOfMemory;
                return .{ .text = "" };
            },
        }
        return settledResult(arena, promise, &try_catch, encoding);
    }

    const text = evalResultText(arena, js_result, encoding) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .text = try formatJsError(arena, &try_catch, err), .is_error = true, .failure = .script_error },
    };
    return .{ .text = text };
}

fn settledResult(arena: std.mem.Allocator, promise: lp.js.Promise, try_catch: *lp.js.TryCatch, encoding: ValueEncoding) error{OutOfMemory}!ToolResult {
    const settled = promise.result();
    const rejected = promise.state() == .rejected;
    // No-return async IIFE → undefined → silence, so pipes stay clean.
    if (!rejected and settled.isUndefined()) return .{ .text = if (encoding == .json) "null" else "" };
    const text = (if (rejected) settled.toStringSliceWithAlloc(arena) else evalResultText(arena, settled, encoding)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .text = try formatJsError(arena, try_catch, err), .is_error = true, .failure = .script_error },
    };
    return .{ .text = text, .is_error = rejected, .failure = if (rejected) .script_error else null };
}

/// Runs `page` until `promise` settles. Returns the error result when it
/// times out or the run is cancelled, null once it settled.
fn waitForPromise(page: *lp.Frame, promise: lp.js.Promise, timeout_ms: u32) ?ToolResult {
    promise.markAsHandled();

    const PromiseSettled = struct {
        promise: lp.js.Promise,
        pub fn met(self: @This()) !bool {
            return self.promise.state() != .pending;
        }
    };
    var runner = page._session.runner(.{});
    runner.waitUntil(page._frame_id, timeout_ms, PromiseSettled{ .promise = promise }) catch |err| return switch (err) {
        error.Cancelled => .{ .text = "promise: cancelled", .is_error = true },
        error.Timeout => .{ .text = "promise: timed out waiting for resolution", .is_error = true },
        else => .{ .text = "promise: tick failed", .is_error = true },
    };
    return null;
}

/// Objects/arrays serialize as JSON so `return obj` prints data, not
/// `[object Object]`; errors and primitives keep their string form.
fn evalResultText(arena: std.mem.Allocator, value: lp.js.Value, encoding: ValueEncoding) ![]const u8 {
    if (encoding == .json) return try value.toJson(arena) orelse "null";
    if (value.isObject() and !value.isFunction() and !value.isNativeError()) {
        return try value.toJson(arena) orelse "undefined";
    }
    return value.toStringSliceWithAlloc(arena);
}

fn formatJsError(arena: std.mem.Allocator, try_catch: *lp.js.TryCatch, err: anyerror) error{OutOfMemory}![]const u8 {
    const caught = try_catch.caughtOrError(arena, err);
    var aw: std.Io.Writer.Allocating = .init(arena);
    caught.format(&aw.writer) catch |fmt_err| switch (fmt_err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return aw.written();
}

const BridgeStore = std.StringHashMapUnmanaged([]const u8);

/// Stored values are already JSON; splice them straight into the literal
/// instead of round-tripping through json.Value.
///
/// A page can have an evaluate still in flight when another one starts, so
/// `lp` isn't simply replaced: what the page changed since its last sync is
/// carried over the fresh copy of the store, and `__lp_base` remembers the
/// store as this page last saw it, for `bridge_postlude` to diff against.
fn bridgePrelude(arena: std.mem.Allocator, store: *const BridgeStore) ![:0]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    try aw.writer.writeAll("(() => { const store = {");
    var it = store.iterator();
    var first = true;
    while (it.next()) |kv| {
        if (!first) try aw.writer.writeByte(',');
        first = false;
        try std.json.Stringify.value(kv.key_ptr.*, .{}, &aw.writer);
        try aw.writer.writeByte(':');
        try aw.writer.writeAll(kv.value_ptr.*);
    }
    try aw.writer.writeAll(
        \\};
        \\const seen = {};
        \\for (const k of Object.keys(store)) seen[k] = JSON.stringify(store[k]);
        \\const base = globalThis.__lp_base, cur = globalThis.lp;
        \\if (base && cur && typeof cur === "object") {
        \\  for (const k of Object.keys(cur)) {
        \\    const v = JSON.stringify(cur[k]);
        \\    if (v !== undefined && v !== base[k]) store[k] = cur[k];
        \\  }
        \\  for (const k of Object.keys(base)) if (!Object.hasOwn(cur, k)) delete store[k];
        \\}
        \\globalThis.lp = store;
        \\Object.defineProperty(globalThis, "__lp_base", { value: seen, writable: true, configurable: true });
        \\})();
    );
    return arena.dupeSentinel(u8, aw.written(), 0);
}

/// What the page changed in `lp` since its last sync, as `{set, del}`: keys
/// with their new value as JSON text, and keys it deleted. A diff, not the
/// whole object, so a page can't undo what another page stored meanwhile.
const bridge_postlude: [:0]const u8 =
    \\(() => {
    \\  const cur = globalThis.lp, base = globalThis.__lp_base || {};
    \\  const set = {}, del = [];
    \\  if (!cur || typeof cur !== "object") return JSON.stringify({ set, del });
    \\  const now = {};
    \\  for (const k of Object.keys(cur)) {
    \\    const v = JSON.stringify(cur[k]);
    \\    if (v === undefined) continue;
    \\    now[k] = v;
    \\    if (v !== base[k]) set[k] = v;
    \\  }
    \\  for (const k of Object.keys(base)) if (!Object.hasOwn(now, k)) del.push(k);
    \\  globalThis.__lp_base = now;
    \\  return JSON.stringify({ set, del });
    \\})()
;

fn bridgeSync(allocator: std.mem.Allocator, store: *BridgeStore, postlude_json: []const u8) !void {
    const Diff = struct { set: std.json.ArrayHashMap([]const u8) = .{}, del: []const []const u8 = &.{} };
    var parsed = std.json.parseFromSlice(Diff, allocator, postlude_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    defer parsed.deinit();

    for (parsed.value.del) |key| {
        if (store.fetchRemove(key)) |kv| {
            allocator.free(kv.key);
            allocator.free(kv.value);
        }
    }
    var it = parsed.value.set.map.iterator();
    while (it.next()) |entry| {
        // Validated: the page wrote this text, and the next prelude splices it
        // into another page as code.
        bridgeStoreSet(allocator, store, entry.key_ptr.*, entry.value_ptr.*) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidJson => {},
        };
    }
}

fn bridgeStoreSet(allocator: std.mem.Allocator, store: *BridgeStore, name: []const u8, json_value: []const u8) !void {
    if (store.getPtr(name)) |slot| {
        if (std.mem.eql(u8, slot.*, json_value)) return;
        if (!try std.json.validate(allocator, json_value)) return error.InvalidJson;
        const new_val = try allocator.dupe(u8, json_value);
        allocator.free(slot.*);
        slot.* = new_val;
        return;
    }
    if (!try std.json.validate(allocator, json_value)) return error.InvalidJson;
    try bridgeStorePut(allocator, store, name, json_value);
}

/// Same as bridgeStoreSet but skips JSON validation. Use only when the
/// caller already produced canonical JSON (e.g. via json.Stringify.value).
fn bridgeStorePut(allocator: std.mem.Allocator, store: *BridgeStore, name: []const u8, json_value: []const u8) !void {
    if (store.getPtr(name)) |slot| {
        if (std.mem.eql(u8, slot.*, json_value)) return;
        const new_val = try allocator.dupe(u8, json_value);
        allocator.free(slot.*);
        slot.* = new_val;
        return;
    }
    const key_owned = try allocator.dupe(u8, name);
    errdefer allocator.free(key_owned);
    const val_owned = try allocator.dupe(u8, json_value);
    errdefer allocator.free(val_owned);
    try store.put(allocator, key_owned, val_owned);
}

/// Resolve a target element from either a CSS selector or a backendNodeId.
fn resolveTarget(
    session: *lp.Session,
    registry: *NodeRegistry,
    selector: ?[]const u8,
    backend_node_id: ?NodeRegistry.Id,
) ToolError!NodeAndPage {
    if (selector) |sel| return resolveBySelector(session, sel);
    if (backend_node_id) |nid| return resolveNodeAndPage(session, registry, nid);
    return ToolError.InvalidParams;
}

/// Look up an optional DOM node by backendNodeId. Returns null when no id was
/// supplied, errors when the id doesn't resolve.
fn resolveOptionalNode(registry: *NodeRegistry, backend_node_id: ?NodeRegistry.Id) ToolError!?*DOMNode {
    const id = backend_node_id orelse return null;
    const node = registry.lookup_by_id.get(id) orelse return ToolError.NodeNotFound;
    return node.dom;
}

pub fn mapActionError(err: anytype) ToolError {
    // Page-side facts the caller can act on, not internal failures.
    if (err == error.InvalidNodeType) return ToolError.InvalidNodeType;
    if (err == error.ActionRefused) return ToolError.ActionRefused;
    log.debug(.browser, "action error", .{ .err = @errorName(err) });
    return ToolError.InternalError;
}

/// If the previous action queued a navigation (form submit, link click,
/// Enter on an input), drive the runner until it completes or times out.
fn awaitQueuedNavigation(session: *lp.Session) ToolError!void {
    // Runner waits are keyed by Page root. Read it before processing: a
    // synthetic root navigation frees the Page in place.
    const frame = session.currentFrame() orelse return;
    const root_frame_id = frame.page.frame._frame_id;
    const navigated = session.processQueuedNavigation() catch return ToolError.InternalError;
    if (navigated == false) {
        return;
    }
    var runner = session.runner(.{});
    // `.done` never arrives on a page with background timers or polling.
    runner.waitForFrame(root_frame_id, 10000, .{ .until = .networkidle }) catch |err|
        return if (err == error.Cancelled) ToolError.Cancelled else ToolError.NavigationFailed;
}

fn formatActionResult(
    arena: std.mem.Allocator,
    prefix: []const u8,
    target: ActionTarget,
    suffix: []const u8,
) ToolError![]const u8 {
    return arena.print("{s} ({f}){s}", .{ prefix, target, suffix }) catch ToolError.InternalError;
}

/// What `finalizeAction` compares against; take it before the action runs.
pub const ActionScope = struct {
    loader_id: ?u32,
    popups: usize,
    /// Budget (ms) to drain pending tasks/fetches after a non-navigating action.
    /// Quiet pages pay nothing; busy ones pay at most this. Click and press
    /// raise it to `late_popup_budget_ms` unless `waitForPopup` is false.
    settle_budget_ms: u32 = action_settle_budget_ms,
};

pub fn beginAction(session: *lp.Session) ActionScope {
    const frame = session.currentFrame();
    return .{
        .loader_id = if (frame) |f| f._loader_id else null,
        .popups = if (frame) |f| session.popupOwner(f.page).popups.items.len else 0,
    };
}

/// Where a settled action left the page.
const Settled = struct {
    frame: *lp.Frame,
    /// What the settle itself did that the caller's own result would not
    /// otherwise mention.
    note: []const u8 = "",
};

/// Finish a state-changing action: drain any queued navigation it triggered,
/// drop node ids a frame swap invalidated, and follow a window it opened.
/// `finalizeAction` adds the prose a single-action tool reports; a tool that
/// writes its own result calls this directly.
pub fn settleAction(session: *lp.Session, registry: *NodeRegistry, scope: ActionScope) ToolError!Settled {
    const before = scope.loader_id;
    var page = try drainNavigation(session, registry, before);

    // Skipped after a navigation: the new page's timers would hold the watch
    // for its full budget, and the old page's pending popup died with it.
    if (scope.settle_budget_ms > 0 and page._loader_id == before and session.popupOwner(page.page).popups.items.len == scope.popups) {
        drainActionTasks(session, scope.popups, scope.settle_budget_ms) catch |err| switch (err) {
            // A cancel must not come out as a successful action.
            error.Cancelled => return ToolError.Cancelled,
            // Best effort: any other tick error just ends the watch.
            else => log.debug(.browser, "action settle drain", .{ .err = err }),
        };
        // The drain can end with a queued navigation still pending.
        page = try drainNavigation(session, registry, before);
    }

    var note: []const u8 = "";
    const popups = session.popupOwner(page.page).popups.items;
    if (popups.len > scope.popups) {
        // The action opened a new window (target=_blank or window.open).
        // Follow it, as a user whose click opened a tab would.
        const popup_id = popups[popups.len - 1];
        var runner = session.runner(.{});
        runner.waitForFrame(popup_id, 10000, .{ .until = .networkidle }) catch |err| switch (err) {
            error.Cancelled => return ToolError.Cancelled,
            // it closed itself while loading
            error.FrameNotFound => {},
            else => return ToolError.NavigationFailed,
        };
        page = try requireFrame(session);
        if (session.findFrameByFrameId(popup_id)) |popup| {
            page = popup;
            session.followPopup(.{ .frame_id = popup_id, .explicit = false });
            registry.reset();
            note = " Opened a new window; tools now act on it.";
        }
    }

    return .{ .frame = page, .note = note };
}

/// Drain a queued navigation and resolve the live frame. A root navigation
/// invalidates every DOMNode pointer in the registry — either by swapping the
/// Page (`Session.replaceRootImmediate` / `commitPendingPage`) or, when
/// `page.group.isShared()`, by re-initializing `&page.frame` at the same
/// pointer address with a new `_loader_id` (`Session.navigateRootInPlace`).
/// Comparing `_loader_id` catches both.
fn drainNavigation(session: *lp.Session, registry: *NodeRegistry, before_loader_id: ?u32) ToolError!*lp.Frame {
    try awaitQueuedNavigation(session);
    const page = try requireFrame(session);
    if (before_loader_id != null and before_loader_id.? != page._loader_id) registry.reset();
    return page;
}

// Non-navigating actions (fill, selectOption, setChecked, hover) run a short
// drain so short timers (e.g. 0 ms) and fast fetches settle before the caller
// inspects the page. `scroll` runs the same path, though `scroll`/`scrollend`
// events are scheduled with `.blocks_done = false`, so `msToNextBlockingTask()`
// skips them and only blocking timers/fetches run during the drain. Quiet
// pages return immediately.
const action_settle_budget_ms = 50;

// Handlers that fetch or set a timer before `window.open`. A quiet page pays
// nothing; a busy one pays at most this.
const late_popup_budget_ms = 1000;

/// Drain pending tasks and fetches up to `budget_ms` after an action. Ends
/// once a popup opens, or once nothing could still run inside the budget: an
/// unrelated timer due after the deadline must not hold the drain.
fn drainActionTasks(session: *lp.Session, popups_before: usize, budget_ms: u32) !void {
    const frame = session.currentFrame() orelse return;
    const Watch = struct {
        session: *lp.Session,
        frame_id: u32,
        before_loader_id: u32,
        popups_before: usize,
        deadline: u64,

        pub fn met(self: @This()) !bool {
            const page = self.session.pendingOrLivePage(self.frame_id) orelse return true;
            if (page.popups.items.len > self.popups_before) return true;
            const current = self.session.currentFrame() orelse return true;
            if (current._queued_navigation != null or current._loader_id != self.before_loader_id) return true;
            const browser = self.session.browser;
            if (!browser.http_client.activity().idle()) return false;
            if (browser.foreground_task_posted.load(.acquire)) return false;
            const next_ms = browser.msToNextBlockingTask() orelse return true;
            return lp.datetime.milliTimestamp(.boot) + next_ms >= self.deadline;
        }
    };
    const watch: Watch = .{
        .session = session,
        .frame_id = session.popupOwner(frame.page).frame._frame_id,
        .before_loader_id = frame._loader_id,
        .popups_before = popups_before,
        .deadline = lp.datetime.milliTimestamp(.boot) + budget_ms,
    };
    var runner = session.runner(.{});
    runner.waitUntil(watch.frame_id, budget_ms, watch) catch |err| switch (err) {
        error.Timeout => {},
        else => return err,
    };
}

/// Wait for `until`, ending early once the page opens a window. The runner
/// re-resolves the page each tick, so a navigation mid-wait can't leave it
/// reading a freed Page.
pub fn watchPopups(session: *lp.Session, popups_before: usize, until: lp.Config.WaitUntil, timeout_ms: u32) !void {
    const frame = session.currentFrame() orelse return;
    var runner = session.runner(.{});
    var conditions = [_]lp.Session.Runner.WaitCondition{.{
        .frame_id = session.popupOwner(frame.page).frame._frame_id,
        .until = until,
        .popups_above = popups_before,
    }};
    _ = try runner.waitResult(timeout_ms, &conditions);
}

/// `settleAction`, plus the resulting page URL and title tagged onto `body` so
/// the caller (LLM, MCP client) can see whether the action navigated.
fn finalizeAction(arena: std.mem.Allocator, session: *lp.Session, registry: *NodeRegistry, scope: ActionScope, body: []const u8) ToolError![]const u8 {
    const settled = try settleAction(session, registry, scope);
    const page_title = settled.frame.getTitle() catch null;
    return arena.print("{s}.{s} Page url: {s}, HTTP {s}, title: {s}", .{
        body, settled.note, settled.frame.url, navStatus(arena, settled.frame), page_title orelse "(none)",
    }) catch ToolError.InternalError;
}

fn execClick(arena: std.mem.Allocator, session: *lp.Session, registry: *NodeRegistry, arguments: ?std.json.Value) ToolError![]const u8 {
    const Params = struct {
        backendNodeId: ?NodeRegistry.Id = null,
        selector: ?[]const u8 = null,
        waitForPopup: bool = true,
    };
    const args = try parseArgs(Params, arena, arguments);
    const resolved = try resolveTarget(session, registry, args.selector, args.backendNodeId);

    // Read before the click: a handler can hide the element it was clicked on.
    const caveat = clickCaveat(resolved);

    var scope = beginAction(session);
    scope.settle_budget_ms = if (args.waitForPopup) late_popup_budget_ms else 0;

    lp.actions.click(resolved.node, resolved.page) catch |err| return mapActionError(err);

    const body = try formatActionResult(arena, "Clicked element", resolved.target, caveat);
    return finalizeAction(arena, session, registry, scope, body);
}

/// Chrome gives a disabled control the pointer events and no click; a
/// hidden element gets a click no user could make. Either way a bare
/// "Clicked element" reads as if the page reacted.
fn clickCaveat(resolved: NodeAndPage) []const u8 {
    const el = lp.actions.pointerTarget(resolved.node) orelse return "";
    if (el.isDisabled()) {
        return " but it is disabled: the page got the pointer events and no click";
    }
    const owner = el.ownerFrame(resolved.page) orelse resolved.page;
    if (owner._style_manager.isHidden(el, .{ .check_visibility = true })) {
        return " but it is hidden (display: none or visibility: hidden): no user could click it";
    }
    if (el.isAriaDisabled(owner)) {
        return " but it is aria-disabled (disabled in the accessibility tree; the click still fired)";
    }
    return "";
}

fn execFill(arena: std.mem.Allocator, session: *lp.Session, registry: *NodeRegistry, arguments: ?std.json.Value) ToolError!ToolResult {
    const Params = struct {
        backendNodeId: ?NodeRegistry.Id = null,
        selector: ?[]const u8 = null,
        value: []const u8,
    };
    const args = try parseArgs(Params, arena, arguments);
    const raw_text = args.value;
    const text = try substituteEnvVars(arena, raw_text);
    const resolved = try resolveTarget(session, registry, args.selector, args.backendNodeId);

    // The same refusal `login` makes, on the path the driver guidance sends a
    // model down when `login` declines.
    if (resolved.node.is(Element)) |element| {
        if (login.isPasswordField(element) and try login.untrustedTarget(arena, resolved.page, element, null)) {
            return .{
                .text = "the page or the URL its form posts to is not https; refusing to fill a password into it",
                .is_error = true,
                .failure = .action_refused,
            };
        }
    }

    const scope = beginAction(session);

    lp.actions.fill(resolved.node, text, resolved.page) catch |err| return mapActionError(err);

    // Show the original reference (e.g. $LP_PASSWORD) in the result, not the resolved value
    const suffix = arena.print(" with \"{s}\"", .{raw_text}) catch return ToolError.InternalError;
    const body = try formatActionResult(arena, "Filled element", resolved.target, suffix);
    return .{ .text = try finalizeAction(arena, session, registry, scope, body) };
}

fn execScroll(arena: std.mem.Allocator, session: *lp.Session, registry: *NodeRegistry, arguments: ?std.json.Value) ToolError![]const u8 {
    const Params = struct {
        backendNodeId: ?NodeRegistry.Id = null,
        selector: ?[]const u8 = null,
        x: ?i32 = null,
        y: ?i32 = null,
    };
    const args = try parseArgsOrDefault(Params, arena, arguments);
    const scope = beginAction(session);
    const resolved: ?NodeAndPage = if (args.selector != null or args.backendNodeId != null)
        try resolveTarget(session, registry, args.selector, args.backendNodeId)
    else
        null;
    const page = if (resolved) |r| r.page else try requireFrame(session);

    const result = lp.actions.scroll(if (resolved) |r| r.node else null, args.x, args.y, page) catch |err| return mapActionError(err);

    const body = (switch (result.target) {
        .window => arena.print("Scrolled window to x: {d}, y: {d}", .{ result.x, result.y }),
        .node => arena.print("Scrolled element ({f}) to x: {d}, y: {d}", .{
            resolved.?.target,
            result.x,
            result.y,
        }),
        .container => |container| blk: {
            const registered = registry.register(container) catch return ToolError.InternalError;
            break :blk arena.print("Scrolled scroll container ({f}) of element ({f}) to x: {d}, y: {d}", .{
                ActionTarget{ .backend_node_id = registered.id },
                resolved.?.target,
                result.x,
                result.y,
            });
        },
    }) catch return ToolError.InternalError;
    return finalizeAction(arena, session, registry, scope, body);
}

/// Default timeout for the `waitFor*` tools — short, since they wait on an
/// already-loaded page rather than a full navigation (which uses 10000).
const default_wait_timeout_ms: u32 = 5000;

/// A wait entered before `load` also inherits the nav budget: a post-load
/// selector keeps the wall time it had when `goto` waited for `load` itself.
/// Shared with CDP's `LP.waitForSelector`, which fronts the same action.
pub fn defaultWaitTimeout(frame: *const lp.Frame) u32 {
    if (frame._load_state == .complete) return default_wait_timeout_ms;
    return default_nav_timeout_ms + default_wait_timeout_ms;
}

fn execWaitForSelector(arena: std.mem.Allocator, session: *lp.Session, registry: *NodeRegistry, arguments: ?std.json.Value) ToolError![]const u8 {
    const Params = struct {
        selector: [:0]const u8,
        timeout: ?u32 = null,
    };
    const args = try parseArgs(Params, arena, arguments);

    const frame = try requireFrame(session);

    const timeout_ms = args.timeout orelse defaultWaitTimeout(frame);

    const node = lp.actions.waitForSelector(args.selector, timeout_ms, frame._frame_id, session) catch |err| switch (err) {
        error.InvalidSelector => return ToolError.InvalidSelector,
        error.Cancelled => return ToolError.Cancelled,
        // Timeout w/o a match: same outcome as `/hover selector=…` on a missing
        // node — surface `NodeNotFound` so the LLM sees a consistent signal.
        error.Timeout => return ToolError.NodeNotFound,
        else => {
            log.debug(.browser, "waitForSelector error", .{ .err = @errorName(err) });
            return ToolError.InternalError;
        },
    };

    const registered = registry.register(node) catch return ToolError.InternalError;
    return arena.print("Element found. backendNodeId: {d}", .{registered.id}) catch return ToolError.InternalError;
}

fn execWaitForScript(arena: std.mem.Allocator, session: *lp.Session, arguments: ?std.json.Value) ToolError![]const u8 {
    const Params = struct {
        script: [:0]const u8,
        timeout: ?u32 = null,
    };
    const args = try parseArgs(Params, arena, arguments);

    const frame = try requireFrame(session);

    const timeout_ms = args.timeout orelse defaultWaitTimeout(frame);

    lp.actions.waitForScript(args.script, timeout_ms, frame._frame_id, session) catch |err| switch (err) {
        error.Cancelled => return ToolError.Cancelled,
        error.Timeout => return ToolError.Timeout,
        error.ScriptError => return ToolError.ScriptError,
        else => {
            log.debug(.browser, "waitForScript error", .{ .err = @errorName(err) });
            return ToolError.InternalError;
        },
    };

    // script may have queued a navigation (e.g. top.location=…); drain it so
    // the next command reads post-navigation state
    try awaitQueuedNavigation(session);

    return "Script returned truthy.";
}

fn execWaitForState(arena: std.mem.Allocator, session: *lp.Session, arguments: ?std.json.Value) ToolError![]const u8 {
    const Params = struct {
        state: lp.Config.WaitUntil,
        timeout: ?u32 = null,
    };
    const args = try parseArgs(Params, arena, arguments);

    const frame = try requireFrame(session);

    const timeout_ms = args.timeout orelse default_wait_timeout_ms;

    lp.actions.waitForState(args.state, timeout_ms, frame._frame_id, session) catch |err| switch (err) {
        error.Cancelled => return ToolError.Cancelled,
        error.Timeout => return ToolError.Timeout,
        else => {
            log.debug(.browser, "waitForState error", .{ .err = @errorName(err) });
            return ToolError.InternalError;
        },
    };

    return arena.print("Page reached {s}.", .{@tagName(args.state)}) catch return ToolError.InternalError;
}

fn execHover(arena: std.mem.Allocator, session: *lp.Session, registry: *NodeRegistry, arguments: ?std.json.Value) ToolError![]const u8 {
    const Params = struct {
        backendNodeId: ?NodeRegistry.Id = null,
        selector: ?[]const u8 = null,
    };
    const args = try parseArgs(Params, arena, arguments);
    const resolved = try resolveTarget(session, registry, args.selector, args.backendNodeId);

    const scope = beginAction(session);

    lp.actions.hover(resolved.node, resolved.page) catch |err| return mapActionError(err);

    const body = try formatActionResult(arena, "Hovered element", resolved.target, "");
    return finalizeAction(arena, session, registry, scope, body);
}

fn execPress(arena: std.mem.Allocator, session: *lp.Session, registry: *NodeRegistry, arguments: ?std.json.Value) ToolError![]const u8 {
    const Params = struct {
        key: []const u8,
        waitForPopup: bool = true,
        selector: ?[]const u8 = null,
        backendNodeId: ?NodeRegistry.Id = null,
    };
    const args = try parseArgs(Params, arena, arguments);

    var page: *lp.Frame = undefined;
    var target_node: ?*DOMNode = null;
    if (args.selector) |sel| {
        const resolved = try resolveBySelector(session, sel);
        page = resolved.page;
        target_node = resolved.node;
    } else {
        page = try requireFrame(session);
        if (args.backendNodeId) |id| target_node = try resolveActionNode(registry, id);
    }

    var scope = beginAction(session);
    scope.settle_budget_ms = if (args.waitForPopup) late_popup_budget_ms else 0;

    lp.actions.press(target_node, args.key, page) catch |err| return mapActionError(err);

    // Pressing Enter on a form input triggers implicit form submission;
    // `finalizeAction` drains the queued navigation before tagging the body.
    const body = arena.print("Pressed key '{s}'", .{args.key}) catch return ToolError.InternalError;
    return finalizeAction(arena, session, registry, scope, body);
}

fn execSelectOption(arena: std.mem.Allocator, session: *lp.Session, registry: *NodeRegistry, arguments: ?std.json.Value) ToolError![]const u8 {
    const Params = struct {
        backendNodeId: ?NodeRegistry.Id = null,
        selector: ?[]const u8 = null,
        value: []const u8,
    };
    const args = try parseArgs(Params, arena, arguments);
    const resolved = try resolveTarget(session, registry, args.selector, args.backendNodeId);

    const scope = beginAction(session);

    lp.actions.selectOption(resolved.node, args.value, resolved.page) catch |err| return mapActionError(err);

    const prefix = arena.print("Selected option '{s}'", .{args.value}) catch return ToolError.InternalError;
    const body = try formatActionResult(arena, prefix, resolved.target, "");
    return finalizeAction(arena, session, registry, scope, body);
}

fn execSetChecked(arena: std.mem.Allocator, session: *lp.Session, registry: *NodeRegistry, arguments: ?std.json.Value) ToolError![]const u8 {
    const Params = struct {
        backendNodeId: ?NodeRegistry.Id = null,
        selector: ?[]const u8 = null,
        checked: bool = true,
    };
    const args = try parseArgs(Params, arena, arguments);
    const resolved = try resolveTarget(session, registry, args.selector, args.backendNodeId);

    const scope = beginAction(session);

    lp.actions.setChecked(resolved.node, args.checked, resolved.page) catch |err| return mapActionError(err);

    const state_str: []const u8 = if (args.checked) "checked" else "unchecked";
    const suffix = arena.print(" to {s}", .{state_str}) catch return ToolError.InternalError;
    const body = try formatActionResult(arena, "Set element", resolved.target, suffix);
    return finalizeAction(arena, session, registry, scope, body);
}

fn execFindElement(arena: std.mem.Allocator, session: *lp.Session, registry: *NodeRegistry, arguments: ?std.json.Value) ToolError!ToolResult {
    const Params = struct {
        role: ?[]const u8 = null,
        name: ?[]const u8 = null,
    };
    const args = try parseArgsOrDefault(Params, arena, arguments);

    if (args.role == null and args.name == null) return ToolError.InvalidParams;

    const page = try requireFrame(session);

    var name_filter: ?lp.interactive.Name = null;
    defer if (name_filter) |nf| switch (nf) {
        .regex => |re| re.deinit(),
        .substring => {},
    };
    if (args.name) |name| {
        if (regexLiteral(name)) |lit| {
            var options: lp.Regex.Options = .{ .case_insensitive = true, .unicode = true };
            for (lit.flags) |flag| switch (flag) {
                'i', 'u' => {},
                's' => options.dot_all = true,
                'm' => options.multiline = true,
                else => return .{
                    .text = try arena.print("findElement: unsupported regex flag '{c}' in '{s}'", .{ flag, name }),
                    .is_error = true,
                },
            };
            var diag: lp.Regex.Diagnostic = .{};
            const regex = session.browser.app.regex_context.compile(lit.body, options, &diag) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidRegex => return .{
                    .text = try arena.print("findElement: invalid name regex '{s}': {s} at offset {d}", .{ lit.body, diag.message(), diag.offset }),
                    .is_error = true,
                },
            };
            name_filter = .{ .regex = regex };
        } else {
            name_filter = .{ .substring = name };
        }
    }

    const matched = lp.interactive.findInteractiveElements(page.document.asNode(), arena, page, .{
        .role = args.role,
        .name = name_filter,
    }) catch return ToolError.InternalError;

    lp.interactive.registerNodes(matched, registry) catch
        return ToolError.InternalError;
    return .{ .text = try renderJson(arena, matched, .{}) };
}

const RegexLiteral = struct {
    body: []const u8,
    flags: []const u8,
};

/// A JavaScript `/body/flags` literal, or null for plain text. A name really
/// written as `/foo/` still matches itself, the search being unanchored.
fn regexLiteral(text: []const u8) ?RegexLiteral {
    if (text.len == 0 or text[0] != '/') return null;
    const close = std.mem.findScalarLast(u8, text, '/') orelse return null;
    if (close < 2) return null;
    const flags = text[close + 1 ..];
    for (flags) |flag| {
        if (std.mem.findScalar(u8, "dgimsuvy", flag) == null) return null;
    }
    return .{ .body = text[1..close], .flags = flags };
}

const testing = @import("../testing.zig");

test "regexLiteral" {
    for ([_][]const u8{ "foo", "/", "//", "//i", "/foo", "/foo/ bar", "/usr/bin" }) |text| {
        try std.testing.expectEqual(null, regexLiteral(text));
    }

    const plain = regexLiteral("/foo/").?;
    try std.testing.expectEqualStrings("foo", plain.body);
    try std.testing.expectEqualStrings("", plain.flags);

    const flagged = regexLiteral("/a/b/gi").?;
    try std.testing.expectEqualStrings("a/b", flagged.body);
    try std.testing.expectEqualStrings("gi", flagged.flags);
}

fn execGetEnv(arena: std.mem.Allocator, arguments: ?std.json.Value) ToolError![]const u8 {
    const Params = struct { name: ?[]const u8 = null };
    const args = try parseArgsOrDefault(Params, arena, arguments);

    // Never the value: it would land in the model's context. `substituteStringArgs`
    // also skips `getEnv` so `$LP_*` in `name` is never expanded.
    if (args.name) |name| {
        return if (lookupLpEnv(name) != null) "Set." else "Not set. Only LP_* variables are visible.";
    }

    const env_names = lpEnvNames(arena) catch return ToolError.InternalError;
    return formatLpEnvNames(arena, env_names);
}

fn formatLpEnvNames(arena: std.mem.Allocator, env_names: []const []const u8) ToolError![]const u8 {
    if (env_names.len == 0) return "No LP_* environment variables are set.";
    var aw: std.Io.Writer.Allocating = .init(arena);
    aw.writer.print("LP_* environment variables ({d}):\n", .{env_names.len}) catch return ToolError.InternalError;
    for (env_names) |n| {
        aw.writer.print("  {s}\n", .{n}) catch return ToolError.InternalError;
    }
    return aw.written();
}

fn execConsoleLogs(arena: std.mem.Allocator, session: *lp.Session) ToolError![]const u8 {
    const text = session.drainConsoleMessages();
    if (text.len == 0) return "No console messages.";
    return arena.dupe(u8, text) catch ToolError.InternalError;
}

fn execGetUrl(session: *lp.Session) ToolError![]const u8 {
    const page = try requireFrame(session);
    return page.url;
}

fn execGetClipboard(arena: std.mem.Allocator, session: *lp.Session) ToolError![]const u8 {
    return try arena.dupe(u8, session.browser.clipboard);
}

/// One entry of the `popups` listing: the page's main window first, then the
/// windows it opened.
const PopupEntry = struct {
    id: u32,
    url: []const u8,
    title: ?[]const u8,
    popup: bool,
    current: bool,
};

/// List the current page's windows (`window.open` / target=_blank), or make
/// one current with `follow`. Not recorded: frame ids are session-scoped, and
/// a replay re-follows through `settleAction`.
fn execPopups(arena: std.mem.Allocator, session: *lp.Session, registry: *NodeRegistry, arguments: ?std.json.Value) ToolError!ToolResult {
    const Params = struct { follow: ?u32 = null };
    const args = try parseArgsOrDefault(Params, arena, arguments);
    const owner = session.popupOwner((try requireFrame(session)).page);

    if (args.follow) |frame_id| {
        // Windows only: the page's own or one it opened.
        const is_window = frame_id == owner.frame._frame_id or std.mem.findScalar(u32, owner.popups.items, frame_id) != null;
        if (!is_window or session.findFrameByFrameId(frame_id) == null) {
            return .{ .text = try arena.print("no window with id {d}; call popups for the current ids", .{frame_id}), .is_error = true };
        }
        session.followPopup(.{ .frame_id = frame_id, .explicit = true });
        registry.reset();
    }

    const current_id: ?u32 = if (session.currentFrame()) |f| f._frame_id else null;
    const root = &owner.frame;
    var entries = std.ArrayList(PopupEntry).initCapacity(arena, owner.popups.items.len + 1) catch return ToolError.InternalError;
    entries.appendAssumeCapacity(.{
        .id = root._frame_id,
        .url = root.url,
        .title = root.getTitle() catch null,
        .popup = false,
        .current = current_id == root._frame_id,
    });
    for (owner.popups.items) |popup_id| {
        // closed
        const popup = session.findFrameByFrameId(popup_id) orelse continue;
        entries.appendAssumeCapacity(.{
            .id = popup_id,
            .url = popup.url,
            .title = popup.getTitle() catch null,
            .popup = true,
            .current = current_id == popup_id,
        });
    }
    return .{ .text = try renderJson(arena, entries.items, .{}) };
}

/// JSON in the form `setCookies` and `--cookie` take, so a model can hand
/// the result back as it is.
fn execGetCookies(arena: std.mem.Allocator, session: *lp.Session, arguments: ?std.json.Value, structured: bool) ToolError![]const u8 {
    const Params = struct { url: ?[]const u8 = null, all: bool = false };
    const args = try parseArgsOrDefault(Params, arena, arguments);

    const jar = &session.cookie_jar;
    jar.removeExpired(null);
    if (jar.len == 0) return "[]";

    const filter_url: ?[:0]const u8 = blk: {
        if (args.all) break :blk null;
        if (args.url) |u| break :blk arena.dupeSentinel(u8, u, 0) catch return ToolError.InternalError;
        if (session.currentFrame()) |f| break :blk f.url;
        if (structured) return ToolError.FrameNotLoaded;
        return "No current page. Pass `url` to filter by host or `all=true` to list every cookie.";
    };
    const host: ?[]const u8 = if (filter_url) |u| lp.URL.getHostname(u) else null;

    var aw: std.Io.Writer.Allocating = .init(arena);
    const writer = &aw.writer;
    var count: usize = 0;
    writer.writeByte('[') catch return ToolError.InternalError;
    var it = jar.iterator();
    while (it.next()) |cookie| {
        if (host) |h| if (!cookie.matchesHost(h)) continue;
        writer.writeAll(if (count == 0) "\n" else ",\n") catch return ToolError.InternalError;
        lp.cookies.writeCookieJson(cookie, writer) catch return ToolError.InternalError;
        count += 1;
    }
    writer.writeAll(if (count == 0) "]" else "\n]") catch return ToolError.InternalError;
    return aw.written();
}

fn execSetCookies(arena: std.mem.Allocator, session: *lp.Session, arguments: ?std.json.Value) ToolError![]const u8 {
    const Params = struct { cookies: []lp.cookies.JsonCookie };
    const args = try parseArgs(Params, arena, arguments);

    var aw: std.Io.Writer.Allocating = .init(arena);
    const writer = &aw.writer;
    const now = lp.datetime.timestamp(.real);
    var stored: usize = 0;
    for (args.cookies) |*jc| {
        // Nested, so the top-level `$LP_*` pass never reached it.
        jc.value = try substituteEnvVars(arena, jc.value);
        lp.cookies.addJson(&session.cookie_jar, jc.*, now) catch |err| {
            writer.print("\nRefused {s} for {s}: {s}", .{ jc.name, jc.domain, @errorName(err) }) catch return ToolError.InternalError;
            continue;
        };
        stored += 1;
    }
    return arena.print("Set {d} of {d} cookies.{s}", .{ stored, args.cookies.len, aw.written() }) catch ToolError.InternalError;
}

/// Generous: the body is the payload, and a slow multi-megabyte PDF is a
/// successful download, not a timeout.
const download_timeout_ms: u32 = 120_000;

fn execDownload(arena: std.mem.Allocator, session: *lp.Session, arguments: ?std.json.Value) ToolError!ToolResult {
    const Params = struct {
        url: [:0]const u8,
        path: []const u8,
    };
    const args = try parseArgs(Params, arena, arguments);
    if (!isPathSafe(args.path)) return .{ .text = unsafe_path_message, .is_error = true };

    // Nothing renders, but the frame owns the cookie jar the download
    // authenticates with, and attributes the request to the page for CDP.
    const frame = try requireFrame(session);

    // Replaces `path` only on success, so a failed download leaves it as it was.
    var af = std.Io.Dir.cwd().createFileAtomic(lp.io, args.path, .{ .replace = true, .make_path = true }) catch |err| {
        return writeError(arena, args.path, err);
    };
    defer af.deinit(lp.io);
    var buf: [64 * 1024]u8 = undefined;
    var file_writer = af.file.writer(lp.io, &buf);

    var req = Download.request(frame, args.url, HttpClient.noopShutdown); // submitSync installs its own
    req.timeout_ms = download_timeout_ms;
    const transfer = Download.newTransfer(frame, req) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            log.debug(.browser, "download request", .{ .err = err, .url = args.url });
            return ToolError.InternalError;
        },
    };

    // Pumps the session inline: other transfers' callbacks for this frame are
    // held back until the fetch settles, so nothing runs JS under us.
    var response = transfer.submitSync(.{ .body_writer = &file_writer.interface }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ClientDisconnected, error.SyncWaitInterrupted => return error.Cancelled,
        error.UrlBlocked => return .{ .text = "url is refused by --block-urls or --adblock-lists", .is_error = true },
        error.WriteFailed => return writeError(arena, args.path, file_writer.err.?),
        else => {
            log.debug(.browser, "download failed", .{ .err = err, .url = args.url });
            return .{
                .text = arena.print("download failed: {s}", .{@errorName(err)}) catch return ToolError.OutOfMemory,
                .is_error = true,
            };
        },
    };
    defer response.deinit();

    if (!Download.isSuccessStatus(response.status)) {
        return .{
            .text = arena.print("HTTP {d} {s}; nothing saved", .{
                response.status,
                response.status_text.get() orelse "",
            }) catch return ToolError.OutOfMemory,
            .is_error = true,
        };
    }

    file_writer.flush() catch |err| return writeError(arena, args.path, err);
    af.replace(lp.io) catch |err| return writeError(arena, args.path, err);

    return .{
        .text = arena.print("saved {d} bytes ({s}) to {s}", .{
            file_writer.logicalPos(),
            response.content_type orelse "unknown content type",
            absolutePath(arena, args.path),
        }) catch return ToolError.OutOfMemory,
    };
}

fn writeError(arena: std.mem.Allocator, path: []const u8, err: anyerror) ToolError!ToolResult {
    return .{
        .text = arena.print("could not write {s}: {s}", .{ path, @errorName(err) }) catch return ToolError.OutOfMemory,
        .is_error = true,
    };
}

pub fn requireFrame(session: *lp.Session) ToolError!*lp.Frame {
    return session.currentFrame() orelse ToolError.FrameNotLoaded;
}

pub fn renderJson(arena: std.mem.Allocator, value: anytype, options: std.json.Stringify.Options) ToolError![]const u8 {
    return std.json.Stringify.valueAlloc(arena, value, options) catch ToolError.InternalError;
}

const ReplacePage = union(enum) {
    /// MCP / single-page tools: replace the session's primary page.
    primary,
    /// PandaScript `Page` handle: replace only that frame (null opens a fresh page).
    frame: ?u32,
};

fn liveFrame(session: *lp.Session, frame_id: ?u32) ?*lp.Frame {
    const fid = frame_id orelse return null;
    const p = session.livePage(fid) orelse return null;
    return &p.frame;
}

fn ensurePage(arena: std.mem.Allocator, session: *lp.Session, registry: *NodeRegistry, url: ?[:0]const u8, timeout: ?u32) ToolError!*lp.Frame {
    return ensurePageInner(arena, session, registry, url, timeout, .primary);
}

fn ensurePageInner(arena: std.mem.Allocator, session: *lp.Session, registry: *NodeRegistry, url: ?[:0]const u8, timeout: ?u32, replace: ReplacePage) ToolError!*lp.Frame {
    const base: ?*lp.Frame = switch (replace) {
        .primary => session.currentFrame(),
        .frame => |fid| liveFrame(session, fid),
    };
    if (url) |raw| {
        const u = try resolveNavigationUrl(arena, base, raw);
        if (base) |frame| {
            if (isHere(frame, u)) return frame;
            if (try navigateFragment(frame, u)) return frame;
        }
        return (try performGoto(session, registry, u, .{ .timeout = timeout, .close = replace })).frame;
    }
    return base orelse ToolError.FrameNotLoaded;
}

/// Navigations wait only for `load` — the fast snapshot. Content rendered by
/// post-load JS (XHR feeds, search results) may still be missing; the model
/// escalates with the `waitForState` tool when a read looks incomplete. `.done`
/// is deliberately avoided as a default: on real sites trackers/timers keep the
/// network from ever fully idling, so it just rides the timeout.
const default_nav_wait: lp.Config.WaitUntil = .load;
const default_nav_timeout_ms: u32 = 10000;

pub const StartedGoto = union(enum) {
    started: struct {
        frame_id: u32,
        timeout_ms: u32,
        until: lp.Config.WaitUntil,
        selector: ?lp.Session.Runner.WaitSelector = null,
    },
    /// What is wrong with the arguments; nothing was navigated.
    invalid: []const u8,
};

/// A link copied from a page's markdown or HTML may come as the page wrote it,
/// so a relative reference resolves against `frame` as following the link
/// would. Anything else keeps address-bar handling, where `example.com` is a
/// host: a bare `page.html` is ambiguous and stays a host too.
fn resolveNavigationUrl(arena: std.mem.Allocator, frame: ?*lp.Frame, url: [:0]const u8) ToolError![:0]const u8 {
    if (!isRelativeReference(url)) return url;
    const f = frame orelse return ToolError.FrameNotLoaded;
    return lp.URL.resolve(arena, f.base(), url, .{ .encoding = f.charset }) catch ToolError.NavigationFailed;
}

/// The loaded page is already at `url`. Reloading would discard what a redirect
/// or an in-page navigation did.
fn isHere(frame: *const lp.Frame, url: []const u8) bool {
    if (!isLoaded(frame)) return false;
    return std.mem.eql(u8, frame.url, url) or std.mem.eql(u8, frame._requested_url, url);
}

fn isLoaded(frame: *const lp.Frame) bool {
    return frame._parse_state != .pre and frame._last_navigate_error == null;
}

fn isFragmentOf(frame: *const lp.Frame, url: [:0]const u8) bool {
    return isLoaded(frame) and std.mem.findScalar(u8, url, '#') != null and lp.URL.eqlDocument(frame.url, url);
}

/// The call's `url` would move the loaded page to another fragment, as
/// `ensurePage` does when it is neither here nor a new document.
fn jumpsFragment(arena: std.mem.Allocator, frame: ?*lp.Frame, args: ?std.json.Value) bool {
    const f = frame orelse return false;
    const a = args orelse return false;
    if (a != .object) return false;
    const raw = switch (a.object.get("url") orelse return false) {
        .string => |str| str,
        else => return false,
    };
    if (raw.len == 0) return false;
    const raw_z = arena.dupeSentinel(u8, raw, 0) catch return false;
    const u = resolveNavigationUrl(arena, f, raw_z) catch return false;
    return !isHere(f, u) and isFragmentOf(f, u);
}

/// A url that only changes the loaded document's fragment moves within the
/// page, as following the link would, so it keeps the page's state instead of
/// reloading. False when `url` needs a real navigation.
fn navigateFragment(frame: *lp.Frame, url: [:0]const u8) ToolError!bool {
    if (!isFragmentOf(frame, url)) return false;
    frame.scheduleNavigation(url, .{ .kind = .{ .push = null } }, .{ .script = null }) catch return ToolError.NavigationFailed;
    return true;
}

fn isRelativeReference(url: []const u8) bool {
    if (url.len == 0) return false;
    return switch (url[0]) {
        '/', '?', '#' => true,
        '.' => std.mem.eql(u8, url, ".") or std.mem.eql(u8, url, "..") or
            std.mem.startsWith(u8, url, "./") or std.mem.startsWith(u8, url, "../"),
        else => false,
    };
}

/// Open a fresh top-level page and start its navigation. The frame is non-null
/// right after createPage but navigate can change/null it, so callers re-fetch.
fn openPage(session: *lp.Session, url: [:0]const u8) ToolError!lp.Session.PageHandle {
    const page = session.createPage() catch return ToolError.NavigationFailed;
    errdefer page.close();
    _ = page.frame().?.navigate(url, .{
        .reason = .address_bar,
        .kind = .{ .push = null },
    }) catch return ToolError.NavigationFailed;
    return page;
}

/// Close a top-level page, evicting its nodes from `registry` first. The
/// `frame_destroyed` eviction waits for the deferred page destroy, and covers
/// only a ToolSession's registry.
pub fn closePage(session: *lp.Session, registry: *NodeRegistry, frame_id: u32) void {
    const page = session.livePage(frame_id) orelse return;
    registry.resetFrame(&page.frame);
    session.closePage(frame_id);
}

/// The frame ids of the session's pages, to tell later which ones a run opened.
pub fn pageIds(arena: std.mem.Allocator, session: *lp.Session) ![]u32 {
    var ids: std.ArrayList(u32) = .empty;
    for (session.pages.items) |page| try ids.append(arena, page.frame._frame_id);
    return ids.items;
}

/// The newest page that isn't in `before`.
pub fn lastPageOpenedSince(session: *lp.Session, before: []const u32) ?u32 {
    var last: ?u32 = null;
    for (session.pages.items) |page| {
        const id = page.frame._frame_id;
        if (std.mem.findScalar(u32, before, id) == null) last = id;
    }
    return last;
}

pub fn closePagesOpenedSince(arena: std.mem.Allocator, session: *lp.Session, registry: *NodeRegistry, before: []const u32) void {
    var opened: std.ArrayList(u32) = .empty;
    for (session.pages.items) |page| {
        const id = page.frame._frame_id;
        if (std.mem.findScalar(u32, before, id) == null) opened.append(arena, id) catch return;
    }
    for (opened.items) |id| closePage(session, registry, id);
}

/// Start a navigation without waiting for it to load, so the agent script Runtime
/// can drive several gotos concurrently. `receiver_frame_id`, when set, is the
/// page a re-goto on the same `Page` object replaces — only that page is closed,
/// and only its nodes are evicted from the registry; sibling pages' node IDs stay
/// valid.
pub fn startGoto(
    arena: std.mem.Allocator,
    selector_arena: std.mem.Allocator,
    session: *lp.Session,
    registry: *NodeRegistry,
    arguments: ?std.json.Value,
    receiver_frame_id: ?u32,
) ToolError!StartedGoto {
    const args = switch (try parsePreparedArgs(GotoParams, arena, .goto, arguments)) {
        .invalid => |result| return .{ .invalid = result.text },
        .ok => |args| args,
    };
    const selector: ?lp.Session.Runner.WaitSelector = if (args.waitSelector) |raw| blk: {
        // parseWaitSelector borrows slices from its input; dupe into
        // `selector_arena` so parsed slices outlive the per-call `arena`.
        const owned = selector_arena.dupe(u8, raw) catch return ToolError.OutOfMemory;
        break :blk parseGotoSelector(selector_arena, owned) catch |err| switch (err) {
            ToolError.InvalidSelector => return .{ .invalid = errorMessage(ToolError.InvalidSelector) },
            else => return err,
        };
    } else null;
    // Only the page this `Page` object already shows: a fresh one has no url
    // of its own, even when another page is loaded.
    const base: ?*lp.Frame = liveFrame(session, receiver_frame_id);
    const url = try resolveNavigationUrl(arena, base, args.url);
    if (base) |frame| if (try navigateFragment(frame, url)) return .{ .started = .{
        .frame_id = frame._frame_id,
        .timeout_ms = args.timeout orelse default_nav_timeout_ms,
        .until = args.waitUntil,
        .selector = selector,
    } };
    if (receiver_frame_id) |fid| closePage(session, registry, fid);
    const page = try openPage(session, url);
    return .{ .started = .{
        .frame_id = page.frame_id,
        .timeout_ms = args.timeout orelse default_nav_timeout_ms,
        .until = args.waitUntil,
        .selector = selector,
    } };
}

const PerformGotoOpts = struct {
    timeout: ?u32 = null,
    wait_until: lp.Config.WaitUntil = default_nav_wait,
    close: ReplacePage = .primary,
    wait_selector: ?lp.Session.Runner.WaitSelector = null,
};

const PerformGotoResult = struct {
    result: lp.Session.Runner.WaitResult,
    frame: *lp.Frame,
};

fn performGoto(session: *lp.Session, registry: *NodeRegistry, url: [:0]const u8, opts: PerformGotoOpts) ToolError!PerformGotoResult {
    switch (opts.close) {
        .primary => if (session.primaryPage()) |old_page| {
            registry.reset();
            old_page.close();
        },
        .frame => |fid| if (fid) |id| closePage(session, registry, id),
    }
    const page = try openPage(session, url);
    errdefer if (opts.close == .frame) closePage(session, registry, page.frame_id);

    var runner = session.runner(.{});
    const condition = lp.Session.Runner.WaitCondition{ .frame_id = page.frame_id, .until = opts.wait_until, .selector = opts.wait_selector };
    var conditions = [_]lp.Session.Runner.WaitCondition{condition};
    const result = runner.waitResult(opts.timeout orelse default_nav_timeout_ms, &conditions) catch |err| {
        return if (err == error.Cancelled) ToolError.Cancelled else ToolError.NavigationFailed;
    };
    if (conditions[0].status == .err) return ToolError.NavigationFailed;

    // re-fetch frame, navigate might have changed it.
    const frame = page.frame() orelse return ToolError.NavigationFailed;
    if (frame._last_navigate_error != null) return ToolError.NavigationFailed;
    if (result == .timeout and frame._parse_state == .pre) return ToolError.NavigationTimeout;
    return .{ .result = result, .frame = frame };
}

fn resolveNodeAndPage(session: *lp.Session, registry: *NodeRegistry, node_id: NodeRegistry.Id) ToolError!NodeAndPage {
    const page = try requireFrame(session);
    const node = try resolveActionNode(registry, node_id);
    return .{ .node = node, .page = page, .target = .{ .backend_node_id = node_id } };
}

/// A re-render leaves the id registered on a detached node; acting on it would
/// miss the live page.
fn resolveActionNode(registry: *NodeRegistry, node_id: NodeRegistry.Id) ToolError!*DOMNode {
    const node = registry.lookup_by_id.get(node_id) orelse return ToolError.NodeNotFound;
    if (!node.dom.isConnected()) return ToolError.NodeNotFound;
    return node.dom;
}

pub fn resolveBySelector(session: *lp.Session, selector: []const u8) ToolError!NodeAndPage {
    const page = try requireFrame(session);
    const element = Selector.querySelector(page.document.asNode(), selector, page) catch |err| switch (err) {
        error.OutOfMemory => return ToolError.InternalError,
        else => return ToolError.InvalidSelector,
    };
    const node = (element orelse return ToolError.NodeNotFound).asNode();
    return .{ .node = node, .page = page, .target = .{ .selector = selector } };
}

test "call: unknown tool name surfaces in-band" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    const r = try call(arena.allocator(), testing.test_session, &registry, "multi_tool_use.parallel", null, .{ .source = .user });
    try std.testing.expect(r.is_error);
    try std.testing.expectEqualStrings("Unknown tool: multi_tool_use.parallel", r.text);
}

test "call: an argument diagnosis is in-band but counts as invalid_params" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    const missing = call(arena.allocator(), testing.test_session, &registry, "evaluate", null, .{ .source = .user });
    try std.testing.expectEqualStrings("missing required argument 'script'", (try missing).text);
    try std.testing.expectEqual(.invalid_params, telemetryOutcome(missing));

    const args = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "{\"state\":\"idle\"}", .{});
    const bad_enum = call(arena.allocator(), testing.test_session, &registry, "waitForState", args, .{ .source = .user });
    try std.testing.expect((try bad_enum).is_error);
    try std.testing.expectEqual(.invalid_params, telemetryOutcome(bad_enum));
}

test "mapActionError: a failure inside an action is internal, not the element's fault" {
    try std.testing.expectEqual(ToolError.InternalError, mapActionError(error.ActionFailed));
    try std.testing.expectEqual(ToolError.ActionRefused, mapActionError(error.ActionRefused));
    try std.testing.expectEqual(ToolError.InvalidNodeType, mapActionError(error.InvalidNodeType));
}

test "errorMessage: every error says more than its name" {
    for (std.meta.tags(ToolError)) |m| {
        try std.testing.expect(!std.mem.eql(u8, errorMessage(m), @errorName(m)));
    }
}

test "click: a playwright-style selector is an InvalidSelector, not bare InvalidParams" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("mcp_actions.html", .{});
    defer page.close();

    const aa = testing.arena_allocator;
    const args = try std.json.parseFromSliceLeaky(std.json.Value, aa, "{\"selector\":\"text=S-Pankki\"}", .{});
    const r = call(aa, page.session, &registry, "click", args, .{ .source = .user });
    try std.testing.expectEqual(.invalid_params, telemetryOutcome(r));
    try std.testing.expectError(error.InvalidSelector, r);
    try std.testing.expect(std.mem.find(u8, errorMessage(error.InvalidSelector), "findElement") != null);
}

test "click: the result says when the target is disabled or hidden" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("mcp_actions.html", .{});
    defer page.close();

    const aa = testing.arena_allocator;
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "{\"selector\":\"#btn\"}", null },
        .{ "{\"selector\":\"#btnDisabled\"}", "but it is disabled" },
        .{ "{\"selector\":\"#btnHidden\"}", "but it is hidden" },
        .{ "{\"selector\":\"#btnInvisible\"}", "but it is hidden" },
    }) |case| {
        const json, const caveat = case;
        const args = try std.json.parseFromSliceLeaky(std.json.Value, aa, json, .{});
        const r = try call(aa, page.session, &registry, "click", args, .{ .source = .user });
        try std.testing.expect(std.mem.startsWith(u8, r.text, "Clicked element"));
        if (caveat) |c| {
            try std.testing.expect(std.mem.find(u8, r.text, c) != null);
        } else {
            try std.testing.expect(std.mem.find(u8, r.text, " but it is ") == null);
        }
    }
}

test "click: aria-disabled target is flagged while the click still fires" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("cdp/aria_disabled.html", .{});
    defer page.close();

    const aa = testing.arena_allocator;
    const caveat = "but it is aria-disabled (disabled in the accessibility tree; the click still fired)";
    for ([_]struct { []const u8, ?[]const u8, []const u8 }{
        .{ "{\"selector\":\"#ariaBtn\"}", caveat, "title: clicked" },
        .{ "{\"selector\":\"#nestedBtn\"}", caveat, "title: nested-clicked" },
        .{ "{\"selector\":\"#nestedFalse\"}", null, "title: false-clicked" },
        .{ "{\"selector\":\"#clickableDisabledPara\"}", null, "title: para-clicked" },
        .{ "{\"selector\":\"#ariaDate\"}", caveat, "title: date-clicked" },
    }) |case| {
        const json, const expected_caveat, const expected_title = case;
        const args = try std.json.parseFromSliceLeaky(std.json.Value, aa, json, .{});
        const r = try call(aa, page.session, &registry, "click", args, .{ .source = .user });
        if (expected_caveat) |c| {
            try std.testing.expect(std.mem.find(u8, r.text, c) != null);
        } else {
            try std.testing.expect(std.mem.find(u8, r.text, "aria-disabled") == null);
        }
        try std.testing.expect(std.mem.find(u8, r.text, expected_title) != null);
    }
}

test "click: waits for the CSS animation it starts" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    testing.test_session.experimental_features.animation = true;
    defer testing.test_session.experimental_features = .{};

    var page = try testing.pageTest("mcp_actions.html", .{});
    defer page.close();

    const aa = testing.arena_allocator;
    _ = try call(aa, page.session, &registry, "evaluate", try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"script":"document.head.append(Object.assign(document.createElement('style'), {textContent: '@keyframes grow { to { opacity: .5 } } .grow { animation: grow .05s }'})); const b = document.getElementById('btn'); b.addEventListener('click', () => b.classList.add('grow')); b.addEventListener('animationend', () => { window.grown = true; }); 1"}
    , .{}), .{ .source = .user });
    _ = try call(aa, page.session, &registry, "click", try std.json.parseFromSliceLeaky(std.json.Value, aa, "{\"selector\":\"#btn\"}", .{}), .{ .source = .user });
    // evaluate does not wait for timers, so this reads the state the click left
    const r = try call(aa, page.session, &registry, "evaluate", try std.json.parseFromSliceLeaky(std.json.Value, aa, "{\"script\":\"String(window.grown)\"}", .{}), .{ .source = .user });
    try std.testing.expect(std.mem.find(u8, r.text, "true") != null);
}

test "evaluate: structured answers with the value as JSON" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("mcp_actions.html", .{});
    defer page.close();

    const aa = testing.arena_allocator;
    const cases = [_]struct { script: []const u8, text: []const u8, json: []const u8 }{
        .{ .script = "'42'", .text = "42", .json = "\"42\"" },
        .{ .script = "42", .text = "42", .json = "42" },
        .{ .script = "({a: [1, null]})", .text = "{\"a\":[1,null]}", .json = "{\"a\":[1,null]}" },
        .{ .script = "undefined", .text = "undefined", .json = "null" },
        .{ .script = "await Promise.resolve()", .text = "", .json = "null" },
        .{ .script = "return await Promise.resolve('x')", .text = "x", .json = "\"x\"" },
    };
    for (cases) |case| {
        var args: std.json.ObjectMap = .empty;
        try args.put(aa, "script", .{ .string = case.script });
        const text = try call(aa, page.session, &registry, "evaluate", .{ .object = args }, .{ .source = .user });
        try std.testing.expectEqualStrings(case.text, text.text);
        const json = try call(aa, page.session, &registry, "evaluate", .{ .object = args }, .{ .source = .user, .structured = true });
        try std.testing.expectEqualStrings(case.json, json.text);
    }
}

test "evaluate: timeout bounds the wait on a returned promise" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("mcp_actions.html", .{});
    defer page.close();

    const aa = testing.arena_allocator;
    const never = try call(aa, page.session, &registry, "evaluate", try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"script":"new Promise(() => {})","timeout":50}
    , .{}), .{ .source = .user });
    try std.testing.expect(never.is_error);
    try std.testing.expectEqualStrings("promise: timed out waiting for resolution", never.text);

    const later = try call(aa, page.session, &registry, "evaluate", try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"script":"new Promise((r) => setTimeout(() => r('ok'), 20))","timeout":5000}
    , .{}), .{ .source = .user });
    try std.testing.expectEqualStrings("ok", later.text);
}

test "fill: the wrong element type names the constraint" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("mcp_actions.html", .{});
    defer page.close();

    const aa = testing.arena_allocator;
    const args = try std.json.parseFromSliceLeaky(std.json.Value, aa, "{\"selector\":\"#plain\",\"value\":\"x\"}", .{});
    const r = call(aa, page.session, &registry, "fill", args, .{ .source = .user });
    try std.testing.expectEqual(.invalid_params, telemetryOutcome(r));
    try std.testing.expectError(error.InvalidNodeType, r);
}

test "fill: a page that cancels the edit is an ActionRefused, not an InternalError" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("mcp_actions.html", .{});
    defer page.close();

    const aa = testing.arena_allocator;
    const args = try std.json.parseFromSliceLeaky(std.json.Value, aa, "{\"selector\":\"#fillCancel\",\"value\":\"x\"}", .{});
    const r = call(aa, page.session, &registry, "fill", args, .{ .source = .user });
    try std.testing.expectEqual(.action_refused, telemetryOutcome(r));
    try std.testing.expectError(error.ActionRefused, r);
}

test "fill: a disabled or read-only control is an ActionRefused, not an InvalidNodeType" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("mcp_actions.html", .{});
    defer page.close();

    const aa = testing.arena_allocator;
    for ([_][]const u8{
        "{\"selector\":\"#fillRo\",\"value\":\"x\"}",
        "{\"selector\":\"#fillDisabled\",\"value\":\"x\"}",
    }) |json| {
        const args = try std.json.parseFromSliceLeaky(std.json.Value, aa, json, .{});
        const r = call(aa, page.session, &registry, "fill", args, .{ .source = .user });
        try std.testing.expectError(error.ActionRefused, r);
        try std.testing.expectEqual(.action_refused, telemetryOutcome(r));
    }
}

test "setChecked: a radio can't be unchecked, and the error says so" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("mcp_actions.html", .{});
    defer page.close();

    const aa = testing.arena_allocator;
    const check = try std.json.parseFromSliceLeaky(std.json.Value, aa, "{\"selector\":\"#rad\",\"checked\":true}", .{});
    _ = try call(aa, page.session, &registry, "setChecked", check, .{ .source = .user });

    const uncheck = try std.json.parseFromSliceLeaky(std.json.Value, aa, "{\"selector\":\"#rad\",\"checked\":false}", .{});
    const r = call(aa, page.session, &registry, "setChecked", uncheck, .{ .source = .user });
    try std.testing.expectError(error.ActionRefused, r);
    try std.testing.expectEqual(.action_refused, telemetryOutcome(r));
}

test "waitForScript: a script that doesn't compile is a ScriptError, not bare InvalidParams" {
    testing.expectLog(&.{.app});
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("mcp_actions.html", .{});
    defer page.close();

    const aa = testing.arena_allocator;
    const args = try std.json.parseFromSliceLeaky(std.json.Value, aa, "{\"script\":\"return (\"}", .{});
    const r = call(aa, page.session, &registry, "waitForScript", args, .{ .source = .user });
    try std.testing.expectError(error.ScriptError, r);
    try std.testing.expect(std.mem.find(u8, errorMessage(error.ScriptError), "evaluate") != null);
}

test "waitForState: a state the page never reaches times out" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    // A 5s timer keeps the page from reaching done, long after it reaches load.
    var page = try testing.pageTest("runner/late_fetch.html", .{ .wait_until_done = false });
    defer page.close();

    const aa = testing.arena_allocator;
    const load = try std.json.parseFromSliceLeaky(std.json.Value, aa, "{\"state\":\"load\",\"timeout\":2000}", .{});
    const loaded = try call(aa, page.session, &registry, "waitForState", load, .{ .source = .user });
    try std.testing.expectEqualStrings("Page reached load.", loaded.text);

    const done = try std.json.parseFromSliceLeaky(std.json.Value, aa, "{\"state\":\"done\",\"timeout\":200}", .{});
    const timed_out = call(aa, page.session, &registry, "waitForState", done, .{ .source = .user });
    try std.testing.expectError(error.Timeout, timed_out);
    try std.testing.expectEqual(.timeout, telemetryOutcome(timed_out));
}

test "tree and nodeDetails read the node's own frame" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("cdp/semantic_tree_iframe.html", .{});
    defer page.close();
    const child = page.frame().?.child_frames.items[0];

    const html = (child.document.getDocumentElement() orelse unreachable).asNode();
    const input = (try child.document.querySelector(.wrap("input"), child)).?.asNode();
    const html_id = (try registry.register(html)).id;
    const input_id = (try registry.register(input)).id;

    const aa = testing.arena_allocator;
    const tree_args = try std.json.parseFromSliceLeaky(std.json.Value, aa, try aa.print("{{\"backendNodeId\":{d}}}", .{html_id}), .{});
    const tree = try call(aa, page.session, &registry, "tree", tree_args, .{ .source = .user });
    try std.testing.expect(std.mem.find(u8, tree.text, "child-label") != null);
    try std.testing.expect(std.mem.find(u8, tree.text, "parent-") == null);

    const details_args = try std.json.parseFromSliceLeaky(std.json.Value, aa, try aa.print("{{\"backendNodeId\":{d}}}", .{input_id}), .{});
    const details = try call(aa, page.session, &registry, "nodeDetails", details_args, .{ .source = .user });
    try std.testing.expect(std.mem.find(u8, details.text, "child-label") != null);
}

test "tree and nodeDetails list iframes with their URL" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("cdp/semantic_tree_iframe.html", .{});
    defer page.close();

    const aa = testing.arena_allocator;
    _ = try call(aa, page.session, &registry, "evaluate", try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"script":"document.querySelector('iframe').contentWindow.history.replaceState(null, '', '?moved'); const f = document.createElement('iframe'); f.setAttribute('src', 'semantic_tree_iframe_child.html?scripted'); document.body.appendChild(f)"}
    , .{}), .{ .source = .user });

    const tree = try call(aa, page.session, &registry, "tree", null, .{ .source = .user });
    try std.testing.expect(std.mem.find(u8, tree.text, "Iframe value='http://127.0.0.1:9582/src/browser/tests/cdp/semantic_tree_iframe_child.html?moved'") != null);
    try std.testing.expect(std.mem.find(u8, tree.text, "Iframe value='http://127.0.0.1:9582/src/browser/tests/cdp/semantic_tree_iframe_child.html?scripted'") != null);

    const iframe = (try page.frame().?.document.querySelector(.wrap("iframe"), page.frame().?)).?.asNode();
    const details_args = try std.json.parseFromSliceLeaky(std.json.Value, aa, try aa.print("{{\"backendNodeId\":{d}}}", .{(try registry.register(iframe)).id}), .{});
    const details = try call(aa, page.session, &registry, "nodeDetails", details_args, .{ .source = .user });
    try std.testing.expect(std.mem.find(u8, details.text, "\"value\":\"http://127.0.0.1:9582/src/browser/tests/cdp/semantic_tree_iframe_child.html?moved\"") != null);
}

test "goto: a navigation stuck waiting for a connection is an error" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    const network = &testing.test_app.network;
    var held: std.ArrayList(*@import("../network/http.zig").Connection) = .empty;
    defer held.deinit(std.testing.allocator);
    defer for (held.items) |conn| network.releaseConnection(conn);
    while (network.getConnection()) |conn| try held.append(std.testing.allocator, conn);

    const session = testing.test_session;
    defer if (session.primaryPage()) |page| page.close();

    const aa = testing.arena_allocator;
    const stuck = try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"url":"http://localhost:9582/src/browser/tests/mcp_actions.html","timeout":50}
    , .{});
    try std.testing.expectError(error.NavigationTimeout, call(aa, session, &registry, "goto", stuck, .{ .source = .user }));

    for (held.items) |conn| network.releaseConnection(conn);
    held.clearRetainingCapacity();

    // Short timeouts are for the stuck case only: slow builds (tsan) need
    // longer than that to actually load the page.
    const args = try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"url":"http://localhost:9582/src/browser/tests/mcp_actions.html","timeout":5000}
    , .{});
    const r = try call(aa, session, &registry, "goto", args, .{ .source = .user });
    try std.testing.expectEqualStrings("Navigated. HTTP 200 OK.", r.text);
}

test "tools: tree exposes Chrome-matched custom ARIA states" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("cdp/ax_aria_states.html", .{});
    defer page.close();

    const result = try call(testing.arena_allocator, page.session, &registry, "tree", null, .{ .source = .user });
    const expected = [_][]const u8{
        "button 'Expanded details' [expanded]",
        "button 'Collapsed details' [collapsed]",
        "button 'Uppercase expanded' [expanded]",
        "button 'Invalid details' [expanded]",
        "button 'Spaced expanded' [expanded]",
        "listitem 'Listitem expanded' [expanded]",
        "checkbox 'Invalid state' [checked]",
        "checkbox 'Empty checked' [unchecked]",
        "checkbox 'Spaced checked' [checked]",
        "option 'Option checked' [checked]",
        "option 'Option mixed' [mixed]",
        "treeitem 'Treeitem checked' [collapsed] [checked]",
        "checkbox 'Padded false' [checked]",
        "button 'Padded collapsed' [expanded]",
        "checkbox 'Uppercase mixed' [mixed]",
        "checkbox 'Absent checked' [unchecked]",
        "switch 'Switch mixed' [unchecked]",
        "menuitemcheckbox 'Menu checkbox mixed' [mixed]",
        "button 'Custom anchor' [expanded]",
        "checkbox 'Checked terms' [checked]",
    };
    for (expected) |fragment| {
        if (std.mem.find(u8, result.text, fragment) == null) {
            std.debug.print("missing {s} in:\n{s}\n", .{ fragment, result.text });
            return error.MissingExpectedAriaState;
        }
    }

    // Unsupported roles, empty expanded values, and options or tree items
    // without aria-checked must not manufacture state.
    const ignored = [_][]const u8{ "'Generic expanded'", "'Empty expanded'", "'Option absent'", "'Treeitem absent'" };
    for (ignored) |name| {
        var lines = std.mem.splitScalar(u8, result.text, '\n');
        var found = false;
        while (lines.next()) |line| {
            if (std.mem.find(u8, line, name) == null) continue;
            found = true;
            if (std.mem.find(u8, line, " [expanded]") != null) return error.UnexpectedExpanded;
            if (std.mem.find(u8, line, " [checked]") != null) return error.UnexpectedChecked;
            if (std.mem.find(u8, line, " [unchecked]") != null) return error.UnexpectedUnchecked;
        }
        if (!found) return error.IgnoredNodeMissing;
    }
    try std.testing.expect(std.mem.find(u8, result.text, "'Hidden terms'") == null);
}

test "tools: tree delta returns what changed since the last full tree" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    const session = testing.test_session;
    defer if (session.primaryPage()) |page| page.close();
    var seen: TreeSeen = .{};
    defer seen.deinit(session.browser.app.allocator);

    const aa = testing.arena_allocator;
    const url = "http://localhost:9582/src/browser/tests/mcp_actions.html";
    _ = try call(aa, session, &registry, "goto", try std.json.parseFromSliceLeaky(std.json.Value, aa, "{\"url\":\"" ++ url ++ "\"}", .{}), .{ .source = .user });
    const delta = try std.json.parseFromSliceLeaky(std.json.Value, aa, "{\"delta\":true}", .{});
    const opts: CallOpts = .{ .tree_seen = &seen, .source = .user };

    const plain = try call(aa, session, &registry, "tree", null, .{ .source = .user });
    const first = try call(aa, session, &registry, "tree", delta, opts);
    try std.testing.expectEqualStrings(try aa.print("[full tree]\n{s}", .{plain.text}), first.text);
    const again = try call(aa, session, &registry, "tree", delta, opts);
    try std.testing.expectEqualStrings("[unchanged since the last full tree]\n", again.text);
    // Without `delta`, keeping a baseline changes nothing in the output.
    try std.testing.expectEqualStrings(plain.text, (try call(aa, session, &registry, "tree", null, opts)).text);

    const frame = session.currentFrame().?;
    const btn = (try registry.register(frame.document.getElementById("btn").?.asNode())).id;
    const hover = (try registry.register(frame.document.getElementById("hoverTarget").?.asNode())).id;
    _ = try call(aa, session, &registry, "evaluate", try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"script":"document.getElementById('btn').textContent = 'Clicked'; document.getElementById('hoverTarget').remove(); const b = document.createElement('button'); b.textContent = 'Added'; document.getElementById('btn').after(b); 1"}
    , .{}), .{ .source = .user });
    const added = (try registry.register((try frame.document.querySelector(.wrap("button + button"), frame)).?.asNode())).id;
    const changed = try call(aa, session, &registry, "tree", delta, opts);
    try std.testing.expectEqualStrings(try aa.print(
        \\[changes since the last full tree: - removed with its subtree, ~ changed, + added]
        \\- {d}
        \\~ {d} [i] button 'Clicked'
        \\+ {d} [i] button 'Added' (after {d})
        \\
    , .{ hover, btn, added, btn }), changed.text);

    // Still against the full tree: the next delta repeats the earlier changes.
    _ = try call(aa, session, &registry, "evaluate", try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"script":"document.getElementById('btn').textContent = 'Clicked twice'; 1"}
    , .{}), .{ .source = .user });
    const twice = try call(aa, session, &registry, "tree", delta, opts);
    try std.testing.expectEqualStrings(try aa.print(
        \\[changes since the last full tree: - removed with its subtree, ~ changed, + added]
        \\- {d}
        \\~ {d} [i] button 'Clicked twice'
        \\+ {d} [i] button 'Added' (after {d})
        \\
    , .{ hover, btn, added, btn }), twice.text);

    // A navigation, or other options, start over with the full tree.
    const moved = try call(aa, session, &registry, "tree", try std.json.parseFromSliceLeaky(std.json.Value, aa, "{\"delta\":true,\"url\":\"" ++ url ++ "?again\"}", .{}), opts);
    try std.testing.expect(std.mem.startsWith(u8, moved.text, "[full tree]\n"));
    const shallow = try call(aa, session, &registry, "tree", try std.json.parseFromSliceLeaky(std.json.Value, aa, "{\"delta\":true,\"maxDepth\":2}", .{}), opts);
    try std.testing.expect(std.mem.startsWith(u8, shallow.text, "[full tree]\n"));

    // A caller that keeps no baseline gets the first-call answer.
    const unseen = try call(aa, session, &registry, "tree", delta, .{ .source = .user });
    try std.testing.expect(std.mem.startsWith(u8, unseen.text, "[full tree]\n"));
}

test "tools: TreeSeen diffs only against the same document, root and options" {
    const allocator = std.testing.allocator;
    var seen: TreeSeen = .{};
    defer seen.deinit(allocator);

    const aa = testing.arena_allocator;
    const key: TreeSeen.Key = .{ .frame_id = 1, .loader_id = 1, .root = 1, .max_depth = null, .max_bytes = null };
    try seen.store(allocator, key, "1 x\n");
    try std.testing.expectEqualStrings("[unchanged since the last full tree]\n", (try seen.delta(aa, key, "1 x\n")).?);

    // Same text, so only the key can tell.
    var others: [5]TreeSeen.Key = @splat(key);
    others[0].frame_id = 2;
    others[1].loader_id = 2;
    others[2].root = 2;
    others[3].max_depth = 2;
    others[4].max_bytes = 100;
    for (others) |other| {
        try std.testing.expectEqual(null, try seen.delta(aa, other, "1 x\n"));
    }
}

test "tools: treeDelta places added and moved nodes, and gives up on a reorder" {
    const aa = testing.arena_allocator;
    var filler: std.Io.Writer.Allocating = .init(aa);
    for (100..120) |id| try filler.writer.print(" {d} paragraph 'A paragraph that stays the same'\n", .{id});
    const old = try aa.print(
        \\1 RootWebArea 'Shop'
        \\ 2 navigation
        \\  3 link 'Home'
        \\  4 link 'Cart'
        \\ 5 main
        \\  6 heading 'Products'
        \\  7 list
        \\   8 listitem 'Apples'
        \\   9 listitem 'Pears'
        \\   10 listitem 'Plums'
        \\  11 [i] button 'Load more'
        \\{s}
    , .{filler.written()});
    const new = try aa.print(
        \\1 RootWebArea 'Shop'
        \\ 5 main
        \\  14 region 'Deals'
        \\   15 link 'Sale'
        \\   6 heading 'Products'
        \\  7 list
        \\   8 listitem 'Apples'
        \\   10 listitem 'Plums'
        \\   13 listitem 'Figs'
        \\  11 [i] button 'Loading'
        \\{s}
    , .{filler.written()});
    try std.testing.expectEqualStrings(
        \\[changes since the last full tree: - removed with its subtree, ~ changed, + added]
        \\- 2
        \\- 9
        \\+ 14 region 'Deals' (first in 5)
        \\+  15 link 'Sale'
        \\~ 6 heading 'Products' (after 15)
        \\+ 13 listitem 'Figs' (after 10)
        \\~ 11 [i] button 'Loading'
        \\
    , (try treeDelta(aa, old, new)).?);

    const swapped = try std.mem.replaceOwned(u8, aa, old, "   8 listitem 'Apples'\n   9 listitem 'Pears'\n", "   9 listitem 'Pears'\n   8 listitem 'Apples'\n");
    try std.testing.expect(try treeDelta(aa, old, swapped) == null);
    try std.testing.expect(try treeDelta(aa, old, try aa.print("{s}[+3 more @7]\n", .{new})) == null);
    try std.testing.expect(try treeDelta(aa, old, "1 RootWebArea 'Shop'\n") == null);
}

test "tools: goto resolves a relative url against the current page" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    const session = testing.test_session;
    defer if (session.primaryPage()) |page| page.close();

    const aa = testing.arena_allocator;
    const steps = [_]struct { url: []const u8, expected: []const u8 }{
        .{ .url = "http://localhost:9582/src/browser/tests/mcp_nav.html", .expected = "http://localhost:9582/src/browser/tests/mcp_nav.html" },
        .{ .url = "../tests/mcp_nav.html?a=1", .expected = "http://localhost:9582/src/browser/tests/mcp_nav.html?a=1" },
        .{ .url = "/src/browser/tests/mcp_nav.html", .expected = "http://localhost:9582/src/browser/tests/mcp_nav.html" },
        .{ .url = "?b=2", .expected = "http://localhost:9582/src/browser/tests/mcp_nav.html?b=2" },
    };
    for (steps) |step| {
        const args = try std.json.parseFromSliceLeaky(std.json.Value, aa, try aa.print("{{\"url\":\"{s}\"}}", .{step.url}), .{});
        const r = try call(aa, session, &registry, "goto", args, .{ .source = .user });
        try std.testing.expectEqualStrings("Navigated. HTTP 200 OK.", r.text);
        try std.testing.expectEqualStrings(step.expected, session.currentFrame().?.url);
    }
}

test "tools: a fragment goto stays on the page instead of reloading it" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    const session = testing.test_session;
    defer if (session.primaryPage()) |page| page.close();

    const aa = testing.arena_allocator;
    _ = try call(aa, session, &registry, "goto", try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"url":"http://localhost:9582/src/browser/tests/mcp_nav.html"}
    , .{}), .{ .source = .user });
    const frame = session.currentFrame().?;
    _ = try call(aa, session, &registry, "evaluate", try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"script":"window.marker = 'kept'; 1"}
    , .{}), .{ .source = .user });

    const r = try call(aa, session, &registry, "goto", try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"url":"#top"}
    , .{}), .{ .source = .user });
    try std.testing.expectEqualStrings("Navigated within the page.", r.text);
    try std.testing.expectEqual(frame, session.currentFrame().?);
    try std.testing.expectEqualStrings("http://localhost:9582/src/browser/tests/mcp_nav.html#top", frame.url);

    // A reading tool's url takes the same path.
    _ = try call(aa, session, &registry, "tree", try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"url":"#bottom"}
    , .{}), .{ .source = .user });
    try std.testing.expectEqual(frame, session.currentFrame().?);
    try std.testing.expectEqualStrings("http://localhost:9582/src/browser/tests/mcp_nav.html#bottom", frame.url);

    const marker = try call(aa, session, &registry, "evaluate", try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"script":"window.marker + ' ' + location.hash"}
    , .{}), .{ .source = .user });
    try std.testing.expect(std.mem.find(u8, marker.text, "kept #bottom") != null);
}

test "tools: goto refuses a relative url when no page is loaded" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    const session = testing.test_session;
    if (session.primaryPage()) |page| page.close();

    const aa = testing.arena_allocator;
    const args = try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"url":"../page.html"}
    , .{});
    try std.testing.expectError(ToolError.FrameNotLoaded, call(aa, session, &registry, "goto", args, .{ .source = .user }));
}

test "tools: isRelativeReference" {
    for ([_][]const u8{ "/a", "//cdn.example.com/a", "./a", "../a", ".", "..", "?q=1", "#x" }) |url| {
        try std.testing.expect(isRelativeReference(url));
    }
    for ([_][]const u8{ "", "https://example.com/", "example.com", "page.html", ".hidden", "about:blank" }) |url| {
        try std.testing.expect(!isRelativeReference(url));
    }
}

test "tools: goto flags an error status instead of reporting success" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    const session = testing.test_session;
    defer if (session.primaryPage()) |page| page.close();

    const aa = testing.arena_allocator;
    const args = try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"url":"http://localhost:9582/status/429"}
    , .{});
    const r = try call(aa, session, &registry, "goto", args, .{ .nav_note = true, .source = .user });
    try std.testing.expectEqualStrings("HTTP 429 Too Many Requests: this is likely an error or rate-limit page, not the requested content.\n\nNavigated. HTTP 429 Too Many Requests.", r.text);
}

test "tools: goto says what a full browser would have shown" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    const session = testing.test_session;
    defer if (session.primaryPage()) |page| page.close();

    const iframes = session.load_resources.iframe;
    session.load_resources.iframe = false;
    defer session.load_resources.iframe = iframes;
    testing.expectLog(&.{ .disabled, .page_error });

    const aa = testing.arena_allocator;
    const args = try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"url":"http://localhost:9582/src/browser/tests/cdp/page_status.html"}
    , .{});
    const r = try call(aa, session, &registry, "goto", args, .{ .nav_note = true, .source = .user });
    try std.testing.expectEqualStrings("The page asked for WebGL, which Lightpanda does not provide: anything it renders that way is missing. 1 iframe(s) were not loaded: subframe loading is off.\n\nNavigated. HTTP 200 OK.", r.text);
}

test "tools: goto names the page's WebMCP tools and pageTools lists them" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    const session = testing.test_session;
    defer if (session.primaryPage()) |page| page.close();

    const aa = testing.arena_allocator;
    const args = try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"url":"http://localhost:9582/src/browser/tests/webmcp/page_tools.html"}
    , .{});
    var seen: PageToolsSeen = .{};
    const nav = try call(aa, session, &registry, "goto", args, .{ .page_tools_seen = &seen, .source = .user });
    const prefix = "The page registers WebMCP tools; callPageTool runs one:\n[{\"name\":\"greet\",\"title\":\"Greet\",\"description\":\"Greets someone\",";
    try std.testing.expect(std.mem.startsWith(u8, nav.text, prefix));
    try std.testing.expect(std.mem.endsWith(u8, nav.text, "}]\n\nNavigated. HTTP 200 OK."));

    const list = try call(aa, session, &registry, "pageTools", null, .{ .source = .user });
    try std.testing.expect(!list.is_error);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, aa, list.text, .{});
    try std.testing.expectEqual(8, parsed.array.items.len);
    const greet = parsed.array.items[0].object;
    try std.testing.expectEqualStrings("greet", greet.get("name").?.string);
    try std.testing.expectEqualStrings("Greet", greet.get("title").?.string);
    try std.testing.expectEqualStrings("string", greet.get("inputSchema").?.object.get("properties").?.object.get("who").?.object.get("type").?.string);
    try std.testing.expect(greet.get("annotations").?.object.get("readOnlyHint").?.bool);
    const shaped = parsed.array.items[1].object;
    try std.testing.expect(shaped.get("title") == null);
    try std.testing.expect(shaped.get("inputSchema") == null);
    try std.testing.expect(shaped.get("annotations") == null);
}

test "tools: results report WebMCP tools registered after load, once per change" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    const session = testing.test_session;
    defer if (session.primaryPage()) |page| page.close();

    const aa = testing.arena_allocator;
    var seen: PageToolsSeen = .{};
    const opts: CallOpts = .{ .page_tools_seen = &seen, .source = .user };
    const nav = try call(aa, session, &registry, "goto", try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"url":"http://localhost:9582/src/browser/tests/webmcp/late_tools.html"}
    , .{}), opts);
    try std.testing.expectEqualStrings("Navigated. HTTP 200 OK.", nav.text);

    const add = try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"script":"addTool()"}
    , .{});
    const drop = try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"script":"dropTool()"}
    , .{});
    const noop = try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"script":"1"}
    , .{});
    const note = "The page registers WebMCP tools; callPageTool runs one:\n[{\"name\":\"late\",\"description\":\"Registered after load\",\"inputSchema\":{\"type\":\"object\",\"properties\":{}}}]\n\n";

    const added = try call(aa, session, &registry, "evaluate", add, opts);
    try std.testing.expectEqualStrings(note ++ "added", added.text);
    const again = try call(aa, session, &registry, "evaluate", noop, opts);
    try std.testing.expectEqualStrings("1", again.text);

    const dropped = try call(aa, session, &registry, "evaluate", drop, opts);
    try std.testing.expectEqualStrings("The page no longer registers WebMCP tools.\n\ndropped", dropped.text);
    const quiet = try call(aa, session, &registry, "evaluate", noop, opts);
    try std.testing.expectEqualStrings("1", quiet.text);

    // A script caller doesn't see the note, and pageTools then shows the set,
    // so the next result doesn't repeat it.
    const scripted = try call(aa, session, &registry, "evaluate", add, .{ .source = .user });
    try std.testing.expectEqualStrings("added", scripted.text);
    _ = try call(aa, session, &registry, "pageTools", null, opts);
    const listed = try call(aa, session, &registry, "evaluate", noop, opts);
    try std.testing.expectEqualStrings("1", listed.text);
}

test "tools: a navigation that keeps the frame id still reports the new page's WebMCP tools" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    const session = testing.test_session;
    defer if (session.primaryPage()) |page| page.close();

    const aa = testing.arena_allocator;
    var seen: PageToolsSeen = .{};
    const opts: CallOpts = .{ .page_tools_seen = &seen, .source = .user };
    _ = try call(aa, session, &registry, "goto", try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"url":"http://localhost:9582/src/browser/tests/webmcp/late_tools.html"}
    , .{}), opts);
    _ = try call(aa, session, &registry, "evaluate", try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"script":"addTool()"}
    , .{}), opts);
    const frame_id = session.currentFrame().?._frame_id;

    // Both pages are at generation 1, so only the document tells them apart.
    const other = try call(aa, session, &registry, "evaluate", try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"script":"location.href = 'other_tool.html'"}
    , .{}), opts);
    try std.testing.expectEqual(frame_id, session.currentFrame().?._frame_id);
    try std.testing.expect(std.mem.startsWith(u8, other.text, "The page registers WebMCP tools; callPageTool runs one:\n[{\"name\":\"other\","));

    // A page that registers nothing hasn't removed the last page's tools.
    const none = try call(aa, session, &registry, "evaluate", try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"script":"location.href = 'late_tools.html'"}
    , .{}), opts);
    try std.testing.expect(std.mem.startsWith(u8, none.text, "late_tools.html\n(Navigated to "));
}

test "tools: a navigation that keeps the frame id counts as navigated" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    const session = testing.test_session;
    defer if (session.primaryPage()) |page| page.close();

    const aa = testing.arena_allocator;
    const opts: CallOpts = .{ .nav_note = true, .source = .user };
    _ = try call(aa, session, &registry, "goto", try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"url":"http://localhost:9582/src/browser/tests/webmcp/late_tools.html"}
    , .{}), opts);
    const frame_id = session.currentFrame().?._frame_id;

    const same_document = try call(aa, session, &registry, "evaluate", try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"script":"history.pushState(null, '', '#moved'); 1"}
    , .{}), opts);
    try std.testing.expect(!same_document.navigated);

    const left = try call(aa, session, &registry, "evaluate", try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"script":"location.href = '/status/404'"}
    , .{}), opts);
    try std.testing.expectEqual(frame_id, session.currentFrame().?._frame_id);
    try std.testing.expect(left.navigated);
    try std.testing.expect(std.mem.startsWith(u8, left.text, "HTTP 404 Not Found: this is likely an error"));
}

test "tools: moved reports the page a call opened, even when it failed" {
    const aa = testing.arena_allocator;
    const session = testing.test_session;
    const page = "http://localhost:9582/src/browser/tests/mcp_actions.html";
    const Step = struct { tool: []const u8 = "extract", args: []const u8, moved: bool, fails: bool = false };
    const ok = "\"schema\":{\"btn\":\"#btn\"}}";
    const bad = "\"schema\":{\"btn\":\"+ p\"}}";

    // Each case starts without a page.
    const cases = [_][]const Step{
        &.{
            .{ .args = "{\"url\":\"" ++ page ++ "\"," ++ ok, .moved = true },
            .{ .args = "{\"url\":\"" ++ page ++ "\"," ++ ok, .moved = false },
            .{ .args = "{\"url\":\"" ++ page ++ "#/route\"," ++ ok, .moved = true },
            .{ .args = "{\"url\":\"#/other\"," ++ ok, .moved = true },
            .{ .args = "{\"url\":\"#/failed\"," ++ bad, .moved = true, .fails = true },
            // Refused before the jump.
            .{ .args = "{\"url\":\"#/never\",\"schema\":1}", .moved = false, .fails = true },
        },
        &.{
            .{ .args = "{\"url\":\"" ++ page ++ "\"," ++ bad, .moved = true, .fails = true },
            .{ .args = "{\"url\":\"" ++ page ++ "\"," ++ ok, .moved = false },
        },
        // Fails with a Zig error rather than in-band.
        &.{
            .{ .tool = "markdown", .args = "{\"url\":\"" ++ page ++ "\",\"selector\":\"#missing\"}", .moved = true, .fails = true },
            .{ .args = "{\"url\":\"" ++ page ++ "\"," ++ ok, .moved = false },
        },
        // The navigation itself failed, so a retry navigates again.
        &.{
            .{ .args = "{\"url\":\"http://localhost:65534/\"," ++ ok, .moved = false, .fails = true },
            .{ .args = "{\"url\":\"" ++ page ++ "\"," ++ ok, .moved = true },
        },
    };
    for (cases) |steps| {
        var registry: NodeRegistry = .init(std.testing.allocator);
        defer registry.deinit();
        defer if (session.primaryPage()) |p| p.close();
        for (steps) |step| {
            errdefer std.debug.print("step: {s} {s}\n", .{ step.tool, step.args });
            var moved = !step.moved;
            const args = try std.json.parseFromSliceLeaky(std.json.Value, aa, step.args, .{});
            const failed = if (call(aa, session, &registry, step.tool, args, .{ .moved = &moved, .source = .user })) |r| r.is_error else |_| true;
            try std.testing.expectEqual(step.fails, failed);
            try std.testing.expectEqual(step.moved, moved);
        }
    }
}

test "tools: callPageTool runs the page's WebMCP tools" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    const session = testing.test_session;
    defer if (session.primaryPage()) |page| page.close();

    const aa = testing.arena_allocator;
    const goto_args = try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"url":"http://localhost:9582/src/browser/tests/webmcp/page_tools.html"}
    , .{});
    _ = try call(aa, session, &registry, "goto", goto_args, .{ .source = .user });

    const cases = [_]struct { args: []const u8, text: []const u8, is_error: bool }{
        .{ .args = "{\"name\":\"greet\",\"arguments\":{\"who\":\"panda\"}}", .text = "{\"greeting\":\"hello panda\"}", .is_error = false },
        .{ .args = "{\"name\":\"mcp_shaped\"}", .text = "first\nsecond", .is_error = false },
        .{ .args = "{\"name\":\"mcp_error\"}", .text = "no such order", .is_error = true },
        .{ .args = "{\"name\":\"throws\"}", .text = "boom", .is_error = true },
        .{ .args = "{\"name\":\"rejects\"}", .text = "Error: later", .is_error = true },
        .{ .args = "{\"name\":\"bad_result\"}", .text = "bad getter", .is_error = true },
        .{ .args = "{\"name\":\"bad_rejection\"}", .text = "bad toString", .is_error = true },
        .{ .args = "{\"name\":\"greet\",\"arguments\":\"{\\\"who\\\":\\\"panda\\\"}\"}", .text = "arguments: must be an object matching the tool's inputSchema", .is_error = true },
        .{ .args = "{\"name\":\"missing\"}", .text = "No WebMCP tool named \"missing\" on this page; pageTools lists them.", .is_error = true },
    };
    for (cases) |c| {
        const args = try std.json.parseFromSliceLeaky(std.json.Value, aa, c.args, .{});
        const r = try call(aa, session, &registry, "callPageTool", args, .{ .source = .user });
        try std.testing.expectEqualStrings(c.text, r.text);
        try std.testing.expectEqual(c.is_error, r.is_error);
    }

    const nav_args = try std.json.parseFromSliceLeaky(std.json.Value, aa, "{\"name\":\"navigates\"}", .{});
    const nav = try call(aa, session, &registry, "callPageTool", nav_args, .{ .source = .user });
    try std.testing.expectEqualStrings("leaving\n(Navigated to http://localhost:9582/src/browser/tests/cdp/webmcp_fixture.html, HTTP 200 OK, title: WebMCP CDP fixture)", nav.text);
}

test "tools: a substituted $LP_* value is put back in the result" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();
    const session = testing.test_session;
    defer if (session.primaryPage()) |page| page.close();

    _ = testing.setenv(@constCast("LP_SCRUB_TEST"), @constCast("hunter22"), 1);
    defer _ = testing.unsetenv(@constCast("LP_SCRUB_TEST"));
    // Set but not passed to the call, so the result keeps it.
    _ = testing.setenv(@constCast("LP_SCRUB_PROTOCOL"), @constCast("HTTP"), 1);
    defer _ = testing.unsetenv(@constCast("LP_SCRUB_PROTOCOL"));

    const aa = testing.arena_allocator;
    const goto_args = try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"url":"http://localhost:9582/src/browser/tests/webmcp/page_tools.html?k=$LP_SCRUB_TEST"}
    , .{});
    const nav = try call(aa, session, &registry, "goto", goto_args, .{ .source = .mcp });
    try std.testing.expectEqualStrings("http://localhost:9582/src/browser/tests/webmcp/page_tools.html?k=$LP_SCRUB_TEST", nav.page_state.?.url);
    try std.testing.expect(std.mem.find(u8, nav.text, "hunter22") == null);
    try std.testing.expect(std.mem.find(u8, nav.text, "HTTP 200 OK") != null);

    const args = try std.json.parseFromSliceLeaky(std.json.Value, aa, "{\"name\":\"$LP_SCRUB_TEST\"}", .{});
    const r = try call(aa, session, &registry, "callPageTool", args, .{ .source = .llm });
    try std.testing.expectEqualStrings("No WebMCP tool named \"$LP_SCRUB_TEST\" on this page; pageTools lists them.", r.text);

    const from_script = try call(aa, session, &registry, "callPageTool", args, .{ .source = .script });
    try std.testing.expectEqualStrings("No WebMCP tool named \"hunter22\" on this page; pageTools lists them.", from_script.text);
}

test "tools: a read tool navigating by url flags an error status" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    const session = testing.test_session;
    defer if (session.primaryPage()) |page| page.close();

    const aa = testing.arena_allocator;
    const args = try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"url":"http://localhost:9582/status/404"}
    , .{});
    const r = try call(aa, session, &registry, "markdown", args, .{ .nav_note = true, .source = .user });
    try std.testing.expect(std.mem.startsWith(u8, r.text, "HTTP 404 Not Found: this is likely an error"));

    const reload = try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"url":"http://localhost:9582/status/403"}
    , .{});
    const s = try call(aa, session, &registry, "markdown", reload, .{ .source = .user });
    try std.testing.expect(std.mem.indexOf(u8, s.text, "rate-limit") == null);
}

test "tools: a read tool keeps a page that moved within the document" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    const session = testing.test_session;
    defer if (session.primaryPage()) |page| page.close();

    const aa = testing.arena_allocator;
    const url = "http://localhost:9582/src/browser/tests/mcp_actions.html";
    _ = try call(aa, session, &registry, "goto", try std.json.parseFromSliceLeaky(std.json.Value, aa, "{\"url\":\"" ++ url ++ "\"}", .{}), .{ .source = .user });
    _ = try call(aa, session, &registry, "evaluate", try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"script":"document.body.dataset.mark = 'kept'; history.pushState(null, '', '?moved')"}
    , .{}), .{ .source = .user });

    const r = try call(aa, session, &registry, "markdown", try std.json.parseFromSliceLeaky(std.json.Value, aa, "{\"url\":\"" ++ url ++ "\"}", .{}), .{ .nav_note = true, .source = .user });
    try std.testing.expect(std.mem.startsWith(u8, r.text, "The page is at " ++ url ++ "?moved, not " ++ url ++ ":"));
    try std.testing.expect(!r.navigated);

    const empty = try call(aa, session, &registry, "tree", try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"url":""}
    , .{}), .{ .nav_note = true, .source = .user });
    try std.testing.expect(!empty.is_error and !empty.navigated);

    const mark = try call(aa, session, &registry, "evaluate", try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"script":"document.body.dataset.mark"}
    , .{}), .{ .source = .user });
    try std.testing.expectEqualStrings("kept", mark.text);
}

test "tools: a read tool keeps a page reached through a redirect" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    const session = testing.test_session;
    defer if (session.primaryPage()) |page| page.close();

    const aa = testing.arena_allocator;
    const args = try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"url":"http://localhost:9582/xhr/redirect"}
    , .{});
    _ = try call(aa, session, &registry, "goto", args, .{ .source = .user });
    _ = try call(aa, session, &registry, "evaluate", try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"script":"document.body.dataset.mark = 'kept'"}
    , .{}), .{ .source = .user });

    _ = try call(aa, session, &registry, "markdown", args, .{ .source = .user });
    const mark = try call(aa, session, &registry, "evaluate", try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"script":"document.body.dataset.mark"}
    , .{}), .{ .source = .user });
    try std.testing.expectEqualStrings("kept", mark.text);
}

test "tools: a bot challenge is named" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    const session = testing.test_session;
    defer if (session.primaryPage()) |page| page.close();

    const aa = testing.arena_allocator;
    const args = try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"url":"http://localhost:9582/challenge/vercel"}
    , .{});
    const r = try call(aa, session, &registry, "tree", args, .{ .nav_note = true, .source = .user });
    try std.testing.expect(std.mem.startsWith(u8, r.text, "Blocked by a vercel bot challenge (HTTP 429 Too Many Requests)"));
}

test "tools: navStatus names the status, or says it has none" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    try std.testing.expectEqualStrings("unknown", navStatus(aa, frame));

    frame._http_status = 403;
    try std.testing.expectEqualStrings("403 Forbidden", navStatus(aa, frame));
    frame._http_status = 404;
    try std.testing.expectEqualStrings("404 Not Found", navStatus(aa, frame));

    // A code std has no phrase for still reports the number.
    frame._http_status = 599;
    try std.testing.expectEqualStrings("599", navStatus(aa, frame));

    // Out of range for std.http.Status, which is an enum(u10).
    frame._http_status = 9999;
    try std.testing.expectEqualStrings("9999", navStatus(aa, frame));
}

test "execGetEnv says an LP_* var is set without its value" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const var_name = "LP_GETENV_TEST_OK";
    const var_value = "hello-world";
    _ = testing.setenv(@constCast(var_name), @constCast(var_value), 1);
    defer _ = testing.unsetenv(@constCast(var_name));

    var obj: std.json.ObjectMap = .empty;
    try obj.put(aa, "name", .{ .string = var_name });
    const arguments: std.json.Value = .{ .object = obj };

    const r = try execGetEnv(aa, arguments);
    try std.testing.expectEqualStrings("Set.", r);
}

test "execGetEnv hides non-LP_ values even when set" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const var_name = "LIGHTPANDA_GETENV_TEST_OUTSIDE";
    const var_value = "should-not-leak";
    _ = testing.setenv(@constCast(var_name), @constCast(var_value), 1);
    defer _ = testing.unsetenv(@constCast(var_name));

    var obj: std.json.ObjectMap = .empty;
    try obj.put(aa, "name", .{ .string = var_name });
    const arguments: std.json.Value = .{ .object = obj };

    const r = try execGetEnv(aa, arguments);
    try std.testing.expectEqualStrings("Not set. Only LP_* variables are visible.", r);
}

test "formatLpEnvNames renders names without values" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const env_names = [_][]const u8{ "LP_BAR", "LP_FOO" };
    const r = try formatLpEnvNames(aa, &env_names);

    try std.testing.expect(std.mem.find(u8, r, "LP_FOO") != null);
    try std.testing.expect(std.mem.find(u8, r, "LP_BAR") != null);
    try std.testing.expect(std.mem.find(u8, r, "secret") == null);
}

test "formatLpEnvNames reports empty when no names" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const r = try formatLpEnvNames(aa, &.{});
    try std.testing.expectEqualStrings("No LP_* environment variables are set.", r);
}

test "isPathSafe: relative paths without traversal are accepted" {
    try std.testing.expect(isPathSafe("foo.txt"));
    try std.testing.expect(isPathSafe("./foo.txt"));
    try std.testing.expect(isPathSafe("sub/foo.txt"));
    try std.testing.expect(isPathSafe("a/b/c/d.png"));
    try std.testing.expect(isPathSafe("dir/file.with..dots"));
}

test "isPathSafe: absolute paths and traversal are rejected" {
    try std.testing.expect(!isPathSafe(""));
    try std.testing.expect(!isPathSafe("/etc/passwd"));
    try std.testing.expect(!isPathSafe("/foo"));
    try std.testing.expect(!isPathSafe("../etc/passwd"));
    try std.testing.expect(!isPathSafe("..\\windows\\system32"));
    try std.testing.expect(!isPathSafe("sub/../etc/passwd"));
    try std.testing.expect(!isPathSafe("sub/.."));
    try std.testing.expect(!isPathSafe(".."));
}

test "markdown: alternate reads the page's text/markdown link" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    const session = testing.test_session;
    defer if (session.primaryPage()) |page| page.close();

    const aa = testing.arena_allocator;
    const base = "http://localhost:9582/src/browser/tests/";
    const source = @embedFile("tests/markdown_source.md");

    const page = try call(aa, session, &registry, "markdown", try std.json.parseFromSliceLeaky(std.json.Value, aa, "{\"url\":\"" ++ base ++ "markdown_alternate.html\"}", .{}), .{ .source = .user });
    try std.testing.expect(std.mem.find(u8, page.text, "Rendered page") != null);

    const followed = try call(aa, session, &registry, "markdown", try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"alternate":true}
    , .{}), .{ .source = .user });
    try std.testing.expectEqualStrings("<!-- markdown alternate: " ++ base ++ "markdown_source.md -->\n" ++ source, followed.text);
    // Read in a page of its own: the current page stays put.
    try std.testing.expect(!followed.navigated);
    try std.testing.expectEqual(1, session.pages.items.len);
    try std.testing.expectEqualStrings(base ++ "markdown_alternate.html", session.currentFrame().?.url);

    const capped = try call(aa, session, &registry, "markdown", try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"alternate":true,"maxBytes":7}
    , .{}), .{ .source = .user });
    try std.testing.expect(std.mem.find(u8, capped.text, "-->\n# Title\n\n[truncated]") != null);

    // The alternate stands for the whole page: no scoping, as in `fetch`.
    try std.testing.expectError(ToolError.InvalidParams, call(aa, session, &registry, "markdown", try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"alternate":true,"selector":"p"}
    , .{}), .{ .source = .user }));

    // Many servers send .md files as text/plain; followed, it is written as-is.
    const plain = try call(aa, session, &registry, "markdown", try std.json.parseFromSliceLeaky(std.json.Value, aa, "{\"alternate\":true,\"url\":\"" ++ base ++ "markdown_alternate_plain.html\"}", .{}), .{ .source = .user });
    try std.testing.expectEqualStrings("<!-- markdown alternate: " ++ base ++ "markdown_source.txt -->\n" ++ source, plain.text);

    // An alternate that doesn't load as markdown falls back to the page.
    const fallback = try call(aa, session, &registry, "markdown", try std.json.parseFromSliceLeaky(std.json.Value, aa, "{\"alternate\":true,\"url\":\"" ++ base ++ "markdown_alternate_html.html\"}", .{}), .{ .source = .user });
    try std.testing.expect(std.mem.find(u8, fallback.text, "Alternate is HTML") != null);
    try std.testing.expectEqual(1, session.pages.items.len);

    // A page that failed keeps its own content: the alternate's 200 would hide it.
    _ = try call(aa, session, &registry, "markdown", try std.json.parseFromSliceLeaky(std.json.Value, aa, "{\"url\":\"" ++ base ++ "markdown_alternate.html\"}", .{}), .{ .source = .user });
    session.currentFrame().?._http_status = 404;
    const failed = try call(aa, session, &registry, "markdown", try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"alternate":true}
    , .{}), .{ .source = .user });
    try std.testing.expect(std.mem.find(u8, failed.text, "Rendered page") != null);
    try std.testing.expect(std.mem.find(u8, failed.text, "markdown alternate") == null);
}

test "startGoto: a navigation that fails to start leaves no page behind" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    const session = testing.test_session;
    const pages = session.pages.items.len;

    const aa = testing.arena_allocator;
    const args = try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"url":"blob:http://localhost:9582/missing"}
    , .{});
    try std.testing.expectError(ToolError.NavigationFailed, startGoto(aa, aa, session, &registry, args, null));
    try std.testing.expectEqual(pages, session.pages.items.len);
}

test "markdown: a same-url page whose navigation failed is navigated again" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    const session = testing.test_session;
    defer if (session.primaryPage()) |page| page.close();

    const aa = testing.arena_allocator;
    const args = try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"url":"http://localhost:65534/"}
    , .{});
    try std.testing.expect((try call(aa, session, &registry, "goto", args, .{ .source = .user })).is_error);
    try std.testing.expect((try call(aa, session, &registry, "markdown", args, .{ .source = .user })).is_error);
}

fn testDownload(registry: *NodeRegistry, url: []const u8, path: []const u8) !ToolResult {
    const aa = testing.arena_allocator;
    const args = try std.json.parseFromSliceLeaky(std.json.Value, aa, try aa.print(
        "{{\"url\":\"{s}\",\"path\":\"{s}\"}}",
        .{ url, path },
    ), .{});
    return call(aa, testing.test_session, registry, "download", args, .{ .source = .user });
}

test "download: an unsafe path is rejected without fetching" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    const r = try testDownload(&registry, "http://127.0.0.1:9582/x", "../escape.bin");
    try std.testing.expect(r.is_error);
    try std.testing.expectEqualStrings(unsafe_path_message, r.text);
}

test "download: a redirect's Set-Cookie lands in the jar and the next hop carries it" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    const session = testing.test_session;
    defer session.cookie_jar.clearRetainingCapacity();
    // The page makes the download same-site (same 127.0.0.1 host), so the
    // Lax cookie the redirect hands out flows on the followed hop.
    var page = try testing.pageTest("mcp_actions.html", .{});
    defer page.close();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testing.tmpPath(&tmp, "redirected.txt");

    const r = try testDownload(&registry, "http://127.0.0.1:9582/download_tool/redirect", path);
    try std.testing.expect(std.mem.startsWith(u8, r.text, "saved "));
    try std.testing.expect(std.mem.find(u8, r.text, "text/plain") != null);

    var in_jar = false;
    var it = session.cookie_jar.iterator();
    while (it.next()) |cookie| {
        if (std.mem.eql(u8, cookie.name, "lp_redirect")) in_jar = true;
    }
    try std.testing.expect(in_jar);

    const body = try std.Io.Dir.cwd().readFileAlloc(lp.io, path, testing.arena_allocator, .limited(8192));
    try std.testing.expect(std.mem.find(u8, body, "lp_redirect=1") != null);
    try std.testing.expect(std.mem.find(u8, body, "Lightpanda/") != null);
}

test "download: a multi-megabyte body arrives intact" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("mcp_actions.html", .{});
    defer page.close();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testing.tmpPath(&tmp, "large.css");

    const r = try testDownload(&registry, "http://127.0.0.1:9582/styles/large.css", path);
    try std.testing.expect(std.mem.startsWith(u8, r.text, "saved 2621473 bytes (text/css)"));

    const body = try std.Io.Dir.cwd().readFileAlloc(lp.io, path, testing.arena_allocator, .limited(4 * 1024 * 1024));
    try std.testing.expect(std.mem.endsWith(u8, body, ".large-hide { display: none; }"));
}

test "download: --http-max-response-size caps memory, not a streamed body's Content-Length" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    const client = &testing.test_session.browser.http_client;
    const max = client.max_response_size;
    defer client.max_response_size = max;
    client.max_response_size = 1024 * 1024;

    var page = try testing.pageTest("mcp_actions.html", .{});
    defer page.close();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testing.tmpPath(&tmp, "large.css");

    const r = try testDownload(&registry, "http://127.0.0.1:9582/styles/large.css", path);
    try std.testing.expect(std.mem.startsWith(u8, r.text, "saved 2621473 bytes"));
}

test "download: a 404 saves nothing" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("mcp_actions.html", .{});
    defer page.close();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testing.tmpPath(&tmp, "missing.html");

    const r = try testDownload(&registry, "http://127.0.0.1:9582/download_tool/missing", path);
    try std.testing.expect(r.is_error);
    try std.testing.expectEqualStrings("HTTP 404 Not Found; nothing saved", r.text);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().readFileAlloc(lp.io, path, testing.arena_allocator, .limited(1024)));
}

test "download: a 204 keeps the file already at path" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("mcp_actions.html", .{});
    defer page.close();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(lp.io, .{ .sub_path = "report.pdf", .data = "good" });
    const path = try testing.tmpPath(&tmp, "report.pdf");

    const r = try testDownload(&registry, "http://127.0.0.1:9582/download_tool/no_content", path);
    try std.testing.expectEqualStrings("HTTP 204 No Content; nothing saved", r.text);

    const body = try std.Io.Dir.cwd().readFileAlloc(lp.io, path, testing.arena_allocator, .limited(1024));
    try std.testing.expectEqualStrings("good", body);

    var it = tmp.dir.iterate();
    var count: usize = 0;
    while (try it.next(lp.io)) |_| count += 1;
    try std.testing.expectEqual(1, count);
}

test "download: missing parent directories are created" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    defer testing.test_session.cookie_jar.clearRetainingCapacity();

    var page = try testing.pageTest("mcp_actions.html", .{});
    defer page.close();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testing.tmpPath(&tmp, "downloads/nested/redirected.txt");

    const r = try testDownload(&registry, "http://127.0.0.1:9582/download_tool/redirect", path);
    try std.testing.expect(!r.is_error);
    try std.testing.expect(std.mem.startsWith(u8, r.text, "saved "));

    const body = try std.Io.Dir.cwd().readFileAlloc(lp.io, path, testing.arena_allocator, .limited(8192));
    try std.testing.expect(std.mem.find(u8, body, "Lightpanda/") != null);
}

test "fill: a password is not typed where it would leave in the clear" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("login_plaintext.html", .{});
    defer page.close();
    // Served over http here, so the downgrade only exists once the page claims
    // to be secure.
    page.frame().?.url = "https://example.com/account";

    const aa = testing.arena_allocator;
    const args = try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"selector":"#pass","value":"hunter2"}
    , .{});
    const refused = try call(aa, page.session, &registry, "fill", args, .{ .source = .user });
    try std.testing.expect(refused.is_error);
    try std.testing.expect(std.mem.find(u8, refused.text, "not https") != null);

    page.frame().?.url = "http://example.com/account";
    const plaintext_page = try call(aa, page.session, &registry, "fill", args, .{ .source = .user });
    try std.testing.expect(plaintext_page.is_error);

    // The identifier is not a credential the scheme can leak, so it still fills.
    const allowed = try call(aa, page.session, &registry, "fill", try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"selector":"#user","value":"ada"}
    , .{}), .{ .source = .user });
    try std.testing.expect(!allowed.is_error);

    const tree = try call(aa, page.session, &registry, "tree", null, .{ .source = .user });
    try std.testing.expect(std.mem.find(u8, tree.text, "hunter2") == null);
    try std.testing.expect(std.mem.find(u8, tree.text, "ada") != null);
}

test "popups: a follow id must be one of the page's windows" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("cdp/semantic_tree_iframe.html", .{});
    defer page.close();
    const session = page.session;
    const aa = testing.arena_allocator;

    // An iframe is a frame but not a window: `findFrameByFrameId` would find
    // it, and following it would leave the listing without a `current` entry.
    const iframe_id = page.frame().?.child_frames.items[0]._frame_id;
    const refused = try call(aa, session, &registry, "popups", try std.json.parseFromSliceLeaky(std.json.Value, aa, try aa.print("{{\"follow\":{d}}}", .{iframe_id}), .{}), .{ .source = .user });
    try std.testing.expect(refused.is_error);
    try std.testing.expect(std.mem.find(u8, refused.text, "no window with id") != null);

    const unknown = try call(aa, session, &registry, "popups", try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"follow":999999}
    , .{}), .{ .source = .user });
    try std.testing.expect(unknown.is_error);

    // The main window's own id follows back to itself.
    const root = try call(aa, session, &registry, "popups", try std.json.parseFromSliceLeaky(std.json.Value, aa, try aa.print("{{\"follow\":{d}}}", .{page.frame_id}), .{}), .{ .source = .user });
    try std.testing.expect(!root.is_error);
}

test "popups: only an explicit follow outranks the script Runtime's tool frame override" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("ticking.html", .{});
    defer page.close();
    const session = page.session;
    const aa = testing.arena_allocator;

    _ = try call(aa, session, &registry, "evaluate", try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"script":"return window.open('about:blank', 'w') != null;"}
    , .{}), .{ .source = .user });
    const root = page.frame().?;
    const popup = session.findFrameByFrameId(root.page.popups.items[0]).?;

    // The Runtime binds every call to the handle's frame. A window a click
    // opened must not move the handle; an explicit follow on the same page
    // must win over that binding, and keep winning after the Runtime unbinds.
    session.setToolFrameOverride(root._frame_id);
    session.followPopup(.{ .frame_id = popup._frame_id, .explicit = false });
    try testing.expectEqual(root._frame_id, session.currentFrame().?._frame_id);
    session.followPopup(.{ .frame_id = popup._frame_id, .explicit = true });
    try testing.expectEqual(popup._frame_id, session.currentFrame().?._frame_id);
    session.setToolFrameOverride(null);
    try testing.expectEqual(popup._frame_id, session.currentFrame().?._frame_id);
    session._followed_popup = null;
}

test "click: a cancel during the late-popup watch stays cancelled" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("mcp_async_popup.html", .{});
    defer page.close();
    const session = page.session;
    const aa = testing.arena_allocator;

    var hook_ctx: u8 = 0;
    const Always = struct {
        fn check(_: *anyopaque) bool {
            return true;
        }
    };
    session.cancel_hook = .{ .context = @ptrCast(&hook_ctx), .check = Always.check };
    defer session.cancel_hook = null;

    // The watch is the first runner wait on this path.
    const result = call(aa, session, &registry, "click", try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"selector":"#delayed"}
    , .{}), .{ .source = .user });
    try std.testing.expectError(error.Cancelled, result);
}

test "watchPopups: watches the page while a popup is followed" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("mcp_async_popup.html", .{});
    defer page.close();
    const session = page.session;
    const aa = testing.arena_allocator;

    _ = try call(aa, session, &registry, "evaluate", try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"script":"window.open('mcp_actions.html'); setTimeout(function() { window.open('mcp_actions.html?f=2'); }, 50); return true;"}
    , .{}), .{ .source = .user });
    const popups = &page.frame().?.page.popups;
    try testing.expectEqual(1, popups.items.len);
    session.followPopup(.{ .frame_id = popups.items[0], .explicit = false });
    defer session._followed_popup = null;

    // Keyed on the followed popup's id, the wait would find no page and
    // return before the timer opens the second window.
    try watchPopups(session, 1, .networkidle, 2000);
    try testing.expectEqual(2, popups.items.len);
}

test "isEmptyJson: no data in the value" {
    const arena = std.testing.allocator;
    var state: std.heap.ArenaAllocator = .init(arena);
    defer state.deinit();
    const a = state.allocator();
    for ([_][]const u8{ "[]", "{}", "null", "\"\"", "[{\"title\":null,\"price\":\"\"}]", "{\"items\":[]}" }) |empty| {
        try std.testing.expect(isEmptyJson(a, empty));
    }
    // No `return` prints nothing; plain text and zero are data.
    for ([_][]const u8{ "", "0", "false", "Bridgestone", "[{\"price\":275}]", "{\"items\":[null,\"x\"]}" }) |data| {
        try std.testing.expect(!isEmptyJson(a, data));
    }
}

test "extract: an invalid selector is named with its field" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("mcp_actions.html", .{});
    defer page.close();

    const aa = testing.arena_allocator;
    const args = try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"schema":{"rows":[{"selector":"body","fields":{"points":"+ tr .score"}}],"btn":"#btn"}}
    , .{});
    const r = try call(aa, page.session, &registry, "extract", args, .{ .source = .user });
    try std.testing.expect(r.is_error);
    try std.testing.expect(std.mem.find(u8, r.text, "invalid CSS selector \"+ tr .score\" at rows[].points (standard CSS only, matched inside the item)") != null);

    const top = try call(aa, page.session, &registry, "extract", try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"schema":{"points":"+ tr .score"}}
    , .{}), .{ .source = .user });
    try std.testing.expect(top.is_error);
    try std.testing.expect(std.mem.find(u8, top.text, "invalid CSS selector \"+ tr .score\" at points (standard CSS only)") != null);
}

test "extract: navigates to url first" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    const session = testing.test_session;
    defer if (session.primaryPage()) |page| page.close();

    const aa = testing.arena_allocator;
    const r = try call(aa, session, &registry, "extract", try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"url":"http://localhost:9582/src/browser/tests/mcp_actions.html","schema":{"btn":"#btn"}}
    , .{}), .{ .source = .user });
    try std.testing.expect(!r.is_error);
    try std.testing.expect(r.navigated);
    try std.testing.expectEqualStrings("{\"btn\":\"Click Me\"}", r.text);
}

test "extract: no_data when every match holds nothing" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("mcp_actions.html", .{});
    defer page.close();

    const aa = testing.arena_allocator;
    for ([_]struct { []const u8, bool }{
        .{ "{\"schema\":\"{\\\"btn\\\":\\\"#btn\\\"}\"}", false },
        .{ "{\"schema\":\"{\\\"rows\\\":[\\\"li.nothing-here\\\"],\\\"btn\\\":\\\"#btn\\\"}\"}", false },
        .{ "{\"schema\":\"{\\\"rows\\\":[\\\"li.nothing-here\\\"]}\"}", true },
        .{ "{\"schema\":{\"btn\":\"#btn\"}}", false },
        .{ "{\"schema\":{\"rows\":[\"li.nothing-here\"]}}", true },
    }) |case| {
        const json, const no_data = case;
        const args = try std.json.parseFromSliceLeaky(std.json.Value, aa, json, .{});
        const r = try call(aa, page.session, &registry, "extract", args, .{ .source = .user });
        try std.testing.expect(!r.is_error);
        try std.testing.expectEqual(no_data, r.no_data);
    }
}

test "settleAction: fill settles a 0ms timer and skips a timer past the budget" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    var page = try testing.pageTest("mcp_async_popup.html", .{});
    defer page.close();
    const session = page.session;
    const aa = testing.arena_allocator;

    const filled = try call(aa, session, &registry, "fill", try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"selector":"#async_fill","value":"hello"}
    , .{}), .{ .source = .user });
    try std.testing.expect(!filled.is_error);
    try std.testing.expect(std.mem.find(u8, filled.text, "title: filled:hello") != null);
    try std.testing.expectEqual(@as(?u64, null), session.browser.msToNextBlockingTask());

    const slow = try call(aa, session, &registry, "fill", try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"selector":"#slow_fill","value":"x"}
    , .{}), .{ .source = .user });
    try std.testing.expect(!slow.is_error);
    try std.testing.expect(std.mem.find(u8, slow.text, "title: filled:hello") != null);
    // The 60 s timer stays queued rather than holding the settle drain open.
    const next_ms = session.browser.msToNextBlockingTask() orelse return error.MissingTimer;
    try std.testing.expect(next_ms > 30_000);
}

test "settleAction: resets NodeRegistry and skips drainActionTasks after in-place root navigation" {
    var registry: NodeRegistry = .init(std.testing.allocator);
    defer registry.deinit();

    const page = try testing.pageTest("mcp_async_popup.html", .{});
    const session = page.session;
    defer session.closeAllPages();

    const opener_frame = page.frame().?;
    {
        var ls: lp.js.Local.Scope = undefined;
        opener_frame.js.localScope(&ls);
        defer ls.deinit();
        try ls.local.eval("window.open('about:blank', 'w');", null);
    }
    try std.testing.expect(opener_frame.page.group.isShared());
    try std.testing.expectEqual(opener_frame, session.currentFrame().?);

    const before_frame_ptr = opener_frame;
    _ = try registry.register(opener_frame.document.asNode());
    try std.testing.expectEqual(@as(usize, 1), registry.lookup_by_id.count());

    var scope = beginAction(session);
    // Generous budget: if `drainActionTasks` mistakenly ran on the new page's
    // 20 ms interval (`ticking.html`), `settleAction` would hold for the full
    // budget and advance `#ticks`.
    scope.settle_budget_ms = 2000;
    try std.testing.expectEqual(@as(usize, 1), scope.popups);

    {
        var ls: lp.js.Local.Scope = undefined;
        opener_frame.js.localScope(&ls);
        defer ls.deinit();
        try ls.local.eval("location.href = 'ticking.html';", null);
    }

    const started = std.Io.Timestamp.now(lp.io, .boot);
    const settled = try settleAction(session, &registry, scope);
    const elapsed_ms = started.untilNow(lp.io, .boot).toMilliseconds();

    try std.testing.expectEqual(before_frame_ptr, settled.frame);
    try std.testing.expect(settled.frame._loader_id != scope.loader_id.?);
    try std.testing.expectEqual(@as(usize, 0), registry.lookup_by_id.count());
    try std.testing.expect(elapsed_ms < 1000);
}
