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
const builtin = @import("builtin");
const zenai = @import("zenai");
const lp = @import("lightpanda");

const cli = @import("cli.zig");
const string = @import("string.zig");
const dump = @import("browser/dump.zig");
const Mime = @import("browser/Mime.zig");

const WebBotAuthConfig = @import("network/WebBotAuth.zig").Config;
const HttpHeader = @import("network/http.zig").Header;

const log = lp.log;
const crypto = @import("sys/libcrypto.zig");
const Allocator = std.mem.Allocator;

// TCP keepalive parameters applied to accepted CDP connections.
// Detection window ≈ IDLE + CNT * INTVL = 4 + 3*2 = 10s.
pub const CDP_KEEPALIVE_IDLE_S: c_int = 4;
pub const CDP_KEEPALIVE_INTVL_S: c_int = 2;
pub const CDP_KEEPALIVE_CNT: c_int = 3;
pub const CDP_TCP_USER_TIMEOUT_MS: c_int = 10_000;

const Config = @This();

fn logFilterValidator(allocator: Allocator, args: *std.process.Args.Iterator, list: *std.ArrayList(log.FilterRule)) !void {
    const str = args.next() orelse return error.MissingArgument;

    defer log.opts.scope_enabled = log.resolveFilters(list.items);

    var it = std.mem.splitScalar(u8, str, ',');
    while (it.next()) |part| {
        if (part.len == 0) continue;

        // `+X` filters in, `-X` filters out, bare `X` is an alias for `-X`
        // (backward compatible). `all` targets every scope.
        var name = part;
        var enable = false;
        switch (part[0]) {
            '+' => {
                enable = true;
                name = part[1..];
            },
            '-' => name = part[1..],
            else => {},
        }

        if (std.mem.eql(u8, name, "all")) {
            try list.append(allocator, .{ .scope = null, .enable = enable });
            continue;
        }

        const v = std.meta.stringToEnum(log.Scope, name) orelse {
            return cli.invalidChoice("--log-filter", part[0 .. part.len - name.len], name, comptime tagNames(log.Scope) ++ &[_][]const u8{"all"});
        };

        try list.append(allocator, .{ .scope = v, .enable = enable });
    }
}

fn logLevelValidator(_: Allocator, args: *std.process.Args.Iterator, target: *?log.Level) !void {
    const str = args.next() orelse return error.MissingArgument;
    if (std.mem.eql(u8, str, "error")) {
        target.* = .err;
        log.opts.level = .err;
        return;
    }

    target.* = std.meta.stringToEnum(log.Level, str) orelse return cli.invalidChoice("--log-level", "", str, tagNames(log.Level));
    log.opts.level = target.*.?;
}

// The MCP host captures stderr into a log file, where pretty's ANSI
// escapes and multi-line entries are noise. Runs before any option is
// read so parse-time lines match; --log-format still overrides.
fn mcpLogDefaults() void {
    log.opts.format = .logfmt;
}

fn logFormatValidator(_: Allocator, args: *std.process.Args.Iterator, target: *?log.Format) !void {
    const str = args.next() orelse return error.MissingArgument;
    const format = std.meta.stringToEnum(log.Format, str) orelse return cli.invalidChoice("--log-format", "", str, tagNames(log.Format));
    target.* = format;
    log.opts.format = format;
}

fn httpHeaderValidator(allocator: Allocator, args: *std.process.Args.Iterator, list: *std.ArrayList(HttpHeader)) !void {
    const str = args.next() orelse return error.MissingArgument;
    const header = HttpHeader.parse(str) orelse {
        log.fatal(.app, "invalid option value", .{ .arg = "--http-header", .value = str, .hint = "expected \"Name: Value\"" });
        return error.InvalidArgument;
    };

    // The same shape script-set headers go through in `Headers`: a name that
    // is an HTTP token, a value that is a CR/LF-free byte string.
    if (Mime.isHttpToken(header.name) == false) {
        log.fatal(.app, "invalid option value", .{ .arg = "--http-header", .value = str, .hint = "name must be a non-empty HTTP token" });
        return error.InvalidArgument;
    }

    if (Mime.isHttpHeaderValue(header.value) == false) {
        log.fatal(.app, "invalid option value", .{ .arg = "--http-header", .value = str, .hint = "value must be Latin-1 text without CR, LF or NUL" });
        return error.InvalidArgument;
    }

    if (std.ascii.eqlIgnoreCase(header.name, "User-Agent")) {
        log.fatal(.app, "invalid option value", .{ .arg = "--http-header", .value = str, .hint = "Use --user-agent instead" });
        return error.InvalidArgument;
    }

    if (std.ascii.eqlIgnoreCase(header.name, "Sec-Ch-Ua")) {
        log.fatal(.app, "invalid option value", .{ .arg = "--http-header", .value = str, .hint = "Sec-Ch-Ua is not overridable" });
        return error.InvalidArgument;
    }

    try list.append(allocator, .{
        .name = try allocator.dupe(u8, header.name),
        .value = try allocator.dupe(u8, header.value),
    });
}

const Cert = struct {
    /// On successful CLI argument parsing phase, ownership of this transferred
    /// to `Network`. Consider it as invalid.
    store: ?*crypto.X509_STORE = null,
    // Number of certificate sources loaded into `store`.
    count: usize = 0,

    fn deinit(self: *Cert) void {
        if (self.store) |store| {
            crypto.X509_STORE_free(store);
        }
        self.* = .{};
    }

    /// Returns the store, creating it on first use. The store is shared by
    /// every `--ca-cert`/`--ca-path` occurrence.
    fn getOrCreate(self: *Cert) !*crypto.X509_STORE {
        if (self.store) |store| {
            return store;
        }
        const store = crypto.X509_STORE_new() orelse
            return error.FailedToCreateCertStore;
        self.store = store;
        return store;
    }
};

fn caCertValidator(
    _: Allocator,
    args: *std.process.Args.Iterator,
    cert: *Cert,
) !void {
    const file_name = args.next() orelse return error.MissingArgument;
    const store = try cert.getOrCreate();
    errdefer cert.deinit();

    if (crypto.X509_STORE_load_locations(store, file_name, null) != 1) {
        log.fatal(.app, "Invalid CA cert", .{ .arg = "--ca-cert", .value = file_name });
        return error.InvalidArgument;
    }
    cert.count += 1;
}

fn caPathValidator(
    allocator: Allocator,
    args: *std.process.Args.Iterator,
    cert: *Cert,
) !void {
    const dir_path = args.next() orelse return error.MissingArgument;

    var dir = std.Io.Dir.cwd().openDir(lp.io, dir_path, .{ .iterate = true }) catch {
        log.fatal(.app, "Invalid CA path", .{ .arg = "--ca-path", .value = dir_path });
        return error.InvalidArgument;
    };
    defer dir.close(lp.io);

    const store = try cert.getOrCreate();
    errdefer cert.deinit();

    // Eagerly load every certificate in the directory rather than
    // registering a lazy hashed lookup: the directory doesn't need to be
    // c_rehash'ed, bad entries surface at startup and `count` reflects
    // what was actually loaded.
    const count_before = cert.count;
    var it = dir.iterate();
    while (it.next(lp.io) catch {
        log.fatal(.app, "Invalid CA path", .{ .arg = "--ca-path", .value = dir_path });
        return error.InvalidArgument;
    }) |entry| {
        if (entry.kind != .file and entry.kind != .sym_link) continue;

        const path = try std.fs.path.joinZ(allocator, &.{ dir_path, entry.name });
        defer allocator.free(path);

        if (crypto.X509_STORE_load_locations(store, path, null) != 1) {
            log.warn(.app, "Skipping invalid CA cert", .{ .arg = "--ca-path", .value = path });
            continue;
        }
        cert.count += 1;
    }

    // An empty directory (or one with no readable certificates) is
    // indistinguishable from a typo; treat it as an error.
    if (cert.count == count_before) {
        log.fatal(.app, "No certificates loaded", .{ .arg = "--ca-path", .value = dir_path });
        return error.InvalidArgument;
    }
}

pub const HttpVersion = enum {
    auto,
    @"1.1",
};

pub const LoadResources = packed struct(u7) {
    image: bool = false,
    iframe: bool = false,
    worker: bool = false,
    stylesheet: bool = false,
    // navigator.sendBeacon sends its request (otherwise it only validates).
    beacon: bool = false,
    // <audio>/<video> sources are requested, for their status and duration.
    media: bool = false,
    // Only marks the option as given, so `--load-resources none` turns off a
    // mode's default.
    none: bool = false,
};

pub const ExperimentalFeatures = packed struct(u7) {
    cors: bool = false, // ignored, kept only for backward compatibility.
    serviceworker: bool = false,
    privatecache: bool = false,
    animation: bool = false,
    webgl: bool = false,
    computedstyle: bool = false, // ignored, always on. Kept for backward compatibility.
    sharedbrowser: bool = false, // serve only
};

const DisabledFeatures = packed struct(u1) {
    cors: bool = false,
};

