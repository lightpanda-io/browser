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
const zenai = @import("zenai");
const lp = @import("lightpanda");
const browser_tools = lp.tools;
const BrowserTool = browser_tools.Tool;
const ProviderTool = zenai.provider.Tool;

const log = lp.log;
const Config = lp.Config;
const Command = lp.Command;
const Schema = lp.Schema;
const Recorder = lp.Recorder;
const ScriptRuntime = lp.Runtime;

const App = @import("../App.zig");
const Conversation = @import("Conversation.zig");
const ModelCall = @import("ModelCall.zig");
const Trace = @import("Trace.zig");
const Terminal = @import("Terminal.zig");
const SlashCommand = @import("SlashCommand.zig");
const settings = @import("settings.zig");
const auth = @import("auth/auth.zig");
const models_dev = @import("auth/models_dev.zig");
const picker = @import("picker.zig");
const save = @import("save.zig");
const welcome = @import("welcome.zig");
const string = @import("../string.zig");

const Agent = @This();

/// Raised by init/listModels after they've printed a user-facing message to
/// stderr; callers should exit non-zero without logging more.
const UserError = error{
    MissingApiKey,
    MissingProvider,
    ConflictingFlags,
    ModelNotAvailable,
};

pub fn isUserError(err: anyerror) bool {
    inline for (@typeInfo(UserError).error_set.error_names.?) |name| {
        if (err == @field(anyerror, name)) return true;
    }
    return false;
}

const default_system_prompt = browser_tools.driver_guidance ++
    \\
    \\Agent-specific behavior:
    \\- Call a tool for every browser action. NEVER claim you performed an
    \\  action, visited a page, or saw content without the corresponding tool
    \\  call. If a task needs a capability Lightpanda lacks (images, PDFs,
    \\  audio), say so rather than improvising.
    \\- Verify before answering: when a task asks for a specific value, ranked
    \\  list, or comparison, and your first source is ambiguous, incomplete,
    \\  or the answer is non-obvious, cross-check on ONE more authoritative
    \\  source before committing. For multi-candidate questions (yes/no,
    \\  A/B/C, pick-N), commit to a choice — don't abstain when you have data
    \\  to reason from.
    \\- If the user asks for account-scoped data (karma, profile, inbox, …)
    \\  and the page shows you're not signed in, log in proactively (per
    \\  the Credentials section above) before reporting unavailable.
    \\
++ lp.skill.semantics_note;

const save_capture_note =
    \\
    \\- Recording a reusable script (--save): when the task asks for data,
    \\  before you answer, call `extract` with CSS selectors for the requested
    \\  data and confirm it returns the data.
;

fn baseSystemPrompt(opts: Config.Agent) []const u8 {
    return opts.system_prompt orelse
        if (opts.save != null) default_system_prompt ++ save_capture_note else default_system_prompt;
}

/// Without today's date the model guesses "now" from its training data and
/// misreads relative dates.
fn withCurrentDate(allocator: std.mem.Allocator, prompt: []const u8, tm: lp.datetime.LibcTm, locale: []const u8) ![]u8 {
    const weekdays = [_][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };
    const offset_min = @divTrunc(tm.tm_gmtoff, 60);
    return allocator.print("{s}\nToday is {s}, {d}-{d:0>2}-{d:0>2} (UTC{c}{d:0>2}:{d:0>2}{s}{s}); browser locale {s}. Resolve relative dates against it.\n", .{
        prompt,
        weekdays[@intCast(tm.tm_wday)],
        tm.tm_year + 1900,
        @as(u32, @intCast(tm.tm_mon + 1)),
        @as(u32, @intCast(tm.tm_mday)),
        @as(u8, if (offset_min < 0) '-' else '+'),
        @abs(offset_min) / 60,
        @abs(offset_min) % 60,
        if (tm.tm_zone != null) ", " else "",
        if (tm.tm_zone) |z| std.mem.span(z) else "",
        locale,
    });
}

// System prompt of the `/save` command: the save instructions plus the
// script skill (`lp.skill`), whose primitives reference is rendered from
// the tool schemas at first use — hence lazy rather than comptime.
var save_prompts_once = lp.once(initSavePrompts);
var save_system_prompt: []const u8 = undefined;
var save_revision_system_prompt: []const u8 = undefined;

// Swapped in instead of `save_system_prompt` when the user message carries a
// previously saved script: the "this session" framing above would otherwise
// make the model discard it as out-of-scope.
const save_revision_note =
    \\This save REVISES an existing script, included in the user message. Its
    \\goal spans every session that contributed to it, not just this one. Use
    \\it as the base: keep its steps, structure, and output shape unchanged
    \\except where this session's commands or the user's instruction require
    \\a change, and add what this session contributes. Output the complete
    \\updated script — never a fragment, diff, or continuation.
;

/// Panics on OOM like `Schema.all()` — the inputs are static, process-lifetime
/// strings, so failure is a build bug, not a runtime condition.
fn initSavePrompts() void {
    const a = std.heap.page_allocator;
    save_system_prompt = std.mem.concat(a, u8, &.{
        browser_tools.save_synthesis_prompt, "\n\n", lp.skill.text(),
    }) catch @panic("OOM building save prompt");
    save_revision_system_prompt = std.mem.concat(a, u8, &.{
        browser_tools.save_synthesis_prompt, "\n", save_revision_note, "\n", lp.skill.text(),
    }) catch @panic("OOM building save prompt");
}

fn savePrompt(revision: bool) []const u8 {
    save_prompts_once.call();
    return if (revision) save_revision_system_prompt else save_system_prompt;
}

