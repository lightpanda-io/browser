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
const Translator = @import("translate_c").Translator;

const lightpanda_version = std.SemanticVersion.parse(@import("build.zig.zon").version) catch unreachable;
const min_zig_version = std.SemanticVersion.parse(@import("build.zig.zon").minimum_zig_version) catch unreachable;

const Build = blk: {
    if (builtin.zig_version.order(min_zig_version) == .lt) {
        @compileError(std.fmt.comptimePrint(
            \\Zig version is too old:
            \\  current Zig version: {f}
            \\  minimum Zig version: {f}
        , .{ builtin.zig_version, min_zig_version }));
    }
    break :blk std.Build;
};

pub fn build(b: *Build) !void {
    const optimize = b.standardOptimizeOption(.{});
    const requested_target = b.standardTargetOptions(.{
        // Windows is MSVC-ABI only, as V8 is.
        .default_target = if (builtin.os.tag == .windows) .{ .abi = .msvc } else .{},
    });

    const enable_tsan = b.option(bool, "tsan", "Enable Thread Sanitizer") orelse false;
    const enable_asan = b.option(bool, "asan", "Enable Address Sanitizer") orelse false;
    const enable_csan = b.option(std.zig.SanitizeC, "csan", "Enable C Sanitizers");

    const prebuilt_v8_path_option = b.option([]const u8, "prebuilt_v8_path", "Path to a prebuilt libc_v8.a or libc_v8.so");
    const prebuilt_rust_path = b.option([]const u8, "prebuilt_rust_path", "Path to a prebuilt liblightpanda_ffi.a (skips invoking cargo)");

    const dev_fast = b.option(bool, "dev_fast", "Linux debug builds: shared V8 + self-hosted backend. Implies -Dshared_v8, -Duse_llvm=false and a bundled-CRT target") orelse
        (builtin.target.os.tag == .linux and builtin.target.cpu.arch == .x86_64 and
            optimize == .debug and requested_target.query.isNative() and
            !enable_tsan and !enable_asan and
            (prebuilt_v8_path_option == null or std.mem.endsWith(u8, prebuilt_v8_path_option.?, ".so")));

    if (dev_fast) {
        if (builtin.target.os.tag != .linux) {
            std.debug.print("-Ddev_fast is Linux-only (host is {s})\n", .{@tagName(builtin.target.os.tag)});
            return error.DevFastUnsupportedHost;
        }
        if (optimize != .debug) {
            std.debug.print("-Ddev_fast is debug-only (optimize is {s})\n", .{@tagName(optimize)});
            return error.DevFastRequiresDebug;
        }
        if (!requested_target.query.isNative()) {
            std.debug.print("-Ddev_fast builds for the host; drop -Dtarget/-Dcpu\n", .{});
            return error.DevFastRequiresNativeTarget;
        }
    }

    const target = if (dev_fast) b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .linux,
        .abi = .gnu,
        // Explicit version => bundled CRT, https://codeberg.org/ziglang/zig/issues/31272
        .glibc_version = devFastGlibcVersion(b),
    }) else requested_target;
    const target_is_windows = target.result.os.tag == .windows;

    // Dependencies never follow -Doptimize, and they build for the requested
    // target rather than the dev_fast bundled-CRT query, so debug and release
    // builds share one set of dependency objects in the cache.
    const debug_deps = b.option(bool, "debug_deps", "Build the C and Rust dependencies in debug instead of fast") orelse false;
    const libc_file = b.option(Build.LazyPath, "libc_file", "libc paths file (zig libc) for targets Zig ships no libc for");
    const rust_target = b.option([]const u8, "rust_target", "Rust target triple for cargo, when it can't be derived from -Dtarget");
    const deps: Deps = .{
        .target = requested_target,
        .libc_file = libc_file,
        .rust_target = rust_target,
        .optimize = if (debug_deps) .debug else .fast,
    };

    // Without an explicit -Dprebuilt_v8_path, pick up whatever `make
    // download-v8` cached rather than building V8 from source.
    // Windows takes V8 from panda-fusion instead.
    const prebuilt_v8_path = prebuilt_v8_path_option orelse if (enable_tsan or enable_asan or target_is_windows) null else findPrebuiltV8(b, target, dev_fast);
    const snapshot_path = b.option([]const u8, "snapshot_path", "Path to v8 snapshot");
    const wpt_extensions = b.option(bool, "wpt_extensions", "Extend WebAPI with WPT driver behavior") orelse false;
    const shared_v8 = b.option(bool, "shared_v8", "Link V8 as a shared library") orelse (dev_fast or (prebuilt_v8_path != null and std.mem.endsWith(u8, prebuilt_v8_path.?, ".so")));
    const use_llvm = b.option(bool, "use_llvm", "Use the LLVM backend") orelse !dev_fast;
    // Hot-code layout for the Linux release artifacts, see orderfile/README.md.
    // Opt-in (CI passes it): it needs LLD and costs link time on every build.
    const orderfile = b.option([]const u8, "orderfile", "Linker script packing hot sections, e.g. orderfile/lightpanda.ld (Linux/LLD release builds)");

    if (target_is_windows) {
        const problem: ?[]const u8 = if (builtin.os.tag != .windows)
            "need a Windows host"
        else if (target.result.cpu.arch != .x86_64 or target.result.abi != .msvc)
            "are x86_64-windows-msvc only"
        else if (enable_tsan or enable_asan)
            "don't support -Dtsan and -Dasan"
        else if (prebuilt_v8_path_option != null or shared_v8)
            "take V8 from panda-fusion; drop -Dprebuilt_v8_path and -Dshared_v8"
        else if (orderfile != null)
            "don't support -Dorderfile"
        else
            null;
        if (problem) |message| {
            std.debug.print("Windows builds {s}\n", .{message});
            return error.UnsupportedWindowsBuild;
        }
    }

    const version = resolveVersion(b);
    std.debug.print("Lightpanda {f}\n", .{version});

    const version_string = b.fmt("{f}", .{version});
    const version_encoded = std.mem.replaceOwned(u8, b.allocator, version_string, "+", "%2B") catch @panic("OOM");

    var opts = b.addOptions();
    opts.addOption([]const u8, "version", version_string);
    opts.addOption([]const u8, "version_encoded", version_encoded);
    opts.addOption(?[]const u8, "snapshot_path", snapshot_path);
    opts.addOption(bool, "wpt_extensions", wpt_extensions);

    const lightpanda_module = b.addModule("lightpanda", .{
        .root_source_file = b.path("src/lightpanda.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        // On Windows the C++ standard library is the libc++ inside V8's archive.
        .link_libcpp = !target_is_windows,
        .sanitize_c = enable_csan,
        .sanitize_thread = enable_tsan,
    });
    lightpanda_module.addImport("lightpanda", lightpanda_module); // allow circular "lightpanda" import
    lightpanda_module.addImport("build_config", opts.createModule());
    if (target_is_windows) {
        // Before any other library, see `windowsCompilerRt`.
        lightpanda_module.linkLibrary(windowsCompilerRt(b, target));
    }

    const fmt_step = b.step("fmt", "Check code formatting");
    const fmt = b.addFmt(.{
        .paths = b.pathList(&.{ "src", "build.zig", "build.zig.zon" }),
        .check = true,
    });
    fmt_step.dependOn(&fmt.step);
    b.default_step.dependOn(fmt_step);

    // With an orderfile, the prebuilt V8 archive is rewritten so its hot
    // functions' sections can be addressed by the linker script.
    const boringssl = if (target_is_windows) linkFusion(b, lightpanda_module) else blk: {
        const v8_archive: ?Build.LazyPath = if (prebuilt_v8_path) |path| .{ .cwd_relative = path } else null;
        const v8_for_link = if (orderfile != null and v8_archive != null and !shared_v8) markHotSections(b, v8_archive.?) else v8_archive;
        linkV8(b, lightpanda_module, enable_asan, enable_tsan, v8_for_link, shared_v8);
        break :blk buildBoringSsl(b, deps.target, deps.optimize, orderfile != null);
    };
    linkCurl(b, lightpanda_module, deps, boringssl, enable_tsan, orderfile != null);
    linkRust(b, lightpanda_module, deps, prebuilt_rust_path);
    linkZenai(b, lightpanda_module);
    linkIsocline(b, lightpanda_module, deps);
    linkSqlite(b, lightpanda_module, deps, enable_csan, enable_tsan, orderfile != null);
    linkPcre2(b, lightpanda_module, deps, enable_csan, enable_tsan, orderfile != null);
    if (deps.target.result.abi.isMusl()) {
        linkMimalloc(b, lightpanda_module, deps, orderfile != null);
    }

    // Check compilation
    const check = b.step("check", "Check if lightpanda compiles");

    const check_lib = b.addLibrary(.{
        .name = "lightpanda_check",
        .root_module = lightpanda_module,
    });
    check.dependOn(&check_lib.step);

    // Extras (snapshot_creator) are off the default install to
    // avoid paying for three exe compiles on every edit. Build explicitly
    // with `zig build extras`.
    const extras_step = b.step("extras", "Build snapshot_creator");

    const exe_config: ExeConfig = .{
        .check = check,
        .lightpanda_module = lightpanda_module,
        .target = target,
        .optimize = optimize,
        .use_llvm = use_llvm,
        .orderfile = orderfile,
        .sanitize_c = enable_csan,
        .sanitize_thread = enable_tsan,
    };

    {
        // browser
        const exe = addExe(b, exe_config, "lightpanda", "lightpanda_exe_check", "src/main.zig");
        b.installArtifact(exe);

        const run_cmd = b.addRunArtifact(exe);
        run_cmd.addPassthruArgs();
        const run_step = b.step("run", "Run the app");
        run_step.dependOn(&run_cmd.step);

        const version_info_step = b.step("version", "Print the resolved version information");
        const version_info_run = b.addRunArtifact(exe);
        version_info_run.addArg("version");
        version_info_step.dependOn(&version_info_run.step);
    }

    {
        // snapshot creator
        const exe = addExe(b, exe_config, "lightpanda-snapshot-creator", "snapshot_creator_check", "src/main_snapshot_creator.zig");
        extras_step.dependOn(&b.addInstallArtifact(exe, .{}).step);

        const run_cmd = b.addRunArtifact(exe);
        run_cmd.addPassthruArgs();
        const run_step = b.step("snapshot_creator", "Generate a v8 snapshot");
        run_step.dependOn(&run_cmd.step);
    }

    {
        // fixture server, for opening src/browser/tests in another browser
        const exe = addExe(b, exe_config, "lightpanda-test-server", "test_server_check", "src/main_test_server.zig");
        const run_cmd = b.addRunArtifact(exe);
        // fixtures are served relative to the cwd
        run_cmd.setCwd(b.path("."));
        const run_step = b.step("test-server", "Serve the test fixtures on 127.0.0.1:9582 (WebSocket 9584)");
        run_step.dependOn(&run_cmd.step);
    }

    addGenerator(b, exe_config, "skills", "Generate LLM skill docs (zig-out/skills/<name>/SKILL.md)");
    addGenerator(b, exe_config, "docs", "Generate reference partials for the docs site (zig-out/docs/*.mdx)");

    {
        // test
        const tests = b.addTest(.{
            .root_module = lightpanda_module,
            .use_llvm = use_llvm,
            .test_runner = .{ .path = b.path("src/test_runner.zig"), .mode = .simple },
        });
        if (target_is_windows) tests.bundle_compiler_rt = false;
        const run_tests = b.addRunArtifact(tests);
        const test_step = b.step("test", "Run unit tests");
        test_step.dependOn(&run_tests.step);
    }

    if (!target_is_windows) {
        // kcov can't read line info from the self-hosted backend's DWARF.
        const cov_tests = b.addTest(.{
            .root_module = lightpanda_module,
            .use_llvm = true,
            .test_runner = .{ .path = b.path("src/test_runner.zig"), .mode = .simple },
        });
        const kcov = b.addSystemCommand(&.{ "kcov", "--clean" });
        // Otherwise stdio is checked and the runner's stderr summary fails the step.
        kcov.has_side_effects = true;
        kcov.addPrefixedDirectoryArg("--include-path=", b.path("src"));
        const report = kcov.addOutputDirectoryArg("coverage");
        kcov.addArtifactArg(cov_tests);
        // Shards are separate processes, each with its own report.
        kcov.setEnvironmentVariable("TEST_JOBS", "1");
        // Part of the cache key, so each filter gets a fresh report directory.
        kcov.setEnvironmentVariable("TEST_FILTER", b.graph.environ_map.get("TEST_FILTER") orelse "");

        const install = b.addInstallDirectory(.{ .source_dir = report, .install_dir = .prefix, .install_subdir = "coverage" });
        const coverage_step = b.step("coverage", "Run unit tests under kcov (zig-out/coverage/index.html)");
        coverage_step.dependOn(&install.step);
    }
}