/// Common CLI args.
const CommonOptions = .{
    .{ .name = "obey_robots", .type = bool },
    .{ .name = "robot_store_entry_limit", .type = ?u32, .default = 1000 },
    .{ .name = "cors_store_entry_limit", .type = ?u32, .default = 1000 },
    .{ .name = "proxy_bearer_token", .type = ?[:0]const u8 },
    .{ .name = "http_proxy", .type = ?[:0]const u8 },
    .{ .name = "http_max_concurrent", .type = ?u16 },
    .{ .name = "http_max_host_open", .type = ?u8 },
    .{ .name = "http_nav_delay", .type = ?u32 },
    .{ .name = "http_nav_burst", .type = ?u32 },
    .{ .name = "http_timeout", .type = ?u31 },
    .{ .name = "http_version", .type = HttpVersion, .default = .auto },
    .{ .name = "http_connect_timeout", .type = ?u31 },
    .{ .name = "http_header", .type = HttpHeader, .multiple = true, .validator = httpHeaderValidator },
    .{ .name = "http_max_response_size", .type = ?usize },
    .{ .name = "ws_max_concurrent", .type = ?u16 },
    .{ .name = "insecure_disable_tls_host_verification", .type = bool },
    .{ .name = "log_level", .type = ?log.Level, .validator = logLevelValidator },
    .{ .name = "log_format", .type = ?log.Format, .validator = logFormatValidator },
    .{ .name = "log_filter", .type = log.FilterRule, .multiple = true, .validator = logFilterValidator },
    .{ .name = "log_filter_scopes", .type = log.FilterRule, .multiple = true, .validator = logFilterValidator, .deprecated = "use --log-filter" },
    .{ .name = "user_agent_suffix", .type = ?[]const u8 },
    .{ .name = "http_cache_dir", .type = ?[]const u8, .path = true },
    .{ .name = "http_cache_entry_limit", .type = ?u32, .default = 1000 },
    .{ .name = "http_debug", .type = bool },
    .{ .name = "http_curves", .type = ?[:0]const u8, .validator = httpCurvesValidator },
    .{ .name = "render_font", .type = []const u8, .multiple = true, .path = true },
    .{ .name = "web_bot_auth_key_file", .type = ?[]const u8, .path = true },
    .{ .name = "web_bot_auth_keyid", .type = ?[]const u8 },
    .{ .name = "web_bot_auth_domain", .type = ?[]const u8 },
    .{ .name = "user_agent", .type = ?[]const u8, .validator = userAgentValidator },
    .{ .name = "locale", .type = [:0]const u8, .default = HttpHeaders.default_locale, .validator = localeValidator },
    .{ .name = "timezone", .type = ?[:0]const u8, .validator = timezoneValidator },
    .{ .name = "block_private_networks", .type = bool },
    .{ .name = "block_cidrs", .type = ?[]const u8, .validator = accumulateValidator },
    .{ .name = "block_urls", .type = ?[]const u8, .validator = accumulateValidator },
    .{ .name = "adblock_lists", .type = ?[]const u8, .validator = accumulateValidator, .path = true },
    .{ .name = "cookie", .type = ?[]const u8, .path = true },
    .{ .name = "cookie_jar", .type = ?[]const u8, .path = true },
    .{ .name = "disable_subframes", .type = bool, .deprecated = "subframes are now disabled by default, use \"--load-resources iframe\" to enable" },
    .{ .name = "disable_workers", .type = bool, .deprecated = "workers are now disabled by default, use \"--load-resources worker\" to enable" },
    .{ .name = "enable_external_stylesheets", .type = bool, .deprecated = "use \"--load-resources stylesheet\" to enable" },
    .{ .name = "disable_features", .type = DisabledFeatures, .default = DisabledFeatures{} },
    .{ .name = "experimental_features", .type = ExperimentalFeatures, .default = ExperimentalFeatures{} },
    .{ .name = "load_resources", .type = LoadResources, .default = LoadResources{} },
    .{ .name = "v8_flags_unsafe", .type = ?[]const u8 },
    .{ .name = "v8_gc_auto_min_mb", .type = ?u16 },
    .{ .name = "v8_gc_request_min_mb", .type = ?u16 },
    .{ .name = "v8_gc_hint_floor_mb", .type = ?u16, .deprecated = "use --v8-gc-request-min-mb" },
    .{ .name = "v8_max_heap_mb", .type = ?u32 },
    .{ .name = "v8_maglev_invocation_count", .type = ?u16, .validator = maglevInvocationCountValidator },
    .{ .name = "watchdog_ms", .type = ?u32 },
    .{
        .name = "ca_cert",
        .field_name = "cert",
        .type = .{
            .cli = [:0]const u8,
            .memory = Cert,
        },
        .default = Cert{},
        .validator = caCertValidator,
        .path = true,
    },
    .{
        .name = "ca_path",
        .field_name = "cert",
        .type = .{
            .cli = []const u8,
            .memory = Cert,
        },
        .default = Cert{},
        .validator = caPathValidator,
        .path = true,
    },
};

fn dumpValidator(_: Allocator, args: *std.process.Args.Iterator, target: *?DumpFormat) !void {
    // Peek next argument.
    var peek_args = args.*;
    if (peek_args.next()) |next_arg| {
        const mode = std.meta.stringToEnum(DumpFormat, next_arg) orelse {
            // Anything else is the positional url, unless it is a misspelt format.
            if (!cli.isUrlLike(next_arg) and string.closest(next_arg, tagNames(DumpFormat)) != null) {
                return cli.invalidChoice("--dump", "", next_arg, tagNames(DumpFormat));
            }
            target.* = .html;
            return;
        };

        // Skip the argument we peek if successful.
        _ = args.next();
        target.* = mode;
        return;
    }

    // Means we couldn't get something like `--dump html` but we do have
    // `--dump`; which should fall to `html` by default.
    target.* = .html;
}

const McpTools = lp.mcp.tools.Enabled;

/// A repeated `--tools` adds to the list.
fn toolsValidator(_: Allocator, args: *std.process.Args.Iterator, target: *?McpTools) !void {
    const str = args.next() orelse return error.MissingArgument;
    var enabled = try lp.mcp.tools.parseEnabled(str);
    if (target.*) |earlier| enabled.setUnion(earlier);
    target.* = enabled;
}

/// What `--provider`, `/provider` and `.lp-agent.zon` name: every zenai client,
/// plus `lightpanda`, which runs one of them through the Lightpanda Cloud
/// gateway.
pub const AiProvider = blk: {
    const zenai_names = std.meta.fieldNames(zenai.provider.Tag);
    const len = zenai_names.len + 1;
    const Int = std.math.IntFittingRange(0, len - 1);
    var names: [len][:0]const u8 = undefined;
    for (zenai_names, 0..) |name, i| names[i] = name;
    names[len - 1] = "lightpanda";
    break :blk @Enum(Int, .exhaustive, &names, &std.simd.iota(Int, len));
};

/// The zenai client for `provider`; null for `lightpanda`, whose client the
/// gateway names.
pub fn zenaiProvider(provider: AiProvider) ?zenai.provider.Tag {
    return switch (provider) {
        .lightpanda => null,
        inline else => |p| @field(zenai.provider.Tag, @tagName(p)),
    };
}

pub fn aiProvider(tag: zenai.provider.Tag) AiProvider {
    return switch (tag) {
        inline else => |t| @field(AiProvider, @tagName(t)),
    };
}

/// Per-turn reasoning budget for `agent` mode, mirroring Claude's effort
/// levels. Maps to each provider's native thinking/reasoning knob. Resolved
/// in `Agent.init` (explicit flag > remembered > mode default), so there is
/// no Config-level accessor like `agentVerbosity`.
pub const Effort = enum {
    /// Send no effort field; the model default applies. Explicit, unlike an
    /// unset `--effort`, which falls back to the provider or mode default.
    null,
    none,
    minimal,
    low,
    medium,
    high,
    xhigh,

    /// The wire level for zenai, or null to send none.
    pub fn level(self: Effort) ?zenai.provider.Effort {
        return switch (self) {
            .null => null,
            inline else => |e| @field(zenai.provider.Effort, @tagName(e)),
        };
    }
};
const SearchEngine = @import("browser/tools/search.zig").Engine;

/// Controls how chatty `agent` mode is on stderr.
pub const AgentVerbosity = enum {
    /// REPL: spinner + per-turn summary. Non-REPL: final answer + errors only.
    low,
    /// + one `● [tool: …]` line per tool call.
    medium,
    /// + the matching `[result: …]` body for each call.
    high,

    pub fn atLeast(self: AgentVerbosity, min: AgentVerbosity) bool {
        return @backingInt(self) >= @backingInt(min);
    }
};

fn waitScriptFileValidator(allocator: Allocator, args: *std.process.Args.Iterator, target: *?[:0]const u8) !void {
    const path = args.next() orelse {
        log.fatal(.app, "missing argument value", .{ .arg = "--wait-script-file" });
        return error.InvalidArgument;
    };

    target.* = std.Io.Dir.cwd().readFileAllocOptions(lp.io, path, allocator, .limited(1024 * 1024), .of(u8), 0) catch |err| {
        log.fatal(.app, "failed to read file", .{ .arg = "--wait-script-file", .path = path, .err = err });
        return error.InvalidArgument;
    };
}

fn injectScriptFileValidator(
    allocator: Allocator,
    args: *std.process.Args.Iterator,
    list: *std.ArrayList([]const u8),
) !void {
    const path = args.next() orelse {
        log.fatal(.app, "missing argument value", .{ .arg = "--inject-script-file" });
        return error.InvalidArgument;
    };

    const bytes = std.Io.Dir.cwd().readFileAllocOptions(lp.io, path, allocator, .unlimited, .of(u8), null) catch |err| {
        log.fatal(.app, "failed to read file", .{ .arg = "--inject-script-file", .path = path, .err = err });
        return error.InvalidArgument;
    };

    return list.append(allocator, bytes);
}