const synthesis_prompt =
    \\You have used your tool budget or cannot finish the exploration.
    \\Give your best final answer using only what the tool outputs above
    \\show, not prior knowledge. If they show only cookie banners,
    \\403/access-denied pages, blocked search results, or empty bodies, say
    \\so plainly (e.g. "the page was blocked by a cookie wall and I could not
    \\extract X") rather than filling the gap. Answer at the length the
    \\question needs.
;

allocator: std.mem.Allocator,
ai_client: ?zenai.provider.Client,
/// The active LLM credential (null = LLM disabled). The AI client borrows
/// its key, so deinit only after the client is gone.
credential: ?settings.Credential,
/// App data dir (owned by `App`, which outlives the agent), used to cache the
/// models.dev catalog. Null when no data dir is available.
app_dir: ?[]const u8,
/// True when the no-LLM state is a persisted preference (remembered null
/// provider or runtime `/provider null`), so `reportSaved` writes
/// `provider = null`. A transient `--no-llm` run leaves it false so saving
/// other settings doesn't clobber the remembered provider.
no_llm_persisted: bool,
model_base_url: ?[:0]const u8,
/// Backs the `X-HF-Bill-To` header the AI client borrows; see `hfBillHeaders`.
hf_bill_header: [1]std.http.Header = undefined,
/// Cached chat-model ids for the current provider, backed by
/// `model_completion_arena`; invalidated on `/provider` switch.
model_completions: ?ModelCompletions,
model_completion_arena: std.heap.ArenaAllocator,
ts: lp.ToolSession,
terminal: Terminal,
save_buffer: Recorder,
save_path: ?[]u8,
script_runtime_mutex: std.Io.Mutex = .init,
active_script_runtime: ?*ScriptRuntime = null,
conversation: Conversation,
model: []u8,
/// Per-turn reasoning budget for LLM turns. Mutable at runtime via `/effort`.
effort: Config.Effort,
/// `--temperature`: null leaves the provider's default.
temperature: ?f32,
script_file: ?[]const u8,
/// `--url`: opened before the first turn, so a `--task` run does not spend a
/// model turn navigating to its own start page.
start_url: ?[:0]const u8,
one_shot_task: ?[]const u8,
one_shot_save: ?[]const u8,
one_shot_attachments: ?[]const []const u8,
cancel_requested: std.atomic.Value(bool) = .init(false),
/// Shuts down the in-flight LLM socket on Ctrl-C so an agent turn aborts
/// mid-request instead of blocking until the model's full response arrives.
http_interrupt: zenai.http.Interrupt = .{},
synthetic_tool_call_id: u32 = 0,
fallback_tool_call_id: u32 = 0,
/// Per-turn record of each tool call the model made, in call order, so
/// `--save` can record a call that addressed its element by `backendNodeId`
/// and the navigation a read tool's `url` made.
save_calls: std.ArrayList(SavedCall) = .empty,
capturing_for_save: bool = false,
/// Set while the model repairs a `--save` script whose replay came back
/// empty: it may read the page the replay left, not act on it or leave it.
save_repair: bool = false,
prompt_target: ?PromptTarget = null,
/// Aggregate Anthropic/OpenAI/Gemini token usage across every model call.
/// Printed as a structured `$usage ...` line on stderr at the end of `--task`
/// (one-shot) mode so wrappers can capture per-task cost.
total_usage: zenai.provider.Usage = .{},
trace: ?Trace = null,
trace_phase: []const u8 = "turn",
/// Set when the last turn ended in a model refusal (safety stop).
last_turn_refused: bool = false,
/// Whether assistant text streams to the terminal as the model produces it.
/// Toggled via `/stream`; persisted in `.lp-agent.zon`.
stream_enabled: bool,
/// True while assistant text is streaming to stdout (spinner paused). Cleared
/// by `endStreamedText`, which also emits the closing newline.
stream_active: bool = false,
/// True when any assistant text streamed during the current turn, so `runTurn`
/// skips the buffered `printMarkdown` that would double-print it.
streamed_text: bool = false,
available_providers: []const []const u8,
/// Cached reachability of each `local_providers` entry, so the per-keystroke
/// `/provider` hinter probes each local server at most once.
local_completable: [local_providers.len]?bool = @splat(null),
api_error_buf: [512]u8 = undefined,
/// Last failure's status+message, surfaced by `runTurn` past `error.ApiError`.
api_error_detail: ?[]const u8 = null,
/// Concrete model reported by the gateway's `X-Lightpanda-Model` header.
resolved_cloud_model: ?[]u8 = null,
/// Pre-fallback selection kept while a session-only Cloud fallback is active,
/// so saving other settings doesn't overwrite `.lp-agent.zon` with the fallback.
persisted_selection: ?PersistedSelection = null,
/// Providers already tried during Cloud fallback, so a bad key doesn't loop or
/// block the remaining configured providers.
fallback_tried: std.EnumSet(Config.AiProvider) = .empty,
/// Set in `afterResponse` and reset before each `ModelCall.run` attempt, to
/// distinguish a bad fallback key failing immediately from one that answered.
call_got_response: bool = false,
/// Test seam for injecting scripted fallback candidates without mutating env vars.
fallback_source: ?FallbackSource = null,

pub fn init(allocator: std.mem.Allocator, app: *App, opts: Config.Agent) !*Agent {
    var providers_buf: settings.ProviderBuf = undefined;
    const found_providers = settings.availableProviders(&providers_buf, null);
    const available_providers = try allocator.alloc([]const u8, found_providers.len);
    for (found_providers, available_providers) |p, *name| name.* = @tagName(p);

    if (opts.task != null and opts.script_file != null) {
        log.fatal(.app, "conflicting flags", .{
            .hint = "--task runs a one-shot turn; drop the positional script or drop --task",
        });
        return error.ConflictingFlags;
    }
    if (opts.save) |save_path| {
        if (opts.task == null) {
            log.fatal(.app, "conflicting flags", .{
                .hint = "--save synthesizes a script from the --task run; pass --task too",
            });
            return error.ConflictingFlags;
        }
        if (save_path.len == 0) {
            log.fatal(.app, "invalid --save filename", .{
                .hint = "--save needs a non-empty file name",
            });
            return error.InvalidFilename;
        }
    }
    if (opts.trace_results and opts.trace == null) {
        log.fatal(.app, "conflicting flags", .{
            .hint = "--trace-results adds result text to the --trace file; pass --trace too",
        });
        return error.ConflictingFlags;
    }
    if (opts.temperature) |t| if (t < 0) {
        log.fatal(.app, "invalid --temperature", .{ .value = t, .hint = "temperature must be non-negative" });
        return error.InvalidArgument;
    };
    if (opts.no_llm and opts.provider != null) {
        log.warn(.app, "ignoring --provider", .{ .reason = "--no-llm takes precedence" });
    }
    if (opts.task == null and opts.attach.items.len > 0) {
        log.warn(.app, "ignoring --attach", .{ .reason = "no --task; attachments are only consumed in one-shot mode" });
    }

    const is_one_shot = opts.task != null;
    const will_repl = !is_one_shot and opts.script_file == null;

    // Load remembered selection up front so a saved null provider can flip the
    // REPL into basic mode before resolution. Pure script runs need nothing.
    var remembered_arena: std.heap.ArenaAllocator = .init(allocator);
    defer remembered_arena.deinit();
    const remembered: ?settings.Remembered = if (will_repl or is_one_shot) settings.loadRemembered(allocator, remembered_arena.allocator()) else null;

    // A remembered null provider means the user disabled the LLM via
    // `/provider null`; honor it for the REPL only (one-shot --task and script
    // runs always need a model). An explicit --provider overrides it.
    const remembered_no_llm = will_repl and opts.provider == null and
        remembered != null and remembered.?.provider == null;

    // Basic-mode REPL (no LLM) must be opted into via --no-llm or a remembered
    // null provider. Without it the REPL accepts natural language, so an absent
    // API key would only surface at the first non-slash-command line — too late.
    // Pure JavaScript script runs stay allowed: no REPL, no LLM.
    const requires_llm = is_one_shot or (will_repl and !opts.no_llm and !remembered_no_llm);

    // Skip resolve when no client is wanted — else resolveCredentials prints
    // "No API key detected" for a run that does not need one.
    const resolve = !opts.no_llm and requires_llm;

    // Print the banner before resolution so it precedes the interactive picker.
    // The Ollama-only path never prompts, so its banner is deferred (below) to
    // avoid probing the local server a second time just to decide ordering.
    const banner_before = will_repl and (!resolve or settings.hasDetectableKey(opts, remembered));
    if (banner_before) welcome.print(resolve);

    var resolved: ?settings.ResolvedProvider = if (resolve) try settings.resolveCredentials(allocator, if (opts.provider == null or opts.provider == .lightpanda) try app.loadedCloud() else null, opts, remembered, will_repl) else null;
    // Before the ai_client errdefer, so on unwind the client goes first.
    errdefer if (resolved) |*r| r.credential.deinit(allocator);

    if (will_repl and !banner_before and resolved != null) welcome.print(resolve);

    if (resolved == null and requires_llm) {
        if (opts.no_llm) {
            std.debug.print("--no-llm forbids LLM use; drop it to run this mode.\n", .{});
        }
        return error.MissingProvider;
    }

    var model = try allocator.dupe(u8, settings.resolveModelName(opts, resolved, remembered));
    errdefer allocator.free(model);

    // The REPL skips this network round trip for snappy startup; an invalid
    // model surfaces on the first turn instead.
    if (resolved) |*r| if (!will_repl) {
        const remembered_matches = remembered != null and remembered.?.provider == r.credential.provider;
        const explicit = opts.model != null or remembered_matches;
        const resolved_model = try settings.reconcileModel(allocator, &r.credential, model, opts.base_url, explicit);
        allocator.free(model);
        model = resolved_model;
    };

    const effort = settings.resolveEffort(opts, remembered, will_repl, if (resolved) |r| r.credential.tag() else null);
    const verbosity = settings.resolveVerbosity(opts, remembered);
    const stream_enabled = settings.resolveStream(remembered);
    browser_tools.search.engine = opts.search_engine orelse settings.resolveSearchEngine(remembered);
    // A keyless engine over its cap fails every search; silence reads as a bad
    // agent rather than a missing key.
    if (browser_tools.search.keyStatus(browser_tools.search.engine)) |key| switch (key.state) {
        .set => {},
        .keyless => log.info(.app, "keyless search endpoint", .{ .env_var = key.env_var, .limit = "rate-limited per client IP" }),
        .missing => log.warn(.app, "search key missing", .{ .env_var = key.env_var, .engine = @tagName(browser_tools.search.engine) }),
    };

    if (resolved) |r| {
        if (r.source == .picked) {
            settings.saveRemembered(.{ .provider = r.credential.provider, .model = model, .effort = effort, .verbosity = verbosity, .stream = stream_enabled, .search_engine = browser_tools.search.engine }) catch {};
        }
        // provider/model now live in the status bar; just space before the help
        std.debug.print("\n", .{});
    }

    const base_prompt = baseSystemPrompt(opts);
    const system_prompt = try withCurrentDate(
        allocator,
        base_prompt,
        try lp.datetime.localTime(@intCast(lp.datetime.timestamp(.real))),
        opts.locale,
    );
    errdefer allocator.free(system_prompt);

    const self = try allocator.create(Agent);
    errdefer allocator.destroy(self);

    const history_paths: ?Terminal.HistoryPaths = if (will_repl)
        .{ .normal = ".lp-history", .js = ".lp-history.js" }
    else
        null;

    self.* = .{
        .allocator = allocator,
        .ai_client = null,
        .credential = if (resolved) |r| r.credential else null,
        .app_dir = app.app_dir_path,
        .no_llm_persisted = remembered_no_llm,
        .model_base_url = opts.base_url,
        .model_completions = null,
        .model_completion_arena = .init(allocator),
        .ts = undefined,
        .terminal = .init(allocator, history_paths, verbosity, will_repl),
        .save_buffer = .init(allocator),
        .save_path = null,
        .conversation = .init(allocator, system_prompt),
        .model = model,
        .effort = effort,
        .temperature = opts.temperature,
        .stream_enabled = stream_enabled,
        .script_file = opts.script_file,
        .start_url = opts.url,
        .one_shot_task = opts.task,
        .one_shot_save = opts.save,
        .one_shot_attachments = if (opts.attach.items.len == 0) null else opts.attach.items,
        .available_providers = available_providers,
    };
    errdefer self.terminal.deinit();
    errdefer self.conversation.deinit();
    self.terminal.installLogSink();
    errdefer self.terminal.uninstallLogSink();

    try self.ts.init(app);
    errdefer self.ts.deinit();
    if (app.config.cookieFile()) |path| lp.cookies.loadFromFile(self.ts.session, path);

    self.ai_client = if (self.credential) |*c| try self.newClient(c) else null;
    errdefer if (self.ai_client) |c| c.deinit(allocator);

    if (opts.trace) |path| {
        self.trace = Trace.create(allocator, path, opts.trace_results) catch |err| {
            log.fatal(.app, "cannot write trace", .{ .path = path, .err = err });
            return err;
        };
        self.trace.?.run(if (self.credential) |c| @tagName(c.provider) else "none", self.model, opts.task);
    }
    errdefer if (self.trace) |*t| t.deinit();
    self.installSessionHooks();
    if (self.ai_client) |c| c.setInterrupt(&self.http_interrupt);

    if (will_repl) {
        self.terminal.attachCompleter(.{
            .context = @ptrCast(self),
            .providers = completionProviders,
            .models = completionModels,
        });
        // The model-list cache fills lazily on the first `/model` completion,
        // so startup never blocks on the network.
        Terminal.setIdleCallback(&idlePump, @ptrCast(self));
    }

    return self;
}

pub fn deinit(self: *Agent) void {
    if (self.trace) |*t| {
        t.end(self.total_usage);
        t.deinit();
    }
    self.terminal.uninstallLogSink();
    self.save_buffer.deinit();
    self.save_calls.deinit(self.allocator);
    if (self.save_path) |p| self.allocator.free(p);
    self.terminal.deinit();
    self.allocator.free(self.conversation.system_prompt);
    self.conversation.deinit();
    self.model_completion_arena.deinit();
    if (self.ts.browser.app.config.cookieJarFile()) |path| lp.cookies.saveToFile(&self.ts.session.cookie_jar, path);
    self.ts.deinit();
    if (self.ai_client) |ai_client| ai_client.deinit(self.allocator);
    if (self.credential) |*c| c.deinit(self.allocator);
    self.clearResolvedCloudModel();
    self.clearPersistedSelection();
    self.allocator.free(self.model);
    self.allocator.free(self.available_providers);
    self.allocator.destroy(self);
}

/// isocline idle hook; returns the delay in ms before the next invocation.
fn idlePump(arg: ?*anyopaque) callconv(.c) c_long {
    const self: *Agent = @ptrCast(@alignCast(arg.?));
    return self.ts.session.idleSlice();
}

/// Wire the session's cancel hook back to this agent so Ctrl-C aborts
/// in-flight page work. Startup and `/reset`.
fn installSessionHooks(self: *Agent) void {
    self.ts.session.cancel_hook = .{ .context = @ptrCast(self), .check = checkCancel };
    if (self.trace != null) self.ts.session.tool_observer = .{ .context = @ptrCast(self), .onCall = traceToolCall };
}

// Compile-time constant; projected once per process to avoid rebuilding per call.
var global_tools_storage: [browser_tools.tool_defs.len]ProviderTool = undefined;
var global_tools_once = lp.once(initGlobalTools);

fn initGlobalTools() void {
    for (Schema.all(), 0..) |s, i| {
        global_tools_storage[i] = .{ .name = s.tool_name, .description = s.description, .parameters = s.parameters };
    }
}

fn globalTools() []const ProviderTool {
    global_tools_once.call();
    return global_tools_storage[0..browser_tools.tool_defs.len];
}

/// Called from the sighandler thread. Flips `cancel_requested` for the LLM
/// streaming/HTTP probe and any code polling `Session.isCancelled`, then asks
/// V8 to bail out of whatever JS is running. No terminal touches from this
/// context.
fn requestCancel(self: *Agent) void {
    self.cancel_requested.store(true, .release);
    self.http_interrupt.fire();
    {
        self.script_runtime_mutex.lockUncancelable(lp.io);
        defer self.script_runtime_mutex.unlock(lp.io);
        if (self.active_script_runtime) |runtime| runtime.cancel();
    }
    self.ts.browser.env.requestTerminate();
}

/// Lives in main's stack so it can be registered with the sighandler before the
/// agent thread exists. The agent attaches once constructed and detaches before
/// deinit, so the sighandler-thread listener can fire safely whether or not an
/// agent is currently up.
pub const SigBridge = struct {
    agent: std.atomic.Value(?*Agent) = .init(null),

    pub fn attach(self: *SigBridge, agent: *Agent) void {
        self.agent.store(agent, .release);
    }

    pub fn detach(self: *SigBridge) void {
        self.agent.store(null, .release);
    }

    pub fn onSignal(self: *SigBridge) void {
        const a = self.agent.load(.acquire) orelse return;
        a.requestCancel();
    }
};

fn beforeTurnRequest(ctx: *anyopaque) void {
    const self: *Agent = @ptrCast(@alignCast(ctx));
    self.conversation.compactForRequest();
    // A delta builds on the full tree, so the model must still have it whole.
    if (self.ts.tree_seen.key != null and !self.conversation.holdsResult("tree", self.ts.tree_seen.text.items)) {
        self.ts.tree_seen.key = null;
    }
    beforeRequest(ctx);
}

fn beforeRequest(ctx: *anyopaque) void {
    const self: *Agent = @ptrCast(@alignCast(ctx));
    if (self.trace) |*t| t.modelStarted();
}

fn afterResponse(ctx: *anyopaque, result: *const zenai.provider.GenerateResult) void {
    const self: *Agent = @ptrCast(@alignCast(ctx));
    self.call_got_response = true;
    self.total_usage.add(result.usage);
    if (self.trace) |*t| t.modelCall(self.trace_phase, result);
    self.updateResolvedCloudModel();
}

fn updateResolvedCloudModel(self: *Agent) void {
    const cred = self.credential orelse return;
    if (cred.provider != .lightpanda) return;
    const client = self.ai_client orelse return;
    const resolved = lp.Cloud.resolvedModel(client.lastHeaders()) orelse return;
    if (self.resolved_cloud_model) |cur| if (std.mem.eql(u8, cur, resolved)) return;
    const duped = self.allocator.dupe(u8, resolved) catch return;
    if (self.resolved_cloud_model) |old| self.allocator.free(old);
    self.resolved_cloud_model = duped;
}

fn clearResolvedCloudModel(self: *Agent) void {
    if (self.resolved_cloud_model) |m| self.allocator.free(m);
    self.resolved_cloud_model = null;
}

fn clearPersistedSelection(self: *Agent) void {
    if (self.persisted_selection) |p| self.allocator.free(p.model);
    self.persisted_selection = null;
}

fn traceToolCall(ctx: *anyopaque, tool_name: []const u8, arguments: ?std.json.Value, result: *const browser_tools.ToolResult, ms: u64, frame: ?*lp.Frame) void {
    const self: *Agent = @ptrCast(@alignCast(ctx));
    self.trace.?.toolCall(tool_name, arguments, result, ms, frame);
}

fn checkCancel(ctx: *anyopaque) bool {
    const self: *Agent = @ptrCast(@alignCast(ctx));
    return self.cancel_requested.load(.acquire);
}

/// Roll the agent back to `baseline` messages, clear the V8 termination flag,
/// drop the cancel signal, and surface `error.UserCancelled`. Caller handles
/// any spinner cleanup not already done on its path.
fn drainCancellation(self: *Agent, baseline: usize) error{UserCancelled} {
    self.resetAfterCancel(baseline);
    return error.UserCancelled;
}

/// The side effects of `drainCancellation` without surfacing the error, for
/// void callers (e.g. `/save` synthesis) that just need to clean up.
fn resetAfterCancel(self: *Agent, baseline: usize) void {
    self.endStreamedText();
    self.conversation.rollback(baseline);
    self.ts.browser.env.cancelTerminate();
    self.cancel_requested.store(false, .release);
    self.http_interrupt.reset();
}

/// On the first delta it pauses the spinner, whose stderr frames would
/// otherwise interleave with this stdout text.
fn streamAssistantDelta(ctx: *anyopaque, delta: []const u8) void {
    const self: *Agent = @ptrCast(@alignCast(ctx));
    if (delta.len == 0) return;
    if (!self.stream_active) {
        self.terminal.spinner.pause();
        self.stream_active = true;
    }
    self.streamed_text = true;
    self.terminal.printAssistantDelta(delta);
}

/// Close an in-progress streamed line with a newline. Idempotent, so every
/// `runTools` exit path can call it unconditionally.
fn endStreamedText(self: *Agent) void {
    if (!self.stream_active) return;
    self.terminal.endAssistantStream();
    self.stream_active = false;
}

/// The text-delta hook, or null when `/stream off` — a null hook makes
/// `runTools` fall back to a buffered response. Streaming is an interactive
/// REPL affordance; one-shot (`--task`) and script modes keep stdout to the
/// buffered final answer so wrappers can parse it cleanly.
fn streamHook(self: *Agent) ?zenai.provider.Client.TextDeltaHook {
    if (!self.stream_enabled or !self.terminal.isRepl()) return null;
    return .{ .context = @ptrCast(self), .onText = streamAssistantDelta };
}

/// One agent turn: the prompt sent to the model, plus optional context — a
/// recorder comment to write before the turn, file attachments to bundle into
/// the first user message, and a display label used in error output.
const TurnInput = struct {
    prompt: []const u8,
    record_comment: ?[]const u8 = null,
    capture_for_save: bool = false,
    suppress_answer: bool = false,
    attachments: ?[]const []const u8 = null,
    label: []const u8 = "Request",
};

/// Returns true on success.
pub fn run(self: *Agent) bool {
    if (self.start_url) |url| {
        if (!self.gotoStart(url)) return false;
    }
    if (self.one_shot_task) |task| {
        const saving = self.one_shot_save != null;
        const ok = self.runTurn(.{
            .prompt = task,
            .attachments = self.one_shot_attachments,
            .capture_for_save = saving,
            .record_comment = if (saving) task else null,
            .suppress_answer = saving,
        });
        // Synthesis is a second LLM call that adds to total_usage, so save
        // before printing the cumulative summary.
        if (ok and saving) self.saveOneShot();
        self.printUsageSummary();
        return ok;
    }
    if (self.script_file) |path| {
        return self.runScript(path);
    }
    self.runRepl();
    return true;
}

/// Opens `--url` through the tool layer, so a bad URL fails like any other
/// tool call and `/save` replays the opening navigation.
fn gotoStart(self: *Agent, url: [:0]const u8) bool {
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var object: std.json.ObjectMap = .empty;
    object.put(a, "url", .{ .string = url }) catch return false;
    const args: std.json.Value = .{ .object = object };
    const result = browser_tools.call(a, self.ts.session, &self.ts.registry, "goto", args, .{ .source = .user }) catch |err| {
        self.terminal.printError("could not open {s}: {s}", .{ url, browser_tools.errorMessage(err) });
        return false;
    };
    // `call` reports a failed navigation in-band, not as an error.
    if (result.is_error) {
        self.terminal.printError("could not open {s}: {s}", .{ url, result.text });
        return false;
    }
    self.recordSaveCommand(Command.fromToolCall(.goto, args), true);
    return true;
}

/// Print single-line cumulative token usage to stderr, so wrappers driving
/// `lightpanda agent --task ...` can capture per-task cost by `grep`-ing the
/// `$usage` prefix. Stable key=value format:
///   $usage prompt=N completion=N total=N cached=N cache_creation=N
/// Fields emit 0 when the provider didn't report them.
fn printUsageSummary(self: *Agent) void {
    const t = Trace.Tokens.of(self.total_usage);
    std.debug.print("$usage input={d} cached={d} cache_creation={d} output={d}\n", .{ t.input, t.cached, t.cache_creation, t.output });
}

fn runTurn(self: *Agent, input: TurnInput) bool {
    const text = self.processUserMessage(input) catch |err| switch (err) {
        error.UnsupportedAttachment, error.AttachmentReadFailed => return false,
        error.UserCancelled => {
            self.terminal.printInfo("Interrupted.", .{});
            self.conversation.prune();
            return false;
        },
        else => {
            self.terminal.printError("{s} failed: {s}", .{ input.label, self.api_error_detail orelse @errorName(err) });
            return false;
        },
    };
    if (!input.suppress_answer) {
        if (text) |t| {
            // Streaming already emitted the text incrementally (plus a closing
            // newline); only the buffered path needs to print it here. Safe as a
            // turn-wide flag: the stream accumulator reconstructs `t` from the
            // same deltas it emitted, and the synthesis fallback also streams, so
            // `streamed_text` implies `t` was already shown in full.
            if (!self.streamed_text) self.terminal.printMarkdown(t);
        } else if (self.last_turn_refused)
            self.terminal.printInfo("(model declined to respond — safety refusal)", .{})
        else if (self.api_error_detail) |detail|
            self.terminal.printError("synthesis failed: {s}", .{detail})
        else
            self.terminal.printInfo("(no response from model)", .{});
    }
    if (self.prompt_target) |target| {
        if (target.data) |d| self.printData(target.cmd.tool, d);
    }
    self.conversation.prune();
    return true;
}

fn runRepl(self: *Agent) void {
    log.debug(.app, "tools loaded", .{ .count = globalTools().len });

    if (self.ai_client != null) {
        self.terminal.printSessionBanner(self.model, @tagName(self.effort), self.stream_enabled);
    }

    repl: while (true) {
        std.debug.print("\n", .{});
        const line = Terminal.readLine("") orelse break;
        defer Terminal.freeLine(line);

        // Slash commands and idle Ctrl-C set the cancel flag without clearing
        // V8's terminate state; drain both before the next turn.
        if (self.cancel_requested.swap(false, .acq_rel)) {
            self.ts.browser.env.cancelTerminate();
        }

        const trimmed = std.mem.trim(u8, line, &std.ascii.whitespace);
        if (trimmed.len == 0) {
            self.terminal.clearPromptFrame();
            continue;
        }
        std.debug.print("\n", .{});

        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        const aa = arena.allocator();

        if (self.terminal.jsMode()) {
            // `line` keeps the `$LP_*` placeholder so the secret never reaches
            // the recorder; only the evaluated copy is expanded.
            const script = browser_tools.substituteEnvVars(aa, line) catch line;
            const result = browser_tools.evalScript(aa, self.ts.session, &self.ts.registry, script) catch |err| {
                self.terminal.printError("{s}", .{switch (err) {
                    error.OutOfMemory => "out of memory",
                    error.FrameNotLoaded => "no page loaded — run /goto <url> first (Esc exits JS mode)",
                    else => aa.print("evaluate failed: {s}", .{@errorName(err)}) catch "evaluate failed",
                }});
                continue :repl;
            };
            // Surface console output: slash commands (and thus /consoleLogs)
            // are unreachable in JS mode, so a console must echo logs itself.
            const logs = std.mem.trimEnd(u8, self.ts.session.drainConsoleMessages(), "\n");
            if (logs.len > 0) self.printData(.consoleLogs, logs);
            if (result.is_error) {
                self.terminal.printError("{s}", .{result.text});
            } else {
                self.printData(.evaluate, result.text);
                self.recordSaveRaw(line);
            }
            continue :repl;
        }

        // A slash command whose `'''…'''` body is still open continues on the
        // following lines until the block closes (the multi-line /extract
        // form). Ctrl-D on the continuation prompt abandons the command.
        const command_text: []const u8 = if (trimmed[0] == '/' and Schema.hasUnclosedTripleQuote(trimmed))
            Terminal.readContinuation(aa, trimmed) orelse continue :repl
        else
            trimmed;

        const slash_split: ?Schema.Split = Schema.parseSlashCommand(command_text);
        if (slash_split) |split| {
            if (SlashCommand.findMeta(split.name)) |meta| {
                if (self.handleMeta(aa, meta, split.rest)) break :repl;
                continue :repl;
            }
        }

        var diag: Schema.Diag = .{};
        const cmd = Command.parseDiag(aa, command_text, &diag) catch |err| switch (err) {
            error.NotASlashCommand => {
                if (self.ai_client == null) {
                    self.terminal.printError("Basic REPL (LLM disabled) accepts only commands. Try /help, or " ++ llm_setup_hint ++ " to enable natural-language prompts.", .{});
                    continue :repl;
                }
                _ = self.runTurn(.{ .prompt = line, .record_comment = line, .capture_for_save = true });
                continue :repl;
            },
            else => |e| {
                const name = if (slash_split) |sp| sp.name else line;
                self.terminal.printSlashParseError(e, name, &diag);
                continue :repl;
            },
        };

        switch (cmd) {
            .comment => continue :repl,
            .llm => |lc| {
                _ = self.runPromptTurn(aa, @tagName(lc), lc.prompt(), line);
            },
            .prompt => |p| {
                var label_buf: [32]u8 = undefined;
                const label = std.mem.print(&label_buf, "/{s}", .{@tagName(p.tool)}) catch "/?";
                if (self.credential == null) {
                    self.terminal.printError("{s}: text without key=value is a prompt and needs an LLM. Pass the fields as key=value (/help {s}), or " ++ llm_setup_hint ++ ".", .{ label, @tagName(p.tool) });
                    continue :repl;
                }
                const prompt = promptCommandText(aa, p) catch continue :repl;
                self.prompt_target = .{ .cmd = p, .arena = aa };
                defer self.prompt_target = null;
                _ = self.runTurn(.{ .prompt = prompt, .record_comment = line, .capture_for_save = true, .label = label });
            },
            .tool_call => |parsed| {
                var tc = parsed;
                if (tc.tool == .login and tc.args == null) {
                    const names = browser_tools.lpEnvNames(aa) catch continue :repl;
                    const has_key = zenai.decisions.envProvider(lp.environ(), App.decision_provider_env_var_name) != null;
                    switch (Command.bareLogin(aa, names, has_key) catch continue :repl) {
                        .args => |args| tc.args = args,
                        .prompt => |prompt| {
                            self.terminal.printInfo("no decision model key (" ++ App.decision_env_hint ++ "); asking the model instead", .{});
                            _ = self.runPromptTurn(aa, tc.name(), prompt, line);
                            continue :repl;
                        },
                        .usage => |message| {
                            self.terminal.printError("{s}", .{message});
                            continue :repl;
                        },
                    }
                }
                self.terminal.beginTool(tc.name(), slash_split.?.rest);
                var moved = false;
                const result = self.runCommand(aa, tc, &moved);
                self.terminal.endTool();

                // Tried before checking the key: the replay path needs none.
                if (result.failure == .missing_api_key) {
                    // No prompt means no model may see this command (a literal
                    // password), so it is not recorded into the conversation
                    // either.
                    const prompt = Command.fallbackPrompt(aa, tc) catch null orelse {
                        self.printCommandResult(tc, result);
                        continue :repl;
                    };
                    self.terminal.printInfo("no decision model key (" ++ App.decision_env_hint ++ "); asking the model instead", .{});
                    if (!self.runPromptTurn(aa, tc.name(), prompt, line)) {
                        self.printCommandResult(tc, result);
                    }
                    continue :repl;
                }

                self.printCommandResult(tc, result);
                const replayable = replayArgs(aa, tc.args, .{
                    .selector = result.selector,
                    .replay_args = result.replay_args,
                });
                if (saveCommand(aa, tc.tool, replayable, .{ .keep = !result.is_error, .moved = moved })) |to_record| self.recordSaveCommand(to_record, moved);
                const seen = tc.forModel(aa, command_text) catch continue :repl;
                self.recordSlashToolCall(seen.line, tc.name(), seen.args, result) catch |err| {
                    self.terminal.printWarning("LLM conversation out of sync (/{s}: {s}); next prompt may not see this action", .{ tc.name(), @errorName(err) });
                };
            },
        }
    }
}

/// Handle a REPL-only meta slash command — not a tool slash command, never
/// reaches the browser tool dispatcher. Returns `true` if the user asked to quit.
fn handleMeta(self: *Agent, arena: std.mem.Allocator, meta: *const SlashCommand.MetaCommand, rest: []const u8) bool {
    switch (meta.tag) {
        .quit => return true,
        .help => self.printSlashHelp(arena, rest),
        .verbosity => self.setEnumOption("verbosity", &self.terminal.verbosity, rest),
        .effort => self.setEnumOption("effort", &self.effort, rest),
        .stream => self.handleStream(rest),
        .usage => self.handleUsage(arena),
        .clear => self.handleClear(),
        .reset => self.handleReset(),
        .save => self.handleSave(arena, rest),
        .load => self.handleLoad(rest),
        .model => self.handleModel(arena, rest),
        .provider => self.handleProvider(arena, rest),
        .searchEngine => self.handleSearchEngine(rest),
    }
    return false;
}

/// Shared body of `/verbosity` and `/effort`: bare prints the current level; an
/// argument is parsed against the enum, stored in `target`, and persisted.
/// `name` drives the slash name, usage hint, and report label.
fn setEnumOption(self: *Agent, comptime name: []const u8, target: anytype, rest: []const u8) void {
    const T = @typeInfo(@TypeOf(target)).pointer.child;
    if (rest.len == 0) {
        self.terminal.printInfo(name ++ ": {s}", .{@tagName(target.*)});
        return;
    }
    const level = std.meta.stringToEnum(T, rest) orelse {
        self.terminal.printError("usage: /" ++ name ++ " " ++ Config.tagHint(T) ++ " (got {s})", .{rest});
        return;
    };
    target.* = level;
    self.reportSaved(name, @tagName(level));
}

/// `/stream`: bare prints the current state; `on`/`off` sets and persists it.
fn handleStream(self: *Agent, rest: []const u8) void {
    if (rest.len == 0) {
        self.terminal.printInfo("stream: {s}", .{if (self.stream_enabled) "on" else "off"});
        return;
    }
    const on = if (std.ascii.eqlIgnoreCase(rest, "on") or std.ascii.eqlIgnoreCase(rest, "true"))
        true
    else if (std.ascii.eqlIgnoreCase(rest, "off") or std.ascii.eqlIgnoreCase(rest, "false"))
        false
    else {
        self.terminal.printError("usage: /stream [on|off] (got {s})", .{rest});
        return;
    };
    self.stream_enabled = on;
    self.reportSaved("stream", if (on) "on" else "off");
}

/// `/searchEngine`: bare prints the current engine; an argument sets and
/// persists it, warning when the chosen engine's API key is unset.
fn handleSearchEngine(self: *Agent, rest: []const u8) void {
    self.setEnumOption("searchEngine", &browser_tools.search.engine, rest);
    const selected = std.meta.stringToEnum(browser_tools.search.Engine, rest) orelse return;
    const key = browser_tools.search.keyStatus(selected) orelse return;
    switch (key.state) {
        .set => {},
        .keyless => self.terminal.printInfo("{s} is not set; using the keyless endpoint (rate-limited per client IP)", .{key.env_var}),
        .missing => self.terminal.printWarning("{s} is not set; the search tool will fail until you export it", .{key.env_var}),
    }
}

/// Print cumulative session token usage, broken down so the cache's effect is
/// visible — the REPL otherwise never surfaces the `$usage` line `--task`
/// prints. Reads `total_usage` (accumulated per model response by `afterResponse`);
/// fresh/cache split semantics live on `Usage`.
fn handleUsage(self: *Agent, arena: std.mem.Allocator) void {
    const u = self.total_usage;
    const input = u.inputTokens();
    const output = u.completion_tokens orelse 0;
    if (input == 0 and output == 0) {
        self.terminal.printInfo("usage: no model turns yet this session", .{});
    } else {
        self.terminal.printInfo(
            "usage: input={d} (fresh={d} · cache read={d} · cache write={d}), output={d}",
            .{ input, u.prompt_tokens orelse 0, u.cached_tokens orelse 0, u.cache_creation_tokens orelse 0, output },
        );
        if (input > 0) {
            self.terminal.printInfo("cache: {d}% of input served from cache", .{u.cacheHitPercent()});
        }
    }
    if (self.credential) |c| if (c.provider == .lightpanda) {
        if (self.resolved_cloud_model) |resolved| if (!std.mem.eql(u8, resolved, self.model)) {
            self.terminal.printInfo("model: {s} ({s})", .{ self.model, resolved });
        };
    };
    if (lp.Cloud.token() != null) {
        const cloud = (self.ts.browser.app.loadedCloud() catch |err| {
            log.warn(.app, "cloud usage unavailable", .{ .err = err });
            return;
        }) orelse return;
        const me = cloud.fetchMe(arena, &self.ts.browser.app.http_client) catch |err| {
            log.warn(.app, "cloud usage fetch failed", .{ .err = err });
            return;
        };
        var buf: [256]u8 = undefined;
        self.terminal.printInfo("{s}", .{lp.Cloud.formatUsageLine(&buf, me)});
    }
}

/// Drop everything tied to the conversation: history (system prompt re-seeds
/// lazily next turn), cumulative usage, the recorded action buffer and its save
/// destination, DOM node IDs, and the tree the next `tree delta` diffs against.
/// Shared by `/clear` and `/reset`.
fn clearConversation(self: *Agent) void {
    self.conversation.rollback(0);
    self.save_buffer.reset();
    if (self.save_path) |p| self.allocator.free(p);
    self.save_path = null;
    self.total_usage = .{};
    self.ts.registry.reset();
    self.ts.tree_seen.key = null;
}

/// Forget the conversation while leaving the browser session live — loaded page
/// stays put, cookies/logins preserved.
fn handleClear(self: *Agent) void {
    self.clearConversation();
    self.terminal.printInfo("Cleared conversation, usage, and node IDs. Page and cookies kept.", .{});
}

/// Full clean slate: everything `/clear` drops, plus a fresh browser session,
/// so the loaded page, cookies, storage, and history are gone too.
fn handleReset(self: *Agent) void {
    self.ts.restartSession() catch |err| {
        self.terminal.printError("reset failed: {s}", .{@errorName(err)});
        return;
    };
    self.installSessionHooks();
    self.clearConversation();
    self.terminal.printInfo("Reset conversation and browser session. Page, cookies, and storage cleared.", .{});
}

fn handleLoad(self: *Agent, rest: []const u8) void {
    const path = std.mem.trim(u8, rest, &std.ascii.whitespace);
    if (path.len == 0) {
        self.terminal.printError("usage: /load <path>", .{});
        return;
    }
    _ = self.runScript(path);
}

const api_keys_hint = settings.api_keys_hint;
const llm_setup_hint = "set an API key (" ++ api_keys_hint ++ ") and run /provider <name>";

/// `/provider <keyword>` disables the LLM and persists it; shared by command
/// parser, autocomplete, and save report so they can't drift apart.
const provider_off_keyword = "null";

/// Keyless local providers (placeholder key), so reachability needs a live probe.
/// Parallel to `local_completable`.
const local_providers = zenai.provider.local_providers;

/// Send a prebuilt prompt as a turn, the way `/logout` and the fallback for
/// `/acceptCookies` and `/login` do. False when there is no model to send to.
fn runPromptTurn(self: *Agent, arena: std.mem.Allocator, name: []const u8, prompt: []const u8, line: []const u8) bool {
    const label = arena.print("/{s}", .{name}) catch "/?";
    if (!self.requireLlm(label)) return false;
    _ = self.runTurn(.{ .prompt = prompt, .record_comment = line, .capture_for_save = true, .label = label });
    return true;
}

fn requireLlm(self: *Agent, name: []const u8) bool {
    if (self.credential == null) {
        self.terminal.printError("{s} requires an LLM — " ++ llm_setup_hint ++ ".", .{name});
        return false;
    }
    return true;
}

fn handleModel(self: *Agent, _: std.mem.Allocator, rest: []const u8) void {
    if (!self.requireLlm("/model")) return;

    const trimmed = std.mem.trim(u8, rest, &std.ascii.whitespace);
    if (trimmed.len == 0) {
        if (self.resolved_cloud_model) |resolved| {
            if (!std.mem.eql(u8, resolved, self.model)) {
                self.terminal.printInfo("Current model: {s} (via Lightpanda Cloud: {s})", .{ self.model, resolved });
                return;
            }
        }
        self.terminal.printInfo("Current model: {s}", .{self.model});
        return;
    }
    const ids = completionModels(self, self.allocator);
    // Empty list = fetch failed or unlisted local models; can't confirm, allow.
    if (ids.len != 0 and !string.isOneOf(trimmed, ids)) {
        self.terminal.printError("unknown model: {s}", .{trimmed});
        return;
    }
    self.setModel(trimmed) catch |err| {
        self.terminal.printError("failed to set model: {s}", .{@errorName(err)});
    };
}

const PersistedSelection = struct {
    provider: Config.AiProvider,
    model: []u8,
    effort: Config.Effort,
    cloud_endpoint: ?zenai.provider.Endpoint = null,
};

const FallbackSource = struct {
    context: *anyopaque,
    next: *const fn (ctx: *anyopaque, tried: *std.EnumSet(Config.AiProvider)) ?settings.Credential,
};

fn shouldSkipSaveDuringFallback(label: []const u8) bool {
    return std.mem.eql(u8, label, "model") or std.mem.eql(u8, label, "effort");
}

fn selectRemembered(
    persisted: ?PersistedSelection,
    provider: ?Config.AiProvider,
    no_llm_persisted: bool,
    model: []const u8,
    effort: Config.Effort,
    verbosity: Config.AgentVerbosity,
    stream: bool,
    search_engine: browser_tools.search.Engine,
) ?settings.Remembered {
    if (persisted) |p| {
        return .{
            .provider = p.provider,
            .model = p.model,
            .effort = p.effort,
            .verbosity = verbosity,
            .stream = stream,
            .search_engine = search_engine,
        };
    }
    // A transient --no-llm run has no provider and no intent to persist one;
    // report without saving so we don't clobber the remembered selection.
    if (provider == null and !no_llm_persisted) return null;
    return .{
        .provider = provider,
        .model = model,
        .effort = effort,
        .verbosity = verbosity,
        .stream = stream,
        .search_engine = search_engine,
    };
}

/// Persist provider/model/effort/verbosity to `.lp-agent.zon` and report it as
/// "<label>: <value>", appending "(saved to …)" on write success. With no model
/// credentials it persists `provider = null` only when that's an intentional
/// preference (`no_llm_persisted`); a transient --no-llm run reports without saving.
/// While a session-only Cloud fallback is active, model/effort changes stay
/// session-only and other settings keep the pre-fallback selection.
fn reportSaved(self: *Agent, label: []const u8, value: []const u8) void {
    if (self.persisted_selection != null and shouldSkipSaveDuringFallback(label)) {
        self.terminal.printInfo("{s}: {s} (this session only)", .{ label, value });
        return;
    }
    const provider: ?Config.AiProvider = if (self.credential) |c| c.provider else null;
    const remembered = selectRemembered(
        self.persisted_selection,
        provider,
        self.no_llm_persisted,
        self.model,
        self.effort,
        self.terminal.verbosity,
        self.stream_enabled,
        browser_tools.search.engine,
    ) orelse {
        self.terminal.printInfo("{s}: {s}", .{ label, value });
        return;
    };
    if (settings.saveRemembered(remembered)) {
        self.terminal.printInfo("{s}: {s} (saved to {s})", .{ label, value, settings.remembered_path });
    } else |_| {
        self.terminal.printInfo("{s}: {s}", .{ label, value });
    }
}

fn setModel(self: *Agent, model: []const u8) !void {
    const new_model = try self.allocator.dupe(u8, model);
    self.allocator.free(self.model);
    self.model = new_model;
    self.clearResolvedCloudModel();
    self.reportSaved("model", self.model);
}

fn handleProvider(self: *Agent, _: std.mem.Allocator, rest: []const u8) void {
    const trimmed = std.mem.trim(u8, rest, &std.ascii.whitespace);

    if (trimmed.len == 0) {
        if (self.credential) |c| {
            self.terminal.printInfo("Current provider: {s}", .{@tagName(c.provider)});
        } else {
            self.terminal.printInfo("Current provider: null — LLM disabled", .{});
        }
        return;
    }

    if (std.mem.eql(u8, trimmed, provider_off_keyword)) {
        self.disableProvider();
        return;
    }

    const provider = std.meta.stringToEnum(Config.AiProvider, trimmed) orelse {
        self.terminal.printError("unknown provider: {s} (or 'null' to disable the LLM)", .{trimmed});
        return;
    };
    // Re-selecting vertex (token refresh) or a subscription provider (the
    // keep/login/logout menu) falls through instead of no-op'ing.
    const vertex_project = provider == .vertex and settings.vertexProjectMode();
    const sub_desc = if (Config.zenaiProvider(provider)) |tag| auth.descriptorFor(tag) else null;
    if (self.credential) |current| if (provider == current.provider and !vertex_project and sub_desc == null and self.persisted_selection == null) {
        self.terminal.printInfo("provider: {s}", .{@tagName(provider)});
        return;
    };
    // Subscription provider: menu over the stored session, or first-time login.
    if (sub_desc) |desc| {
        var owned = if (auth.sessionFor(self.allocator, desc.provider) catch null) |stored|
            self.promptStoredSubscription(desc, stored) orelse return
        else
            self.subscriptionLogin(desc) orelse return;
        self.setProvider(.{ .provider = provider, .key = .{ .session = owned } }) catch |err| {
            owned.deinit();
            self.terminal.printError("failed to set provider: {s}", .{@errorName(err)});
        };
        return;
    }
    const cloud = if (provider == .lightpanda) self.ts.browser.app.loadedCloud() catch {
        self.terminal.printError("{s} unavailable: out of memory", .{@tagName(provider)});
        return;
    } else null;
    var credential = (settings.credentialFor(self.allocator, cloud, provider, self.model_base_url) catch |err| {
        self.terminal.printError("{s} unavailable: {s} (details above)", .{ @tagName(provider), @errorName(err) });
        return;
    }) orelse {
        self.terminal.printError("no credentials for {s}; set {s}", .{ @tagName(provider), settings.keyHint(provider) });
        return;
    };
    self.setProvider(credential) catch |err| {
        credential.deinit(self.allocator);
        self.terminal.printError("failed to set provider: {s}", .{@errorName(err)});
    };
}

/// Interactive device-code login; cancellation/failure is reported here.
fn subscriptionLogin(self: *Agent, desc: *const auth.Descriptor) ?auth.Session {
    return auth.login(self.allocator, desc, &self.http_interrupt) catch |err| {
        if (err == error.LoginCancelled) {
            // Undo `requestCancel`'s side effects before the next turn.
            self.resetAfterCancel(self.conversation.messages.items.len);
            self.terminal.printInfo("{s} login cancelled", .{desc.label});
            return null;
        }
        self.terminal.printError("{s} login failed: {s}", .{ desc.label, @errorName(err) });
        return null;
    };
}

/// Menu for re-selecting an already-logged-in subscription provider: keep the
/// stored login, re-run it (switch accounts), or log out. Null when there is
/// nothing to activate.
fn promptStoredSubscription(self: *Agent, desc: *const auth.Descriptor, stored: auth.Session) ?auth.Session {
    var session = stored;
    var header_buf: [128]u8 = undefined;
    const header = std.mem.print(&header_buf, "Already logged in with your {s}. Pick:", .{desc.label}) catch
        "Already logged in. Pick:";
    const idx = picker.promptNumberedChoice(header, &.{
        "keep — use the stored login",
        "login — run the login again (e.g. to switch accounts)",
        "logout — forget the stored login",
    }, 0) catch {
        session.deinit();
        return null;
    };
    if (idx == 0) return session;
    session.deinit();
    if (idx == 1) return self.subscriptionLogin(desc);
    auth.logout(self.allocator, desc) catch |err| {
        self.terminal.printError("could not remove the stored login: {s}", .{@errorName(err)});
        return null;
    };
    self.terminal.printInfo("{s} logged out.", .{desc.label});
    if (self.credential) |c| if (c.provider == Config.aiProvider(desc.provider)) self.disableProvider();
    return null;
}

/// Tear down the LLM client and persist a null provider so the next REPL launch
/// starts in basic mode without re-prompting. Inverse of `setProvider`.
fn disableProvider(self: *Agent) void {
    if (self.ai_client) |client| client.deinit(self.allocator);
    self.ai_client = null;
    if (self.credential) |*c| c.deinit(self.allocator);
    self.credential = null;
    self.clearResolvedCloudModel();
    self.clearPersistedSelection();
    self.fallback_tried = .empty;
    self.model_completions = null;
    self.no_llm_persisted = true;
    self.reportSaved("provider", provider_off_keyword);
}

/// `HF_BILL_TO` org for routed requests; null for non-HF providers. Without it,
/// requests bill the token owner's personal account instead of the org.
/// `X-HF-Bill-To` from HF_BILL_TO for Hugging Face, so the router bills that
/// org instead of the token owner. The result borrows `self`.
fn hfBillHeaders(self: *Agent) []const std.http.Header {
    const v = std.c.getenv("HF_BILL_TO") orelse return &.{};
    self.hf_bill_header = .{.{ .name = "X-HF-Bill-To", .value = std.mem.span(v) }};
    return &self.hf_bill_header;
}

fn newClient(self: *Agent, credential: *const settings.Credential) !zenai.provider.Client {
    var endpoint = credential.endpoint(self.model_base_url);
    if (credential.provider == .huggingface) endpoint.extra_headers = self.hfBillHeaders();
    return zenai.provider.Client.init(lp.io, self.allocator, endpoint, .{
        .retry_policy = .long_running,
        .http_client = &self.ts.browser.app.http_client,
    });
}

/// `credential` transfers ownership of its key resources on success; on error
/// the caller still owns them. The previous credential is released only after
/// the old client is gone.
fn setProvider(self: *Agent, credential: settings.Credential) !void {
    try self.activateCredential(credential, true);
}

fn activateCredential(self: *Agent, credential: settings.Credential, persist: bool) !void {
    var snapshot_model: ?[]u8 = null;
    var snapshot_provider: Config.AiProvider = undefined;
    var snapshot_effort: Config.Effort = undefined;
    var snapshot_cloud_endpoint: ?zenai.provider.Endpoint = null;
    if (!persist and self.persisted_selection == null) {
        if (self.credential) |c| {
            snapshot_model = try self.allocator.dupe(u8, self.model);
            snapshot_provider = c.provider;
            snapshot_effort = self.effort;
            snapshot_cloud_endpoint = switch (c.key) {
                .lightpanda => |ep| ep,
                else => null,
            };
        }
    }
    errdefer if (snapshot_model) |m| self.allocator.free(m);

    const new_client = try self.newClient(&credential);
    errdefer new_client.deinit(self.allocator);

    // A same-provider re-select (vertex token refresh) must not reset the model.
    const same_provider = if (self.credential) |c| c.provider == credential.provider else false;
    const new_model = try self.allocator.dupe(u8, if (same_provider) self.model else credential.defaultModel());
    if (persist) {
        self.clearPersistedSelection();
        self.fallback_tried = .empty;
    } else if (snapshot_model) |m| {
        self.persisted_selection = .{
            .provider = snapshot_provider,
            .model = m,
            .effort = snapshot_effort,
            .cloud_endpoint = snapshot_cloud_endpoint,
        };
        snapshot_model = null;
    }
    if (self.ai_client) |client| client.deinit(self.allocator);
    if (self.credential) |*c| c.deinit(self.allocator);
    self.credential = credential;
    new_client.setInterrupt(&self.http_interrupt);
    self.ai_client = new_client;
    self.clearResolvedCloudModel();
    self.no_llm_persisted = false;
    self.model_completions = null;
    self.allocator.free(self.model);
    self.model = new_model;
    if (persist) {
        if (auth.descriptorFor(credential.tag())) |d| {
            self.terminal.printInfo("provider: {s} ({s})", .{ @tagName(credential.provider), d.label });
        } else {
            self.terminal.printInfo("provider: {s}", .{@tagName(credential.provider)});
        }
    }
    if (zenai.provider.omitsEffort(credential.tag()) and self.effort != .null) {
        self.effort = .null;
        self.terminal.printInfo("effort: null ({s} default)", .{@tagName(credential.provider)});
    }
    if (persist) {
        self.reportSaved("model", self.model);
        // Prime the completion cache on the command, not on a `/model` keystroke.
        if (self.terminal.isRepl()) _ = completionModels(self, self.allocator);
    }
}

fn nextFallbackProvider(available: []const Config.AiProvider, tried: *std.EnumSet(Config.AiProvider)) ?Config.AiProvider {
    for (available) |p| {
        if (tried.contains(p)) continue;
        tried.insert(p);
        return p;
    }
    return null;
}

fn shouldAdvanceFallback(is_cloud_quota: bool, probing_fallback: bool, got_response: bool) bool {
    return is_cloud_quota or (probing_fallback and !got_response);
}

fn restorePreFallback(self: *Agent) void {
    const p = self.persisted_selection orelse return;
    const ep = p.cloud_endpoint orelse return;
    const prev_name = if (self.credential) |c| @tagName(c.provider) else "fallback";
    var cred: settings.Credential = .{ .provider = p.provider, .key = .{ .lightpanda = ep } };
    const restored_client = self.newClient(&cred) catch return;
    const restored_model = self.allocator.dupe(u8, p.model) catch {
        restored_client.deinit(self.allocator);
        return;
    };
    if (self.ai_client) |client| client.deinit(self.allocator);
    if (self.credential) |*c| c.deinit(self.allocator);
    self.credential = cred;
    restored_client.setInterrupt(&self.http_interrupt);
    self.ai_client = restored_client;
    self.allocator.free(self.model);
    self.model = restored_model;
    self.effort = p.effort;
    self.clearResolvedCloudModel();
    self.model_completions = null;
    self.clearPersistedSelection();
    self.fallback_tried = .empty;
    self.terminal.printWarning("no fallback provider succeeded; returning to {s} ({s}).", .{ @tagName(p.provider), self.model });
    if (self.trace) |*t| t.fallback(prev_name, @tagName(p.provider), self.model, "all fallbacks failed");
}

fn nextFallbackCredential(self: *Agent, avail: []const Config.AiProvider) ?settings.Credential {
    if (self.fallback_source) |src| return src.next(src.context, &self.fallback_tried);
    while (nextFallbackProvider(avail, &self.fallback_tried)) |p| {
        const cred = (settings.credentialFor(self.allocator, null, p, self.model_base_url) catch continue) orelse continue;
        return cred;
    }
    return null;
}

/// Switch to the next configured non-Cloud provider for the rest of the
/// session without persisting it. `from_bad_fallback` formats the warning when
/// replacing a fallback candidate whose first request failed (e.g. HTTP 401).
fn tryNextFallback(self: *Agent, reason: []const u8, from_bad_fallback: bool) bool {
    const prev_name = if (self.credential) |c| @tagName(c.provider) else "fallback";
    var buf: settings.ProviderBuf = undefined;
    const avail: []const Config.AiProvider = if (self.fallback_source == null) settings.availableProviders(&buf, .lightpanda) else &.{};
    while (self.nextFallbackCredential(avail)) |cred_in| {
        var cred = cred_in;
        const p = cred.provider;
        self.activateCredential(cred, false) catch {
            cred.deinit(self.allocator);
            continue;
        };
        if (from_bad_fallback) {
            self.terminal.printWarning("{s} failed ({s}); trying {s} ({s}) for this session.", .{ prev_name, reason, @tagName(p), self.model });
        } else {
            self.terminal.printWarning("{s}; falling back to {s} ({s}) for this session.", .{ reason, @tagName(p), self.model });
        }
        if (self.trace) |*t| t.fallback(prev_name, @tagName(p), self.model, reason);
        return true;
    }
    return false;
}

/// Keep a subscription (bearer) token current before a model request: when the
/// active session's token is near expiry, re-import from the source and repoint
/// the client at the fresh token (`keySlice` readers see it automatically).
/// A no-op for API-key auth. Runs between turns on the single agent thread, so
/// the client is repointed before the next request borrows the token.
fn refreshAuthIfNeeded(self: *Agent) void {
    const cred = if (self.credential) |*c| c else return;
    if (cred.key != .session) return;
    const session = &cred.key.session;
    const refreshed = session.ensureFresh() catch |err| {
        self.terminal.printError("could not refresh the subscription token: {s}", .{@errorName(err)});
        return;
    };
    if (refreshed) if (self.ai_client) |client| client.setApiKey(session.tokens.access_token);
}

const PathAndMode = struct { path: []const u8, mode: save.Mode };

const SavedCall = struct {
    name: []const u8 = "",
    arguments: []const u8 = "{}",
    is_error: bool = false,
    selector: ?[]const u8 = null,
    replay_args: ?[]const u8 = null,
    /// The call took the page to its `url` (`CallOpts.moved`).
    moved: bool = false,
    /// Pinned prompt args as the call ran (conversation arena).
    args: ?std.json.Value = null,
    /// An `extract` that matched nothing, so its selectors are wrong for the page.
    no_data: bool = false,
};

/// Active `/click the sign in…`-style turn: one target call, read-only tools only.
const PromptTarget = struct {
    cmd: Command.Prompt,
    /// REPL line arena; outlives the turn.
    arena: std.mem.Allocator,
    done: bool = false,
    data: ?[]const u8 = null,
};

fn urlArg(args: ?std.json.Value) ?std.json.Value {
    const a = args orelse return null;
    if (a != .object) return null;
    const url = a.object.get("url") orelse return null;
    if (url != .string or url.string.len == 0) return null;
    return url;
}

/// A deep copy into `arena`: the model's args live in zenai's per-call arena,
/// freed before the turn records the call.
fn pinArgs(arena: std.mem.Allocator, args: ?std.json.Value, pinned: ?std.json.Value) error{OutOfMemory}!?std.json.Value {
    const p = pinned orelse return args;
    var obj: std.json.ObjectMap = if (args) |a| (if (a == .object) (try zenai.json.dupeValue(arena, a)).object else .empty) else .empty;
    var it = p.object.iterator();
    while (it.next()) |entry| try obj.put(arena, entry.key_ptr.*, entry.value_ptr.*);
    return .{ .object = obj };
}

/// User turn for a prompt command. Names pinned fields but not their values
/// (a `fill` value may be a literal secret).
fn promptCommandText(arena: std.mem.Allocator, p: Command.Prompt) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    const name = @tagName(p.tool);
    try w.print("Make exactly one successful `{s}` call for this request:\n\n{s}\n\n", .{ name, p.text });
    if (p.args) |args| {
        try w.writeAll("These fields are fixed and filled in for you, so leave them out:");
        var it = args.object.iterator();
        while (it.next()) |entry| try w.print(" `{s}`", .{entry.key_ptr.*});
        try w.writeAll(".\n");
    }
    try w.print("Inspect the current page with the read-only tools if you need to; do not navigate. Once `{s}` succeeds, reply in one short sentence.", .{name});
    return aw.written();
}