const Deps = struct {
    target: Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    libc_file: ?Build.LazyPath = null,
    rust_target: ?[]const u8 = null,
};

const ExeConfig = struct {
    check: *Build.Step,
    lightpanda_module: *Build.Module,
    target: Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    use_llvm: bool,
    orderfile: ?[]const u8,
    sanitize_c: ?std.zig.SanitizeC,
    sanitize_thread: bool,
};

/// A `zig build <name>` step that runs `src/main_<name>.zig` with an output
/// directory and installs what it writes to `zig-out/<name>`.
fn addGenerator(b: *Build, config: ExeConfig, comptime name: []const u8, description: []const u8) void {
    const exe = addExe(b, config, "lightpanda-" ++ name, name ++ "_check", "src/main_" ++ name ++ ".zig");
    const run_cmd = b.addRunArtifact(exe);
    const out_dir = run_cmd.addOutputDirectoryArg2(name, .{});
    const install = b.addInstallDirectory(.{
        .source_dir = out_dir,
        .install_dir = .prefix,
        .install_subdir = name,
    });
    b.step(name, description).dependOn(&install.step);
}

fn addExe(b: *Build, config: ExeConfig, name: []const u8, check_name: []const u8, root_source_file: []const u8) *Build.Step.Compile {
    const exe = b.addExecutable(.{
        .name = name,
        .use_llvm = config.use_llvm,
        .root_module = b.createModule(.{
            .root_source_file = b.path(root_source_file),
            .target = config.target,
            .optimize = config.optimize,
            .sanitize_c = config.sanitize_c,
            .sanitize_thread = config.sanitize_thread,
            .imports = &.{
                .{ .name = "lightpanda", .module = config.lightpanda_module },
            },
        }),
    });

    if (config.target.result.os.tag == .windows) {
        // See `windowsCompilerRt`.
        exe.bundle_compiler_rt = false;
    }

    if (config.orderfile) |path| {
        // Per-function/per-datum sections exist only so the orderfile script
        // can place individual hot functions; the self-hosted backend used by
        // debug builds does not support them on the C libraries, so they are
        // gated on the orderfile being set (release/LLVM only).
        exe.link_function_sections = true;
        exe.link_data_sections = true;
        exe.linker_script = .{ .cwd_relative = path };
    }

    const exe_check = b.addLibrary(.{
        .name = check_name,
        .root_module = exe.root_module,
    });
    config.check.dependOn(&exe_check.step);

    return exe;
}

fn devFastGlibcVersion(b: *Build) std.SemanticVersion {
    const host = b.graph.host.result.os.version_range.linux.glibc;
    const newest_known: std.SemanticVersion = .{ .major = 2, .minor = 43, .patch = 0 };
    return if (host.order(newest_known) == .gt) newest_known else host;
}