/// Definition for all the commands and its arguments. See @cli.zig for further.
pub const Commands = cli.Builder(.{
    .{
        .name = "serve",
        .options = .{
            .{ .name = "host", .type = ?[]const u8 },
            .{ .name = "port", .type = ?u16 },
            .{ .name = "unix_socket", .type = ?[:0]const u8, .path = true },
            .{ .name = "advertise_host", .type = ?[]const u8 },
            // Repeatable; one server can speak several on the same port.
            .{ .name = "protocol", .type = Protocol, .multiple = true },
            .{ .name = "cdp_allow_timezone_override", .type = bool },
            .{ .name = "cdp_max_connections", .type = u16, .default = 16 },
            .{ .name = "cdp_max_pending_connections", .type = u16, .default = 128 },
            .{ .name = "cdp_max_message_size", .type = u32, .default = 1024 * 1024 },
            .{ .name = "cdp_max_http_message_size", .type = u32, .default = 1024 * 1024 },
            .{ .name = "http_session_timeout", .type = u32, .default = 60 },
            .{ .name = "remote_allow_origins", .type = []const u8, .multiple = true },
            .{ .name = "disable_metrics", .type = bool },
        },
        .shared_options = CommonOptions,
    },
    .{
        .name = "fetch",
        // One or more URLs; can be given out of order, interleaved with options.
        .positional = .{ .name = "url", .type = [:0]const u8, .multiple = true },
        .options = .{
            .{ .name = "dump", .type = ?DumpFormat, .validator = dumpValidator },
            .{ .name = "with_base", .type = bool },
            .{ .name = "with_frames", .type = bool },
            .{ .name = "strip_mode", .type = dump.Opts.Strip, .default = dump.Opts.Strip{} },
            .{ .name = "dump_selector", .type = ?[:0]const u8 },
            .{ .name = "dump_max_bytes", .type = ?u32 },
            .{ .name = "png_mode", .type = lp.screenshot.Mode, .default = .layout },
            .{ .name = "fail_on_http_error", .type = bool },
            .{ .name = "markdown_alternate", .type = bool },
            .{ .name = "wait_ms", .type = u32, .default = 5_000 },
            .{ .name = "wait_until", .type = ?WaitUntil },
            .{
                .name = "wait_script",
                .type = ?[:0]const u8,
                .variants = .{
                    .{ .name = "wait_script_file", .validator = waitScriptFileValidator, .path = true },
                },
            },
            .{ .name = "wait_selector", .type = ?[:0]const u8 },
            .{
                .name = "inject_script",
                .type = []const u8,
                .multiple = true,
                .variants = .{
                    .{ .name = "inject_script_file", .validator = injectScriptFileValidator, .path = true },
                },
            },
            .{ .name = "terminate_ms", .type = ?u32 },
            .{ .name = "json", .type = bool },
            .{ .name = "metrics", .type = bool },
        },
        .shared_options = CommonOptions,
    },
    .{
        .name = "mcp",
        .before_parse = mcpLogDefaults,
        .options = .{
            .{ .name = "port", .type = ?u16 },
            .{ .name = "host", .type = []const u8, .default = "127.0.0.1" },
            .{ .name = "cdp_port", .type = ?u16 },
            .{ .name = "http_session_timeout", .type = u32, .default = 0 },
            .{ .name = "tools", .type = ?McpTools, .validator = toolsValidator, .choices = &lp.mcp.tools.tool_names },
            .{ .name = "list_tools", .type = bool },
        },
        .shared_options = CommonOptions,
    },
    .{
        .name = "agent",
        .positional = .{ .name = "script_file", .type = ?[:0]const u8, .path = true },
        .options = .{
            .{ .name = "provider", .type = ?AiProvider },
            .{ .name = "model", .type = ?[:0]const u8 },
            .{ .name = "base_url", .type = ?[:0]const u8 },
            .{ .name = "system_prompt", .type = ?[:0]const u8 },
            .{ .name = "task", .type = ?[]const u8 },
            .{ .name = "temperature", .type = ?f32 },
            .{ .name = "trace", .type = ?[]const u8, .path = true },
            .{ .name = "trace_results", .type = bool },
            .{ .name = "save", .type = ?[]const u8, .path = true },
            .{ .name = "attach", .short = 'a', .type = []const u8, .multiple = true, .path = true },
            .{ .name = "verbosity", .type = ?AgentVerbosity },
            .{ .name = "effort", .type = ?Effort },
            .{ .name = "search_engine", .type = ?SearchEngine },
            .{ .name = "url", .type = ?[:0]const u8 },
            .{ .name = "list_models", .type = bool },
            .{ .name = "no_llm", .type = bool },
        },
        .shared_options = CommonOptions,
    },
    .{
        // Normalized to `.agent` in `parseArgs`; intentionally no LLM options.
        .name = "run",
        .positional = .{ .name = "script_file", .type = ?[:0]const u8, .path = true },
        .options = .{},
        .shared_options = CommonOptions,
    },
    .{ .name = "version", .options = .{
        .{ .name = "check", .type = bool },
    } },
    .{
        .name = "completion",
        .positional = .{ .name = "shell", .type = ?Shell },
        .options = .{},
    },
});

const RunMode = Commands.Enum;
pub const Mode = Commands.Union;
pub const Agent = @FieldType(Mode, "agent");

mode: Mode,
// The command as typed. Mirrors `mode`, except `run` normalizes to `.agent`
// for execution while this keeps `.run` for telemetry.
command: RunMode,
exec_name: []const u8,
http_headers: HttpHeaders,

fn modeNeedsHttp(mode: Mode) bool {
    return switch (mode) {
        .help => false,
        .version => |*opts| opts.check,
        else => true,
    };
}

pub fn init(allocator: Allocator, exec_name: []const u8, mode: Mode) !Config {
    var config = Config{
        .mode = mode,
        .command = std.meta.activeTag(mode),
        .exec_name = exec_name,
        .http_headers = undefined,
    };
    if (modeNeedsHttp(mode)) {
        config.http_headers = try HttpHeaders.init(allocator, &config);
    }

    switch (config.mode) {
        inline else => |*m| {
            if (@hasField(@TypeOf(m.*), "enable_external_stylesheets")) {
                if (m.enable_external_stylesheets) {
                    // map deprecated property onto updated one
                    m.load_resources.stylesheet = true;
                }
            }
            // The agent-facing modes read visibility, which is wrong without
            // external stylesheets: a menu hidden by an author class looks
            // open. An explicit --load-resources replaces this default.
            if (@hasField(@TypeOf(m.*), "load_resources")) {
                const given = m.load_resources != LoadResources{};
                if (!given and (config.command == .mcp or config.command == .agent)) {
                    m.load_resources.stylesheet = true;
                }
            }
        },
    }

    return config;
}

pub fn deinit(self: *const Config, allocator: Allocator) void {
    if (modeNeedsHttp(self.mode)) {
        self.http_headers.deinit(allocator);
    }
}

pub fn interactive(self: *const Config) bool {
    return switch (self.mode) {
        .fetch => false,
        .serve, .mcp => true,
        .agent => |*opts| opts.script_file == null,
        else => unreachable,
    };
}

pub fn tlsVerifyHost(self: *const Config) bool {
    return switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| !opts.insecure_disable_tls_host_verification,
        // `version --check` talks to the release endpoint; always verify.
        .version => true,
        else => unreachable,
    };
}

pub fn obeyCors(self: *const Config) bool {
    return switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| opts.disable_features.cors == false,
        else => unreachable,
    };
}

pub fn obeyRobots(self: *const Config) bool {
    return switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| opts.obey_robots,
        else => unreachable,
    };
}

pub fn robotStoreEntryLimit(self: *const Config) u32 {
    return switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| opts.robot_store_entry_limit.?,
        else => 1000,
    };
}

pub fn corsStoreEntryLimit(self: *const Config) u32 {
    return switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| opts.cors_store_entry_limit.?,
        else => 1000,
    };
}

pub fn httpVersion(self: *const Config) HttpVersion {
    return switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| opts.http_version,
        else => unreachable,
    };
}

pub fn experimentalFeatures(self: *const Config) ExperimentalFeatures {
    return switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| opts.experimental_features,
        else => unreachable,
    };
}

pub fn watchdogMs(self: *const Config) ?u32 {
    return switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| {
            const ms = opts.watchdog_ms orelse 30000;
            return if (ms == 0) null else ms;
        },
        else => unreachable,
    };
}

pub fn loadResources(self: *const Config) LoadResources {
    return switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| opts.load_resources,
        else => unreachable,
    };
}

pub fn v8Flags(self: *const Config) ?[]const u8 {
    return switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| opts.v8_flags_unsafe,
        else => unreachable,
    };
}

pub fn v8GCAutoMinMb(self: *const Config) ?u16 {
    const mb = switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| opts.v8_gc_auto_min_mb orelse 32,
        else => unreachable,
    };
    return if (mb == 0) null else mb;
}

pub fn v8GCRequestMin(self: *const Config) ?u64 {
    const mb = switch (self.mode) {
        .fetch => |*opts| opts.v8_gc_request_min_mb orelse opts.v8_gc_hint_floor_mb,
        inline .serve, .mcp, .agent => |*opts| opts.v8_gc_request_min_mb orelse opts.v8_gc_hint_floor_mb orelse 1,
        else => unreachable,
    } orelse return null;

    return 1024 * 1024 * @as(u64, @intCast(mb));
}

pub fn v8MaxHeapMb(self: *const Config) ?u32 {
    return switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| opts.v8_max_heap_mb,
        else => unreachable,
    };
}

pub fn v8MaglevInvocationCount(self: *const Config) u16 {
    return switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| opts.v8_maglev_invocation_count orelse 2000,
        else => unreachable,
    };
}

pub fn httpProxy(self: *const Config) ?[:0]const u8 {
    return switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| opts.http_proxy,
        .version => null,
        else => unreachable,
    };
}

pub fn httpHeaders(self: *const Config) []const HttpHeader {
    return switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| opts.http_header.items,
        else => &.{},
    };
}

fn proxyBearerToken(self: *const Config) ?[:0]const u8 {
    return switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| opts.proxy_bearer_token,
        else => null,
    };
}

pub fn httpMaxConcurrent(self: *const Config) u16 {
    return switch (self.mode) {
        .serve => |*opts| opts.http_max_concurrent orelse std.math.clamp(opts.cdp_max_connections *| 8, 40, 256),
        inline .fetch, .mcp, .agent => |*opts| opts.http_max_concurrent orelse 40,
        else => unreachable,
    };
}

pub fn httpMaxHostOpen(self: *const Config) u8 {
    return switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| opts.http_max_host_open orelse 6,
        else => unreachable,
    };
}

pub fn httpNavDelay(self: *const Config) ?u32 {
    const ms = switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| opts.http_nav_delay,
        else => unreachable,
    } orelse return null;
    return if (ms == 0) null else ms;
}

pub fn httpNavBurst(self: *const Config) u32 {
    const burst = switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| opts.http_nav_burst,
        else => unreachable,
    } orelse 1;
    return @max(burst, 1);
}

pub fn httpConnectTimeout(self: *const Config) u31 {
    return switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| opts.http_connect_timeout orelse 8000,
        .version => 0,
        else => unreachable,
    };
}

pub fn httpTimeout(self: *const Config) u31 {
    return switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| opts.http_timeout orelse 15000,
        .version => 5000,
        else => unreachable,
    };
}

// https://fetch.spec.whatwg.org/#http-redirect-fetch
// "If request’s redirect count is 20, then return a network error."
pub fn httpMaxRedirects(_: *const Config) u8 {
    return 20;
}

pub fn httpMaxResponseSize(self: *const Config) ?usize {
    return switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| opts.http_max_response_size,
        else => unreachable,
    };
}

pub fn wsMaxConcurrent(self: *const Config) u16 {
    return switch (self.mode) {
        .serve => |*opts| opts.ws_max_concurrent orelse std.math.clamp(opts.cdp_max_connections *| 8, 40, 256),
        inline .fetch, .mcp, .agent => |*opts| opts.ws_max_concurrent orelse 40,
        else => unreachable,
    };
}

/// Resolve --verbosity. Explicit value wins. Else: --task with stderr
/// captured (pipe/file) defaults to .high so benchmark harnesses and
/// other programmatic consumers get the [tool/result] trace; REPL and
/// --task on a TTY default to .low.
pub fn agentVerbosity(opts: Agent) AgentVerbosity {
    if (opts.verbosity) |v| return v;
    const piped_one_shot = opts.task != null and !stderrIsTty();
    return if (piped_one_shot) .high else .low;
}

/// `isatty(STDERR)` is a syscall and `agentVerbosity` is on the log hot
/// path (every gate check resolves through it). Cache once — the fd
/// doesn't change after process start.
var stderr_tty_cached: bool = undefined;
var stderr_tty_once = lp.once(initStderrTty);
fn initStderrTty() void {
    stderr_tty_cached = std.Io.File.stderr().isTty(lp.io) catch false;
}
pub fn stderrIsTty() bool {
    stderr_tty_once.call();
    return stderr_tty_cached;
}