fn resolveSavePathAndMode(self: *Agent, arena: std.mem.Allocator, filename: ?[]const u8) ?PathAndMode {
    if (self.save_path) |saved| {
        if (filename) |name| {
            if (!std.mem.eql(u8, saved, name)) {
                self.terminal.printError("already saving to {s}; use /save without a filename to update it", .{saved});
                return null;
            }
        }
        // A repeat save reuses the destination without re-asking: revision
        // when a model can merge, plain append for the verbatim dump.
        return .{ .path = saved, .mode = if (self.ai_client != null) .update else .append };
    } else if (filename) |name| {
        const exists = save.fileExists(name) catch |err| {
            self.terminal.printError("failed to inspect {s}: {s}", .{ name, @errorName(err) });
            return null;
        };
        const mode = if (exists)
            self.promptSaveMode(name) orelse return null
        else
            .replace;
        return .{ .path = name, .mode = mode };
    } else {
        const path = save.randomFilename(arena) catch |err| {
            self.terminal.printError("failed to choose save filename: {s}", .{@errorName(err)});
            return null;
        };
        return .{ .path = path, .mode = .replace };
    }
}

fn handleSave(self: *Agent, arena: std.mem.Allocator, rest: []const u8) void {
    const parsed = save.parseCommand(arena, rest) catch |err| {
        const msg: []const u8 = switch (err) {
            error.UnterminatedQuote => "unterminated filename quote",
            error.EmptyFilename => "filename cannot be empty",
            error.OutOfMemory => "out of memory",
        };
        self.terminal.printError("{s}", .{msg});
        return;
    };

    if (self.ai_client != null) {
        self.synthesizeSave(arena, parsed.filename, parsed.prompt);
        return;
    }

    if (parsed.prompt != null) {
        self.terminal.printWarning("prompt ignored without an LLM; saving the recorded commands as-is", .{});
    }
    const resolved = self.resolveSavePathAndMode(arena, parsed.filename) orelse return;

    lp.script_file.write(resolved.path, self.save_buffer.bytes(), resolved.mode == .append) catch |err| {
        self.terminal.printError("failed to save {s}: {s}", .{ resolved.path, @errorName(err) });
        return;
    };

    self.rememberSavePath(resolved.path) catch |err| {
        self.terminal.printWarning("failed to remember save destination {s}: {s}", .{ resolved.path, @errorName(err) });
    };
    const saved_lines = self.save_buffer.lines;
    self.save_buffer.reset();
    self.terminal.printInfo("Saved {d} line(s) to {s}", .{ saved_lines, resolved.path });
}