/// Looks for the prebuilt V8 that `make download-v8` caches. The cache
/// path is keyed on the zig-v8 release tag, read from the install action so
/// it cannot drift from CI (the Makefile reads the same source of truth).
fn findPrebuiltV8(b: *Build, target: Build.ResolvedTarget, dev_fast: bool) ?[]const u8 {
    const io = b.graph.io;
    const action_path = ".github/actions/install/action.yml";
    b.dependOnFileContents(b.path(action_path));
    const action = std.Io.Dir.cwd().readFileAlloc(
        io,
        rootPath(b, action_path),
        b.allocator,
        .limited(64 * 1024),
    ) catch return null;

    const tag = actionDefault(action, "zig-v8:") orelse return null;
    if (tag.len == 0) {
        return null;
    }

    const cache_dir = ".lp-cache";
    // The .so must keep the name the exe's DT_NEEDED records; the archive
    // name encodes V8 version, os, arch and, for musl, the ABI.
    const path = if (dev_fast)
        b.pathJoin(&.{ cache_dir, "prebuilt-v8", tag, "libc_v8.so" })
    else blk: {
        const version = actionDefault(action, "v8:") orelse return null;
        break :blk b.pathJoin(&.{ cache_dir, "prebuilt-v8", tag, b.fmt("libc_v8_{s}_{s}_{s}{s}.a", .{
            version,
            @tagName(target.result.os.tag),
            @tagName(target.result.cpu.arch),
            if (target.result.abi.isMusl()) "_musl" else "",
        }) });
    };
    std.Io.Dir.cwd().access(io, rootPath(b, path), .{}) catch {
        // Zig can't track a missing file as a configure dependency; the
        // source-build path poisons the configure cache instead.
        std.debug.print("No prebuilt V8 at {s}; using the V8 source-build path. `make download-v8` fetches the prebuilt.\n", .{path});
        return null;
    };
    b.dependOnFileMetadata(b.path(path));
    std.debug.print("Using prebuilt V8: {s}\n", .{path});
    return rootPath(b, path);
}

fn rootPath(b: *Build, sub_path: []const u8) []const u8 {
    return b.root.joinString(b.allocator, sub_path) catch @panic("OOM");
}

/// Returns the quoted `default:` value of a top-level `key` in the install
/// action's yaml.
fn actionDefault(action: []const u8, key: []const u8) ?[]const u8 {
    var in_key = false;
    var lines = std.mem.splitScalar(u8, action, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "  ") and !std.mem.startsWith(u8, line, "   ")) {
            in_key = std.mem.eql(u8, std.mem.trimEnd(u8, line[2..], " \r"), key);
            continue;
        }
        if (!in_key) continue;
        const trimmed = std.mem.trim(u8, line, " \r");
        if (std.mem.startsWith(u8, trimmed, "default:")) {
            var it = std.mem.splitScalar(u8, trimmed, '\'');
            _ = it.next();
            if (it.next()) |value| return value;
            break;
        }
    }
    std.debug.print("Can't parse the `{s} default:` value from .github/actions/install/action.yml; prebuilt V8 discovery skipped.\n", .{key});
    return null;
}

/// Renames the hot V8 functions' sections (`.text` -> `.text.hot.<sym>`, see
/// orderfile/mark_hot_sections.zig) so the orderfile script can gather them.
fn markHotSections(b: *Build, archive: Build.LazyPath) Build.LazyPath {
    const tool = b.addExecutable(.{
        .name = "mark_hot_sections",
        .root_module = b.createModule(.{
            .root_source_file = b.path("orderfile/mark_hot_sections.zig"),
            .target = b.graph.host,
            .optimize = .safe,
        }),
    });
    const run = b.addRunArtifact(tool);
    run.addFileArg(archive);
    run.addFileArg(b.path("orderfile/v8.txt"));
    return run.addOutputFileArg2("libc_v8.a", .{});
}

/// Per-function/per-datum sections let the -Dorderfile linker script place
/// individual hot functions. Only enabled for orderfile (release/LLVM) builds:
/// the self-hosted backend used by debug builds fails to link the C libraries
/// with them.
fn sectionize(lib: *Build.Step.Compile, enabled: bool) *Build.Step.Compile {
    if (enabled) {
        lib.link_function_sections = true;
        lib.link_data_sections = true;
    }
    return lib;
}

fn linkV8(
    b: *Build,
    mod: *Build.Module,
    is_asan: bool,
    is_tsan: bool,
    prebuilt_v8_path: ?Build.LazyPath,
    shared_v8: bool,
) void {
    const target = mod.resolved_target.?;

    const dep = b.dependency("v8", .{
        .target = target,
        .optimize = mod.optimize.?,
        .is_asan = is_asan,
        .is_tsan = is_tsan,
        .inspector_subtype = false,
        .v8_enable_sandbox = is_tsan,
        .cache_root = rootPath(b, ".lp-cache"),
        .prebuilt_v8_path = prebuilt_v8_path,
        .shared_v8 = shared_v8,
    });
    mod.addImport("v8", dep.module("v8"));
}

/// compiler-rt as a library of its own. Zig's compiler-rt and the
/// `compiler_builtins` in the Rust archive define the same helpers, and on
/// COFF neither is weak. Zig links its compiler-rt last, by which time some of
/// Rust's are already in: a duplicate symbol error. Linked first, Zig's
/// resolves them all and Rust's are never loaded.
fn windowsCompilerRt(b: *Build, target: Build.ResolvedTarget) *Build.Step.Compile {
    const lib = b.addLibrary(.{
        .name = "compiler_rt",
        .root_module = b.createModule(.{
            .root_source_file = b.addWriteFiles().add("empty.zig", ""),
            .target = target,
            .optimize = .fast,
        }),
    });
    lib.bundle_compiler_rt = true;
    return lib;
}

/// V8 and BoringSSL for Windows targets, built by the same toolchain and
/// against the same libc++. Returns BoringSSL's libraries.
fn linkFusion(b: *Build, mod: *Build.Module) [2]*Build.Step.Compile {
    // No `cache_root`: the package keeps its own V8 checkout.
    const dep = b.dependency("panda-fusion", .{
        .target = mod.resolved_target.?,
        .optimize = mod.optimize.?,
        .inspector_subtype = false,
    });
    mod.addImport("v8", dep.module("v8"));

    return .{ dep.artifact("ssl"), dep.artifact("crypto") };
}

fn linkRust(b: *Build, mod: *Build.Module, deps: Deps, prebuilt_rust_path: ?[]const u8) void {
    if (deps.target.result.os.tag == .windows) {
        // What Rust's standard library imports (rustc --print native-static-libs).
        for ([_][]const u8{ "ntdll", "userenv", "ws2_32", "dbghelp", "synchronization" }) |name| {
            mod.linkSystemLibrary(name, .{});
        }
    }

    if (prebuilt_rust_path) |path| {
        mod.addObjectFile(.{ .cwd_relative = path });
        return;
    }

    // Cargo's "dev" profile writes to target/debug.
    const profile, const profile_dir = if (deps.optimize == .debug) .{ "dev", "debug" } else .{ "release", "release" };

    // One cargo workspace, one staticlib (src/rust/Cargo.toml explains why).
    const exec_cargo = b.addSystemCommand(&.{ "cargo", "build", "--profile", profile, "--manifest-path" });
    exec_cargo.addFileArg(b.path("src/rust/ffi/Cargo.toml"));

    const target_is_windows = deps.target.result.os.tag == .windows;
    if (target_is_windows) {
        // The static C runtime, as V8 uses.
        const crt_static = "-Ctarget-feature=+crt-static";
        const rustflags = if (b.graph.environ_map.get("RUSTFLAGS")) |flags| b.fmt("{s} {s}", .{ flags, crt_static }) else crt_static;
        exec_cargo.setEnvironmentVariable("RUSTFLAGS", rustflags);
    }

    const out_subdir = if (deps.target.query.isNative()) profile_dir else blk: {
        const triple = deps.rust_target orelse rustTriple(b, deps.target.result);
        exec_cargo.addArgs(&.{ "--target", triple });
        break :blk b.pathJoin(&.{ triple, profile_dir });
    };

    addDirInputs(b, exec_cargo, "src/rust", "target") catch |err| {
        std.debug.panic("walk src/rust: {t}", .{err});
    };

    // Cargo reports progress on stderr; left uncaptured, Zig prints it as a
    // "failed command: ..." diagnostic on a successful build. A non-zero exit
    // still surfaces the captured output.
    _ = exec_cargo.captureStdErr(.{});

    // TODO: We can prefer `--artifact-dir` once it become stable.
    const out_dir = exec_cargo.addOutputDirectoryArg2("rust", .{ .prefix = "--target-dir=" });

    const rust_step = b.step("rust", "Build the Rust staticlib (requires cargo)");
    rust_step.dependOn(&exec_cargo.step);

    const obj = out_dir.path(b, out_subdir).path(b, if (target_is_windows) "lightpanda_ffi.lib" else "liblightpanda_ffi.a");
    mod.addObjectFile(obj);
}