fn userAgentSuffix(self: *const Config) ?[]const u8 {
    return switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| opts.user_agent_suffix,
        else => null,
    };
}

pub fn userAgent(self: *const Config) ?[]const u8 {
    return switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| opts.user_agent,
        else => null,
    };
}

pub fn locale(self: *const Config) [:0]const u8 {
    return switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| opts.locale,
        else => HttpHeaders.default_locale,
    };
}

pub fn timezone(self: *const Config) ?[:0]const u8 {
    return switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| opts.timezone,
        else => null,
    };
}

pub fn httpCacheDir(self: *const Config) ?[]const u8 {
    return switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| opts.http_cache_dir,
        else => null,
    };
}

pub fn httpDebug(self: *const Config) bool {
    return switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| opts.http_debug,
        else => false,
    };
}

pub fn httpCurves(self: *const Config) ?[:0]const u8 {
    return switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| opts.http_curves,
        else => null,
    };
}

pub fn renderFonts(self: *const Config) []const []const u8 {
    return switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| opts.render_font.items,
        else => &.{},
    };
}

pub fn httpCacheEntryLimit(self: *const Config) u32 {
    return switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| opts.http_cache_entry_limit.?,
        else => 1000,
    };
}

pub fn cookieFile(self: *const Config) ?[]const u8 {
    return switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| opts.cookie,
        else => null,
    };
}

pub fn cookieJarFile(self: *const Config) ?[]const u8 {
    return switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| opts.cookie_jar,
        else => null,
    };
}

pub fn port(self: *const Config) u16 {
    return switch (self.mode) {
        .serve => |*opts| opts.port orelse 9222,
        .mcp => |*opts| opts.cdp_port orelse 0,
        else => unreachable,
    };
}

// Optional in the option table so --unix-socket can reject an explicit one.
pub fn serveHost(self: *const Config) []const u8 {
    return self.mode.serve.host orelse "127.0.0.1";
}

pub fn advertiseHost(self: *const Config) []const u8 {
    return switch (self.mode) {
        .serve => |*opts| opts.advertise_host orelse advertiseHostFallback(self.serveHost()),
        .mcp => "127.0.0.1",
        else => unreachable,
    };
}

// The --advertise-host value when the operator set one. Unlike
// advertiseHost() there is no fallback: only an explicit choice may widen the
// Host check (see isAllowedHost in server/http.zig).
pub fn explicitAdvertiseHost(self: *const Config) ?[]const u8 {
    return switch (self.mode) {
        .serve => |*opts| opts.advertise_host,
        else => null,
    };
}

// The origins (or `*`) a WebSocket upgrade may carry, as Chrome's flag of
// the same name. Empty, any Origin is rejected.
pub fn remoteAllowOrigins(self: *const Config) []const []const u8 {
    return switch (self.mode) {
        .serve => |*opts| opts.remote_allow_origins.items,
        else => &.{},
    };
}

fn advertiseHostFallback(host: []const u8) []const u8 {
    if (isHostWildcard(host)) {
        return "127.0.0.1";
    }
    return host;
}

// True when serve is binding a wildcard address (e.g. Docker --host
// 0.0.0.0) without an explicit --advertise-host. /json/version replaces
// the wildcard with 127.0.0.1 in advertiseHostFallback so the URL stays
// resolvable, but the caller still benefits from emitting a guidance log.
pub fn bindIsWildcard(self: *const Config) bool {
    return switch (self.mode) {
        .serve => |*opts| opts.advertise_host == null and isHostWildcard(self.serveHost()),
        else => false,
    };
}

fn isHostWildcard(host: []const u8) bool {
    return std.mem.eql(u8, host, "0.0.0.0") or std.mem.eql(u8, host, "::");
}

pub fn webBotAuth(self: *const Config) ?WebBotAuthConfig {
    return switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| WebBotAuthConfig{
            .key_file = opts.web_bot_auth_key_file orelse return null,
            .keyid = opts.web_bot_auth_keyid orelse return null,
            .domain = opts.web_bot_auth_domain orelse return null,
        },
        else => null,
    };
}

pub fn blockPrivateNetworks(self: *const Config) bool {
    return switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| opts.block_private_networks,
        else => unreachable,
    };
}

pub fn blockCidrs(self: *const Config) ?[]const u8 {
    return switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| opts.block_cidrs,
        else => unreachable,
    };
}

pub fn blockedUrlPatterns(self: *const Config) ?std.mem.SplitIterator(u8, .scalar) {
    const patterns = switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| opts.block_urls,
        else => unreachable,
    } orelse return null;
    return std.mem.splitScalar(u8, patterns, ',');
}

pub fn adblockLists(self: *const Config) ?std.mem.SplitIterator(u8, .scalar) {
    const paths = switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| opts.adblock_lists,
        else => unreachable,
    } orelse return null;
    return std.mem.splitScalar(u8, paths, ',');
}

pub const Protocol = enum {
    cdp,
    webdriver,
};

pub fn protocols(self: *const Config) []const Protocol {
    return switch (self.mode) {
        .serve => |*opts| if (opts.protocol.items.len == 0) &.{.cdp} else opts.protocol.items,
        .mcp => &.{.cdp},
        else => unreachable,
    };
}

pub fn maxConnections(self: *const Config) u16 {
    return switch (self.mode) {
        .serve => |*opts| opts.cdp_max_connections,
        .mcp => 16,
        .fetch, .agent => 0,
        else => unreachable,
    };
}

// Null disables the reaper: sessions then only end on DELETE.
pub fn httpSessionTimeout(self: *const Config) ?u64 {
    return switch (self.mode) {
        inline .serve, .mcp => |*opts| if (opts.http_session_timeout == 0) null else @as(u64, opts.http_session_timeout) * 1000,
        else => unreachable,
    };
}

/// The tools the MCP server exposes: every one unless `--tools` named some.
pub fn mcpTools(self: *const Config) McpTools {
    return switch (self.mode) {
        .mcp => |*opts| opts.tools orelse .full,
        else => .full,
    };
}

pub fn maxPendingConnections(self: *const Config) u31 {
    return switch (self.mode) {
        .serve => |*opts| opts.cdp_max_pending_connections,
        .mcp => 128,
        else => unreachable,
    };
}

/// Off by default: the override moves the time zone of the whole process, so
/// every connection sees it, not only the one that asked.
pub fn cdpAllowTimezoneOverride(self: *const Config) bool {
    return switch (self.mode) {
        .serve => |*opts| opts.cdp_allow_timezone_override,
        else => false,
    };
}

pub fn cdpMaxMessageSize(self: *const Config) u32 {
    return switch (self.mode) {
        .serve => |*opts| opts.cdp_max_message_size,
        else => unreachable,
    };
}

pub fn metricsEndpointEnabled(self: *const Config) bool {
    return switch (self.mode) {
        .serve => |*opts| !opts.disable_metrics,
        else => unreachable,
    };
}

pub fn dumpMetricsOnExit(self: *const Config) bool {
    return switch (self.mode) {
        .fetch => |*opts| opts.metrics,
        else => false,
    };
}

pub fn cdpMaxHTTPMessageSize(self: *const Config) u32 {
    return switch (self.mode) {
        .serve => |*opts| opts.cdp_max_http_message_size,
        else => unreachable,
    };
}

/// Returns the user-supplied certificate store (`--ca-cert`/`--ca-path`),
/// if any was loaded during argument parsing. The caller takes ownership.
pub fn customCertStore(self: *const Config) ?*crypto.X509_STORE {
    return switch (self.mode) {
        inline .serve, .fetch, .mcp, .agent => |*opts| {
            const store = opts.cert.store orelse return null;
            // Validators guarantee a created store loaded something.
            lp.assert(opts.cert.count > 0, "empty custom cert store", .{});
            return store;
        },
        else => null,
    };
}

pub const DumpFormat = enum {
    html,
    markdown,
    png,
    pdf,
    wpt,
    semantic_tree,
    semantic_tree_text,
    structured_data,
};

pub const Shell = enum { bash, fish, zsh };

pub const WaitUntil = enum {
    load,
    domcontentloaded,
    networkalmostidle,
    networkidle,
    settled,
    done,
};