fn promptSaveMode(self: *Agent, path: []const u8) ?save.Mode {
    var header_buf: [256]u8 = undefined;
    const header = std.mem.print(&header_buf, "{s} already exists. Pick save mode:", .{path}) catch
        "File already exists. Pick save mode:";
    const with_llm = self.ai_client != null;
    const modes: []const save.Mode = if (with_llm)
        &.{ .update, .append, .replace }
    else
        &.{ .append, .replace };
    const labels: []const [:0]const u8 = if (with_llm)
        &.{
            "update — revise the saved script with this session's actions and the prompt",
            "append — keep the file as-is and add the new script at the end",
            "replace — discard the file and write a fresh script",
        }
    else
        &.{
            "append — add the recorded commands at the end",
            "replace — overwrite with the recorded commands",
        };
    const idx = picker.promptNumberedChoice(header, labels, 0) catch {
        self.terminal.printInfo("Save cancelled.", .{});
        return null;
    };
    return modes[idx];
}

fn failSave(self: *Agent, reason: []const u8) void {
    self.terminal.printError("save failed: {s}", .{reason});
}

/// Roll the in-flight save turn back out of the conversation, then report the
/// failure — so a doomed `/save` synthesis never leaks its messages into history.
fn abortSave(self: *Agent, baseline: usize, reason: []const u8) void {
    self.conversation.rollback(baseline);
    self.failSave(reason);
}

/// Save synthesis warrants more reasoning than a normal turn. `.null` and
/// `.none` are kept as chosen.
fn bumpedEffort(effort: Config.Effort) Config.Effort {
    return switch (effort) {
        .null => .null,
        .none => .none,
        .minimal => .low,
        .low => .medium,
        .medium => .high,
        .high, .xhigh => .xhigh,
    };
}

/// LLM-synthesized `/save`: hand the model the builtin catalog, the full
/// conversation, and the deterministic record of what ran, then write the
/// idiomatic script it returns.
fn synthesizeSave(self: *Agent, arena: std.mem.Allocator, filename: ?[]const u8, prompt: ?[]const u8) void {
    // With nothing recorded and no prompt, a re-synthesis has nothing to act
    // on — it would just re-roll the previous output.
    if (self.save_buffer.bytes().len == 0 and prompt == null) {
        if (self.save_path) |saved| {
            self.terminal.printWarning("nothing ran since the last save; run more commands or give a prompt to revise {s}, e.g. /save <what to change>", .{saved});
        } else {
            self.terminal.printWarning("nothing to save yet; run some commands or give a prompt, e.g. /save <what the script should do>", .{});
        }
        return;
    }

    const resolved = self.resolveSavePathAndMode(arena, filename) orelse return;
    self.synthesizeSaveTo(arena, resolved.path, resolved.mode, prompt, .none);
}

/// One-shot `--task ... --save`: overwrites the destination without the REPL's
/// interactive file-exists prompt. The task doubles as the synthesis prompt so
/// the empty-buffer guard in `synthesizeSaveTo` never trips.
fn saveOneShot(self: *Agent) void {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const path = save.ensureJsExtension(arena.allocator(), self.one_shot_save.?) catch self.one_shot_save.?;
    self.synthesizeSaveTo(arena.allocator(), path, .replace, self.one_shot_task.?, .replay);
}

const SaveCheck = enum { none, replay };

/// LLM synthesis + write for an already-resolved destination. Shared by the
/// interactive `/save` and one-shot `--save`.
fn synthesizeSaveTo(self: *Agent, arena: std.mem.Allocator, path: []const u8, mode: save.Mode, prompt: ?[]const u8, check: SaveCheck) void {
    self.refreshAuthIfNeeded();

    // Only update feeds the saved script back to the model; append stays
    // blind — the script is synthesized from this session alone and written
    // after the existing content.
    const previous_script: ?[]const u8 = if (mode == .update)
        save.readScript(arena, path) catch |err| {
            self.terminal.printError("failed to read {s}: {s}", .{ path, @errorName(err) });
            return;
        }
    else
        null;

    self.conversation.ensureSystemPrompt() catch return self.failSave("out of memory");

    // Swap the dedicated save_system_prompt in as the system prompt for this one turn;
    // regular turns keep the driver prompt. (`messages[0]` is the system
    // message — rollback and prune never touch it.)
    const plain_system = self.conversation.messages.items[0].content;
    self.conversation.messages.items[0].content = savePrompt(previous_script != null);
    defer self.conversation.messages.items[0].content = plain_system;

    const ma = self.conversation.arena.allocator();
    const baseline = self.conversation.messages.items.len;

    const user_msg = self.buildSaveSynthesisMessage(ma, path, previous_script, prompt) catch return self.failSave("out of memory");
    self.conversation.messages.append(self.allocator, .{ .role = .user, .content = user_msg }) catch return self.failSave("out of memory");

    self.trace_phase = "save";
    defer self.trace_phase = "turn";
    var script = switch (self.synthesizeScript(arena, .blind)) {
        .script => |s| s,
        .cancelled => return self.resetAfterCancel(baseline),
        .failed => |reason| return self.abortSave(baseline, reason),
    };
    if (check == .replay) {
        script = self.replayAndRepair(arena, script) orelse return self.resetAfterCancel(baseline);
    }

    // The save turn is a meta-action; keep it out of the ongoing conversation.
    self.conversation.rollback(baseline);

    lp.script_file.write(path, script, mode == .append) catch |err| {
        self.terminal.printError("failed to save {s}: {s}", .{ path, @errorName(err) });
        return;
    };

    self.rememberSavePath(path) catch |err| {
        self.terminal.printWarning("failed to remember save destination {s}: {s}", .{ path, @errorName(err) });
    };
    self.save_buffer.reset();
    self.terminal.printInfo("Saved synthesized script to {s}", .{path});
}

const Synthesis = union(enum) {
    /// In the command arena, so it outlives the conversation rollback.
    script: []const u8,
    cancelled,
    failed: []const u8,
};

const SynthesisMode = enum {
    blind,
    /// A few turns with the read-only tools, to check selectors on the page.
    inspect,
};

const max_repair_turns = 8;

/// The model's reply stays in the conversation, so a repair turn can follow it.
fn synthesizeScript(self: *Agent, arena: std.mem.Allocator, mode: SynthesisMode) Synthesis {
    const inspect = mode == .inspect;
    self.save_repair = inspect;
    defer self.save_repair = false;
    self.http_interrupt.reset();
    self.terminal.spinner.start();
    var result = self.runModelCall(.{
        // The full list, as in a prompt turn; `toolOutcome` refuses the rest.
        .tools = if (inspect) globalTools() else &.{},
        .max_turns = if (inspect) max_repair_turns else 1,
        .max_tokens = 8192,
        .tool_choice = if (inspect) .auto else .none,
        .temperature = self.temperature,
        .cancel = .{ .context = @ptrCast(self), .checkFn = checkCancel },
        .before_request = .{ .context = @ptrCast(self), .callFn = beforeRequest },
        .after_response = .{ .context = @ptrCast(self), .callFn = afterResponse },
    }, .bumped) catch |err| {
        self.terminal.spinner.cancel();
        if (self.cancel_requested.load(.acquire)) return .cancelled;
        log.err(.app, "AI save synthesis error", .{ .err = err });
        return .{ .failed = self.api_error_detail orelse @errorName(err) };
    };
    self.terminal.spinner.stop();
    defer result.deinit();

    if (result.cancelled) return .cancelled;

    // `extractCodeBlock` accepts an unclosed block, so a truncated script is
    // indistinguishable from a complete one once it is on disk.
    if (result.finish_reason == .max_tokens) return .{ .failed = "the model ran out of output tokens mid-script" };

    const raw = result.text orelse return .{ .failed = "the model returned no script" };

    // `result.text` lives in the conversation arena, freed by the rollback;
    // copy into the command arena first (scrubbing may return its input as-is).
    // A model may explain itself before the script, after tool calls above all.
    const code = save.extractCodeBlock(raw);
    const owned = arena.dupe(u8, code) catch return .{ .failed = "out of memory" };
    const script = browser_tools.reverseSubstituteEnvVars(arena, owned) catch return .{ .failed = "out of memory" };
    return .{ .script = script };
}

const max_replay_feedback_bytes = 4096;
const replay_timeout_ms = 60_000;