/// Registers every file under `root` (relative to the build root) as an
/// input of `run`, skipping the `skip_dir` subtree at any depth.
fn addDirInputs(b: *Build, run: *Build.Step.Run, root: []const u8, skip_dir: []const u8) !void {
    const io = b.graph.io;
    var dir = try std.Io.Dir.cwd().openDir(io, rootPath(b, root), .{ .iterate = true });
    defer dir.close(io);

    b.dependOnDirectoryContents(b.path(root));
    var walker = try dir.walk(b.allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        switch (entry.kind) {
            .directory => if (std.mem.eql(u8, entry.basename, skip_dir))
                walker.leave(io)
            else
                b.dependOnDirectoryContents(b.path(b.pathJoin(&.{ root, entry.path }))),
            .file => run.addFileInput(b.path(b.pathJoin(&.{ root, entry.path }))),
            else => {},
        }
    }
}

fn linkSqlite(b: *Build, mod: *Build.Module, deps: Deps, enable_csan: ?std.zig.SanitizeC, is_tsan: bool, section: bool) void {
    const dep = b.dependency("sqlite3", .{});

    const lib_mod = cLibModule(b, deps.target, deps.optimize, is_tsan);
    lib_mod.sanitize_c = enable_csan;
    lib_mod.addCSourceFile(.{ .file = dep.path("sqlite3.c") });
    const lib = sectionize(b.addLibrary(.{ .name = "sqlite3", .root_module = lib_mod }), section);

    const macros = [_]struct { []const u8, []const u8 }{
        .{ "SQLITE_DEFAULT_FILE_PERMISSIONS", "0600" },
        .{ "SQLITE_DEFAULT_MEMSTATUS", "0" },
        .{ "SQLITE_DEFAULT_WAL_SYNCHRONOUS", "1" },
        .{ "SQLITE_DQS", "0" },
        .{ "SQLITE_ENABLE_API_ARMOR", "1" },
        .{ "SQLITE_ENABLE_UNLOCK_NOTIFY", "1" },
        .{ "SQLITE_TEMP_STORE", "3" },
        .{ "SQLITE_THREADSAFE", "1" },
        .{ "SQLITE_UNTESTABLE", "1" },
        .{ "SQLITE_USE_ALLOCA", "1" },
        .{ "SQLITE_OMIT_AUTHORIZATION", "1" },
        .{ "SQLITE_OMIT_AUTOMATIC_INDEX", "1" },
        .{ "SQLITE_OMIT_AUTORESET", "1" },
        .{ "SQLITE_OMIT_AUTOVACUUM", "1" },
        .{ "SQLITE_OMIT_BETWEEN_OPTIMIZATION", "1" },
        .{ "SQLITE_OMIT_CASE_SENSITIVE_LIKE_PRAGMA", "1" },
        .{ "SQLITE_OMIT_COMPLETE", "1" },
        .{ "SQLITE_OMIT_DECLTYPE", "1" },
        .{ "SQLITE_OMIT_DEPRECATED", "1" },
        .{ "SQLITE_OMIT_DESERIALIZE", "1" },
        .{ "SQLITE_OMIT_GET_TABLE", "1" },
        .{ "SQLITE_OMIT_INCRBLOB", "1" },
        .{ "SQLITE_OMIT_JSON", "1" },
        .{ "SQLITE_OMIT_LIKE_OPTIMIZATION", "1" },
        .{ "SQLITE_OMIT_LOAD_EXTENSION", "1" },
        .{ "SQLITE_OMIT_PROGRESS_CALLBACK", "1" },
        .{ "SQLITE_OMIT_SHARED_CACHE", "1" },
        .{ "SQLITE_OMIT_TCL_VARIABLE", "1" },
        .{ "SQLITE_OMIT_TEMPDB", "1" },
        .{ "SQLITE_OMIT_TRACE", "1" },
        .{ "SQLITE_OMIT_UTF16", "1" },
        .{ "SQLITE_OMIT_XFER_OPT", "1" },
    };
    for (macros) |m| {
        lib.root_module.addCMacro(m[0], m[1]);
    }

    mod.linkLibrary(lib);

    mod.addImport("sqlite3", translateC(b, mod, deps, dep.path("sqlite3.h")).mod);
}

fn linkPcre2(b: *Build, mod: *Build.Module, deps: Deps, enable_csan: ?std.zig.SanitizeC, is_tsan: bool, section: bool) void {
    const dep = b.dependency("pcre2", .{
        .target = deps.target,
        .optimize = deps.optimize,
        .linkage = .static,
    });

    const lib = sectionize(dep.artifact("pcre2-8"), section);
    lib.root_module.sanitize_c = enable_csan;
    lib.root_module.sanitize_thread = is_tsan;
    mod.linkLibrary(lib);

    const translator = translateC(b, mod, deps, lib.getEmittedIncludeTree().path(b, "pcre2.h"));
    translator.defineCMacro("PCRE2_CODE_UNIT_WIDTH", "8");
    if (deps.target.result.os.tag == .windows) {
        // Otherwise the declarations are dllimport.
        translator.defineCMacro("PCRE2_STATIC", "1");
    }
    mod.addImport("pcre2", translator.mod);
}

/// Replaces Zig's libc malloc (std.heap.SmpAllocator) on musl targets: it
/// never unmaps small-allocation slabs, so freed memory stays resident. This
/// covers C, C++ and Rust code; Zig code goes through malloc_tuning.allocator.
fn linkMimalloc(b: *Build, mod: *Build.Module, deps: Deps, section: bool) void {
    const dep = b.dependency("mimalloc", .{});

    const lib_mod = cLibModule(b, deps.target, deps.optimize, false);
    lib_mod.addIncludePath(dep.path("include"));
    lib_mod.addCSourceFile(.{
        .file = dep.path("src/static.c"),
        .flags = &.{ "-fno-builtin-malloc", "-ftls-model=initial-exec" },
    });
    lib_mod.addCMacro("MI_MALLOC_OVERRIDE", "1");
    lib_mod.addCMacro("MI_LIBC_MUSL", "1");
    lib_mod.addCMacro("MI_BUILD_RELEASE", "1");
    // mimalloc's default (2) avoids splitting THP by only purging 2MB ranges,
    // leaving freed pages resident. 1 keeps THP enabled for the process (V8
    // included) while purging at 4KB granularity; MIMALLOC_ALLOW_THP still
    // overrides it.
    lib_mod.addCMacro("MI_DEFAULT_ALLOW_THP", "1");

    const lib = sectionize(b.addLibrary(.{ .name = "mimalloc", .root_module = lib_mod }), section);
    mod.linkLibrary(lib);
}