/// HTTP header values shared across Http and Client.
/// Must be initialized with an allocator that outlives all HTTP connections.
pub const HttpHeaders = struct {
    const user_agent_base: [:0]const u8 = "Lightpanda/1.0";

    const Brand = struct {
        brand: [:0]const u8,
        version: [:0]const u8,
        full_version: []const u8,
    };

    /// Source of truth for client-hints brand data. Both the Sec-Ch-Ua
    /// HTTP header and navigator.userAgentData.brands derive from this
    /// list, so the two sides cannot drift.
    pub const brands = [_]Brand{
        .{ .brand = "Lightpanda", .version = "1", .full_version = lp.build_config.version },
    };

    pub const platform: [:0]const u8 = switch (builtin.target.os.tag) {
        .macos => "macOS",
        .windows => "Windows",
        .linux => "Linux",
        .freebsd => "FreeBSD",
        else => "Unknown",
    };

    pub const sec_ch_ua_platform: [:0]const u8 = "\"" ++ platform ++ "\"";

    pub const sec_ch_ua: [:0]const u8 = blk: {
        var out: [:0]const u8 = "";
        for (brands, 0..) |b, i| {
            const sep = if (i == 0) "" else ", ";
            out = out ++ sep ++ "\"" ++ b.brand ++ "\";v=\"" ++ b.version ++ "\"";
        }
        break :blk out;
    };

    pub const sec_ch_ua_full_version_list: [:0]const u8 = blk: {
        var out: [:0]const u8 = "";
        for (brands, 0..) |b, i| {
            const sep = if (i == 0) "" else ", ";
            out = out ++ sep ++ "\"" ++ b.brand ++ "\";v=\"" ++ b.full_version ++ "\"";
        }
        break :blk out;
    };

    // The neutral default: some bot-protection frontends (e.g. Akamai on
    // canada.ca) RST the HTTP/2 stream when a client sends Accept-Encoding
    // without Accept-Language.
    const default_locale: [:0]const u8 = "en-US";

    // Document-navigation Accept value Chrome sends.
    pub const navigation_accept: [:0]const u8 = "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8";

    user_agent: [:0]const u8, // User agent value (e.g. "Lightpanda/1.0")

    proxy_bearer_header: ?[:0]const u8,

    accept_language: AcceptLanguage,

    /// An Accept-Language header and the tags it lists, which is what
    /// navigator.languages reports (Chrome keeps the two in step).
    pub const AcceptLanguage = struct {
        header: [:0]const u8,
        // Sub-slices of `header`.
        languages: []const []const u8,

        pub fn init(allocator: Allocator, value: []const u8) !AcceptLanguage {
            const header = try allocator.dupeSentinel(u8, value, 0);
            errdefer allocator.free(header);

            var languages: std.ArrayList([]const u8) = .empty;
            errdefer languages.deinit(allocator);

            var it = std.mem.splitScalar(u8, header, ',');
            while (it.next()) |item| {
                const end = std.mem.findScalar(u8, item, ';') orelse item.len;
                const tag = std.mem.trim(u8, item[0..end], " \t");
                if (tag.len > 0) {
                    try languages.append(allocator, tag);
                }
            }

            return .{
                .header = header,
                .languages = try languages.toOwnedSlice(allocator),
            };
        }

        pub fn deinit(self: *const AcceptLanguage, allocator: Allocator) void {
            allocator.free(self.languages);
            allocator.free(self.header);
        }
    };

    pub fn init(allocator: Allocator, config: *const Config) !HttpHeaders {
        const user_agent: [:0]const u8 = if (config.userAgent()) |ua|
            try allocator.dupeSentinel(u8, ua, 0)
        else if (config.userAgentSuffix()) |suffix|
            try allocator.printSentinel("{s} {s}", .{ user_agent_base, suffix }, 0)
        else
            user_agent_base;
        errdefer if (config.userAgent() != null or config.userAgentSuffix() != null) allocator.free(user_agent);

        const proxy_bearer_header: ?[:0]const u8 = if (config.proxyBearerToken()) |token|
            try allocator.printSentinel("Proxy-Authorization: Bearer {s}", .{token}, 0)
        else
            null;
        errdefer if (proxy_bearer_header) |hdr| allocator.free(hdr);

        var buf: [64]u8 = undefined;
        const accept_language: AcceptLanguage = try .init(allocator, acceptLanguageFor(&buf, config.locale()));

        return .{
            .user_agent = user_agent,
            .proxy_bearer_header = proxy_bearer_header,
            .accept_language = accept_language,
        };
    }

    pub fn deinit(self: *const HttpHeaders, allocator: Allocator) void {
        if (self.proxy_bearer_header) |hdr| {
            allocator.free(hdr);
        }
        if (self.user_agent.ptr != user_agent_base.ptr) {
            allocator.free(self.user_agent);
        }
        self.accept_language.deinit(allocator);
    }

    /// Chrome's shape: the tag, then its language alone, then English as a
    /// last resort, with descending q values. `buf` must hold the longest
    /// output for a tag that passed validateLocale (35 + 24 bytes).
    fn acceptLanguageFor(buf: *[64]u8, tag: []const u8) []const u8 {
        const primary = tag[0 .. std.mem.findScalar(u8, tag, '-') orelse tag.len];
        var w: std.Io.Writer = .fixed(buf);
        w.writeAll(tag) catch unreachable;
        var q: u8 = 9;
        if (primary.len != tag.len) {
            w.print(",{s};q=0.{d}", .{ primary, q }) catch unreachable;
            q -= 1;
        }
        if (!std.ascii.eqlIgnoreCase(primary, "en")) {
            w.print(",en;q=0.{d}", .{q}) catch unreachable;
        }
        return w.buffered();
    }
};

pub fn printUsageAndExit(self: *const Config, allocator: Allocator, help_for: RunMode, success: bool) !void {
    const exec_name = self.exec_name;
    const Help = @import("help.zon");
    const info_or_warn = if (comptime lp.IS_DEBUG) "info" else "warn";
    const pretty_or_logfmt = if (comptime lp.IS_DEBUG) "pretty" else "logfmt";
    const comptimePrint = std.fmt.comptimePrint;

    const text = switch (help_for) {
        // Requested help for everything.
        .help => text: {
            const template = comptimePrint(
                \\{s}
                \\
            , .{Help.general});
            break :text try allocator.print(template, .{exec_name});
        },
        inline .fetch, .serve, .mcp, .agent, .run => |tag| text: {
            const template = comptimePrint(
                \\{s}
                \\
                \\{s}
                \\
            , .{ @field(Help, @tagName(tag)), Help.common_options });
            break :text try allocator.print(template, .{ exec_name, info_or_warn, pretty_or_logfmt });
        },
        inline .version, .completion => |tag| text: {
            const template = @field(Help, @tagName(tag)) ++ "\n";
            break :text try allocator.print(template, .{exec_name});
        },
    };
    defer allocator.free(text);

    if (success) {
        printPaged(allocator, text);
        return std.process.cleanExit(lp.io);
    }
    var stderr = std.Io.File.stderr().writerStreaming(lp.io, &.{});
    stderr.interface.writeAll(text) catch {};
    std.process.exit(1);
}

fn printPlain(text: []const u8) void {
    var stdout = std.Io.File.stdout().writerStreaming(lp.io, &.{});
    stdout.interface.writeAll(text) catch {};
}

/// Pages explicitly requested help through $PAGER (fallback: less) when
/// stdout is an interactive terminal; prints plainly otherwise.
fn printPaged(allocator: Allocator, text: []const u8) void {
    const is_tty = std.Io.File.stdout().isTty(lp.io) catch false;
    if (!is_tty) {
        return printPlain(text);
    }
    const term = if (std.c.getenv("TERM")) |t| std.mem.span(t) else "";
    if (term.len == 0 or std.mem.eql(u8, term, "dumb")) {
        return printPlain(text);
    }

    const pager = if (std.c.getenv("PAGER")) |p| std.mem.span(p) else "";
    const argv: []const []const u8 = if (pager.len > 0)
        &.{ "/bin/sh", "-c", pager }
    else
        &.{ "less", "-FIRX" };

    // Pass the real environment so the pager sees TERM/LESS.
    var environ_map = lp.environMap(allocator) catch return printPlain(text);
    defer environ_map.deinit();

    // lp.io cannot spawn children: failing allocator, empty environ (no PATH).
    var pager_threaded: std.Io.Threaded = .init(allocator, .{ .environ = lp.environ() });
    defer pager_threaded.deinit();
    const pager_io = pager_threaded.io();

    var child = std.process.spawn(pager_io, .{
        .argv = argv,
        .environ_map = &environ_map,
        .stdin = .pipe,
    }) catch return printPlain(text);

    if (child.stdin) |stdin| {
        var writer = stdin.writerStreaming(pager_io, &.{});
        // A write error here is the pager exiting early (user quit, or the
        // command failed) — wait() below decides which.
        writer.interface.writeAll(text) catch {};
        stdin.close(pager_io);
        child.stdin = null;
    }

    const term_result = child.wait(pager_io) catch return printPlain(text);
    const clean_exit = term_result == .exited and term_result.exited == 0;
    // Quitting the pager early is still exit 0; a non-zero exit means the
    // pager failed (e.g. $PAGER not found) and the help was never shown.
    if (!clean_exit) {
        printPlain(text);
    }
}

pub fn parseArgs(allocator: Allocator, proc_args: std.process.Args) !Config {
    const exec_name, var command = try Commands.parse(allocator, proc_args);
    const invoked = std.meta.activeTag(command);
    // Rewrite `run` to `.agent` so nothing downstream needs a `.run` case.
    if (command == .run) {
        const run = command.run;
        if (run.script_file == null) {
            log.fatal(.app, "missing script file", .{ .hint = "usage: lightpanda run <script.js | ->" });
            return error.MissingArgument;
        }
        // run's fields are a strict subset of Agent's (compile error otherwise).
        var agent_opts: Agent = .{};
        inline for (@typeInfo(@TypeOf(run)).@"struct".field_names) |field_name| {
            @field(agent_opts, field_name) = @field(run, field_name);
        }
        command = .{ .agent = agent_opts };
    }

    if (command == .serve) {
        if (command.serve.unix_socket) |path| {
            const opts = command.serve;
            if (opts.host != null or opts.port != null or opts.advertise_host != null) {
                log.fatal(.app, "invalid argument", .{ .arg = "--unix-socket", .hint = "cannot be combined with --host, --port or --advertise-host" });
                return error.InvalidArgument;
            }
            // `:` would end the path in the advertised ws+unix:// URL.
            if (std.fs.path.isAbsolute(path) == false or std.mem.findScalar(u8, path, ':') != null) {
                log.fatal(.app, "invalid argument", .{ .arg = "--unix-socket", .value = path, .hint = "must be an absolute path without ':'" });
                return error.InvalidArgument;
            }
            if (path.len >= @sizeOf(@FieldType(std.posix.sockaddr.un, "path"))) {
                log.fatal(.app, "invalid argument", .{ .arg = "--unix-socket", .value = path, .hint = "path is too long" });
                return error.InvalidArgument;
            }
        }
    }

    if (command == .fetch and command.fetch.url.items.len == 0) {
        log.fatal(.app, "missing URL", .{ .hint = "usage: lightpanda fetch <url>... [OPTIONS]" });
        return error.MissingArgument;
    }

    if (command == .fetch) {
        const opts = command.fetch;
        if (opts.with_frames) {
            const supported = if (opts.dump) |d| switch (d) {
                .html, .markdown, .semantic_tree, .semantic_tree_text => true,
                .png, .pdf, .wpt, .structured_data => false,
            } else false;
            if (!supported) {
                log.fatal(.app, "invalid argument", .{
                    .arg = "--with-frames",
                    .dump = opts.dump,
                    .hint = "requires --dump html, markdown, semantic_tree, or semantic_tree_text",
                });
                return error.InvalidArgument;
            }
        }
    }

    // Agent mode quiets page-driven `console.error` noise unless
    // verbosity=high. Depends on --verbosity/--task, so it can only be
    // resolved after the options are parsed; an explicit --log-level wins.
    if (command == .agent) {
        const opts = command.agent;
        if (opts.log_level == null and agentVerbosity(opts) != .high) {
            log.opts.level = .err;
        }
    }

    var config = try Config.init(allocator, exec_name, command);
    config.command = invoked;
    return config;
}

test "Config: adblockLists splits comma-separated paths" {
    var config = try Config.init(std.testing.allocator, "test", .{ .serve = .{
        .adblock_lists = "easylist.txt,easyprivacy.txt",
    } });
    defer config.deinit(std.testing.allocator);

    var paths = config.adblockLists().?;
    try std.testing.expectEqualStrings("easylist.txt", paths.next().?);
    try std.testing.expectEqualStrings("easyprivacy.txt", paths.next().?);
    try std.testing.expectEqual(null, paths.next());
}