/// Replays a synthesized script once with no model; when the replay fails or
/// returns nothing, the model gets one turn to fix it on the page the replay
/// ended on. A fix is kept only when its own replay passes. A script that
/// acts on a page is written unchecked rather than replayed. Null when the
/// user cancelled.
fn replayAndRepair(self: *Agent, arena: std.mem.Allocator, script: []const u8) ?[]const u8 {
    if (!readsOnly(script)) return script;
    const session = self.ts.session;
    const before = browser_tools.pageIds(arena, session) catch return script;
    defer browser_tools.closePagesOpenedSince(arena, session, &self.ts.registry, before);

    const replay = self.replayScript(arena, script);
    const problem = switch (replay) {
        .ok => return script,
        .unchecked => |reason| {
            self.terminal.printWarning("can't replay the script ({s}); saving it unchecked", .{reason});
            return script;
        },
        .cancelled => return null,
        .failed, .empty => |p| p,
    };
    const empty = replay == .empty;
    self.terminal.printWarning("the script's replay {s}; asking the model to check it", .{firstLine(problem)});

    const diagnosis: []const u8 = if (empty)
        "An empty result is right when the page holds nothing that matches, as when the run above found nothing either: then reply with the script unchanged. Otherwise the script reads the page wrong"
    else
        "The run above found the answer, so the script reads the page wrong";
    const last_page = browser_tools.lastPageOpenedSince(session, before);
    const page_note: []const u8 = if (last_page != null)
        "The page the replay ended on is open, as it is now. It kept loading after the script read it, so if it holds what the script missed, make the script wait for it (goto with waitUntil: \"networkidle\", or waitForSelector)"
    else
        "The replay opened no page; the browser holds the page this session last loaded";
    const feedback = self.conversation.arena.allocator().print(
        \\I replayed that script once with no model, in this browser session (its
        \\cookies and storage carry over), and it {s}
        \\
        \\{s}. {s}.
        \\Read it with the read-only tools and try your extract schema on it before
        \\you answer. Check each selector and each filter against what the page
        \\actually holds, not against what it usually looks like. Then reply with the
        \\script in full, with the same output rules: the script alone, no
        \\explanation.
    , .{ problem, diagnosis, page_note }) catch return script;
    self.conversation.messages.append(self.allocator, .{ .role = .user, .content = feedback }) catch return script;

    // The repair's tool calls read the replay's page, not `pages[0]`.
    session.setToolFrameOverride(last_page);
    const repair = self.synthesizeScript(arena, .inspect);
    session.setToolFrameOverride(null);
    const fixed = switch (repair) {
        .script => |s| s,
        .cancelled => return null,
        .failed => |reason| {
            self.terminal.printWarning("the fix failed ({s}); keeping the first script", .{reason});
            return script;
        },
    };
    const ws = &std.ascii.whitespace;
    if (empty and std.mem.eql(u8, std.mem.trim(u8, fixed, ws), std.mem.trim(u8, script, ws))) {
        self.terminal.printInfo("the model kept the script: the empty result is the answer", .{});
        return script;
    }
    if (!readsOnly(fixed)) {
        self.terminal.printWarning("the fix acts on a page, so it can't be checked; keeping the first script", .{});
        return script;
    }
    switch (self.replayScript(arena, fixed)) {
        .ok => return fixed,
        .cancelled => return null,
        .unchecked => |reason| {
            self.terminal.printWarning("can't replay the fixed script ({s}); keeping the first script", .{reason});
            return script;
        },
        .failed, .empty => |p| {
            self.terminal.printWarning("the fixed script's replay {s}; keeping the first script", .{firstLine(p)});
            return script;
        },
    }
}

/// Whether the script calls no tool `BrowserTool.replaySafe` rules out. A
/// script that fails before its first act would otherwise be "repaired"; the
/// read-only Runtime still refuses any act this text match misses.
fn readsOnly(script: []const u8) bool {
    inline for (comptime std.enums.values(BrowserTool)) |tool| {
        if (comptime !tool.replaySafe()) {
            if (std.mem.find(u8, script, "." ++ @tagName(tool) ++ "(") != null) return false;
        }
    }
    return true;
}

fn firstLine(text: []const u8) []const u8 {
    return text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len];
}

const Replay = union(enum) {
    ok,
    /// Why the replay couldn't run: the script acts on a page, or the
    /// runtime couldn't start.
    unchecked: []const u8,
    cancelled,
    /// Completes "it …" in a sentence, then the script's console output.
    failed: []const u8,
    /// Same, for a run that returned an empty value, which may be the answer.
    empty: []const u8,
};

fn replayScript(self: *Agent, arena: std.mem.Allocator, script: []const u8) Replay {
    const runtime = self.beginScriptRuntime() catch |err| return .{ .unchecked = @errorName(err) };
    defer self.endScriptRuntime(runtime);

    runtime.timeout_ms = replay_timeout_ms;
    runtime.read_only = true;

    self.terminal.beginTool("replay", "saved script");
    // Captured, which keeps the replay's output off stdout.
    const captured = runtime.runCaptured(arena, script, "replay", max_replay_feedback_bytes);
    self.terminal.endTool();
    if (self.cancel_requested.load(.acquire)) return .cancelled;
    if (runtime.refused) |tool| return .{ .unchecked = arena.print("it calls {s}", .{@tagName(tool)}) catch "it acts on a page" };

    const done = captured catch |err| return .{ .failed = arena.print("failed: {s}", .{@errorName(err)}) catch "failed" };
    const output = std.mem.trim(u8, done.returned, &std.ascii.whitespace);
    const logged = std.mem.trim(u8, done.console, &std.ascii.whitespace);
    const empty = !done.timed_out and done.message == null and browser_tools.isEmptyJson(arena, output);
    const verdict: []const u8 = if (done.timed_out)
        arena.print("timed out after {d} s.", .{replay_timeout_ms / 1000}) catch "timed out."
    else if (done.message) |m|
        arena.print("failed: {s}", .{m}) catch "failed."
    else if (empty)
        arena.print("returned an empty result: {s}", .{output[0..@min(output.len, max_replay_feedback_bytes)]}) catch "returned an empty result."
    else
        return .ok;
    const problem = if (logged.len == 0) verdict else arena.print("{s}\n\nIts console output:\n{s}", .{ verdict, logged }) catch verdict;
    return if (empty) .{ .empty = problem } else .{ .failed = problem };
}

/// Persist `path` as the destination reused by a subsequent bare `/save`.
fn rememberSavePath(self: *Agent, path: []const u8) !void {
    if (self.save_path) |old| {
        if (std.mem.eql(u8, old, path)) return;
    }
    const dup = try self.allocator.dupe(u8, path);
    if (self.save_path) |old| self.allocator.free(old);
    self.save_path = dup;
}

fn buildSaveSynthesisMessage(self: *Agent, arena: std.mem.Allocator, path: []const u8, previous_script: ?[]const u8, prompt: ?[]const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    if (previous_script) |script| {
        try w.print("\nThe previously saved script in {s}, the base you are revising:\n", .{path});
        try w.writeAll(script);
    }
    const recorded = self.save_buffer.bytes();
    if (recorded.len > 0) {
        const since: []const u8 = if (previous_script != null) " since the last save" else " this session";
        try w.print("\nCommands and JS that actually ran{s}:\n", .{since});
        try w.writeAll(recorded);
    }
    if (prompt) |p| {
        try w.writeAll("\nThe user's instruction for this script:\n");
        try w.writeAll(p);
    }
    return out.written();
}

fn logSaveBufferError(self: *Agent, err: anyerror) void {
    self.terminal.printError("save buffer disabled: {s}", .{@errorName(err)});
}

/// The args a replay should use: the call's own, with any locators the tool
/// resolved for itself merged over them, and an ephemeral `backendNodeId`
/// swapped for the selector the tool layer resolved. A decision the tool made
/// by asking a model — which control dismisses a banner, which field takes the
/// password — is written into the script this way, so the script repeats the
/// act instead of paying to decide it again.
fn replayArgs(arena: std.mem.Allocator, args: ?std.json.Value, saved: SavedCall) ?std.json.Value {
    return withSelector(arena, withResolved(arena, args, saved.replay_args), saved.selector);
}

/// `resolved` (a JSON object) put over `args`. Merged, not substituted: the
/// call's own arguments include the `$LP_*` placeholders, which must stay
/// placeholders in a recording.
fn withResolved(arena: std.mem.Allocator, args: ?std.json.Value, resolved: ?[]const u8) ?std.json.Value {
    const json = resolved orelse return args;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch return args;
    if (parsed != .object) return args;

    var merged: std.json.ObjectMap = blk: {
        const original = args orelse break :blk .empty;
        if (original != .object) return args;
        break :blk original.object.clone(arena) catch return args;
    };
    var it = parsed.object.iterator();
    while (it.next()) |entry| {
        merged.put(arena, entry.key_ptr.*, entry.value_ptr.*) catch return args;
    }
    return .{ .object = merged };
}

/// Swap a call's ephemeral `backendNodeId` for the selector the tool layer
/// resolved, so the call can be replayed.
fn withSelector(arena: std.mem.Allocator, args: ?std.json.Value, selector: ?[]const u8) ?std.json.Value {
    const sel = selector orelse return args;
    const original = args orelse return args;
    if (original != .object) return args;
    if (!original.object.contains("backendNodeId")) return args;

    var rewritten = original.object.clone(arena) catch return args;
    _ = rewritten.swapRemove("backendNodeId");
    rewritten.put(arena, "selector", .{ .string = sel }) catch return args;
    return .{ .object = rewritten };
}

fn recordSaveCommand(self: *Agent, cmd: Command, moved: bool) void {
    self.save_buffer.record(cmd, moved) catch |err| self.logSaveBufferError(err);
}

/// Synthesize the `goto` a navigating read tool performed (`markdown {url}`, …)
/// so `/save` can replay it; null when it didn't move the page. The result borrows
/// `args`/`arena` — record it before either is freed.
fn navigationGoto(arena: std.mem.Allocator, tool: BrowserTool, args: ?std.json.Value, moved: bool) ?Command {
    if (!moved or !tool.navigatesToUrl()) return null;
    const url = urlArg(args) orelse return null;
    var obj: std.json.ObjectMap = .empty;
    obj.put(arena, "url", url) catch return null;
    if (args.?.object.get("timeout")) |t| obj.put(arena, "timeout", t) catch return null;
    return Command.fromToolCall(.goto, .{ .object = obj });
}

const SaveOpts = struct {
    /// False for a call the script leaves out: it failed, or a later `extract`
    /// answered instead. Later calls still ran on the page it opened.
    keep: bool,
    moved: bool,
};

/// What `/save` records for a call: the call itself when it is kept and
/// recorded, else the `goto` it performed. Null when there is nothing to replay.
fn saveCommand(arena: std.mem.Allocator, tool: BrowserTool, args: ?std.json.Value, opts: SaveOpts) ?Command {
    const cmd = Command.fromToolCall(tool, args);
    if (opts.keep and cmd.isRecorded()) return cmd;
    return navigationGoto(arena, tool, args, opts.moved);
}

fn recordSaveComment(self: *Agent, comment: []const u8) void {
    self.save_buffer.recordComment(comment) catch |err| self.logSaveBufferError(err);
}

fn recordSaveRaw(self: *Agent, line: []const u8) void {
    self.save_buffer.recordRaw(line) catch |err| self.logSaveBufferError(err);
}

fn printSlashHelp(self: *Agent, arena: std.mem.Allocator, target: []const u8) void {
    if (target.len == 0) {
        const all = Schema.all();
        const browser = arena.alloc(SlashCommand.Help, all.len) catch return;
        for (all, browser) |*s, *e| e.* = .{ .name = s.tool_name, .description = s.summary };
        self.terminal.printHelpSection("Browser commands:", browser);

        if (self.ai_client != null) {
            const llm = arena.alloc(SlashCommand.Help, SlashCommand.llm_commands.len) catch return;
            @memcpy(llm, &SlashCommand.llm_commands);
            self.terminal.printHelpSection("\nLLM commands:", llm);
        }

        const meta = arena.alloc(SlashCommand.Help, SlashCommand.meta_commands.len) catch return;
        for (SlashCommand.meta_commands, meta) |m, *e| e.* = .{ .name = m.name, .description = m.description };
        self.terminal.printHelpSection("\nMeta commands:", meta);
        return;
    }
    if (SlashCommand.findMeta(target)) |meta| {
        switch (meta.tag) {
            .help => self.terminal.printInfo("/help [name] — show help for a command, or list all when [name] is omitted", .{}),
            .quit => self.terminal.printInfo("/quit — exit the REPL", .{}),
            .verbosity => self.terminal.printInfo(
                "/verbosity " ++ Config.tagHint(Config.AgentVerbosity) ++ " — set REPL agent verbosity (currently: {s}). Bare /verbosity prints the level.",
                .{@tagName(self.terminal.verbosity)},
            ),
            .effort => self.terminal.printInfo(
                "/effort " ++ Config.tagHint(Config.Effort) ++ " — set per-turn reasoning effort (currently: {s}); saved to {s}. Bare /effort prints the level.",
                .{ @tagName(self.effort), settings.remembered_path },
            ),
            .stream => self.terminal.printInfo(
                "/stream [on|off] — stream assistant text as it's generated (currently: {s}); saved to {s}. Bare /stream prints the state.",
                .{ if (self.stream_enabled) "on" else "off", settings.remembered_path },
            ),
            .usage => self.terminal.printInfo(
                "/usage — show cumulative token usage and cache hit rate for this session",
                .{},
            ),
            .clear => self.terminal.printInfo(
                "/clear — forget the conversation (history, usage, recorded actions, node IDs); keeps the loaded page and cookies",
                .{},
            ),
            .reset => self.terminal.printInfo(
                "/reset — full reset: everything /clear does plus a new browser session, dropping the page, cookies, storage, and history",
                .{},
            ),
            .save => self.terminal.printInfo(
                "/save [filename.js] [prompt] — save the session to [filename.js] (a random session-*.js if omitted). With an LLM, synthesizes an idiomatic script from the session and the optional prompt, and a repeat /save with a prompt revises the saved script; with --no-llm, dumps the recorded actions verbatim.",
                .{},
            ),
            .load => self.terminal.printInfo(
                "/load <path> — read a script from disk and run it against the current session; Tab completes file paths",
                .{},
            ),
            .model => self.terminal.printInfo(
                "/model [name] — change the model; Tab completes the provider's models, bare /model shows the current one",
                .{},
            ),
            .provider => self.terminal.printInfo(
                "/provider [name|null] — change the provider, or 'null' to disable the LLM (persisted, so the next launch starts in basic mode); Tab completes detected providers, bare /provider shows the current one",
                .{},
            ),
            .searchEngine => self.terminal.printInfo(
                "/searchEngine " ++ Config.tagHint(browser_tools.search.Engine) ++ " — set the web search engine behind the search tool (currently: {s}); saved to {s}. 'auto' " ++ browser_tools.search.cascade_prose ++ "; an explicit engine is used alone. Bare /searchEngine prints the engine.",
                .{ @tagName(browser_tools.search.engine), settings.remembered_path },
            ),
        }
        return;
    }
    if (self.ai_client != null) {
        for (SlashCommand.llm_commands) |row| {
            if (std.ascii.eqlIgnoreCase(row.name, target)) {
                self.terminal.printInfo("/{s} — {s}", .{ row.name, row.description });
                return;
            }
        }
    }
    const tool_schema = Schema.findByName(target) orelse {
        if (SlashCommand.closestCommand(target)) |near| {
            self.terminal.printError("unknown command: {s}. Did you mean " ++ Terminal.highlightCmd("/help {s}") ++ "?", .{ target, near });
        } else {
            self.terminal.printError("unknown command: {s}", .{target});
        }
        return;
    };
    self.terminal.printInfo("/{s} — {s}", .{ tool_schema.tool_name, tool_schema.description });
    if (tool_schema.tool == .login) self.terminal.printInfo("{s}", .{Command.bare_login_help});
}

fn runCommand(self: *Agent, arena: std.mem.Allocator, tc: Command.ToolCall, moved: *bool) browser_tools.ToolResult {
    // The terminal can't show an image, but the conversation can.
    return browser_tools.call(arena, self.ts.session, &self.ts.registry, tc.name(), tc.args, .{ .inline_image = self.ai_client != null, .record = true, .moved = moved, .nav_note = true, .page_tools_seen = &self.ts.page_tools_seen, .tree_seen = &self.ts.tree_seen, .source = .user }) catch |err| .{
        .text = switch (err) {
            error.OutOfMemory => "out of memory",
            error.FrameNotLoaded => "no page loaded — run /goto <url> first",
            else => arena.print("{s} failed: {s}", .{ tc.name(), browser_tools.errorMessage(err) }) catch "tool failed",
        },
        .is_error = true,
    };
}

/// Data output (/extract, /evaluate, /markdown, /tree, …) → plain stdout on
/// success so a caller can pipe it. Everything else routes through
/// `printToolOutcome`, which lays down the green ● / red ● dot shared with the
/// LLM tool-call path.
fn printCommandResult(self: *Agent, tc: Command.ToolCall, result: browser_tools.ToolResult) void {
    if (tc.tool.producesData() and !result.is_error) {
        self.printData(tc.tool, result.text);
        return;
    }
    self.terminal.printToolOutcome(tc.name(), result.text, result.is_error);
}

/// Only `markdown` is rendered as markdown; the rest is JSON (re-indented
/// here, MCP keeps renderJson's compact form) or verbatim text.
fn printData(self: *Agent, tool: browser_tools.Tool, text: []const u8) void {
    if (tool == .markdown) return self.terminal.printMarkdown(text);
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    self.terminal.printPlain(Terminal.reindentJson(arena.allocator(), text) orelse text);
}

/// Tracks whether a `/load`-run script emitted any `console.*` output, deciding
/// how `runScript` ends: one that printed nothing freezes the spinner into a
/// `/goto`-style bullet; one that printed leaves its output as the result.
const ScriptOutput = struct {
    terminal: *Terminal,
    emitted: bool = false,

    /// `Runtime.ConsoleObserver` callback: on the first line, clear the live
    /// spinner so output starts clean instead of colliding with the indicator.
    fn observe(context: *anyopaque, _: ScriptRuntime.ConsoleMethod, _: []const u8) void {
        const self: *ScriptOutput = @ptrCast(@alignCast(context));
        if (self.emitted) return;
        self.emitted = true;
        self.terminal.endTool();
    }
};

/// `lightpanda run -` reads the script from stdin.
const stdin_script_path = "-";