fn linkCurl(b: *Build, mod: *Build.Module, deps: Deps, boringssl: [2]*Build.Step.Compile, is_tsan: bool, section: bool) void {
    const curl = buildCurl(b, deps.target, deps.optimize, is_tsan, section);
    mod.linkLibrary(curl);

    const dep = b.dependency("curl", .{});
    const translator = translateC(b, mod, deps, dep.path("include/curl/curl.h"));
    translator.addIncludePath(dep.path("include"));
    if (deps.target.result.os.tag == .windows) {
        // Otherwise the declarations are dllimport.
        translator.defineCMacro("CURL_STATICLIB", "1");
        // curl.h includes Winsock, whose headers translate-c can't parse.
        // These stand in for them with the few types curl.h needs.
        // FIXME: Include these from somewhere else(?)
        const winsock = b.addWriteFiles();
        _ = winsock.add("winsock2.h",
            \\typedef unsigned long long SOCKET;
            \\#define INVALID_SOCKET (SOCKET)(~0)
            \\struct sockaddr { unsigned short sa_family; char sa_data[14]; };
            \\typedef struct fd_set { unsigned int fd_count; SOCKET fd_array[64]; } fd_set;
            \\
        );
        _ = winsock.add("ws2tcpip.h", "");
        translator.addIncludePath(winsock.getDirectory());
    }
    mod.addImport("curl", translator.mod);

    // zlib and brotli are linked to curl for their installed headers, and to
    // mod since Compression Streams call them directly.
    const zlib = buildZlib(b, deps.target, deps.optimize, is_tsan, section);
    curl.root_module.linkLibrary(zlib);
    mod.linkLibrary(zlib);

    const brotli = buildBrotli(b, deps.target, deps.optimize, is_tsan, section);
    curl.root_module.linkLibrary(brotli);
    mod.linkLibrary(brotli);

    const zstd = buildZstd(b, deps.target, deps.optimize, is_tsan, section);
    curl.root_module.linkLibrary(zstd);

    const nghttp2 = buildNghttp2(b, deps.target, deps.optimize, is_tsan, section);
    curl.root_module.linkLibrary(nghttp2);

    for (boringssl) |lib| curl.root_module.linkLibrary(lib);

    if (deps.target.result.os.tag == .windows) {
        for ([_][]const u8{ "ws2_32", "crypt32", "bcrypt", "iphlpapi" }) |name| {
            curl.root_module.linkSystemLibrary(name, .{});
        }
    }

    if (deps.target.result.os.tag == .macos) {
        // needed for proxying on mac
        const framework_path = if (b.graph.environ_map.get("SDKROOT")) |sdk_root|
            b.pathJoin(&.{ sdk_root, "System/Library/Frameworks" })
        else
            "/System/Library/Frameworks";
        mod.addSystemFrameworkPath(.{ .cwd_relative = framework_path });
        mod.linkFramework("CoreFoundation", .{});
        mod.linkFramework("SystemConfiguration", .{});
    }
}

fn cLibModule(b: *Build, target: Build.ResolvedTarget, optimize: std.lang.Optimize, is_tsan: bool) *Build.Module {
    return b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .sanitize_thread = is_tsan,
    });
}

fn buildZlib(b: *Build, target: Build.ResolvedTarget, optimize: std.lang.Optimize, is_tsan: bool, section: bool) *Build.Step.Compile {
    const dep = b.dependency("zlib", .{});

    const mod = cLibModule(b, target, optimize, is_tsan);
    const lib = sectionize(b.addLibrary(.{ .name = "z", .root_module = mod }), section);
    lib.installHeadersDirectory(dep.path(""), "", .{});
    mod.addCSourceFiles(.{
        .root = dep.path(""),
        .flags = if (target.result.os.tag == .windows) &.{
            "-DHAVE_SYS_TYPES_H",
            "-DHAVE_STDINT_H",
            "-DHAVE_STDDEF_H",
        } else &.{
            "-DHAVE_SYS_TYPES_H",
            "-DHAVE_STDINT_H",
            "-DHAVE_STDDEF_H",
            "-DHAVE_UNISTD_H",
        },
        .files = &.{
            "adler32.c", "compress.c", "crc32.c",
            "deflate.c", "gzclose.c",  "gzlib.c",
            "gzread.c",  "gzwrite.c",  "infback.c",
            "inffast.c", "inflate.c",  "inftrees.c",
            "trees.c",   "uncompr.c",  "zutil.c",
        },
    });

    return lib;
}

fn buildBrotli(b: *Build, target: Build.ResolvedTarget, optimize: std.lang.Optimize, is_tsan: bool, section: bool) *Build.Step.Compile {
    const dep = b.dependency("brotli", .{});

    const mod = cLibModule(b, target, optimize, is_tsan);
    mod.addIncludePath(dep.path("c/include"));

    // One archive: common, dec and enc share a module, so separate libraries
    // each carried every object, which -fincremental's linker rejects as
    // duplicate definitions.
    const lib = sectionize(b.addLibrary(.{ .name = "brotli", .root_module = mod }), section);
    lib.installHeadersDirectory(dep.path("c/include/brotli"), "brotli", .{});
    mod.addCSourceFiles(.{
        .root = dep.path("c/common"),
        .files = &.{
            "transform.c",  "shared_dictionary.c", "platform.c",
            "dictionary.c", "context.c",           "constants.c",
        },
    });
    mod.addCSourceFiles(.{
        .root = dep.path("c/dec"),
        .files = &.{
            "bit_reader.c", "decode.c", "huffman.c",
            "prefix.c",     "state.c",  "static_init.c",
        },
    });
    mod.addCSourceFiles(.{
        .root = dep.path("c/enc"),
        .files = &.{
            "backward_references.c",        "backward_references_hq.c", "bit_cost.c",
            "block_splitter.c",             "brotli_bit_stream.c",      "cluster.c",
            "command.c",                    "compound_dictionary.c",    "compress_fragment.c",
            "compress_fragment_two_pass.c", "dictionary_hash.c",        "encode.c",
            "encoder_dict.c",               "entropy_encode.c",         "fast_log.c",
            "histogram.c",                  "literal_cost.c",           "memory.c",
            "metablock.c",                  "static_dict.c",            "static_dict_lut.c",
            "static_init.c",                "utf8_util.c",
        },
    });

    return lib;
}

fn buildZstd(b: *Build, target: Build.ResolvedTarget, optimize: std.lang.Optimize, is_tsan: bool, section: bool) *Build.Step.Compile {
    const dep = b.dependency("zstd", .{});

    const mod = cLibModule(b, target, optimize, is_tsan);
    const lib = sectionize(b.addLibrary(.{ .name = "zstd", .root_module = mod }), section);
    lib.installHeader(dep.path("lib/zstd.h"), "zstd.h");
    lib.installHeader(dep.path("lib/zstd_errors.h"), "zstd_errors.h");
    const flags = [_][]const u8{
        // RFC 9659 caps the zstd content coding's window at 8MB, as Chrome does.
        "-DZSTD_MAXWINDOWSIZE_DEFAULT=(1<<23)",
        // Clang's default, except for MSVC targets where it leaves __GNUC__
        // undefined. Without it zstd drops its assembly, and builds the BMI2
        // code it picks at runtime without BMI2.
        "-fgnuc-version=4.2.1",
    };
    // curl only decodes, so the compressor is left out.
    mod.addCSourceFiles(.{
        .root = dep.path("lib"),
        // -O3 is only passed for fast builds.
        .flags = if (optimize == .fast) &(flags ++ .{"-O3"}) else &flags,
        .files = &.{
            "common/debug.c",                    "common/entropy_common.c",
            "common/error_private.c",            "common/fse_decompress.c",
            "common/xxhash.c",                   "common/zstd_common.c",
            "decompress/huf_decompress.c",       "decompress/zstd_ddict.c",
            "decompress/zstd_decompress.c",      "decompress/zstd_decompress_block.c",
            // Empty unless the x86_64 BMI2 fast path is enabled.
            "decompress/huf_decompress_amd64.S",
        },
    });

    return lib;
}

fn buildBoringSsl(b: *Build, target: Build.ResolvedTarget, optimize: std.lang.Optimize, section: bool) [2]*Build.Step.Compile {
    const dep = b.dependency("boringssl-zig", .{
        .target = target,
        .optimize = optimize,
        .force_pic = true,
    });

    const ssl = sectionize(dep.artifact("ssl"), section);
    ssl.bundle_ubsan_rt = false;

    const crypto = sectionize(dep.artifact("crypto"), section);
    crypto.bundle_ubsan_rt = false;

    return .{ ssl, crypto };
}