test "Config: blockedUrlPatterns splits comma-separated patterns" {
    var config = try Config.init(std.testing.allocator, "test", .{ .serve = .{
        .block_urls = "*doubleclick*,*://*/*.png",
    } });
    defer config.deinit(std.testing.allocator);

    var patterns = config.blockedUrlPatterns().?;
    try std.testing.expectEqualStrings("*doubleclick*", patterns.next().?);
    try std.testing.expectEqualStrings("*://*/*.png", patterns.next().?);
    try std.testing.expectEqual(null, patterns.next());
}

// /json/version must never advertise a wildcard bind address because
// clients (Chromedp, Playwright MCP, etc.) cannot dial 0.0.0.0/::. See
// issue #1922.
test "Config: advertiseHost falls back to loopback for wildcard binds" {
    {
        var config = try Config.init(std.testing.allocator, "test", .{ .serve = .{
            .host = "0.0.0.0",
        } });
        defer config.deinit(std.testing.allocator);
        try std.testing.expect(config.bindIsWildcard());
        try std.testing.expectEqualStrings("127.0.0.1", config.advertiseHost());
    }
    {
        var config = try Config.init(std.testing.allocator, "test", .{ .serve = .{
            .host = "::",
        } });
        defer config.deinit(std.testing.allocator);
        try std.testing.expect(config.bindIsWildcard());
        try std.testing.expectEqualStrings("127.0.0.1", config.advertiseHost());
    }
}

test "Config: advertiseHost honors explicit --advertise-host override" {
    var config = try Config.init(std.testing.allocator, "test", .{ .serve = .{
        .host = "0.0.0.0",
        .advertise_host = "192.168.0.5",
    } });
    defer config.deinit(std.testing.allocator);
    // The explicit --advertise-host silences the wildcard guidance log.
    try std.testing.expect(!config.bindIsWildcard());
    try std.testing.expectEqualStrings("192.168.0.5", config.advertiseHost());
}

test "Config: advertiseHost preserves concrete host when not a wildcard" {
    var config = try Config.init(std.testing.allocator, "test", .{ .serve = .{
        .host = "127.0.0.1",
    } });
    defer config.deinit(std.testing.allocator);
    try std.testing.expect(!config.bindIsWildcard());
    try std.testing.expectEqualStrings("127.0.0.1", config.advertiseHost());
}

/// `parseArgs` for an argv. Windows hands a process one command line
/// instead, which is built from `argv` here.
fn parseTestArgs(allocator: Allocator, argv: []const [*:0]const u8) !Config {
    if (comptime builtin.os.tag != .windows) {
        return parseArgs(allocator, .{ .vector = argv });
    }

    var utf8_buf: [1024]u8 = undefined;
    var utf16_buf: [1024]u16 = undefined;
    const command_line = windowsCommandLine(&utf8_buf, argv);
    const len = try std.unicode.utf8ToUtf16Le(&utf16_buf, command_line);
    return parseArgs(allocator, .{ .vector = utf16_buf[0..len] });
}

/// Joins `argv` into a command line, quoted so that Windows' argument
/// parsing gives the same arguments back.
fn windowsCommandLine(buf: []u8, argv: []const [*:0]const u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    for (argv, 0..) |arg_ptr, i| {
        const arg = std.mem.span(arg_ptr);
        if (i != 0) w.writeByte(' ') catch unreachable;

        const quoted = arg.len == 0 or std.mem.findAny(u8, arg, " \t\r\n\"") != null;
        if (quoted) w.writeByte('"') catch unreachable;
        var backslashes: usize = 0;
        for (arg) |c| {
            switch (c) {
                '\\' => backslashes += 1,
                '"' => {
                    // Backslashes before a quote are doubled, and one more
                    // escapes the quote itself.
                    w.splatByteAll('\\', backslashes + 1) catch unreachable;
                    backslashes = 0;
                },
                else => backslashes = 0,
            }
            w.writeByte(c) catch unreachable;
        }
        if (quoted) {
            // So are those before the closing quote.
            w.splatByteAll('\\', backslashes) catch unreachable;
            w.writeByte('"') catch unreachable;
        }
    }
    return w.buffered();
}

test "Config: parseArgs refuses a mozilla user-agent" {
    log.expectLog(&.{.app});
    const argv = [_][*:0]const u8{ "lightpanda", "fetch", "--user-agent", "mozilla/1.0" };
    try std.testing.expectError(error.InvalidArgument, parseTestArgs(std.testing.allocator, &argv));
}

test "Config: parseArgs --v8-maglev-invocation-count" {
    // parseArgs allocations live for the process; an arena stands in for main's.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    {
        const argv = [_][*:0]const u8{ "lightpanda", "fetch", "https://example.com" };
        const config = try parseTestArgs(arena.allocator(), &argv);
        try std.testing.expectEqual(2000, config.v8MaglevInvocationCount());
    }
    {
        const argv = [_][*:0]const u8{ "lightpanda", "serve", "--v8-maglev-invocation-count", "1" };
        const config = try parseTestArgs(arena.allocator(), &argv);
        try std.testing.expectEqual(1, config.v8MaglevInvocationCount());
    }
    {
        const argv = [_][*:0]const u8{ "lightpanda", "serve", "--v8-maglev-invocation-count", "16000" };
        const config = try parseTestArgs(arena.allocator(), &argv);
        try std.testing.expectEqual(16000, config.v8MaglevInvocationCount());
    }
    for ([_][*:0]const u8{ "0", "16001", "70000", "x" }) |value| {
        log.expectLog(&.{.app});
        const argv = [_][*:0]const u8{ "lightpanda", "fetch", "--v8-maglev-invocation-count", value };
        try std.testing.expectError(error.InvalidArgument, parseTestArgs(arena.allocator(), &argv));
    }
}

test "Config: parseArgs --http-version" {
    // parseArgs allocations live for the process; an arena stands in for main's.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    {
        const argv = [_][*:0]const u8{ "lightpanda", "fetch", "https://example.com" };
        const config = try parseTestArgs(arena.allocator(), &argv);
        try std.testing.expectEqual(.auto, config.httpVersion());
    }
    {
        const argv = [_][*:0]const u8{ "lightpanda", "serve", "--http-version", "1.1" };
        const config = try parseTestArgs(arena.allocator(), &argv);
        try std.testing.expectEqual(.@"1.1", config.httpVersion());
    }
    {
        log.expectLog(&.{.app});
        const argv = [_][*:0]const u8{ "lightpanda", "fetch", "--http-version", "3" };
        try std.testing.expectError(error.InvalidArgument, parseTestArgs(std.testing.allocator, &argv));
    }
}

test "Config: parseArgs --http-session-timeout" {
    // parseArgs allocations live for the process; an arena stands in for main's.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    {
        const argv = [_][*:0]const u8{ "lightpanda", "serve" };
        const config = try parseTestArgs(arena.allocator(), &argv);
        try std.testing.expectEqual(60_000, config.httpSessionTimeout());
    }
    {
        // 0 disables the reaper
        const argv = [_][*:0]const u8{ "lightpanda", "serve", "--http-session-timeout", "0" };
        const config = try parseTestArgs(arena.allocator(), &argv);
        try std.testing.expectEqual(null, config.httpSessionTimeout());
    }
    {
        const argv = [_][*:0]const u8{ "lightpanda", "mcp" };
        const config = try parseTestArgs(arena.allocator(), &argv);
        try std.testing.expectEqual(null, config.httpSessionTimeout());
    }
    {
        const argv = [_][*:0]const u8{ "lightpanda", "mcp", "--http-session-timeout", "600" };
        const config = try parseTestArgs(arena.allocator(), &argv);
        try std.testing.expectEqual(600_000, config.httpSessionTimeout());
    }
    {
        const argv = [_][*:0]const u8{ "lightpanda", "mcp", "--http-session-timeout", "0" };
        const config = try parseTestArgs(arena.allocator(), &argv);
        try std.testing.expectEqual(null, config.httpSessionTimeout());
    }
}

test "Config: mcp --tools and --list-tools" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    {
        const argv = [_][*:0]const u8{ "lightpanda", "mcp" };
        const config = try parseTestArgs(arena.allocator(), &argv);
        try std.testing.expectEqual(McpTools.full, config.mcpTools());
        try std.testing.expectEqual(false, config.mode.mcp.list_tools);
    }
    {
        const argv = [_][*:0]const u8{ "lightpanda", "mcp", "--tools", "goto,tree" };
        const config = try parseTestArgs(arena.allocator(), &argv);
        try std.testing.expectEqual(try lp.mcp.tools.parseEnabled("tree,goto"), config.mcpTools());
    }
    {
        const argv = [_][*:0]const u8{ "lightpanda", "mcp", "--tools", "goto", "--tools", "tree,goto" };
        const config = try parseTestArgs(arena.allocator(), &argv);
        try std.testing.expectEqual(try lp.mcp.tools.parseEnabled("goto,tree"), config.mcpTools());
    }
    {
        log.expectLog(&.{.app});
        const argv = [_][*:0]const u8{ "lightpanda", "mcp", "--tools", "goto,markdwon" };
        try std.testing.expectError(error.InvalidArgument, parseTestArgs(arena.allocator(), &argv));
    }
    {
        const argv = [_][*:0]const u8{ "lightpanda", "mcp", "--list-tools" };
        const config = try parseTestArgs(arena.allocator(), &argv);
        try std.testing.expectEqual(true, config.mode.mcp.list_tools);
    }
    {
        log.expectLog(&.{.app});
        const argv = [_][*:0]const u8{ "lightpanda", "mcp", "--tools" };
        try std.testing.expectError(error.MissingArgument, parseTestArgs(arena.allocator(), &argv));
    }
}

test "Config: httpMaxConcurrent default scales with --cdp-max-connections on serve" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const cases = [_]struct { argv: []const [*:0]const u8, expected: u16 }{
        .{ .argv = &.{ "lightpanda", "serve" }, .expected = 128 },
        .{ .argv = &.{ "lightpanda", "serve", "--cdp-max-connections", "2" }, .expected = 40 },
        .{ .argv = &.{ "lightpanda", "serve", "--cdp-max-connections", "100" }, .expected = 256 },
        .{ .argv = &.{ "lightpanda", "serve", "--cdp-max-connections", "65535" }, .expected = 256 },
        .{ .argv = &.{ "lightpanda", "serve", "--cdp-max-connections", "100", "--http-max-concurrent", "1000" }, .expected = 1000 },
        .{ .argv = &.{ "lightpanda", "serve", "--http-max-concurrent", "10" }, .expected = 10 },
        .{ .argv = &.{ "lightpanda", "fetch", "https://example.com" }, .expected = 40 },
        .{ .argv = &.{ "lightpanda", "mcp" }, .expected = 40 },
    };
    for (cases) |case| {
        const config = try parseTestArgs(arena.allocator(), case.argv);
        try std.testing.expectEqual(case.expected, config.httpMaxConcurrent());
    }
}