fn runScript(self: *Agent, path: []const u8) bool {
    var script_arena: std.heap.ArenaAllocator = .init(self.allocator);
    defer script_arena.deinit();

    const from_stdin = std.mem.eql(u8, path, stdin_script_path);
    const name = if (from_stdin) "<stdin>" else path;
    const content = readScriptSource(script_arena.allocator(), path, from_stdin) catch |err| {
        self.terminal.printError("Failed to read script '{s}': {s}", .{ name, @errorName(err) });
        return false;
    };

    const runtime = self.beginScriptRuntime() catch |err| {
        self.terminal.printError("Failed to initialize script runtime: {s}", .{@errorName(err)});
        return false;
    };
    defer self.endScriptRuntime(runtime);

    var output: ScriptOutput = .{ .terminal = &self.terminal };
    runtime.console_observer = .{ .context = @ptrCast(&output), .notify = ScriptOutput.observe };
    self.terminal.beginTool("script", name);
    const result = runtime.runSource(content, name);
    self.terminal.endTool();

    if (result catch |err| {
        self.terminal.printError("Script failed: {s}", .{@errorName(err)});
        return false;
    }) |message| {
        self.terminal.printError("{s}", .{message});
        return false;
    }

    // A script that printed nothing leaves no trace, so freeze the spinner into
    // a green bullet (like /goto); one that printed already showed its result.
    if (!output.emitted) self.terminal.printScriptDone("script", name);
    return true;
}

/// A script runtime on the agent's session, registered so Ctrl-C cancels it.
fn beginScriptRuntime(self: *Agent) !*ScriptRuntime {
    const runtime = try ScriptRuntime.init(self.allocator, self.ts.browser.app, self.ts.session, &self.ts.registry);
    self.script_runtime_mutex.lockUncancelable(lp.io);
    self.active_script_runtime = runtime;
    self.script_runtime_mutex.unlock(lp.io);
    return runtime;
}

fn endScriptRuntime(self: *Agent, runtime: *ScriptRuntime) void {
    self.script_runtime_mutex.lockUncancelable(lp.io);
    self.active_script_runtime = null;
    self.script_runtime_mutex.unlock(lp.io);
    self.ts.browser.env.cancelTerminate();
    self.cancel_requested.store(false, .release);
    runtime.deinit();
}

fn readScriptSource(allocator: std.mem.Allocator, path: []const u8, from_stdin: bool) ![]u8 {
    if (!from_stdin) {
        return lp.script_file.read(allocator, path);
    }
    var buf: [64 * 1024]u8 = undefined;
    var stdin = std.Io.File.stdin().readerStreaming(lp.io, &buf);
    return stdin.interface.allocRemaining(allocator, .limited(lp.script_file.max_bytes));
}

/// Mirror a user-typed slash command into `self.conversation.messages` as if the
/// LLM had called the tool itself, so the next natural-language turn sees the
/// same conversation shape either way.
fn recordSlashToolCall(
    self: *Agent,
    user_input: []const u8,
    tool_name: []const u8,
    args: ?std.json.Value,
    result: browser_tools.ToolResult,
) !void {
    if (self.ai_client == null) return;
    try self.conversation.ensureSystemPrompt();

    const ma = self.conversation.arena.allocator();
    self.synthetic_tool_call_id += 1;

    const user_content = try ma.dupe(u8, user_input);

    const tool_calls = try ma.alloc(zenai.provider.ToolCall, 1);
    tool_calls[0] = .{
        .id = try ma.print("lp-slash-{d}", .{self.synthetic_tool_call_id}),
        .name = try ma.dupe(u8, tool_name),
        .arguments = if (args) |v| try zenai.json.valueToString(ma, v) else "{}",
    };

    // capToolOutput returns its input unchanged under the cap; dupe so content
    // doesn't alias the caller's per-iteration arena.
    const formatted = try formatToolContent(ma, tool_name, result);
    const content = if (formatted.ptr == result.text.ptr) try ma.dupe(u8, formatted) else formatted;

    const tool_results = try ma.alloc(zenai.provider.ToolResult, 1);
    tool_results[0] = .{
        .id = try ma.dupe(u8, tool_calls[0].id),
        .name = try ma.dupe(u8, tool_calls[0].name),
        .content = content,
        .parts = if (result.image) |image| try imageParts(ma, content, &image) else null,
        .is_error = result.is_error,
    };

    const baseline = self.conversation.messages.items.len;
    errdefer self.conversation.messages.shrinkRetainingCapacity(baseline);
    // User turn before the assistant tool_call satisfies Gemini's rule
    // that a function call must follow a user or function-response turn.
    try self.conversation.messages.append(self.allocator, .{
        .role = .user,
        .content = user_content,
    });
    try self.conversation.messages.append(self.allocator, .{
        .role = .assistant,
        .tool_calls = tool_calls,
    });
    try self.conversation.messages.append(self.allocator, .{
        .role = .tool,
        .tool_results = tool_results,
    });
}

/// Format the client's last failure into `api_error_buf`: HTTP status+message,
/// or the raw error name when there's no status (transport/parse failures).
fn formatApiError(self: *Agent, client: zenai.provider.Client, err: anyerror) []const u8 {
    if (lp.Cloud.describeError(&self.api_error_buf, client.lastHeaders())) |m| return m;
    const e = client.lastError();
    const status = e.status orelse return @errorName(err);
    const owned_key = if (self.credential) |c| c.key == .owned else false;
    const hint = if (status == 401 and client == .vertex)
        if (owned_key)
            " (Vertex token may have expired; run /provider vertex to refresh)"
        else
            " (Vertex express mode needs an express API key — a Gemini Developer key won't work)"
    else
        "";
    if (e.message) |m| {
        if (std.mem.print(&self.api_error_buf, "HTTP {d} — {s}{s}", .{ status, m, hint })) |s| return s else |_| {}
    }
    return std.mem.print(&self.api_error_buf, "HTTP {d}{s}", .{ status, hint }) catch @errorName(err);
}

const EffortMode = enum { current, synthesis, bumped };

fn effortFor(self: *const Agent, mode: EffortMode) ?zenai.provider.Effort {
    return switch (mode) {
        // Per-turn reasoning budget; resolved from --effort / .lp-agent.zon /
        // mode default, adjustable at runtime via /effort. Ignored by
        // non-thinking models.
        .current => self.effort.level(),
        // .low caps thinking so reasoning models still emit an answer;
        // `.null` and `.none` are kept as chosen.
        .synthesis => switch (self.effort) {
            .null => null,
            .none => .none,
            else => .low,
        },
        .bumped => bumpedEffort(self.effort).level(),
    };
}

/// Assign matching non-empty IDs to assistant tool calls and adjacent tool
/// results that lack them (Gemini allows empty IDs; Anthropic/OpenAI reject them).
fn ensureToolCallIds(arena: std.mem.Allocator, messages: []zenai.provider.Message, next_id: *u32) !void {
    for (messages, 0..) |*msg, i| {
        if (msg.role != .assistant) continue;
        const calls = msg.tool_calls orelse continue;
        var has_empty = false;
        for (calls) |tc| {
            if (tc.id.len == 0) {
                has_empty = true;
                break;
            }
        }
        if (!has_empty) continue;

        const new_calls = try arena.dupe(zenai.provider.ToolCall, calls);
        const tool_msg: ?*zenai.provider.Message = if (i + 1 < messages.len and messages[i + 1].role == .tool) &messages[i + 1] else null;
        const new_results = if (tool_msg) |tm|
            if (tm.tool_results) |res| try arena.dupe(zenai.provider.ToolResult, res) else null
        else
            null;

        for (new_calls, 0..) |*tc, j| {
            if (tc.id.len != 0) continue;
            next_id.* += 1;
            const id = try arena.print("lp-fb-{d}", .{next_id.*});
            tc.id = id;
            if (new_results) |res| {
                if (j < res.len and res[j].id.len == 0) res[j].id = id;
            }
        }
        msg.tool_calls = new_calls;
        if (tool_msg) |tm| {
            if (new_results) |res| tm.tool_results = res;
        }
    }
}

/// Run `ModelCall.run` against the conversation, continuing in place on the next
/// configured provider when Lightpanda Cloud hits quota/capacity or a fallback
/// candidate fails before returning a response (e.g. a stale 401 key).
fn runModelCall(self: *Agent, config: zenai.provider.Client.RunToolsConfig, effort_mode: EffortMode) zenai.provider.Client.Error!zenai.provider.Client.RunToolsResult {
    var probing_fallback = false;
    while (true) {
        const provider_client = self.ai_client orelse return error.ApiError;
        self.refreshAuthIfNeeded();
        self.call_got_response = false;
        var attempt_cfg = config;
        attempt_cfg.effort = self.effortFor(effort_mode);
        const res = ModelCall.run(
            self.ts.session,
            provider_client,
            self.model,
            &self.conversation.messages,
            self.allocator,
            self.conversation.arena.allocator(),
            .{ .context = @ptrCast(self), .callFn = handleToolCall },
            attempt_cfg,
        ) catch |err| {
            self.endStreamedText();
            if (self.cancel_requested.load(.acquire)) return err;
            const is_cloud_quota = if (self.credential) |c|
                c.provider == .lightpanda and lp.Cloud.isQuotaExceeded(provider_client.lastHeaders())
            else
                false;
            self.api_error_detail = self.formatApiError(provider_client, err);
            if (shouldAdvanceFallback(is_cloud_quota, probing_fallback, self.call_got_response)) {
                if (self.tryNextFallback(self.api_error_detail orelse @errorName(err), !is_cloud_quota)) {
                    ensureToolCallIds(self.conversation.arena.allocator(), self.conversation.messages.items, &self.fallback_tool_call_id) catch {};
                    probing_fallback = true;
                    continue;
                }
                if (probing_fallback) {
                    self.restorePreFallback();
                } else {
                    self.fallback_tried = .empty;
                }
            }
            return err;
        };
        self.api_error_detail = null;
        return res;
    }
}

/// Returned text lives in `conversation.arena`, valid only until the next prune.
/// Caller must call `conversation.prune()` after consuming it — pruning earlier
/// frees the arena the slice points into. `null` means the model emitted nothing
/// even after the synthesis turn.
fn processUserMessage(self: *Agent, input: TurnInput) !?[]const u8 {
    const ma = self.conversation.arena.allocator();
    self.api_error_detail = null;
    self.streamed_text = false;
    // Defensive: if an exit path ever missed `endStreamedText`, a stale-true
    // `stream_active` would skip the spinner pause on the next turn's first
    // delta and let frames interleave with the text. Reset it at the source.
    self.stream_active = false;
    self.http_interrupt.reset();

    try self.conversation.ensureSystemPrompt();

    // Attachments only ride on the first user turn (just after the system prompt).
    const turn_attachments: ?[]const []const u8 =
        if (self.conversation.messages.items.len == 1) input.attachments else null;

    // Roll-back baseline: on API failure the failed user turn would otherwise
    // stay in history and replay on the next attempt.
    const msg_baseline = self.conversation.messages.items.len;

    if (turn_attachments) |paths| {
        const parts = try self.buildUserMessageParts(ma, input.prompt, paths);
        try self.conversation.messages.append(self.allocator, .{
            .role = .user,
            .parts = parts,
        });
    } else {
        try self.conversation.messages.append(self.allocator, .{
            .role = .user,
            .content = try ma.dupe(u8, input.prompt),
        });
    }

    if (self.ai_client == null) return error.NoAiClient;

    self.capturing_for_save = input.capture_for_save;
    defer self.capturing_for_save = false;
    self.save_calls.clearRetainingCapacity();

    self.terminal.spinner.start();
    var result = self.runModelCall(.{
        // The full list even in a prompt turn: a narrower one would change
        // the cached prefix; `toolOutcome` refuses the rest.
        .tools = globalTools(),
        .before_request = .{ .context = @ptrCast(self), .callFn = beforeTurnRequest },
        .after_response = .{ .context = @ptrCast(self), .callFn = afterResponse },
        .max_turns = 100,
        .max_tool_calls = 200,
        .max_tokens = 4096,
        .tool_choice = .auto,
        .temperature = self.temperature,
        .cancel = .{ .context = @ptrCast(self), .checkFn = checkCancel },
        // Suppressed turns (e.g. `--save` capture) must keep stdout clean;
        // streaming would bypass the `suppress_answer` guard in `runTurn`.
        .stream = if (input.suppress_answer) null else self.streamHook(),
    }, .current) catch |err| {
        self.terminal.spinner.cancel();
        // Ctrl-C can land while runTools unwinds an HTTP error — surface
        // UserCancelled, not ApiError, so the user sees the outcome they asked for.
        if (self.cancel_requested.load(.acquire)) return self.drainCancellation(msg_baseline);
        log.err(.app, "AI API error", .{ .err = err });
        self.conversation.rollback(msg_baseline);
        return error.ApiError;
    };
    self.endStreamedText();
    self.terminal.spinner.stop();
    defer result.deinit();

    if (result.cancelled) return self.drainCancellation(msg_baseline);

    if (input.capture_for_save) {
        // When the LLM tries multiple `extract` schemas in one turn, only the
        // last one that found data is the answer; earlier probes are noise.
        // With none that found data, the last successful one is kept, marked.
        var last_extract: ?usize = null;
        var last_with_data: ?usize = null;
        for (self.save_calls.items, 0..) |saved, i| {
            const t = std.meta.stringToEnum(BrowserTool, saved.name) orelse continue;
            if (saved.is_error or t != .extract) continue;
            last_extract = i;
            if (!saved.no_data) last_with_data = i;
        }
        const answer_extract = last_with_data orelse last_extract;

        var recorded_any = false;
        for (self.save_calls.items, 0..) |saved, i| {
            const tool = std.meta.stringToEnum(BrowserTool, saved.name) orelse continue;
            const keep = !saved.is_error and (tool != .extract or answer_extract == i);
            const ca = self.conversation.arena.allocator();
            const call_args = saved.args orelse (zenai.provider.ToolCall.parseArguments(ca, saved.arguments) catch null);
            const args = browser_tools.normalizeArgs(ca, tool, call_args) catch call_args;
            const cmd = saveCommand(ca, tool, replayArgs(ca, args, saved), .{ .keep = keep, .moved = saved.moved }) orelse continue;
            if (!recorded_any) {
                if (input.record_comment) |c| self.recordSaveComment(c);
                recorded_any = true;
            }
            if (keep and tool == .extract and saved.no_data) {
                self.recordSaveComment("This extract returned no data: its selectors match nothing on the page.");
            }
            self.recordSaveCommand(cmd, saved.moved);
        }
    }

    // Dupe into the conversation arena — RunToolsResult arenas deinit below.
    self.last_turn_refused = result.finish_reason == .safety;
    const final_text: ?[]const u8 = blk: {
        if (result.text) |text| {
            if (std.mem.trim(u8, text, " \t\r\n").len > 0) break :blk try ma.dupe(u8, text);
        }

        // A refusal is deterministic; re-prompting just refuses again.
        if (self.last_turn_refused) break :blk null;

        // Without a synthesis turn forbidding tools+pretraining, models
        // confabulate when the page was blocked or empty.
        log.info(.app, "synthesizing final answer", .{});
        const synth_baseline = self.conversation.messages.items.len;
        try self.conversation.messages.append(self.allocator, .{
            .role = .user,
            .content = try ma.dupe(u8, synthesis_prompt),
        });

        self.trace_phase = "synthesis";
        defer self.trace_phase = "turn";
        var synth = self.runModelCall(.{
            .tools = &.{},
            .max_turns = 1,
            .max_tokens = 4096,
            .tool_choice = .none,
            .temperature = self.temperature,
            .cancel = .{ .context = @ptrCast(self), .checkFn = checkCancel },
            .before_request = .{ .context = @ptrCast(self), .callFn = beforeRequest },
            .after_response = .{ .context = @ptrCast(self), .callFn = afterResponse },
            .stream = if (input.suppress_answer) null else self.streamHook(),
        }, .synthesis) catch |err| {
            if (self.cancel_requested.load(.acquire)) return self.drainCancellation(msg_baseline);
            log.err(.app, "AI synthesis error", .{ .err = err });
            self.conversation.rollback(synth_baseline);
            break :blk null;
        };
        self.endStreamedText();
        defer synth.deinit();

        if (synth.cancelled) return self.drainCancellation(msg_baseline);

        break :blk if (synth.text) |text| try ma.dupe(u8, text) else null;
    };

    // NB: pruning is deferred to the caller. `final_text` is in the conversation
    // arena, and `conversation.prune()` may rebuild that arena — running it here
    // would hand the caller a dangling slice.
    return final_text;
}

/// Build a `parts`-based user message when `--attach` was given. Text-ish files
/// are inlined into the text prefix (surrounded by clear markers); binary files
/// (image/audio/pdf) are base64-encoded as provider inline-data parts. Unknown
/// extensions error out so the caller fails loudly instead of silently dropping
/// the attachment.
fn buildUserMessageParts(
    self: *Agent,
    ma: std.mem.Allocator,
    user_input: []const u8,
    paths: []const []const u8,
) ![]const zenai.provider.ContentPart {
    var text_prefix: std.ArrayList(u8) = .empty;
    var inline_parts: std.ArrayList(zenai.provider.ContentPart) = .empty;

    for (paths) |path| {
        const mime = zenai.provider.inferInlineMimeType(path) orelse {
            log.err(.app, "unsupported attachment", .{ .path = path });
            self.terminal.printError("unsupported attachment type: {s}", .{path});
            return error.UnsupportedAttachment;
        };

        const is_text = std.mem.startsWith(u8, mime, "text/");
        const limit: usize = if (is_text) 512 * 1024 else 20 * 1024 * 1024;
        const content = std.Io.Dir.cwd().readFileAlloc(lp.io, path, ma, .limited(limit)) catch |err| {
            log.err(.app, "read attachment failed", .{ .path = path, .err = err });
            self.terminal.printError("could not read attachment: {s}", .{path});
            return error.AttachmentReadFailed;
        };

        if (is_text) {
            try text_prefix.print(
                ma,
                "[Attached file: {s}]\n{s}\n[End of attachment]\n\n",
                .{ path, content },
            );
        } else {
            const b64 = try ma.alloc(u8, std.base64.standard.Encoder.calcSize(content.len));
            _ = std.base64.standard.Encoder.encode(b64, content);
            try inline_parts.append(ma, .{ .image = .{
                .data = b64,
                .mime_type = try ma.dupe(u8, mime),
            } });
        }
    }

    try text_prefix.appendSlice(ma, user_input);
    try inline_parts.insert(ma, 0, .{ .text = try text_prefix.toOwnedSlice(ma) });
    return inline_parts.toOwnedSlice(ma);
}

// Tool results are re-sent with every subsequent turn, so an unscoped read of
// a huge page is paid once per remaining turn — the cap bounds that growth.
// `extract` is exempt up to the loose backstop: its output is schema-shaped
// JSON the model explicitly asked for, and truncation would corrupt it.
const tool_output_max_bytes: usize = 64 * 1024;
const extract_output_max_bytes: usize = 1024 * 1024;

fn toolOutputCap(tool_name: []const u8) usize {
    return if (std.mem.eql(u8, tool_name, "extract")) extract_output_max_bytes else tool_output_max_bytes;
}

fn formatToolContent(allocator: std.mem.Allocator, tool_name: []const u8, result: browser_tools.ToolResult) ![]const u8 {
    const capped = capToolOutput(allocator, tool_name, result.text);
    const note = result.truncated_note orelse return capped;
    return std.mem.concat(allocator, u8, &.{ capped, "\n", note });
}