fn buildNghttp2(b: *Build, target: Build.ResolvedTarget, optimize: std.lang.Optimize, is_tsan: bool, section: bool) *Build.Step.Compile {
    const dep = b.dependency("nghttp2", .{});

    const mod = cLibModule(b, target, optimize, is_tsan);
    mod.addIncludePath(dep.path("lib/includes"));

    const config = b.addConfigHeader(.{
        .include_path = "nghttp2ver.h",
        .style = .{ .cmake = dep.path("lib/includes/nghttp2/nghttp2ver.h.in") },
    }, .{
        .PACKAGE_VERSION = "1.68.90",
        .PACKAGE_VERSION_NUM = 0x016890,
    });
    mod.addConfigHeader(config);

    const lib = sectionize(b.addLibrary(.{ .name = "nghttp2", .root_module = mod }), section);

    lib.installConfigHeader(config);
    lib.installHeadersDirectory(dep.path("lib/includes/nghttp2"), "nghttp2", .{});
    mod.addCSourceFiles(.{
        .root = dep.path("lib"),
        .flags = if (target.result.os.tag == .windows) &.{
            "-DNGHTTP2_STATICLIB",
            "-DHAVE_TIME_H",
            // The Microsoft C runtime has no ssize_t.
            "-Dssize_t=__int64",
        } else &.{
            "-DNGHTTP2_STATICLIB",
            "-DHAVE_TIME_H",
            "-DHAVE_ARPA_INET_H",
            "-DHAVE_NETINET_IN_H",
        },
        .files = &.{
            "sfparse.c",                 "nghttp2_alpn.c",   "nghttp2_buf.c",
            "nghttp2_callbacks.c",       "nghttp2_debug.c",  "nghttp2_extpri.c",
            "nghttp2_frame.c",           "nghttp2_hd.c",     "nghttp2_hd_huffman.c",
            "nghttp2_hd_huffman_data.c", "nghttp2_helper.c", "nghttp2_http.c",
            "nghttp2_map.c",             "nghttp2_mem.c",    "nghttp2_option.c",
            "nghttp2_outbound_item.c",   "nghttp2_pq.c",     "nghttp2_priority_spec.c",
            "nghttp2_queue.c",           "nghttp2_rcbuf.c",  "nghttp2_session.c",
            "nghttp2_stream.c",          "nghttp2_submit.c", "nghttp2_version.c",
            "nghttp2_ratelim.c",         "nghttp2_time.c",
        },
    });

    return lib;
}