test "Config: wsMaxConcurrent default scales with --cdp-max-connections on serve" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const cases = [_]struct { argv: []const [*:0]const u8, expected: u16 }{
        .{ .argv = &.{ "lightpanda", "serve" }, .expected = 128 },
        .{ .argv = &.{ "lightpanda", "serve", "--cdp-max-connections", "2" }, .expected = 40 },
        .{ .argv = &.{ "lightpanda", "serve", "--cdp-max-connections", "65535" }, .expected = 256 },
        .{ .argv = &.{ "lightpanda", "serve", "--ws-max-concurrent", "1000" }, .expected = 1000 },
        .{ .argv = &.{ "lightpanda", "serve", "--http-max-concurrent", "10" }, .expected = 128 },
        .{ .argv = &.{ "lightpanda", "fetch", "https://example.com" }, .expected = 40 },
        .{ .argv = &.{ "lightpanda", "mcp" }, .expected = 40 },
    };
    for (cases) |case| {
        const proc_args: std.process.Args = .{ .vector = case.argv };
        const config = try parseArgs(arena.allocator(), proc_args);
        try std.testing.expectEqual(case.expected, config.wsMaxConcurrent());
    }
}

test "Config: parseArgs --dump tells a url from a misspelt format" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    {
        const argv = [_][*:0]const u8{ "lightpanda", "fetch", "--dump", "markdown.com" };
        const config = try parseTestArgs(arena.allocator(), &argv);
        try std.testing.expectEqual(.html, config.mode.fetch.dump);
        try std.testing.expectEqualStrings("markdown.com", config.mode.fetch.url.items[0]);
    }
    {
        log.expectLog(&.{.app});
        const argv = [_][*:0]const u8{ "lightpanda", "fetch", "--dump", "markdwon", "https://example.com" };
        try std.testing.expectError(error.InvalidArgument, parseTestArgs(arena.allocator(), &argv));
    }
}

test "Config: parseArgs --with-frames validates --dump format" {
    const allowed = [_][*:0]const u8{ "html", "markdown", "semantic_tree", "semantic_tree_text" };
    for (allowed) |format| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const argv = [_][*:0]const u8{ "lightpanda", "fetch", "--dump", format, "--with-frames", "https://example.com" };
        const config = try parseArgs(arena.allocator(), .{ .vector = &argv });
        try std.testing.expect(config.mode.fetch.with_frames);
    }
    const rejected = [_][*:0]const u8{ "png", "pdf", "wpt", "structured_data" };
    for (rejected) |format| {
        log.expectLog(&.{.app});
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const argv = [_][*:0]const u8{ "lightpanda", "fetch", "--dump", format, "--with-frames", "https://example.com" };
        try std.testing.expectError(error.InvalidArgument, parseArgs(arena.allocator(), .{ .vector = &argv }));
    }
    {
        log.expectLog(&.{.app});
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const argv = [_][*:0]const u8{ "lightpanda", "fetch", "--with-frames", "https://example.com" };
        try std.testing.expectError(error.InvalidArgument, parseArgs(arena.allocator(), .{ .vector = &argv }));
    }
}

test "Config: parseArgs tells a url from a misspelt command" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    {
        const argv = [_][*:0]const u8{ "lightpanda", "version.io" };
        const config = try parseTestArgs(arena.allocator(), &argv);
        try std.testing.expectEqualStrings("version.io", config.mode.fetch.url.items[0]);
    }
    {
        log.expectLog(&.{.app});
        const argv = [_][*:0]const u8{ "lightpanda", "versoin" };
        try std.testing.expectError(error.UnknownCommand, parseTestArgs(arena.allocator(), &argv));
    }
}

test "Config: validateUserAgent" {
    try validateUserAgent("Lightpanda/1.0");
    try std.testing.expectError(error.Reserved, validateUserAgent("mozilla/1.0"));
    try std.testing.expectError(error.Reserved, validateUserAgent("Mozilla/5.0"));
    try std.testing.expectError(error.NonPrintable, validateUserAgent("bad\x01ua"));
}

test "Config: validateLocale" {
    try validateLocale("en");
    try validateLocale("en-US");
    try validateLocale("zh-Hant-TW");
    try validateLocale("es-419");
    try std.testing.expectError(error.InvalidLanguage, validateLocale(""));
    try std.testing.expectError(error.InvalidLanguage, validateLocale("e"));
    try std.testing.expectError(error.InvalidLanguage, validateLocale("en_US"));
    try std.testing.expectError(error.InvalidSubtag, validateLocale("en-"));
    try std.testing.expectError(error.InvalidSubtag, validateLocale("en-U"));
    try std.testing.expectError(error.InvalidSubtag, validateLocale("en-US-x-toolongsub"));
    try std.testing.expectError(error.InvalidSubtag, validateLocale("en-U$"));
    try std.testing.expectError(error.TooLong, validateLocale("en-" ++ string.repeat("a", 40)));
}

test "Config: validateTimezone" {
    try validateTimezone("UTC");
    try validateTimezone("Europe/Paris");
    try validateTimezone("America/Argentina/Buenos_Aires");
    try std.testing.expectError(error.Empty, validateTimezone(""));
    try std.testing.expectError(error.InvalidCharacter, validateTimezone("Europe/ Paris"));
    try std.testing.expectError(error.InvalidCharacter, validateTimezone("UTC\n"));
    try std.testing.expectError(error.TooLong, validateTimezone(string.repeat("a", 65)));
}

test "Config: HttpHeaders.acceptLanguageFor" {
    const cases = [_]struct { tag: []const u8, expected: []const u8 }{
        .{ .tag = "en-US", .expected = "en-US,en;q=0.9" },
        .{ .tag = "en-GB", .expected = "en-GB,en;q=0.9" },
        .{ .tag = "de-DE", .expected = "de-DE,de;q=0.9,en;q=0.8" },
        .{ .tag = "de", .expected = "de,en;q=0.9" },
        .{ .tag = "en", .expected = "en" },
        .{ .tag = "zh-Hant-TW", .expected = "zh-Hant-TW,zh;q=0.9,en;q=0.8" },
    };
    for (cases) |case| {
        var buf: [64]u8 = undefined;
        try std.testing.expectEqualStrings(case.expected, HttpHeaders.acceptLanguageFor(&buf, case.tag));
    }
}

test "Config: HttpHeaders.AcceptLanguage lists the header's tags" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { header: []const u8, tags: []const []const u8 }{
        .{ .header = "en-US,en;q=0.9", .tags = &.{ "en-US", "en" } },
        .{ .header = "de-DE,de;q=0.9, en;q=0.8", .tags = &.{ "de-DE", "de", "en" } },
        .{ .header = "fr-FR", .tags = &.{"fr-FR"} },
        .{ .header = " , ;q=0.5,", .tags = &.{} },
        .{ .header = "", .tags = &.{} },
    };
    for (cases) |case| {
        const al: HttpHeaders.AcceptLanguage = try .init(allocator, case.header);
        defer al.deinit(allocator);
        try std.testing.expectEqualStrings(case.header, al.header);
        try std.testing.expectEqual(case.tags.len, al.languages.len);
        for (case.tags, al.languages) |expected, actual| {
            try std.testing.expectEqualStrings(expected, actual);
        }
    }
}

test "Config: locale drives http_headers" {
    const allocator = std.testing.allocator;
    {
        var config = try Config.init(allocator, "test", .{ .serve = .{ .host = "127.0.0.1" } });
        defer config.deinit(allocator);
        try std.testing.expectEqualStrings("en-US,en;q=0.9", config.http_headers.accept_language.header);
        try std.testing.expectEqual(2, config.http_headers.accept_language.languages.len);
        try std.testing.expectEqualStrings("en", config.http_headers.accept_language.languages[1]);
    }
    {
        var config = try Config.init(allocator, "test", .{ .serve = .{ .host = "127.0.0.1", .locale = "fr" } });
        defer config.deinit(allocator);
        try std.testing.expectEqualStrings("fr,en;q=0.9", config.http_headers.accept_language.header);
        try std.testing.expectEqual(2, config.http_headers.accept_language.languages.len);
        try std.testing.expectEqualStrings("fr", config.http_headers.accept_language.languages[0]);
    }
}

test "Config: parseArgs refuses an invalid --locale and --timezone" {
    {
        log.expectLog(&.{.app});
        const argv = [_][*:0]const u8{ "lightpanda", "fetch", "--locale", "en_US" };
        try std.testing.expectError(error.InvalidArgument, parseTestArgs(std.testing.allocator, &argv));
    }
    {
        log.expectLog(&.{.app});
        const argv = [_][*:0]const u8{ "lightpanda", "fetch", "--timezone", "Europe/ Paris" };
        try std.testing.expectError(error.InvalidArgument, parseTestArgs(std.testing.allocator, &argv));
    }
}

test "Config: parseArgs refuses an invalid --http-header" {
    const invalid = [_][*:0]const u8{
        // no colon to split on
        "not-a-header",
        // empty name
        ": value",
        // names that aren't HTTP tokens
        "Foo Bar: value",
        "X(Foo)=a: value",
        // CR/LF in the value would smuggle a second header onto the wire
        "X-A: b\r\nX-B: c",
        "X-A: b\n",
        // reserved names have their own flag, or none at all
        "User-Agent: Custom/1.0",
        "Sec-Ch-Ua: \"Chromium\";v=\"140\"",
    };

    for (invalid) |header| {
        log.expectLog(&.{.app});
        const argv = [_][*:0]const u8{ "lightpanda", "fetch", "--http-header", header };
        try std.testing.expectError(error.InvalidArgument, parseTestArgs(std.testing.allocator, &argv));
    }
}

test "Config: parseArgs accumulates repeated list flags" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const argv = [_][*:0]const u8{
        "lightpanda",         "fetch",
        "--adblock-lists",    "easylist.txt",
        "--adblock-lists",    "easyprivacy.txt,annoyances.txt",
        "--block-cidrs",      "10.0.0.0/8",
        "--block-cidrs",      "-10.0.0.42/32",
        "http://example.com",
    };
    const config = try parseTestArgs(arena.allocator(), &argv);

    var paths = config.adblockLists().?;
    try std.testing.expectEqualStrings("easylist.txt", paths.next().?);
    try std.testing.expectEqualStrings("easyprivacy.txt", paths.next().?);
    try std.testing.expectEqualStrings("annoyances.txt", paths.next().?);
    try std.testing.expectEqual(null, paths.next());

    try std.testing.expectEqualStrings("10.0.0.0/8,-10.0.0.42/32", config.blockCidrs().?);
}