fn capToolOutput(allocator: std.mem.Allocator, tool_name: []const u8, output: []const u8) []const u8 {
    const cap = toolOutputCap(tool_name);
    if (output.len <= cap) return output;
    const prefix = string.truncateUtf8(output, cap);
    var suffix_buf: [128]u8 = undefined;
    const suffix = std.mem.print(&suffix_buf, "\n...[truncated, original {d} bytes — re-read scoped (selector/backendNodeId)]", .{output.len}) catch return prefix;
    return std.mem.concat(allocator, u8, &.{ prefix, suffix }) catch prefix;
}

fn handleToolCall(ctx: *anyopaque, allocator: std.mem.Allocator, tool_name: []const u8, args_json: []const u8) zenai.provider.Client.ToolHandler.Result {
    const self: *Agent = @ptrCast(@alignCast(ctx));
    // Close any assistant text streamed this turn before the tool spinner shows.
    self.endStreamedText();
    const arguments: ?std.json.Value = zenai.provider.ToolCall.parseArguments(allocator, args_json) catch null;
    // The spinner doesn't render args, and `agentToolDone` skips the body line
    // at low verbosity — don't pay for the stringify when nobody reads it.
    const needs_args = self.terminal.spinner.isEnabled() or self.terminal.verbosity != .low;
    // Stringify the pre-substitution args so $LP_* placeholders the model
    // emitted stay redacted in the UI, on one line however the model spaced them.
    const args_str: []const u8 = if (needs_args) (if (arguments) |v|
        std.json.Stringify.valueAlloc(allocator, v, .{}) catch ""
    else
        "") else "";
    self.terminal.spinner.setTool(tool_name, args_str);
    defer self.terminal.spinner.setThinking();

    var saved: SavedCall = .{};
    const outcome = self.toolOutcome(allocator, tool_name, arguments, &saved) catch |err| zenai.provider.Client.ToolHandler.Result{
        .content = allocator.print("Error: {s}", .{browser_tools.errorMessage(err)}) catch "Error: tool execution failed",
        .is_error = true,
    };
    if (self.capturing_for_save) {
        // Record every call directly in call order so `--save` keeps calls made
        // before a mid-turn fallback. The conversation arena outlives the turn
        // that reads them; `allocator` here is zenai's per-call arena.
        const ca = self.conversation.arena.allocator();
        const kept_name = ca.dupe(u8, tool_name) catch "";
        const kept_args = ca.dupe(u8, args_json) catch "{}";
        const kept = if (saved.selector) |sel| ca.dupe(u8, sel) catch null else null;
        const kept_replay = if (saved.replay_args) |json| ca.dupe(u8, json) catch null else null;
        self.save_calls.append(self.allocator, .{
            .name = kept_name,
            .arguments = kept_args,
            .is_error = outcome.is_error,
            .selector = kept,
            .replay_args = kept_replay,
            .moved = saved.moved,
            .args = saved.args,
            .no_data = saved.no_data,
        }) catch {};
    }

    self.terminal.agentToolDone(tool_name, args_str, !outcome.is_error);
    if (self.terminal.verbosity == .high) self.terminal.printToolOutcome(tool_name, outcome.content, outcome.is_error);
    return outcome;
}

const ReadOnlyRefusal = enum { other_tool, navigation };

/// Why `tool` can't run in a turn limited to reading the current page, as a
/// prompt request or a `--save` repair is; null when it can.
fn readOnlyRefusal(tool: ?BrowserTool, args: ?std.json.Value) ?ReadOnlyRefusal {
    const t = tool orelse return .other_tool;
    if (t.group() != .reading) return .other_tool;
    if (t.navigatesToUrl() and urlArg(args) != null) return .navigation;
    return null;
}

/// The text plus the rendered PNG, for backends that can show the model an image.
fn toolOutcome(self: *Agent, allocator: std.mem.Allocator, tool_name: []const u8, arguments: ?std.json.Value, saved: *SavedCall) browser_tools.ToolError!zenai.provider.Client.ToolHandler.Result {
    var args = arguments;
    var is_target = false;
    if (self.prompt_target) |t| {
        if (t.done) return .{ .content = "Error: the request is already done. Reply without calling more tools.", .is_error = true };
        const tool = std.meta.stringToEnum(BrowserTool, tool_name);
        is_target = tool == t.cmd.tool;
        if (is_target) {
            if (t.cmd.args != null) {
                args = try pinArgs(self.conversation.arena.allocator(), args, t.cmd.args);
                saved.args = args;
            }
        } else if (readOnlyRefusal(tool, args)) |refusal| return switch (refusal) {
            .other_tool => .{ .content = allocator.print("Error: only {s} and the read-only tools are available for this request.", .{@tagName(t.cmd.tool)}) catch "Error: tool not available", .is_error = true },
            .navigation => .{ .content = "Error: read the current page; this request must not navigate.", .is_error = true },
        };
    }

    if (self.save_repair) {
        const tool = std.meta.stringToEnum(BrowserTool, tool_name);
        // `extract` isn't in the reading group, but may still only read.
        const refusal: ?ReadOnlyRefusal = if (tool == .extract)
            (if (urlArg(args) != null) .navigation else null)
        else
            readOnlyRefusal(tool, args);
        if (refusal) |r| return switch (r) {
            .other_tool => .{ .content = "Error: only the read-only tools and extract are available while fixing the script.", .is_error = true },
            .navigation => .{ .content = "Error: read the page that is open; don't navigate.", .is_error = true },
        };
    }

    const result = try browser_tools.call(allocator, self.ts.session, &self.ts.registry, tool_name, args, .{
        .inline_image = true,
        .record = self.capturing_for_save,
        .moved = &saved.moved,
        .nav_note = true,
        .page_tools_seen = &self.ts.page_tools_seen,
        .tree_seen = &self.ts.tree_seen,
        .source = .llm,
    });
    saved.selector = result.selector;
    saved.replay_args = result.replay_args;
    saved.no_data = result.no_data;
    if (is_target and !result.is_error) {
        const t = &self.prompt_target.?;
        t.done = true;
        if (t.cmd.tool.producesData()) t.data = try t.arena.dupe(u8, result.text);
    }
    const content = try formatToolContent(allocator, tool_name, result);
    return .{
        .content = content,
        .is_error = result.is_error,
        .parts = if (result.image) |image| try imageParts(allocator, content, &image) else null,
    };
}

fn imageParts(arena: std.mem.Allocator, text: []const u8, image: *const lp.screenshot.Prepared) browser_tools.ToolError![]const zenai.provider.ContentPart {
    const data = image.base64Alloc(arena) catch return error.InternalError;
    return try arena.dupe(zenai.provider.ContentPart, &.{ .{ .text = text }, .{ .image = .{ .data = data, .mime_type = "image/png" } } });
}

/// One-shot for `--list-models`: resolve provider+key, fetch chat-capable model
/// IDs, print to stdout one per line.
pub fn listModels(allocator: std.mem.Allocator, opts: Config.Agent) !void {
    if (opts.no_llm) {
        log.fatal(.app, "list-models needs LLM", .{
            .hint = "--no-llm and --list-models conflict; drop --no-llm",
        });
        return error.ConflictingFlags;
    }
    if (opts.task != null or opts.script_file != null) {
        log.fatal(.app, "list-models is exclusive", .{
            .hint = "--list-models only takes --provider/--model/--base-url",
        });
        return error.ConflictingFlags;
    }
    const app_dir = App.getAndMakeAppDir(allocator);
    defer if (app_dir) |d| allocator.free(d);
    var cloud = if (opts.provider == null or opts.provider == .lightpanda) try lp.Cloud.load(allocator, app_dir, null) else null;
    defer if (cloud) |*c| c.deinit();
    var resolved = (try settings.resolveCredentials(allocator, if (cloud) |*c| c else null, opts, null, false)) orelse return error.MissingProvider;
    defer resolved.credential.deinit(allocator);

    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    // A subscription provider can't list models via the provider API; use the
    // free models.dev catalog.
    const ids: []const []const u8 = if (auth.descriptorFor(resolved.credential.tag())) |desc|
        models_dev.modelIds(arena.allocator(), desc.models_dev_id, app_dir)
    else
        zenai.provider.listChatModelIds(lp.io, allocator, arena.allocator(), resolved.credential.endpoint(opts.base_url), .{}) catch |err| {
            if (resolved.credential.provider == .vertex and !settings.vertexProjectMode()) {
                std.debug.print("Vertex express mode cannot list models (the endpoint requires OAuth); set GOOGLE_CLOUD_PROJECT for project mode.\n", .{});
            }
            return err;
        };

    var stdout_file = std.Io.File.stdout().writerStreaming(lp.io, &.{});
    const w = &stdout_file.interface;
    for (ids) |id| try w.print("{s}\n", .{id});
    try w.flush();
}

const ModelCompletions = struct {
    provider: Config.AiProvider,
    /// Empty when the fetch failed — cached so the per-keystroke hinter doesn't
    /// re-hit the network each press.
    ids: []const []const u8,
};

/// `CompletionSource.providers`. Reuses pre-detected available providers to
/// avoid reading environment variables on each autocomplete keypress.
fn completionProviders(context: *anyopaque, arena: std.mem.Allocator) []const []const u8 {
    const self: *Agent = @ptrCast(@alignCast(context));
    // A local server joins completions only when it answers (placeholder key).
    var reachable: [local_providers.len]bool = undefined;
    var extra: usize = 0;
    for (local_providers, 0..) |tag, i| {
        reachable[i] = self.local_completable[i] orelse blk: {
            const v = settings.detectLocalProvider(self.allocator, tag, self.model_base_url) != null;
            self.local_completable[i] = v;
            break :blk v;
        };
        if (reachable[i]) extra += 1;
    }
    const names = arena.alloc([]const u8, self.available_providers.len + auth.registry.len + 1 + extra) catch return &.{};
    @memcpy(names[0..self.available_providers.len], self.available_providers);
    var n = self.available_providers.len;
    // Subscription providers complete even without a stored token — selecting
    // one is what starts the login.
    for (auth.registry) |desc| {
        const name = @tagName(desc.provider);
        if (!string.isOneOf(name, self.available_providers)) {
            names[n] = name;
            n += 1;
        }
    }
    for (local_providers, reachable) |tag, r| if (r) {
        names[n] = @tagName(tag);
        n += 1;
    };
    names[n] = provider_off_keyword;
    return names[0 .. n + 1];
}

/// `CompletionSource.models`. Blocks on a one-time fetch per provider, caching
/// success or empty so the per-keystroke hinter pays the round-trip once.
fn completionModels(context: *anyopaque, _: std.mem.Allocator) []const []const u8 {
    const self: *Agent = @ptrCast(@alignCast(context));
    const cred = if (self.credential) |*c| c else return &.{};
    if (self.model_completions) |c| if (c.provider == cred.provider) return c.ids;

    _ = self.model_completion_arena.reset(.retain_capacity);
    const arena = self.model_completion_arena.allocator();
    // A subscription provider can't hit the provider's `/models` endpoint, so
    // list from the free, unauthenticated models.dev catalog instead.
    const ids = if (auth.descriptorFor(cred.tag())) |desc|
        models_dev.modelIds(arena, desc.models_dev_id, self.app_dir)
    else
        zenai.provider.listChatModelIds(
            lp.io,
            self.allocator,
            arena,
            cred.endpoint(self.model_base_url),
            .{},
        ) catch &.{};
    self.model_completions = .{ .provider = cred.provider, .ids = ids };
    return ids;
}

test {
    _ = save;
    _ = settings;
    _ = picker;
    _ = Conversation;
    _ = Terminal;
    _ = Trace;
}

test "savePrompt: save instructions followed by the rendered script skill" {
    const prompt = savePrompt(false);
    try std.testing.expect(std.mem.startsWith(u8, prompt, browser_tools.save_synthesis_prompt));
    try std.testing.expect(std.mem.endsWith(u8, prompt, lp.skill.text()));

    const revision = savePrompt(true);
    try std.testing.expect(std.mem.find(u8, revision, save_revision_note) != null);
    try std.testing.expect(std.mem.endsWith(u8, revision, lp.skill.text()));
}

test "withCurrentDate: appends weekday, ISO date, UTC offset, zone and locale" {
    var tm = std.mem.zeroes(lp.datetime.LibcTm);
    tm.tm_year = 126;
    tm.tm_mon = 9;
    tm.tm_mday = 4;
    tm.tm_wday = 0;
    tm.tm_gmtoff = -7 * 3600;
    tm.tm_zone = "PDT";
    const prompt = try withCurrentDate(std.testing.allocator, "base", tm, "en-US");
    defer std.testing.allocator.free(prompt);
    try std.testing.expectEqualStrings("base\nToday is Sunday, 2026-10-04 (UTC-07:00, PDT); browser locale en-US. Resolve relative dates against it.\n", prompt);
}

test "capToolOutput: passes through when under cap" {
    const ta = std.testing.allocator;
    const out = capToolOutput(ta, "markdown", "short");
    try std.testing.expectEqualStrings("short", out);
}

// Boundary correctness lives in string.zig's `truncateUtf8` tests; here we only
// assert the agent-specific policy: an over-cap body keeps valid UTF-8 and gains
// the truncation marker.
test "capToolOutput: appends a marker when truncating" {
    const ta = std.testing.allocator;

    // 3-byte Hangul codepoint (U+D55C '한' = 0xED 0x95 0x9C) straddling the cap.
    const cap = tool_output_max_bytes;
    const buf = try ta.alloc(u8, cap + 8);
    defer ta.free(buf);
    @memset(buf[0 .. cap - 1], 'a');
    buf[cap - 1] = 0xED;
    buf[cap + 0] = 0x95;
    buf[cap + 1] = 0x9C;
    @memset(buf[cap + 2 ..], 'b');

    const out = capToolOutput(ta, "markdown", buf);
    defer if (out.ptr != buf.ptr) ta.free(out);

    try std.testing.expect(std.unicode.utf8ValidateSlice(out));
    try std.testing.expect(std.mem.find(u8, out, "truncated") != null);
}

test "capToolOutput: extract is exempt from the default cap" {
    const ta = std.testing.allocator;

    const buf = try ta.alloc(u8, tool_output_max_bytes + 8);
    defer ta.free(buf);
    @memset(buf, 'a');

    const out = capToolOutput(ta, "extract", buf);
    try std.testing.expect(out.ptr == buf.ptr);

    try std.testing.expectEqual(extract_output_max_bytes, toolOutputCap("extract"));
    try std.testing.expectEqual(tool_output_max_bytes, toolOutputCap("html"));
}

test "formatToolContent: keeps truncated_note when tool output exceeds cap" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const buf = try aa.alloc(u8, tool_output_max_bytes + 8);
    @memset(buf, 'a');

    const note = "[truncated: maxBytes=65536 reached]";
    const out = try formatToolContent(aa, "detectForms", .{ .text = buf, .truncated_note = note });
    try std.testing.expect(std.mem.endsWith(u8, out, "\n" ++ note));
}

test "pinArgs: the result outlives the model's args" {
    var dst: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer dst.deinit();
    const da = dst.allocator();

    var src: std.heap.ArenaAllocator = .init(std.testing.allocator);
    const sa = src.allocator();
    var model: std.json.ObjectMap = .empty;
    try model.put(sa, try sa.dupe(u8, "selector"), .{ .string = try sa.dupe(u8, "#email") });
    try model.put(sa, try sa.dupe(u8, "value"), .{ .string = try sa.dupe(u8, "guess") });

    var pinned: std.json.ObjectMap = .empty;
    try pinned.put(da, "value", .{ .string = "$LP_EMAIL" });

    const out = (try pinArgs(da, .{ .object = model }, .{ .object = pinned })).?;
    src.deinit();

    try std.testing.expectEqualStrings("#email", out.object.get("selector").?.string);
    try std.testing.expectEqualStrings("$LP_EMAIL", out.object.get("value").?.string);
}

test "replayArgs: the tool's own locators go over the call's args" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const args = try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"password":"$LP_PASSWORD","username":"$LP_USERNAME"}
    , .{});
    const merged = replayArgs(aa, args, .{
        .replay_args = "{\"passwordSelector\":\"#pass\",\"submitSelector\":\"#submit\"}",
    }).?;

    // The placeholders stay placeholders: the tool was handed the resolved
    // secret, and a recording must not be.
    try std.testing.expectEqualStrings("$LP_PASSWORD", merged.object.get("password").?.string);
    try std.testing.expectEqualStrings("$LP_USERNAME", merged.object.get("username").?.string);
    try std.testing.expectEqualStrings("#pass", merged.object.get("passwordSelector").?.string);
    try std.testing.expectEqualStrings("#submit", merged.object.get("submitSelector").?.string);
}

test "replayArgs: a backendNodeId still becomes the resolved selector" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const args = try std.json.parseFromSliceLeaky(std.json.Value, aa, "{\"backendNodeId\":7}", .{});
    const rewritten = replayArgs(aa, args, .{ .selector = "#main" }).?;
    try std.testing.expect(rewritten.object.get("backendNodeId") == null);
    try std.testing.expectEqualStrings("#main", rewritten.object.get("selector").?.string);
}

test "saveCommand: a call left out of the script still records the page it opened" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var recorder: Recorder = .init(std.testing.allocator);
    defer recorder.deinit();

    const dropped = try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"url":"https://example.com/","timeout":5000,"schema":{"t":"+ p"}}
    , .{});
    const kept = try std.json.parseFromSliceLeaky(std.json.Value, aa,
        \\{"url":"https://example.com/","schema":{"t":"p"}}
    , .{});
    try recorder.record(saveCommand(aa, .extract, dropped, .{ .keep = false, .moved = true }).?, true);
    try recorder.record(saveCommand(aa, .extract, kept, .{ .keep = true, .moved = false }).?, false);
    try std.testing.expectEqualStrings(
        "const page = new Page();\nawait page.goto({ url: \"https://example.com/\", timeout: 5000 });\npage.extract({ t: \"p\" });\n",
        recorder.bytes(),
    );

    try std.testing.expect(saveCommand(aa, .extract, dropped, .{ .keep = false, .moved = false }) == null);
}

test "readsOnly: scripts that act on a page are not replayed" {
    try std.testing.expect(readsOnly(
        \\const page = new Page();
        \\await page.goto("https://example.com");
        \\return page.extract({ title: "h1" });
    ));
    try std.testing.expect(!readsOnly("page.fill(\"#q\", \"x\");\npage.click(\"button\");"));
    try std.testing.expect(!readsOnly("return page.evaluate(\"document.title\");"));
}