fn buildCurl(
    b: *Build,
    target: Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    is_tsan: bool,
    section: bool,
) *Build.Step.Compile {
    const dep = b.dependency("curl", .{});

    const mod = cLibModule(b, target, optimize, is_tsan);
    mod.addIncludePath(dep.path("lib"));
    mod.addIncludePath(dep.path("include"));

    const os = target.result.os.tag;
    const abi = target.result.abi;

    const is_gnu = abi.isGnu();
    const is_ios = os == .ios;
    const is_android = abi.isAndroid();
    const is_linux = os == .linux;
    const is_darwin = os.isDarwin();
    const target_is_windows = os == .windows;
    // The Microsoft C runtime has no POSIX headers.
    const is_msvc = abi == .msvc;
    const is_netbsd = os == .netbsd;
    const is_openbsd = os == .openbsd;
    const is_freebsd = os == .freebsd;

    const byte_size = struct {
        fn it(b2: *std.Build, target2: Build.ResolvedTarget, name: []const u8, ctype: std.Target.CType) []const u8 {
            return b2.fmt("#define SIZEOF_{s} {d}", .{ name, target2.result.cTypeByteSize(ctype).? });
        }
    }.it;

    const config = .{
        .HAVE_LIBZ = true,
        .HAVE_BROTLI = true,
        .HAVE_ZSTD = true,
        .USE_NGHTTP2 = true,

        .USE_OPENSSL = true,
        .CURL_BORINGSSL_VERSION = null,
        .CURL_CA_PATH = null,
        .CURL_CA_BUNDLE = null,
        .CURL_CA_FALLBACK = false,
        .CURL_CA_SEARCH_SAFE = false,
        .CURL_DEFAULT_SSL_BACKEND = "openssl",

        .CURL_DISABLE_AWS = true,
        .CURL_DISABLE_DICT = true,
        .CURL_DISABLE_DOH = true,
        .CURL_DISABLE_FILE = true,
        .CURL_DISABLE_FTP = true,
        .CURL_DISABLE_GOPHER = true,
        .CURL_DISABLE_KERBEROS_AUTH = true,
        .CURL_DISABLE_IMAP = true,
        .CURL_DISABLE_IPFS = true,
        .CURL_DISABLE_LDAP = true,
        .CURL_DISABLE_LDAPS = true,
        .CURL_DISABLE_MQTT = true,
        .CURL_DISABLE_PROGRESS_METER = true,
        .CURL_DISABLE_POP3 = true,
        .CURL_DISABLE_RTSP = true,
        .CURL_DISABLE_SMTP = true,
        .CURL_DISABLE_TELNET = true,
        .CURL_DISABLE_TFTP = true,
        .CURL_DISABLE_WEBSOCKETS = false, // Enable WebSocket support

        .ssize_t = if (is_msvc) "__int64" else null,
        ._FILE_OFFSET_BITS = 64,

        .USE_IPV6 = true,
        // IDN is handled before libcurl (HttpClient calls URL.ensureHostAscii,
        // backed by rust-url), so libcurl always receives an ASCII host and
        // does not link libidn2.
        .HAVE_LIBIDN2 = false,
        .HAVE_IDN2_H = false,
        .CURL_OS = switch (os) {
            .linux => if (is_android) "\"android\"" else "\"linux\"",
            else => b.fmt("\"{s}\"", .{@tagName(os)}),
        },

        .SIZEOF_INT_CODE = byte_size(b, target, "INT", .int),
        .SIZEOF_LONG_CODE = byte_size(b, target, "LONG", .long),

        .SIZEOF_OFF_T_CODE = byte_size(b, target, "OFF_T", if (target_is_windows) .long else .longlong),
        .SIZEOF_CURL_OFF_T_CODE = byte_size(b, target, "CURL_OFF_T", .longlong),
        .SIZEOF_CURL_SOCKET_T_CODE = byte_size(b, target, "CURL_SOCKET_T", if (target_is_windows) .longlong else .int),

        .SIZEOF_SIZE_T_CODE = byte_size(b, target, "SIZE_T", .longlong),
        .SIZEOF_TIME_T_CODE = byte_size(b, target, "TIME_T", .longlong),

        // headers availability
        .HAVE_ARPA_INET_H = !target_is_windows,
        .HAVE_DIRENT_H = !is_msvc,
        .HAVE_FCNTL_H = true,
        .HAVE_IFADDRS_H = !target_is_windows,
        .HAVE_IO_H = target_is_windows,
        .HAVE_LIBGEN_H = !is_msvc,
        .HAVE_LINUX_TCP_H = is_linux and is_gnu,
        .HAVE_LOCALE_H = true,
        .HAVE_NETDB_H = !target_is_windows,
        .HAVE_NETINET_IN6_H = is_android,
        .HAVE_NETINET_IN_H = !target_is_windows,
        .HAVE_NETINET_TCP_H = !target_is_windows,
        .HAVE_NETINET_UDP_H = !target_is_windows,
        .HAVE_NET_IF_H = !target_is_windows,
        .HAVE_POLL_H = !target_is_windows,
        .HAVE_PWD_H = !target_is_windows,
        .HAVE_STDATOMIC_H = true,
        .HAVE_STDBOOL_H = true,
        .HAVE_STRINGS_H = !is_msvc,
        .HAVE_STROPTS_H = false,
        .HAVE_SYS_EVENTFD_H = is_linux or is_freebsd or is_netbsd,
        .HAVE_SYS_FILIO_H = !is_linux and !target_is_windows,
        .HAVE_SYS_IOCTL_H = !target_is_windows,
        .HAVE_SYS_PARAM_H = !is_msvc,
        .HAVE_SYS_POLL_H = !target_is_windows,
        .HAVE_SYS_RESOURCE_H = !target_is_windows,
        .HAVE_SYS_SELECT_H = !target_is_windows,
        .HAVE_SYS_SOCKIO_H = !is_linux and !target_is_windows,
        .HAVE_SYS_TYPES_H = true,
        .HAVE_SYS_UN_H = !target_is_windows,
        .HAVE_SYS_UTIME_H = target_is_windows,
        .HAVE_TERMIOS_H = !target_is_windows,
        .HAVE_TERMIO_H = is_linux,
        .HAVE_UNISTD_H = !is_msvc,
        .HAVE_UTIME_H = !is_msvc,

        // general environment
        .CURL_KRB5_VERSION = null,
        .CURL_PATCHSTAMP = null,
        .HAVE_ALARM = !target_is_windows,
        .HAVE_ARC4RANDOM = is_android,
        .HAVE_ATOMIC = true,
        .HAVE_BOOL_T = true,
        .HAVE_BUILTIN_AVAILABLE = true,
        .HAVE_CLOCK_GETTIME_MONOTONIC = !is_darwin and !target_is_windows,
        .HAVE_CLOCK_GETTIME_MONOTONIC_RAW = is_linux,
        .HAVE_GETEUID = !target_is_windows,
        .HAVE_GETPPID = !target_is_windows,
        .HAVE_GETTIMEOFDAY = !is_msvc,
        .HAVE_GLIBC_STRERROR_R = is_gnu,
        .HAVE_GMTIME_R = !target_is_windows,
        .HAVE_LOCALTIME_R = !target_is_windows,
        .HAVE_MACH_ABSOLUTE_TIME = is_darwin,
        .HAVE_MEMRCHR = !is_darwin and !target_is_windows,
        .HAVE_POSIX_STRERROR_R = !is_gnu and !target_is_windows,
        .HAVE_THREADS_POSIX = !target_is_windows,
        .HAVE_SETLOCALE = true,
        .HAVE_SETRLIMIT = !target_is_windows,
        .HAVE_SIGACTION = !target_is_windows,
        .HAVE_SIGINTERRUPT = !target_is_windows,
        .HAVE_SIGNAL = true,
        .HAVE_SIGSETJMP = !target_is_windows,
        .HAVE_STRCASECMP = !target_is_windows,
        .HAVE_STRCMPI = target_is_windows,
        .HAVE_STRERROR_R = !target_is_windows,
        .HAVE_STRICMP = target_is_windows,
        .HAVE_STRUCT_TIMEVAL = true,
        .HAVE_TIME_T_UNSIGNED = false,
        .HAVE_UTIME = true,
        .HAVE_UTIMES = !target_is_windows,
        .HAVE_WRITABLE_ARGV = !target_is_windows,
        .USE_RESOLV_THREADED = true,

        // filesystem, network
        .HAVE_ACCEPT4 = is_linux or is_freebsd or is_netbsd or is_openbsd,
        .HAVE_BASENAME = !is_msvc,
        .HAVE_CLOSESOCKET = target_is_windows,
        .HAVE_DECL_FSEEKO = !target_is_windows,
        .HAVE_EVENTFD = is_linux or is_freebsd or is_netbsd,
        .HAVE_FCHMOD = !target_is_windows,
        .HAVE_FCNTL = !target_is_windows,
        .HAVE_FCNTL_O_NONBLOCK = !target_is_windows,
        .HAVE_FNMATCH = !target_is_windows,
        .HAVE_FREEADDRINFO = true,
        .HAVE_FSEEKO = !target_is_windows,
        .HAVE_FSETXATTR = is_darwin or is_linux or is_netbsd,
        .HAVE_FSETXATTR_5 = is_linux or is_netbsd,
        .HAVE_FSETXATTR_6 = is_darwin,
        .HAVE_GETADDRINFO = true,
        .HAVE_GETADDRINFO_THREADSAFE = is_linux or is_freebsd or is_netbsd or target_is_windows,
        .HAVE_GETHOSTBYNAME_R = is_linux or is_freebsd,
        .HAVE_GETHOSTBYNAME_R_3 = false,
        .HAVE_GETHOSTBYNAME_R_5 = false,
        .HAVE_GETHOSTBYNAME_R_6 = is_linux,
        .HAVE_GETHOSTNAME = true,
        .HAVE_GETIFADDRS = if (target_is_windows) false else !is_android or target.result.os.versionRange().linux.android >= 24,
        .HAVE_GETPASS_R = is_netbsd,
        .HAVE_GETPEERNAME = true,
        .HAVE_GETPWUID = !target_is_windows,
        .HAVE_GETPWUID_R = !target_is_windows,
        .HAVE_GETRLIMIT = !target_is_windows,
        .HAVE_GETSOCKNAME = true,
        .HAVE_IF_NAMETOINDEX = !target_is_windows,
        .HAVE_IOCTLSOCKET = target_is_windows,
        .HAVE_IOCTLSOCKET_CAMEL = false,
        .HAVE_IOCTLSOCKET_CAMEL_FIONBIO = false,
        .HAVE_IOCTLSOCKET_FIONBIO = target_is_windows,
        .HAVE_IOCTL_FIONBIO = !target_is_windows,
        .HAVE_IOCTL_SIOCGIFADDR = !target_is_windows,
        .HAVE_OPENDIR = !is_msvc,
        .HAVE_PIPE = !target_is_windows,
        .HAVE_PIPE2 = is_linux or is_freebsd or is_netbsd or is_openbsd,
        .HAVE_POLL = !target_is_windows,
        .HAVE_REALPATH = !target_is_windows,
        .HAVE_RECV = true,
        .HAVE_SA_FAMILY_T = !target_is_windows,
        .HAVE_SCHED_YIELD = !target_is_windows,
        .HAVE_SEND = true,
        .HAVE_SENDMMSG = !is_darwin and !target_is_windows,
        .HAVE_SENDMSG = !target_is_windows,
        .HAVE_SETSOCKOPT_SO_NONBLOCK = false,
        .HAVE_SOCKADDR_IN6_SIN6_SCOPE_ID = true,
        .HAVE_SOCKET = true,
        .HAVE_SOCKETPAIR = !target_is_windows,
        .HAVE_STRUCT_SOCKADDR_STORAGE = true,
        .HAVE_SUSECONDS_T = is_android or is_ios,
        .USE_UNIX_SOCKETS = !target_is_windows,
    };

    const curl_config = b.addConfigHeader(.{
        .include_path = "curl_config.h",
        .style = .{ .cmake = dep.path("lib/curl_config-cmake.h.in") },
    }, .{
        .CURL_EXTERN_SYMBOL = "__attribute__ ((__visibility__ (\"default\"))",
    });
    curl_config.addValues(config);

    const lib = sectionize(b.addLibrary(.{ .name = "curl", .root_module = mod }), section);
    mod.addConfigHeader(curl_config);
    lib.installHeadersDirectory(dep.path("include/curl"), "curl", .{});
    mod.addCSourceFiles(.{
        .root = dep.path("lib"),
        .flags = &.{
            "-D_GNU_SOURCE",
            "-DHAVE_CONFIG_H",
            "-DCURL_STATICLIB",
            "-DBUILDING_LIBCURL",
            // Otherwise nghttp2's declarations are dllimport on Windows.
            "-DNGHTTP2_STATICLIB",
        },
        .files = &.{
            // You can include all files from lib, libcurl uses #ifdef-guards to exclude code for disabled functions
            "altsvc.c",                "amigaos.c",           "api.c",                 "bufq.c",
            "bufref.c",                "cf-h1-proxy.c",       "cf-h2-proxy.c",         "cf-haproxy.c",
            "cf-https-connect.c",      "cfilters.c",          "cf-ip-happy.c",         "cf-recvbuf.c",
            "cf-setup.c",              "cf-socket.c",         "conncache.c",           "connect.c",
            "content_encoding.c",      "cookie.c",            "creds.c",               "cshutdn.c",
            "curl_addrinfo.c",         "curl_ed25519.c",      "curl_endian.c",         "curl_fnmatch.c",
            "curl_fopen.c",            "curl_gethostname.c",  "curl_get_line.c",       "curl_gssapi.c",
            "curl_memrchr.c",          "curl_ntlm_core.c",    "curl_range.c",          "curl_sasl.c",
            "curl_sha512_256.c",       "curl_share.c",        "curl_sspi.c",           "curl_threads.c",
            "curl_trc.c",              "curlx/base64.c",      "curlx/basename.c",      "curlx/dynbuf.c",
            "curlx/inet_ntop.c",       "curlx/inet_pton.c",   "curlx/multibyte.c",     "curlx/nonblock.c",
            "curlx/snprintf.c",        "curlx/strcopy.c",     "curlx/strdup.c",        "curlx/strerr.c",
            "curlx/strparse.c",        "curlx/timediff.c",    "curlx/timeval.c",       "curlx/version_win32.c",
            "curlx/wait.c",            "curlx/warnless.c",    "curlx/win32-fopen.c",   "curlx/winapi.c",
            "cw-out.c",                "cw-pause.c",          "dict.c",                "dllmain.c",
            "dynhds.c",                "easy.c",              "easygetopt.c",          "easyoptions.c",
            "escape.c",                "fake_addrinfo.c",     "file.c",                "fileinfo.c",
            "formdata.c",              "ftp.c",               "ftplistparser.c",       "getenv.c",
            "getinfo.c",               "gopher.c",            "hash.c",                "headers.c",
            "hmac.c",                  "hsts.c",              "http1.c",               "http2.c",
            "http_aws_sigv4.c",        "http.c",              "http_chunks.c",         "http_digest.c",
            "http_httpsig.c",          "http_negotiate.c",    "http_ntlm.c",           "http_proxy.c",
            "idn.c",                   "if2ip.c",             "imap.c",                "ldap.c",
            "llist.c",                 "macos.c",             "md4.c",                 "md5.c",
            "memdebug.c",              "mime.c",              "mprintf.c",             "mqtt.c",
            "multi.c",                 "multi_ev.c",          "multi_ntfy.c",          "netrc.c",
            "openldap.c",              "parsedate.c",         "peer.c",                "pingpong.c",
            "pop3.c",                  "progress.c",          "protocol.c",            "proxy.c",
            "psl.c",                   "ptrarray.c",          "rand.c",                "ratelimit.c",
            "request.c",               "rtsp.c",              "select.c",              "sendf.c",
            "setopt.c",                "sha256.c",            "slist.c",               "smtp.c",
            "socketpair.c",            "socks.c",             "socks_gssapi.c",        "socks_sspi.c",
            "splay.c",                 "strcase.c",           "strequal.c",            "strerror.c",
            "telnet.c",                "tftp.c",              "thrdpool.c",            "thrdqueue.c",
            "transfer.c",              "u32_ptrset.c",        "u8_strset.c",           "uint-bset.c",
            "uint-spbset.c",           "uint-table.c",        "urlapi.c",              "url.c",
            "vauth/cleartext.c",       "vauth/cram.c",        "vauth/digest.c",        "vauth/digest_sspi.c",
            "vauth/gsasl.c",           "vauth/krb5_gssapi.c", "vauth/krb5_sspi.c",     "vauth/ntlm.c",
            "vauth/ntlm_sspi.c",       "vauth/oauth2.c",      "vauth/spnego_gssapi.c", "vauth/spnego_sspi.c",
            "vauth/vauth.c",           "vdns/asyn-ares.c",    "vdns/asyn-base.c",      "vdns/asyn-thrdd.c",
            "vdns/cf-dns.c",           "vdns/dnscache.c",     "vdns/doh.c",            "vdns/hostip4.c",
            "vdns/hostip6.c",          "vdns/hostip.c",       "vdns/httpsrr.c",        "version.c",
            "vquic/capsule.c",         "vquic/cf-capsule.c",  "vquic/cf-ngtcp2.c",     "vquic/cf-ngtcp2-cmn.c",
            "vquic/cf-ngtcp2-proxy.c", "vquic/cf-quiche.c",   "vquic/vquic.c",         "vquic/vquic-tls.c",
            "vssh/libssh2.c",          "vssh/libssh.c",       "vssh/vssh.c",           "vtls/apple.c",
            "vtls/cipher_suite.c",     "vtls/gtls.c",         "vtls/hostcheck.c",      "vtls/keylog.c",
            "vtls/mbedtls.c",          "vtls/openssl.c",      "vtls/rustls.c",         "vtls/schannel.c",
            "vtls/schannel_verify.c",  "vtls/vtls.c",         "vtls/vtls_config.c",    "vtls/vtls_scache.c",
            "vtls/vtls_spack.c",       "vtls/wolfssl.c",      "vtls/x509asn1.c",       "ws.c",
        },
    });

    return lib;
}