test "Config: parseArgs collects --http-header" {
    // The parsed headers are owned by the allocator for the process lifetime;
    // an arena stands in for main's.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const argv = [_][*:0]const u8{
        "lightpanda",         "fetch",
        "--http-header",      "Accept-Language: fr-FR,fr;q=0.9",
        "--http-header",      " \tX-Empty \t: \t",
        "http://example.com",
    };
    const config = try parseTestArgs(arena.allocator(), &argv);

    const headers = config.httpHeaders();
    try std.testing.expectEqual(2, headers.len);
    try std.testing.expectEqualStrings("Accept-Language", headers[0].name);
    try std.testing.expectEqualStrings("fr-FR,fr;q=0.9", headers[0].value);
    // Name and value are trimmed; an empty value is legal.
    try std.testing.expectEqualStrings("X-Empty", headers[1].name);
    try std.testing.expectEqualStrings("", headers[1].value);
}

test "Config: httpHeaders accessor" {
    {
        var config = try Config.init(std.testing.allocator, "test", .{ .serve = .{} });
        defer config.deinit(std.testing.allocator);
        try std.testing.expectEqual(0, config.httpHeaders().len);
    }
    {
        var list: std.ArrayList(HttpHeader) = .empty;
        defer list.deinit(std.testing.allocator);
        try list.append(std.testing.allocator, .{ .name = "X-Extra", .value = "1" });

        var config = try Config.init(std.testing.allocator, "test", .{ .serve = .{
            .http_header = list,
        } });
        defer config.deinit(std.testing.allocator);

        const headers = config.httpHeaders();
        try std.testing.expectEqual(1, headers.len);
        try std.testing.expectEqualStrings("X-Extra", headers[0].name);
        try std.testing.expectEqualStrings("1", headers[0].value);
    }
}

/// For comma-separated flags the help documents as repeatable: each
/// occurrence appends to what earlier ones left, so "--x a --x b" equals
/// "--x a,b" instead of the last flag silently winning.
fn accumulateValidator(allocator: Allocator, args: *std.process.Args.Iterator, field: *?[]const u8) !void {
    const str = args.next() orelse return error.MissingArgument;
    const existing = field.* orelse {
        field.* = try allocator.dupe(u8, str);
        return;
    };
    field.* = try std.mem.join(allocator, ",", &.{ existing, str });
}

fn userAgentValidator(allocator: Allocator, args: *std.process.Args.Iterator, ua: *?[]const u8) !void {
    const str = args.next() orelse return error.MissingArgument;
    validateUserAgent(str) catch |err| {
        log.fatal(.app, "invalid user-agent", .{ .err = err, .hint = "must be printable ASCII and can't contain Mozilla" });
        return error.InvalidArgument;
    };

    ua.* = try allocator.dupe(u8, str);
}

pub fn validateUserAgent(ua: []const u8) !void {
    for (ua) |c| {
        if (!std.ascii.isPrint(c)) {
            return error.NonPrintable;
        }
    }

    if (std.ascii.findIgnoreCase(ua, "mozilla") != null) {
        return error.Reserved;
    }
}

fn localeValidator(allocator: Allocator, args: *std.process.Args.Iterator, field: *[:0]const u8) !void {
    const str = args.next() orelse return error.MissingArgument;
    validateLocale(str) catch |err| {
        log.fatal(.app, "invalid option value", .{ .arg = "--locale", .value = str, .err = err, .hint = "must be a BCP 47 tag such as en-US, de or zh-Hant-TW" });
        return error.InvalidArgument;
    };
    field.* = try allocator.dupeSentinel(u8, str, 0);
}

fn timezoneValidator(allocator: Allocator, args: *std.process.Args.Iterator, field: *?[:0]const u8) !void {
    const str = args.next() orelse return error.MissingArgument;
    validateTimezone(str) catch |err| {
        log.fatal(.app, "invalid option value", .{ .arg = "--timezone", .value = str, .err = err, .hint = "must be an IANA time zone such as Europe/Paris or UTC" });
        return error.InvalidArgument;
    };
    field.* = try allocator.dupeSentinel(u8, str, 0);
}

// V8 keeps the tier-up budget (call count x bytecode length) in an int, and
// uses INT_MAX / 2 as "never" for its largest optimizable functions (60KB of
// bytecode); 16000 calls stays below that.
const max_maglev_invocation_count = 16000;

fn maglevInvocationCountValidator(_: Allocator, args: *std.process.Args.Iterator, field: *?u16) !void {
    const str = args.next() orelse return error.MissingArgument;
    const count = std.fmt.parseInt(u16, str, 10) catch 0;
    if (count == 0 or count > max_maglev_invocation_count) {
        log.fatal(.app, "invalid option value", .{ .arg = "--v8-maglev-invocation-count", .value = str, .hint = "must be an integer from 1 to 16000" });
        return error.InvalidArgument;
    }
    field.* = count;
}

// libcurl only stores the string; BoringSSL parses it at handshake time, so
// a bad name would fail every request with a misleading SslCipher error.
fn httpCurvesValidator(allocator: Allocator, args: *std.process.Args.Iterator, field: *?[:0]const u8) !void {
    const str = args.next() orelse return error.MissingArgument;

    const ctx = crypto.SSL_CTX_new(crypto.TLS_method()) orelse return error.OutOfMemory;
    defer crypto.SSL_CTX_free(ctx);

    if (crypto.SSL_CTX_set1_curves_list(ctx, str) != 1) {
        log.fatal(.app, "invalid option value", .{ .arg = "--http-curves", .value = str, .hint = "must be a colon-separated list such as X25519MLKEM768:X25519:P-256:P-384" });
        return error.InvalidArgument;
    }
    field.* = try allocator.dupeSentinel(u8, str, 0);
}

/// A BCP 47 tag restricted to what ICU and the Accept-Language derivation
/// need: a 2-3 letter language followed by 2-8 character alphanumeric subtags.
pub fn validateLocale(tag: []const u8) !void {
    if (tag.len > 35) {
        return error.TooLong;
    }
    var it = std.mem.splitScalar(u8, tag, '-');
    const language = it.next().?;
    if (language.len < 2 or language.len > 3) {
        return error.InvalidLanguage;
    }
    for (language) |c| {
        if (!std.ascii.isAlphabetic(c)) {
            return error.InvalidLanguage;
        }
    }
    while (it.next()) |subtag| {
        if (subtag.len < 2 or subtag.len > 8) {
            return error.InvalidSubtag;
        }
        for (subtag) |c| {
            if (!std.ascii.isAlphanumeric(c)) {
                return error.InvalidSubtag;
            }
        }
    }
}

/// Only the shape is checked; ICU resolves the id itself and falls back to
/// GMT for names it does not know.
pub fn validateTimezone(id: []const u8) !void {
    if (id.len == 0) {
        return error.Empty;
    }
    if (id.len > 64) {
        return error.TooLong;
    }
    for (id) |c| {
        if (c <= ' ' or c == 0x7f) {
            return error.InvalidCharacter;
        }
    }
}

/// Tag names of a Zig enum, so a command's allowed values can't drift from the
/// enum it sets.
pub const tagNames = cli.tagNames;

/// `<a|b|c>` ghost-text hint built from the same enum's tag names.
pub fn tagHint(comptime E: type) []const u8 {
    var s: []const u8 = "<";
    for (@typeInfo(E).@"enum".field_names, 0..) |field_name, i| {
        s = s ++ (if (i == 0) field_name else "|" ++ field_name);
    }
    return s ++ ">";
}

/// JSON array `["a","b","c"]` representation of the enum tag names.
pub fn tagJsonArray(comptime E: type) []const u8 {
    var s: []const u8 = "[";
    for (@typeInfo(E).@"enum".field_names, 0..) |field_name, i| {
        s = s ++ (if (i == 0) "\"" else ",\"") ++ field_name ++ "\"";
    }
    return s ++ "]";
}

test "Config: parseArgs --load-resources defaults stylesheets on for mcp and agent" {
    // Parsing agent mode lowers the global log level, which other tests in
    // this process expect log lines from.
    const saved_log_opts = log.opts;
    defer log.opts = saved_log_opts;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const cases = [_]struct { argv: []const [*:0]const u8, stylesheet: bool, image: bool, beacon: bool = false }{
        .{ .argv = &.{ "lightpanda", "mcp" }, .stylesheet = true, .image = false },
        .{ .argv = &.{ "lightpanda", "agent", "--no-llm" }, .stylesheet = true, .image = false },
        .{ .argv = &.{ "lightpanda", "fetch", "https://example.com" }, .stylesheet = false, .image = false },
        .{ .argv = &.{ "lightpanda", "mcp", "--load-resources", "none" }, .stylesheet = false, .image = false },
        .{ .argv = &.{ "lightpanda", "mcp", "--load-resources", "image" }, .stylesheet = false, .image = true },
        .{ .argv = &.{ "lightpanda", "fetch", "--load-resources", "beacon", "https://example.com" }, .stylesheet = false, .image = false, .beacon = true },
    };
    for (cases) |case| {
        const config = try parseTestArgs(arena.allocator(), case.argv);
        const resources = config.loadResources();
        try std.testing.expectEqual(case.stylesheet, resources.stylesheet);
        try std.testing.expectEqual(case.image, resources.image);
        try std.testing.expectEqual(case.beacon, resources.beacon);
    }
}

test "Config: --unix-socket rejects TCP flags and bad paths" {
    log.expectLog(&.{ .app, .app, .app, .app, .app });
    var long: [120:0]u8 = @splat('a');
    long[0] = '/';
    const cases = [_][]const [*:0]const u8{
        &.{ "lightpanda", "serve", "--unix-socket", "/tmp/lp.sock", "--port", "9322" },
        &.{ "lightpanda", "serve", "--unix-socket", "/tmp/lp.sock", "--host", "127.0.0.1" },
        &.{ "lightpanda", "serve", "--unix-socket", "lp.sock" },
        &.{ "lightpanda", "serve", "--unix-socket", "/tmp/lp:1.sock" },
        &.{ "lightpanda", "serve", "--unix-socket", &long },
    };
    for (cases) |vector| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        try std.testing.expectError(error.InvalidArgument, parseTestArgs(arena.allocator(), vector));
    }
}

test "Config: --unix-socket" {
    const vector = [_][*:0]const u8{ "lightpanda", "serve", "--unix-socket", "/tmp/lp.sock", "--protocol", "webdriver" };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const config = try parseTestArgs(arena.allocator(), &vector);
    try std.testing.expectEqualStrings("/tmp/lp.sock", config.mode.serve.unix_socket.?);
}