test "baseSystemPrompt: --save appends note on a new line and yields to --system-prompt" {
    const plain = baseSystemPrompt(.{});
    try std.testing.expectEqualStrings(default_system_prompt, plain);
    try std.testing.expect(std.mem.find(u8, plain, "Recording a reusable script") == null);

    const saved = baseSystemPrompt(.{ .save = "out.js" });
    try std.testing.expect(std.mem.startsWith(u8, saved, default_system_prompt));
    try std.testing.expect(std.mem.startsWith(u8, saved[default_system_prompt.len..], "\n- Recording a reusable script (--save):"));
    try std.testing.expect(!std.mem.endsWith(u8, saved, "\n"));

    const custom = baseSystemPrompt(.{ .save = "out.js", .system_prompt = "custom" });
    try std.testing.expectEqualStrings("custom", custom);
}

test "selectRemembered and shouldSkipSaveDuringFallback" {
    try std.testing.expect(shouldSkipSaveDuringFallback("model"));
    try std.testing.expect(shouldSkipSaveDuringFallback("effort"));
    try std.testing.expect(!shouldSkipSaveDuringFallback("verbosity"));
    try std.testing.expect(!shouldSkipSaveDuringFallback("stream"));
    try std.testing.expect(!shouldSkipSaveDuringFallback("searchEngine"));

    // Normal save uses live provider/model/effort.
    const normal = selectRemembered(null, .anthropic, false, "claude-test", .medium, .low, true, .brave).?;
    try std.testing.expectEqual(Config.AiProvider.anthropic, normal.provider.?);
    try std.testing.expectEqualStrings("claude-test", normal.model);
    try std.testing.expectEqual(Config.Effort.medium, normal.effort.?);
    try std.testing.expectEqual(Config.AgentVerbosity.low, normal.verbosity.?);
    try std.testing.expectEqual(true, normal.stream.?);

    // Transient --no-llm skips saving.
    try std.testing.expectEqual(null, selectRemembered(null, null, false, "", .null, .low, false, .brave));

    // Active fallback keeps the pre-fallback provider/model/effort while persisting other settings.
    const persisted: PersistedSelection = .{
        .provider = .lightpanda,
        .model = @constCast("default"),
        .effort = .high,
    };
    const during_fallback = selectRemembered(persisted, .anthropic, false, "claude-fallback", .null, .medium, false, .brave).?;
    try std.testing.expectEqual(Config.AiProvider.lightpanda, during_fallback.provider.?);
    try std.testing.expectEqualStrings("default", during_fallback.model);
    try std.testing.expectEqual(Config.Effort.high, during_fallback.effort.?);
    try std.testing.expectEqual(Config.AgentVerbosity.medium, during_fallback.verbosity.?);
    try std.testing.expectEqual(false, during_fallback.stream.?);
}

test "nextFallbackProvider and shouldAdvanceFallback" {
    const avail = [_]Config.AiProvider{ .anthropic, .openai };
    var tried: std.EnumSet(Config.AiProvider) = .empty;

    // Cloud quota always advances, whether or not a prior response occurred.
    try std.testing.expect(shouldAdvanceFallback(true, false, false));
    try std.testing.expect(shouldAdvanceFallback(true, false, true));
    // Non-quota error on Cloud does not fall back.
    try std.testing.expect(!shouldAdvanceFallback(false, false, false));
    // Bad first fallback key (no response yet) advances to the next provider.
    try std.testing.expect(shouldAdvanceFallback(false, true, false));
    // Working fallback that fails after responding does not advance.
    try std.testing.expect(!shouldAdvanceFallback(false, true, true));

    try std.testing.expectEqual(Config.AiProvider.anthropic, nextFallbackProvider(&avail, &tried).?);
    try std.testing.expectEqual(Config.AiProvider.openai, nextFallbackProvider(&avail, &tried).?);
    try std.testing.expectEqual(null, nextFallbackProvider(&avail, &tried));
}

test "ensureToolCallIds: fills empty Gemini pairs with monotonic IDs and leaves existing IDs" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var next_id: u32 = 0;

    const calls = [_]zenai.provider.ToolCall{
        .{ .id = "", .name = "click", .arguments = "{}" },
        .{ .id = "keep-me", .name = "read", .arguments = "{}" },
    };
    const results = [_]zenai.provider.ToolResult{
        .{ .id = "", .name = "click", .content = "ok" },
        .{ .id = "keep-me", .name = "read", .content = "text" },
    };
    var msgs = [_]zenai.provider.Message{
        .{ .role = .assistant, .tool_calls = &calls },
        .{ .role = .tool, .tool_results = &results },
    };

    try ensureToolCallIds(arena.allocator(), &msgs, &next_id);
    try std.testing.expectEqualStrings("lp-fb-1", msgs[0].tool_calls.?[0].id);
    try std.testing.expectEqualStrings("lp-fb-1", msgs[1].tool_results.?[0].id);
    try std.testing.expectEqualStrings("keep-me", msgs[0].tool_calls.?[1].id);
    try std.testing.expectEqualStrings("keep-me", msgs[1].tool_results.?[1].id);

    // Calling again on a new slice at index 0 must not collide with lp-fb-1.
    const calls2 = [_]zenai.provider.ToolCall{.{ .id = "", .name = "getUrl", .arguments = "{}" }};
    const results2 = [_]zenai.provider.ToolResult{.{ .id = "", .name = "getUrl", .content = "about:blank" }};
    var msgs2 = [_]zenai.provider.Message{
        .{ .role = .assistant, .tool_calls = &calls2 },
        .{ .role = .tool, .tool_results = &results2 },
    };
    try ensureToolCallIds(arena.allocator(), &msgs2, &next_id);
    try std.testing.expectEqualStrings("lp-fb-2", msgs2[0].tool_calls.?[0].id);
    try std.testing.expectEqualStrings("lp-fb-2", msgs2[1].tool_results.?[0].id);
}

const FallbackTestServer = struct {
    const Reply = struct {
        status: std.http.Status,
        extra_headers: []const std.http.Header = &.{},
        body: []const u8,
    };

    server: std.Io.net.Server,
    replies: []const Reply,
    requests: [8][]u8 = undefined,
    served: usize = 0,
    stop: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    url_buf: [64]u8 = undefined,

    fn start(replies: []const Reply) !FallbackTestServer {
        const loopback: std.Io.net.IpAddress = try .parse("127.0.0.1", 0);
        return .{
            .server = try loopback.listen(lp.io, .{}),
            .replies = replies,
        };
    }

    fn spawn(self: *FallbackTestServer) !void {
        self.thread = try std.Thread.spawn(.{}, FallbackTestServer.run, .{self});
    }

    fn url(self: *FallbackTestServer) ![:0]const u8 {
        return std.fmt.bufPrintSentinel(&self.url_buf, "http://127.0.0.1:{d}", .{self.server.socket.address.getPort()}, 0);
    }

    fn run(self: *FallbackTestServer) void {
        while (!self.stop.load(.acquire)) {
            const stream = self.server.accept(lp.io) catch break;
            defer stream.close(lp.io);
            if (self.stop.load(.acquire)) break;
            var read_buf: [8192]u8 = undefined;
            var write_buf: [4096]u8 = undefined;
            var reader = stream.reader(lp.io, &read_buf);
            var writer = stream.writer(lp.io, &write_buf);
            var http_server: std.http.Server = .init(&reader.interface, &writer.interface);
            var req = http_server.receiveHead() catch continue;
            var body_buf: [8192]u8 = undefined;
            const body = req.readerExpectNone(&body_buf).allocRemaining(std.testing.allocator, .unlimited) catch |err| {
                std.debug.print("FallbackTestServer body read failed: {t}\n", .{err});
                continue;
            };
            if (self.served >= self.replies.len) {
                std.testing.allocator.free(body);
                req.respond("{\"error\":{\"message\":\"unexpected request\"}}", .{ .status = .internal_server_error, .keep_alive = false }) catch {};
                continue;
            }
            const idx = self.served;
            self.requests[idx] = body;
            self.served += 1;
            const reply = self.replies[idx];
            req.respond(reply.body, .{
                .status = reply.status,
                .keep_alive = false,
                .extra_headers = reply.extra_headers,
            }) catch {};
        }
    }

    fn deinit(self: *FallbackTestServer) void {
        self.stop.store(true, .release);
        if (self.thread) |t| {
            const addr = std.Io.net.IpAddress.parse("127.0.0.1", self.server.socket.address.getPort()) catch null;
            if (addr) |a| if (a.connect(lp.io, .{ .mode = .stream })) |s| s.close(lp.io) else |_| {};
            t.join();
            self.thread = null;
        }
        for (self.requests[0..self.served]) |r| std.testing.allocator.free(r);
        self.server.deinit(lp.io);
    }
};

const ScriptedFallback = struct {
    provider: Config.AiProvider,
    used: bool = false,

    fn next(ctx: *anyopaque, tried: *std.EnumSet(Config.AiProvider)) ?settings.Credential {
        const self: *ScriptedFallback = @ptrCast(@alignCast(ctx));
        if (self.used or tried.contains(self.provider)) return null;
        self.used = true;
        tried.insert(self.provider);
        return .{ .provider = self.provider, .key = .{ .env = "test-fallback-key" } };
    }

    fn source(self: *ScriptedFallback) FallbackSource {
        return .{ .context = @ptrCast(self), .next = next };
    }
};

const cloud_test_capture_headers = [_][]const u8{ "x-lightpanda-error", "x-lightpanda-resets-at", "x-lightpanda-model" };

fn initFallbackTestAgent(
    allocator: std.mem.Allocator,
    cloud_url: [:0]const u8,
    fallback_base_url: ?[:0]const u8,
    fallback_source: ?FallbackSource,
    trace: ?Trace,
) !*Agent {
    const lp_testing = @import("../testing.zig");
    const self = try allocator.create(Agent);
    errdefer allocator.destroy(self);

    const model = try allocator.dupe(u8, "default");
    errdefer allocator.free(model);
    const system_prompt = try allocator.dupe(u8, "test system");
    errdefer allocator.free(system_prompt);
    const available_providers = try allocator.alloc([]const u8, 0);
    errdefer allocator.free(available_providers);

    const cloud_cred: settings.Credential = .{
        .provider = .lightpanda,
        .key = .{
            .lightpanda = .{
                .backend = .gemini,
                .key = "cloud-tok",
                .base_url = cloud_url,
                .default_model = "default",
                .capture_headers = &cloud_test_capture_headers,
            },
        },
    };

    self.* = .{
        .allocator = allocator,
        .ai_client = null,
        .credential = cloud_cred,
        .app_dir = null,
        .no_llm_persisted = false,
        .model_base_url = fallback_base_url,
        .model_completions = null,
        .model_completion_arena = .init(allocator),
        .ts = undefined,
        .terminal = .init(allocator, null, .high, false),
        .save_buffer = .init(allocator),
        .save_path = null,
        .conversation = .init(allocator, system_prompt),
        .model = model,
        .effort = .medium,
        .temperature = null,
        .script_file = null,
        .start_url = null,
        .one_shot_task = null,
        .one_shot_save = null,
        .one_shot_attachments = null,
        .trace = trace,
        .stream_enabled = false,
        .available_providers = available_providers,
        .fallback_source = fallback_source,
    };
    errdefer self.terminal.deinit();
    errdefer self.conversation.deinit();
    errdefer self.model_completion_arena.deinit();
    errdefer self.save_buffer.deinit();

    try self.ts.init(lp_testing.test_app);
    errdefer self.ts.deinit();
    self.installSessionHooks();
    self.ai_client = try self.newClient(&self.credential.?);
    self.ai_client.?.setInterrupt(&self.http_interrupt);
    return self;
}

const json_ct = std.http.Header{ .name = "content-type", .value = "application/json" };
const quota_hdrs = [_]std.http.Header{
    json_ct,
    .{ .name = "x-lightpanda-error", .value = "quota_exceeded" },
    .{ .name = "x-should-retry", .value = "false" },
};
const cloud_model_hdrs = [_]std.http.Header{
    json_ct,
    .{ .name = "x-lightpanda-model", .value = "gemini-cloud-real" },
};

test "agent cloud fallback: mid-turn quota switches in place, keeps tool history and usage, leaves config unchanged" {
    const lp_testing = @import("../testing.zig");
    const a = std.testing.allocator;

    const prior_config: ?[]u8 = std.Io.Dir.cwd().readFileAlloc(lp.io, settings.remembered_path, a, .limited(64 * 1024)) catch null;
    defer if (prior_config) |bytes| a.free(bytes);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const trace_path = try lp_testing.tmpPath(&tmp, "trace.jsonl");
    const trace = try Trace.create(a, trace_path, false);

    var server = try FallbackTestServer.start(&.{
        .{
            .status = .ok,
            .extra_headers = &cloud_model_hdrs,
            .body =
            \\{"candidates":[{"content":{"role":"model","parts":[{"functionCall":{"name":"getUrl","args":{}}}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":10,"candidatesTokenCount":5}}
            ,
        },
        .{
            .status = .too_many_requests,
            .extra_headers = &quota_hdrs,
            .body =
            \\{"error":{"code":429,"message":"quota exceeded"}}
            ,
        },
        .{
            .status = .ok,
            .extra_headers = &.{json_ct},
            .body =
            \\{"id":"msg_1","type":"message","role":"assistant","content":[{"type":"text","text":"Done after fallback"}],"stop_reason":"end_turn","usage":{"input_tokens":20,"output_tokens":7}}
            ,
        },
    });
    defer server.deinit();
    const base_url = try server.url();
    try server.spawn();

    var scripted: ScriptedFallback = .{ .provider = .anthropic };
    const agent = try initFallbackTestAgent(a, base_url, base_url, scripted.source(), trace);
    defer agent.deinit();

    const text = (try agent.processUserMessage(.{
        .prompt = "check page",
        .capture_for_save = true,
        .suppress_answer = true,
        .label = "test",
    })).?;

    try std.testing.expectEqualStrings("Done after fallback", text);
    try std.testing.expectEqual(@as(usize, 3), server.served);
    // Tool ran exactly once before the quota hit.
    try std.testing.expectEqual(@as(usize, 1), agent.save_calls.items.len);
    try std.testing.expectEqualStrings("getUrl", agent.save_calls.items[0].name);
    // Fallback request carried over the tool call, tool result, and generated ID.
    try std.testing.expect(std.mem.find(u8, server.requests[2], "getUrl") != null);
    try std.testing.expect(std.mem.find(u8, server.requests[2], "tool_result") != null);
    try std.testing.expect(std.mem.find(u8, server.requests[2], "lp-fb-1") != null);
    // Usage accumulated across Cloud and fallback calls.
    try std.testing.expectEqual(@as(?i32, 30), agent.total_usage.prompt_tokens);
    try std.testing.expectEqual(@as(?i32, 12), agent.total_usage.completion_tokens);
    // Active credential switched, persisted selection stayed on Cloud.
    try std.testing.expectEqual(Config.AiProvider.anthropic, agent.credential.?.provider);
    try std.testing.expectEqual(Config.AiProvider.lightpanda, agent.persisted_selection.?.provider);
    try std.testing.expectEqual(Config.Effort.medium, agent.persisted_selection.?.effort);

    // Model/effort saves during fallback must leave `.lp-agent.zon` unchanged.
    agent.reportSaved("model", "other");
    agent.reportSaved("effort", "low");
    const after_config: ?[]u8 = std.Io.Dir.cwd().readFileAlloc(lp.io, settings.remembered_path, a, .limited(64 * 1024)) catch null;
    defer if (after_config) |bytes| a.free(bytes);
    if (prior_config) |before| {
        try std.testing.expectEqualStrings(before, after_config.?);
    } else {
        try std.testing.expectEqual(@as(?[]u8, null), after_config);
    }

    // Flush trace and confirm the fallback event was recorded.
    agent.trace.?.end(agent.total_usage);
    agent.trace.?.deinit();
    agent.trace = null;
    const trace_bytes = try std.Io.Dir.cwd().readFileAlloc(lp.io, trace_path, a, .limited(64 * 1024));
    defer a.free(trace_bytes);
    try std.testing.expect(std.mem.find(u8, trace_bytes, "\"type\":\"fallback\"") != null);
    try std.testing.expect(std.mem.find(u8, trace_bytes, "\"from\":\"lightpanda\"") != null);
    try std.testing.expect(std.mem.find(u8, trace_bytes, "\"to\":\"anthropic\"") != null);
}

test "agent cloud fallback: all fallbacks failing restores Cloud credential, model, effort, and tried set" {
    const a = std.testing.allocator;
    var server = try FallbackTestServer.start(&.{
        .{
            .status = .too_many_requests,
            .extra_headers = &quota_hdrs,
            .body =
            \\{"error":{"code":429,"message":"quota exceeded"}}
            ,
        },
        .{
            .status = .unauthorized,
            .extra_headers = &.{json_ct},
            .body =
            \\{"message":"Unauthorized"}
            ,
        },
    });
    defer server.deinit();
    const base_url = try server.url();
    try server.spawn();

    // Mistral forces `effort = .null` in `activateCredential`, so verifying `.medium`
    // after restore confirms effort is rolled back too.
    var scripted: ScriptedFallback = .{ .provider = .mistral };
    const agent = try initFallbackTestAgent(a, base_url, base_url, scripted.source(), null);
    defer agent.deinit();

    try std.testing.expectError(error.ApiError, agent.processUserMessage(.{
        .prompt = "hello",
        .capture_for_save = false,
        .suppress_answer = true,
        .label = "test",
    }));

    try std.testing.expectEqual(@as(usize, 2), server.served);
    try std.testing.expectEqual(Config.AiProvider.lightpanda, agent.credential.?.provider);
    try std.testing.expectEqualStrings("default", agent.model);
    try std.testing.expectEqual(Config.Effort.medium, agent.effort);
    try std.testing.expectEqual(@as(?PersistedSelection, null), agent.persisted_selection);
    try std.testing.expectEqual(@as(usize, 0), agent.fallback_tried.count());
}

test "agent cloud fallback: failed synthesis preserves turn success and keeps api_error_detail" {
    const a = std.testing.allocator;
    var server = try FallbackTestServer.start(&.{
        .{
            .status = .ok,
            .extra_headers = &cloud_model_hdrs,
            .body =
            \\{"candidates":[{"content":{"role":"model","parts":[]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":4,"candidatesTokenCount":0}}
            ,
        },
        .{
            .status = .too_many_requests,
            .extra_headers = &quota_hdrs,
            .body =
            \\{"error":{"code":429,"message":"quota exceeded"}}
            ,
        },
    });
    defer server.deinit();
    const base_url = try server.url();
    try server.spawn();

    var empty_fb: ScriptedFallback = .{ .provider = .anthropic, .used = true };
    const agent = try initFallbackTestAgent(a, base_url, base_url, empty_fb.source(), null);
    defer agent.deinit();

    const ok = agent.runTurn(.{
        .prompt = "do work",
        .capture_for_save = false,
        .suppress_answer = true,
        .label = "test",
    });

    try std.testing.expect(ok);
    try std.testing.expectEqual(@as(usize, 2), server.served);
    try std.testing.expectStringStartsWith(agent.api_error_detail.?, "Lightpanda Cloud allowance used up");
}