fn linkZenai(b: *Build, mod: *Build.Module) void {
    const dep = b.dependency("zenai", .{});
    mod.addImport("zenai", dep.module("zenai"));
}

fn linkIsocline(b: *Build, mod: *Build.Module, deps: Deps) void {
    const dep = b.dependency("isocline", .{});
    mod.addIncludePath(dep.path("include"));
    mod.addCSourceFile(.{
        .file = dep.path("src/isocline.c"),
    });

    mod.addImport("isocline", translateC(b, mod, deps, dep.path("include/isocline.h")).mod);
}

fn translateC(b: *Build, mod: *Build.Module, deps: Deps, header: Build.LazyPath) Translator {
    return .init(b.dependency("translate_c", .{}), .{
        .c_source_file = header,
        .target = mod.resolved_target.?,
        .optimize = mod.optimize.?,
        .libc_file = deps.libc_file,
        // Zig 0.16's built-in translate-c defaulted to this.
        .default_init = true,
    });
}

/// The Rust target triple for a Zig target, for cross-compiling with cargo.
fn rustTriple(b: *Build, target: std.Target) []const u8 {
    const arch = @tagName(target.cpu.arch);
    return switch (target.os.tag) {
        .linux => if (target.abi.isMusl())
            b.fmt("{s}-unknown-linux-musl", .{arch})
        else
            b.fmt("{s}-unknown-linux-gnu", .{arch}),
        .macos => b.fmt("{s}-apple-darwin", .{arch}),
        .windows => b.fmt("{s}-pc-windows-msvc", .{arch}),
        else => |tag| std.debug.panic("no Rust target triple for {t}; pass -Drust_target", .{tag}),
    };
}

/// Resolves the semantic version of the build.
///
/// The base version is read from `build.zig.zon`. This can be overridden
/// using the `-Dversion` command-line flag:
/// - If the flag contains a full semantic version (e.g., `1.2.3`), it replaces
///   the base version entirely.
/// - If the flag contains a simple string (e.g., `nightly`), it replaces only
///   the pre-release tag of the base version (e.g., `1.1.0-dev` -> `1.1.0-nightly`).
///
/// For versions that have a pre-release tag and no explicit build metadata,
/// this function automatically enriches the version with the git commit count
/// and short hash (e.g., `1.1.0-dev.5243+dbe45229`).
fn resolveVersion(b: *std.Build) std.SemanticVersion {
    const opt_version = b.option([]const u8, "version", "Override the version of this build");

    const version = if (opt_version) |v|
        std.SemanticVersion.parse(v) catch blk: {
            var fallback = lightpanda_version;
            fallback.pre = v;
            break :blk fallback;
        }
    else
        lightpanda_version;

    if (version.pre == null or version.build != null) return version;

    const git_hash_raw = runGit(b, &.{ "rev-parse", "--short", "HEAD" }) catch return version;
    const commit_hash = std.mem.trim(u8, git_hash_raw, " \n\r");

    const git_count_raw = runGit(b, &.{ "rev-list", "--count", "HEAD" }) catch return version;
    const commit_count = std.mem.trim(u8, git_count_raw, " \n\r");

    return .{
        .major = version.major,
        .minor = version.minor,
        .patch = version.patch,
        .pre = b.fmt("{s}.{s}", .{ version.pre.?, commit_count }),
        .build = commit_hash,
    };
}

fn runGit(b: *std.Build, args: []const []const u8) ![]const u8 {
    // HEAD moves without touching any file the cache could track cheaply.
    b.graph.poisonCache();
    const command = try std.mem.concat(b.allocator, []const u8, &.{
        &.{ "git", "-C", rootPath(b, ".") },
        args,
    });
    return switch (b.runFallible(command, .{ .stderr_behavior = .ignore })) {
        .success => |stdout| stdout,
        else => error.GitFailed,
    };
}
