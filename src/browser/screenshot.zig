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

const Base64Writer = @import("../Base64Writer.zig");
const isAllWhitespace = @import("../string.zig").isAllWhitespace;

const URL = @import("URL.zig");
const Frame = @import("Frame.zig");
const page_layout = @import("layout.zig");
const text_measure = @import("text_measure.zig");
const Viewport = @import("Viewport.zig");
const RenderTree = @import("RenderTree.zig");
const StyleManager = @import("StyleManager.zig");

const RGBA = @import("color.zig").RGBA;
const parseRGBA = @import("color.zig").parseRGBA;
const Cascade = @import("css/Cascade.zig");
const lengths = @import("css/lengths.zig");
const properties = @import("css/properties.zig");

const Node = @import("webapi/Node.zig");
const Element = @import("webapi/Element.zig");
const Slot = @import("webapi/element/html/Slot.zig");
const LengthContext = @import("webapi/css/CSSStyleDeclaration.zig").LengthContext;

const log = lp.log;
const Allocator = std.mem.Allocator;

pub const Mode = enum {
    reader,
    layout,
};

pub const Opts = struct {
    width: u32,
    height: u32 = 0,
    clip: ?Clip = null,
    scale: f32 = 1.0,
    mode: Mode = .reader,
    // Layout mode: draw each box's edges, to see where the layout put it.
    outline: bool = false,
    // Layout mode: resolve colors. Off when only the height is wanted.
    colors: bool = true,

    const Clip = struct {
        x: f32,
        y: f32,
        width: f32,
        height: f32,
    };

    /// Height 0 renders the whole content instead of one viewport.
    pub fn fromViewport(viewport: Viewport, full_page: bool, mode: Mode) Opts {
        return .{
            .width = viewport.width,
            .height = if (full_page) 0 else viewport.height,
            .scale = viewport.scale,
            .mode = mode,
        };
    }
};

// The --render-font files, mapped read-only for the life of the App.
pub const Fonts = struct {
    maps: []std.Io.File.MemoryMap,
    files: []LpFontFile,

    pub fn load(allocator: Allocator, paths: []const []const u8) !Fonts {
        if (paths.len == 0) {
            return .{ .maps = &.{}, .files = &.{} };
        }
        const maps = try allocator.alloc(std.Io.File.MemoryMap, paths.len);
        errdefer allocator.free(maps);

        const files = try allocator.alloc(LpFontFile, paths.len);
        errdefer allocator.free(files);

        var loaded: usize = 0;
        errdefer for (maps[0..loaded]) |*m| unmap(m);

        for (paths, maps, files) |path, *m, *f| {
            m.* = mapFile(path) catch |err| {
                log.fatal(.app, "failed to load font", .{ .arg = "--render-font", .path = path, .err = err });
                return error.InvalidArgument;
            };
            loaded += 1;
            f.* = .{ .data = m.memory.ptr, .data_len = m.memory.len };
        }
        return .{ .maps = maps, .files = files };
    }

    pub fn deinit(self: *Fonts, allocator: Allocator) void {
        for (self.maps) |*m| unmap(m);
        allocator.free(self.maps);
        allocator.free(self.files);
    }

    fn mapFile(path: []const u8) !std.Io.File.MemoryMap {
        const file = try std.Io.Dir.cwd().openFile(lp.io, path, .{});
        errdefer file.close(lp.io);
        const len = try file.length(lp.io);
        if (len == 0) {
            return error.EmptyFile;
        }
        return file.createMemoryMap(lp.io, .{
            .len = @intCast(len),
            .populate = false,
            .protection = .{ .read = true },
        });
    }

    fn unmap(m: *std.Io.File.MemoryMap) void {
        const file = m.file;
        m.destroy(lp.io);
        file.close(lp.io);
    }
};

// Parsed fonts, shaping scratch and the glyph cache, on the Rust side. One
// per Browser, created on the first screenshot.
pub const Renderer = opaque {
    pub fn init(fonts: []const LpFontFile) !*Renderer {
        return lp_render_new(fonts.ptr, fonts.len) orelse error.RendererInit;
    }

    pub fn deinit(self: *Renderer) void {
        lp_render_free(self);
    }
};

/// The block model laid out by the Rust side at scale 1, as flat arrays
/// (see `LpLayout`). Lives on the Rust heap until `deinit`.
pub const Layout = struct {
    handle: *LayoutHandle,
    raw: LpLayout,

    pub fn deinit(self: *Layout) void {
        lp_layout_free(self.handle);
    }

    pub fn blocks(self: *const Layout) []const LpLayoutBlock {
        return self.raw.blocks[0..self.raw.blocks_len];
    }
    pub fn lines(self: *const Layout) []const LpLine {
        return self.raw.lines[0..self.raw.lines_len];
    }
    pub fn runs(self: *const Layout) []const LpRun {
        return self.raw.runs[0..self.raw.runs_len];
    }
    pub fn glyphs(self: *const Layout) []const LpGlyph {
        return self.raw.glyphs[0..self.raw.glyphs_len];
    }
    pub fn clusters(self: *const Layout) []const LpCluster {
        return self.raw.clusters[0..self.raw.clusters_len];
    }
    pub fn fonts(self: *const Layout) []const LpFont {
        return self.raw.fonts[0..self.raw.fonts_len];
    }
};

const LayoutHandle = opaque {};

/// Flows `blocks` into a column `width` layout px wide with `margin` on
/// every side.
pub fn layout(renderer: *Renderer, blocks: []const LpBlock, width: f32, margin: f32) error{LayoutFailed}!Layout {
    var raw: LpLayout = undefined;
    const handle = lp_layout_new(renderer, blocks.ptr, blocks.len, width, margin, &raw) orelse return error.LayoutFailed;
    return .{ .handle = handle, .raw = raw };
}

pub fn rendererFor(frame: *Frame) !*Renderer {
    const browser = frame._session.browser;
    if (browser.renderer) |r| {
        return r;
    }
    const r = try Renderer.init(browser.app.render_fonts.files);
    browser.renderer = r;
    return r;
}

pub fn png(arena: Allocator, state: RenderTree.State, opts: Opts, writer: *std.Io.Writer, frame: *Frame) !u32 {
    const prepared = try preparePng(arena, state, opts, frame);
    return prepared.write(writer);
}

/// The height a render at `width` would have.
pub fn contentHeight(arena: Allocator, node: *Node, width: u32, mode: Mode, frame: *Frame) !u32 {
    const prepared = try preparePng(arena, .{ .root = node }, .{ .width = width, .mode = mode, .colors = false }, frame);
    return prepared.measure();
}

// The DOM walk, done up front so it can fail (allocation) before any output
// starts. Rasterizing is then a pure write: `Prepared` can be embedded in a
// std.json value and streams itself as a base64 string.
pub fn preparePng(arena: Allocator, state: RenderTree.State, opts: Opts, frame: *Frame) !Prepared {
    if (opts.width == 0 or !(opts.scale > 0 and opts.scale <= 8)) {
        return error.InvalidScreenshotOptions;
    }
    return .{
        .opts = opts,
        .content = switch (opts.mode) {
            .reader => .{ .reader = try collect(arena, state, frame) },
            .layout => .{ .layout = try collectBoxes(arena, state, opts, frame) },
        },
        .renderer = try rendererFor(frame),
    };
}

pub fn collect(arena: Allocator, state: RenderTree.State, frame: *Frame) ![]const LpBlock {
    var builder: Builder = .{
        .frame = frame,
        .arena = arena,
        .tree = .{ .frame = frame, .state = state },
    };
    try builder.render(state.root);
    try builder.closeBlock();
    return builder.blocks.items;
}

// Any non-zero rc means nothing usable was written, so the caller has to fail
// rather than hand back a truncated file. WriteFailed is the only error
// jsonStringify's signature can carry, hence the log line.
fn renderFailed(comptime what: []const u8, rc: i32) error{WriteFailed} {
    log.err(.browser, what, .{ .reason = switch (rc) {
        RC_WRITE_REFUSED => "write refused",
        RC_INVALID => "invalid options",
        RC_NO_RASTER => "raster allocation failed",
        RC_ENCODE_FAILED => "png encoding failed",
        RC_PANIC => "renderer panicked",
        else => "unknown",
    }, .rc = rc });
    return error.WriteFailed;
}

pub const Prepared = struct {
    opts: Opts,
    content: Content,
    renderer: *Renderer,

    const Content = union(Mode) {
        reader: []const LpBlock,
        layout: []const LpBox,
    };

    pub fn write(self: *const Prepared, writer: *std.Io.Writer) std.Io.Writer.Error!u32 {
        return self.render(writer, 0);
    }

    /// The content height at `opts.width`, without rasterizing.
    pub fn measure(self: *const Prepared) std.Io.Writer.Error!u32 {
        var discard: std.Io.Writer.Discarding = .init(&.{});
        return self.render(&discard.writer, RENDER_MEASURE_ONLY);
    }

    /// Bound the render for a consumer with size limits. Layout reflows to
    /// the width, so the height is measured after narrowing, and only when it
    /// isn't already a fixed strip within the limit.
    pub fn fit(self: *Prepared, max_width: u32, max_height: u32) std.Io.Writer.Error!void {
        self.opts.width = @min(self.opts.width, max_width);
        if (self.opts.height == 0 or self.opts.height > max_height) {
            self.opts.height = @min(try self.measure(), max_height);
        }
    }

    fn render(self: *const Prepared, writer: *std.Io.Writer, flags: u32) std.Io.Writer.Error!u32 {
        const opts = self.opts;
        const clip = opts.clip orelse Opts.Clip{ .x = 0, .y = 0, .width = 0, .height = 0 };
        var content_height: u32 = 0;
        var sink: Sink = .{ .writer = writer };
        const render_opts: LpRenderOpts = .{
            .width = opts.width,
            .height = opts.height,
            .clip_x = clip.x,
            .clip_y = clip.y,
            .clip_w = clip.width,
            .clip_h = clip.height,
            .scale = opts.scale,
            .flags = flags,
        };
        const rc = switch (self.content) {
            .reader => |blocks| lp_render_png(self.renderer, blocks.ptr, blocks.len, render_opts, &content_height, &sink, Sink.write),
            .layout => |boxes| lp_render_boxes_png(self.renderer, boxes.ptr, boxes.len, render_opts, &content_height, &sink, Sink.write),
        };

        if (rc == RC_OK) {
            return content_height;
        }
        return renderFailed("screenshot render", rc);
    }

    // Serializes as a base64 string, streamed: no PNG or base64 buffer.
    pub fn jsonStringify(self: *const Prepared, jws: *std.json.Stringify) std.Io.Writer.Error!void {
        try jws.beginWriteRaw();
        try jws.writer.writeByte('"');
        try self.writeBase64(jws.writer);
        try jws.writer.writeByte('"');
        jws.endWriteRaw();
    }

    /// The PNG as base64, for APIs that want it as one string.
    pub fn base64Alloc(self: *const Prepared, arena: Allocator) ![]const u8 {
        var aw: std.Io.Writer.Allocating = .init(arena);
        try self.writeBase64(&aw.writer);
        return aw.written();
    }

    fn writeBase64(self: *const Prepared, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        var b64 = Base64Writer.init(writer, .standard);
        _ = try self.write(&b64.writer);
        try b64.finish();
    }
};

const Sink = struct {
    writer: *std.Io.Writer,

    fn write(ctx: *anyopaque, data: [*]const u8, len: usize) callconv(.c) bool {
        const self: *Sink = @ptrCast(@alignCast(ctx));
        self.writer.writeAll(data[0..len]) catch return false;
        return true;
    }
};

// Mirrors the C ABI in src/rust/render/lib.rs.
const LpSpan = extern struct {
    text: [*]const u8,
    len: usize,
    flags: u32,
    color: u32,
    href: [*]const u8,
    href_len: usize,
};

pub const LpBlock = extern struct {
    spans: [*]const LpSpan,
    spans_len: usize,
    marker: [*]const u8,
    marker_len: usize,
    kind: Kind,
    level: u8,
    list_depth: u8,
    quote_depth: u8,
    flags: u8,

    pub const Kind = enum(u8) {
        paragraph = 0,
        heading = 1,
        pre = 2,
        rule = 3,
    };
};

// A box placed by the page's layout, in CSS px from the output's top-left.
const LpBox = extern struct {
    x: f32,
    y: f32,
    width: f32,
    height: f32,
    spans: [*]const LpSpan,
    spans_len: usize,
    font_size: f32,
    flags: u32,
    background: u32 = 0, // 0xAARRGGBB
    // Where its text goes: from its left and top edges, and its content box
    text_x: f32 = 0,
    text_y: f32 = 0,
    text_width: f32 = 0,
    text_height: f32 = 0,
};

const BOX_OUTLINE: u32 = 1 << 0;
const BOX_CLIP: u32 = 1 << 1;
const BOX_NOWRAP: u32 = 1 << 2;
const BOX_CLIP_LINES: u32 = 1 << 3;
const BOX_CANVAS: u32 = 1 << 4;

const LpRenderOpts = extern struct {
    width: u32,
    height: u32,
    clip_x: f32,
    clip_y: f32,
    clip_w: f32,
    clip_h: f32,
    scale: f32,
    flags: u32,
};

const SPAN_BOLD: u32 = 1 << 0;
const SPAN_ITALIC: u32 = 1 << 1;
const SPAN_UNDERLINE: u32 = 1 << 2;
const SPAN_MONO: u32 = 1 << 3;
const SPAN_STRIKE: u32 = 1 << 4;
const SPAN_HAS_COLOR: u32 = 1 << 5;
const SPAN_HIDDEN: u32 = 1 << 6;

const BLOCK_TIGHT: u8 = 1 << 0;

const RENDER_MEASURE_ONLY: u32 = 1 << 0;

// The laid-out document `lp_layout_new` exports, in layout px: blocks own a
// range of lines, lines a range of runs and clusters, runs a range of
// glyphs. Consumed by pdf.zig; see the Rust definitions for field docs.
const LpLayout = extern struct {
    height: f32,
    pre_pad: f32,
    quote_indent: f32,
    rule_color: u32,
    pre_bg: u32,
    blocks: [*]const LpLayoutBlock,
    blocks_len: usize,
    lines: [*]const LpLine,
    lines_len: usize,
    runs: [*]const LpRun,
    runs_len: usize,
    glyphs: [*]const LpGlyph,
    glyphs_len: usize,
    clusters: [*]const LpCluster,
    clusters_len: usize,
    fonts: [*]const LpFont,
    fonts_len: usize,
};

pub const LAYOUT_NONE: u32 = std.math.maxInt(u32);

pub const LpLayoutBlock = extern struct {
    x: f32,
    y: f32,
    quote_x: f32,
    lines: u32,
    lines_len: u32,
    marker_line: u32,
    kind: u8,
    quote_bars: u8,
};

pub const LpLine = extern struct {
    x: f32,
    top: f32,
    bottom: f32,
    runs: u32,
    runs_len: u32,
    clusters: u32,
    clusters_len: u32,
};

pub const LpRun = extern struct {
    font: u32,
    size: f32,
    skew: f32,
    color: u32,
    offset: f32,
    baseline: f32,
    advance: f32,
    glyphs: u32,
    glyphs_len: u32,
    underline: LpDecoration,
    strike: LpDecoration,
};

pub const LpDecoration = extern struct {
    enabled: u32,
    offset: f32,
    size: f32,
    color: u32,
};

const LpGlyph = extern struct {
    id: u32,
    x: f32,
    y: f32,
    advance: f32,
};

pub const LpCluster = extern struct {
    font: u32,
    glyph: u32,
    text_start: u32,
    text_len: u32,
    x: f32,
    advance: f32,
    flags: u32,
};

pub const CLUSTER_LIGATURE_START: u32 = 1 << 0;
pub const CLUSTER_LIGATURE_CONT: u32 = 1 << 1;

pub const LpFont = extern struct {
    data: [*]const u8,
    data_len: usize,
    index: u32,
    name: [*]const u8,
    name_len: usize,
    mono: u8,
};

/// A --render-font file; the bytes outlive every Renderer.
pub const LpFontFile = extern struct {
    data: [*]const u8,
    data_len: usize,
};

const RC_OK: i32 = 0;
const RC_WRITE_REFUSED: i32 = 1;
const RC_INVALID: i32 = 2;
const RC_NO_RASTER: i32 = 3;
const RC_ENCODE_FAILED: i32 = 4;
const RC_PANIC: i32 = 5;

// What the Rust side reports about the mirror above; see the "rust abi" test.
const LpAbi = extern struct {
    size: u32,

    span_size: u32,
    span_align: u32,
    span_text: u32,
    span_len: u32,
    span_flags: u32,
    span_color: u32,
    span_href: u32,
    span_href_len: u32,

    block_size: u32,
    block_align: u32,
    block_spans: u32,
    block_spans_len: u32,
    block_marker: u32,
    block_marker_len: u32,
    block_kind: u32,
    block_level: u32,
    block_list_depth: u32,
    block_quote_depth: u32,
    block_flags: u32,

    box_size: u32,
    box_align: u32,
    box_x: u32,
    box_y: u32,
    box_width: u32,
    box_height: u32,
    box_spans: u32,
    box_spans_len: u32,
    box_font_size: u32,
    box_flags: u32,
    box_outline: u32,
    box_clip: u32,
    box_nowrap: u32,
    box_clip_lines: u32,
    box_background: u32,
    box_canvas: u32,
    box_text_x: u32,
    box_text_y: u32,
    box_text_width: u32,
    box_text_height: u32,

    opts_size: u32,
    opts_align: u32,
    opts_width: u32,
    opts_height: u32,
    opts_clip_x: u32,
    opts_clip_y: u32,
    opts_clip_w: u32,
    opts_clip_h: u32,
    opts_scale: u32,
    opts_flags: u32,

    layout_sizeof: u32,
    layout_alignof: u32,
    layout_height: u32,
    layout_pre_pad: u32,
    layout_quote_indent: u32,
    layout_rule_color: u32,
    layout_pre_bg: u32,
    layout_blocks: u32,
    layout_blocks_len: u32,
    layout_lines: u32,
    layout_lines_len: u32,
    layout_runs: u32,
    layout_runs_len: u32,
    layout_glyphs: u32,
    layout_glyphs_len: u32,
    layout_clusters: u32,
    layout_clusters_len: u32,
    layout_fonts: u32,
    layout_fonts_len: u32,
    lblock_sizeof: u32,
    lblock_alignof: u32,
    lblock_x: u32,
    lblock_y: u32,
    lblock_quote_x: u32,
    lblock_lines: u32,
    lblock_lines_len: u32,
    lblock_marker_line: u32,
    lblock_kind: u32,
    lblock_quote_bars: u32,
    line_sizeof: u32,
    line_alignof: u32,
    line_x: u32,
    line_top: u32,
    line_bottom: u32,
    line_runs: u32,
    line_runs_len: u32,
    line_clusters: u32,
    line_clusters_len: u32,
    run_sizeof: u32,
    run_alignof: u32,
    run_font: u32,
    run_size: u32,
    run_skew: u32,
    run_color: u32,
    run_offset: u32,
    run_baseline: u32,
    run_advance: u32,
    run_glyphs: u32,
    run_glyphs_len: u32,
    run_underline: u32,
    run_strike: u32,
    deco_sizeof: u32,
    deco_alignof: u32,
    deco_enabled: u32,
    deco_offset: u32,
    deco_size: u32,
    deco_color: u32,
    glyph_sizeof: u32,
    glyph_alignof: u32,
    glyph_id: u32,
    glyph_x: u32,
    glyph_y: u32,
    glyph_advance: u32,
    cluster_sizeof: u32,
    cluster_alignof: u32,
    cluster_font: u32,
    cluster_glyph: u32,
    cluster_text_start: u32,
    cluster_text_len: u32,
    cluster_x: u32,
    cluster_advance: u32,
    cluster_flags: u32,
    font_sizeof: u32,
    font_alignof: u32,
    font_data: u32,
    font_data_len: u32,
    font_index: u32,
    font_name: u32,
    font_name_len: u32,
    font_mono: u32,
    layout_none: u32,
    cluster_ligature_start: u32,
    cluster_ligature_cont: u32,
    span_bold: u32,
    span_italic: u32,
    span_underline: u32,
    span_mono: u32,
    span_strike: u32,
    span_has_color: u32,
    span_hidden: u32,

    block_heading: u32,
    block_pre: u32,
    block_rule: u32,
    block_tight: u32,

    render_measure_only: u32,

    rc_ok: u32,
    rc_write_refused: u32,
    rc_invalid: u32,
    rc_no_raster: u32,
    rc_encode_failed: u32,
    rc_panic: u32,
};

const LINK_COLOR: u32 = 0x1a0dab;
const MUTED_COLOR: u32 = 0x6b6b6b;

extern "c" fn lp_render_new(fonts: [*]const LpFontFile, fonts_len: usize) ?*Renderer;
extern "c" fn lp_render_free(r: *Renderer) void;
extern "c" fn lp_render_png(
    r: *Renderer,
    blocks: [*]const LpBlock,
    blocks_len: usize,
    opts: LpRenderOpts,
    content_height: *u32,
    ctx: *anyopaque,
    write: *const fn (ctx: *anyopaque, data: [*]const u8, len: usize) callconv(.c) bool,
) i32;
extern "c" fn lp_render_boxes_png(
    r: *Renderer,
    boxes: [*]const LpBox,
    boxes_len: usize,
    opts: LpRenderOpts,
    content_height: *u32,
    ctx: *anyopaque,
    write: *const fn (ctx: *anyopaque, data: [*]const u8, len: usize) callconv(.c) bool,
) i32;
extern "c" fn lp_layout_new(
    r: *Renderer,
    blocks: [*]const LpBlock,
    blocks_len: usize,
    width: f32,
    margin: f32,
    out: *LpLayout,
) ?*LayoutHandle;
extern "c" fn lp_layout_free(h: *LayoutHandle) void;
extern "c" fn lp_render_abi(out: *LpAbi) void;

// Iterative else large trees will stackoverflow
const Builder = struct {
    frame: *Frame,
    arena: Allocator,
    tree: RenderTree,

    // Content still to render, followed by what closes the element.
    stack: std.ArrayList(Open) = .empty,

    blocks: std.ArrayList(LpBlock) = .empty,

    // The block being built.
    block_open: bool = false,
    kind: LpBlock.Kind = .paragraph,
    level: u8 = 0,
    marker: []const u8 = "",
    spans: std.ArrayList(LpSpan) = .empty,
    // Text of the span being built, and the flags it was started with.
    text: std.ArrayList(u8) = .empty,
    text_flags: u32 = 0,
    text_color: u32 = 0,
    text_href: []const u8 = "",
    has_content: bool = false,
    pending_space: bool = false,
    // Nothing appended since an <a> closed. Adjacent links with no whitespace
    // between them (nav bars) would otherwise fuse into one word.
    after_anchor: bool = false,

    // Set by <li>; consumed by the first block it produces.
    pending_marker: []const u8 = "",

    // Inline style nesting.
    bold: u8 = 0,
    italic: u8 = 0,
    underline: u8 = 0,
    mono: u8 = 0,
    strike: u8 = 0,
    link: u8 = 0,
    // Resolved href of the nearest enclosing <a>; "" outside one.
    href: []const u8 = "",
    muted: u8 = 0,
    // Nearest enclosing <pre>, for whitespace preservation.
    pre_node: ?*Node = null,

    quote_depth: u8 = 0,
    list_depth: u8 = 0,
    list_stack: [16]ListState = undefined,
    // Blocks closed while > 0 get list-like vertical spacing.
    tight: u8 = 0,

    const ListState = struct {
        ordered: bool,
        index: u32,
    };

    const Open = struct {
        iter: RenderTree.Slotted,
        epilogue: Epilogue,
    };

    // what follows after the children
    const Epilogue = union(enum) {
        none,
        block,
        pre: ?*Node,
        list: bool,
        list_item: bool,
        blockquote,
        anchor: Anchor,
        cell: bool,
        element: Element.Tag,

        const Anchor = struct {
            linked: bool,
            prev_href: []const u8,
            standalone: bool,
        };
    };

    const Error = Allocator.Error;

    fn currentFlags(self: *const Builder) u32 {
        var flags: u32 = 0;
        if (self.bold > 0) {
            flags |= SPAN_BOLD;
        }
        if (self.italic > 0) {
            flags |= SPAN_ITALIC;
        }
        if (self.underline > 0 or self.link > 0) {
            flags |= SPAN_UNDERLINE;
        }
        if (self.mono > 0) {
            flags |= SPAN_MONO;
        }
        if (self.strike > 0) {
            flags |= SPAN_STRIKE;
        }
        if (self.link > 0 or self.muted > 0) {
            flags |= SPAN_HAS_COLOR;
        }
        return flags;
    }

    fn currentColor(self: *const Builder) u32 {
        if (self.link > 0) {
            return LINK_COLOR;
        }
        if (self.muted > 0) {
            return MUTED_COLOR;
        }
        return 0;
    }

    fn openBlock(self: *Builder, kind: LpBlock.Kind, level: u8) Error!void {
        try self.closeBlock();
        self.block_open = true;
        self.kind = kind;
        self.level = level;
        self.marker = self.pending_marker;
        self.pending_marker = "";
    }

    fn ensureBlock(self: *Builder) Error!void {
        if (!self.block_open) {
            try self.openBlock(.paragraph, 0);
        }
    }

    fn flushSpan(self: *Builder) Error!void {
        if (self.text.items.len == 0) return;
        const copy = try self.arena.dupe(u8, self.text.items);
        try self.spans.append(self.arena, .{
            .text = copy.ptr,
            .len = copy.len,
            .flags = self.text_flags,
            .color = self.text_color,
            .href = self.text_href.ptr,
            .href_len = self.text_href.len,
        });
        self.text.clearRetainingCapacity();
    }

    fn closeBlock(self: *Builder) Error!void {
        if (!self.block_open) return;
        try self.flushSpan();
        if (self.spans.items.len > 0 or self.kind == .rule) {
            const spans = try self.arena.dupe(LpSpan, self.spans.items);
            try self.blocks.append(self.arena, .{
                .spans = spans.ptr,
                .spans_len = spans.len,
                .marker = self.marker.ptr,
                .marker_len = self.marker.len,
                .kind = self.kind,
                .level = self.level,
                .list_depth = self.list_depth,
                .quote_depth = self.quote_depth,
                .flags = if (self.tight > 0) BLOCK_TIGHT else 0,
            });
        } else if (self.marker.len > 0) {
            // Empty <li>: keep the marker for whatever block comes next.
            self.pending_marker = self.marker;
        }
        self.block_open = false;
        self.marker = "";
        self.spans.clearRetainingCapacity();
        self.has_content = false;
        self.pending_space = false;
        self.after_anchor = false;
    }

    // Appends already-collapsed text in the current inline style.
    fn append(self: *Builder, text: []const u8) Error!void {
        try self.ensureBlock();
        const flags = self.currentFlags();
        const color = self.currentColor();
        if (self.text.items.len > 0 and (flags != self.text_flags or color != self.text_color or !std.mem.eql(u8, self.href, self.text_href))) {
            try self.flushSpan();
        }
        self.text_flags = flags;
        self.text_color = color;
        self.text_href = self.href;
        try self.text.appendSlice(self.arena, text);
        self.has_content = true;
        self.after_anchor = false;
    }

    fn appendWord(self: *Builder, word: []const u8) Error!void {
        if (self.pending_space and self.has_content) {
            try self.appendSpace();
        }
        self.pending_space = false;
        try self.append(word);
    }

    // A collapsed space between two runs takes only the styling both sides
    // share, so an underline never spills onto the gap before a link.
    fn appendSpace(self: *Builder) Error!void {
        var flags = self.text_flags & self.currentFlags();
        var color = self.text_color;
        if (flags & SPAN_HAS_COLOR != 0 and color != self.currentColor()) {
            flags &= ~SPAN_HAS_COLOR;
        }
        if (flags & SPAN_HAS_COLOR == 0) color = 0;
        // Same for the link: the gap is part of it only when both sides are
        // the same link, so a hit box never bridges two.
        const href = if (std.mem.eql(u8, self.text_href, self.href)) self.text_href else "";

        if (flags != self.text_flags or color != self.text_color or !std.mem.eql(u8, href, self.text_href)) {
            try self.flushSpan();
            self.text_flags = flags;
            self.text_color = color;
            self.text_href = href;
        }
        try self.text.append(self.arena, ' ');
    }

    fn render(self: *Builder, node: *Node) Error!void {
        switch (node._type) {
            .document, .document_fragment => try self.open(.init(self.tree.children(node, false)), .none),
            else => if (self.tree.classify(node, .{})) |child| try self.renderChild(child),
        }

        while (self.stack.items.len > 0) {
            // renderChild can grow the stack, so we can't re-use top on continue
            const top = &self.stack.items[self.stack.items.len - 1];
            if (top.iter.next()) |child| {
                try self.renderChild(child);
                continue;
            }
            try self.close(self.stack.pop().?.epilogue);
        }
    }

    fn open(self: *Builder, iter: RenderTree.Slotted, close_with: Epilogue) Error!void {
        return self.stack.append(self.arena, .{ .iter = iter, .epilogue = close_with });
    }

    fn openContent(self: *Builder, el: *Element, boxed: bool, close_with: Epilogue) Error!void {
        return self.open(.init(self.tree.content(el, boxed)), close_with);
    }

    fn renderChild(self: *Builder, child: RenderTree.Child) Error!void {
        if (child.separated and !child.hidden) self.pending_space = true;
        switch (child.what) {
            .element => |display| try self.renderElement(child.node.subtype(Node.Element), display, child.hidden),
            .text => |text| if (!child.hidden) try self.renderText(text),
        }
    }

    fn renderText(self: *Builder, text: []const u8) Error!void {
        if (text.len == 0) return;

        if (self.pre_node != null) {
            return self.append(text);
        }

        if (isAllWhitespace(text)) {
            self.pending_space = true;
            return;
        }

        if (std.ascii.isWhitespace(text[0])) {
            self.pending_space = true;
        }
        var it = std.mem.tokenizeAny(u8, text, " \t\n\r");
        while (it.next()) |word| {
            try self.appendWord(word);
            self.pending_space = true;
        }
        self.pending_space = std.ascii.isWhitespace(text[text.len - 1]);
    }

    fn renderElement(self: *Builder, el: *Element, display: StyleManager.Display, hidden: bool) Error!void {
        const tag = el.getTag();
        const boxed = display == .flex or display == .grid;

        switch (tag) {
            .h1, .h2, .h3, .h4, .h5, .h6 => {
                if (hidden) {
                    try self.closeBlock();
                } else {
                    const level: u8 = switch (tag) {
                        .h1 => 1,
                        .h2 => 2,
                        .h3 => 3,
                        .h4 => 4,
                        .h5 => 5,
                        else => 6,
                    };
                    try self.openBlock(.heading, level);
                }
                return self.openContent(el, boxed, .block);
            },
            .pre => {
                if (hidden and !RenderTree.hasVisibleContent(el, self.frame)) {
                    try self.closeBlock();
                    return;
                }
                try self.openBlock(.pre, 0);
                const prev = self.pre_node;
                self.pre_node = el.asNode();
                return self.openContent(el, boxed, .{ .pre = prev });
            },
            .hr => {
                if (hidden) {
                    try self.closeBlock();
                    return;
                }
                try self.openBlock(.rule, 0);
                return self.closeBlock();
            },
            .br => {
                if (self.pre_node != null and !hidden) return self.append("\n");
                if (!self.has_content) return;
                // A hard break within the block: parley honors '\n'.
                try self.append("\n");
                self.pending_space = false;
                return;
            },
            .ul, .ol => {
                try self.closeBlock();
                const pushed = self.list_depth < self.list_stack.len;
                if (pushed) {
                    self.list_stack[self.list_depth] = .{ .ordered = tag == .ol, .index = 1 };
                    self.list_depth += 1;
                }
                return self.openContent(el, boxed, .{ .list = pushed });
            },
            .li => {
                try self.closeBlock();
                if (hidden) {
                    if (self.list_depth > 0 and self.list_stack[self.list_depth - 1].ordered) {
                        self.list_stack[self.list_depth - 1].index += 1;
                    }
                    return self.openContent(el, boxed, .block);
                }
                // A stray <li> outside any list still gets a bullet.
                const stray = self.list_depth == 0;
                if (stray) self.list_depth = 1;
                if (!stray and self.list_stack[self.list_depth - 1].ordered) {
                    const state = &self.list_stack[self.list_depth - 1];
                    self.pending_marker = try self.arena.print("{d}.", .{state.index});
                    state.index += 1;
                } else {
                    self.pending_marker = "•";
                }
                return self.openContent(el, boxed, .{ .list_item = stray });
            },
            .blockquote => {
                try self.closeBlock();
                if (hidden) return self.openContent(el, boxed, .block);
                self.quote_depth +|= 1;
                return self.openContent(el, boxed, .blockquote);
            },
            .img => {
                if (hidden) return;
                const alt = el.getAttributeInterned("alt") orelse return;
                if (isAllWhitespace(alt)) return;
                self.italic += 1;
                self.muted += 1;
                try self.renderText(alt);
                self.muted -= 1;
                self.italic -= 1;
                return;
            },
            .input => {
                if (hidden) return;
                const input = el.is(Element.Html.Input) orelse return;
                if (input._input_type == .checkbox) {
                    const checked = el.getAttributeInterned("checked") != null;
                    try self.appendWord(if (checked) "☑" else "☐");
                    self.pending_space = true;
                }
                return;
            },
            .a => {
                // Intentionally drop link styling/annotation on a hidden anchor
                // while still descending for any visibility:visible child text.
                if (hidden) return self.openContent(el, boxed, .none);
                const href = el.getAttributeInterned("href");
                const label = el.getAttributeInterned("aria-label") orelse el.getAttributeInterned("title");
                const info = RenderTree.analyzeContent(el, self.frame);
                if (!info.has_visible and label == null) return;

                // Same split as markdown: an anchor wrapping blocks, or one
                // sitting among element-only siblings (nav bars, post lists),
                // gets its own tight block instead of flowing inline.
                const standalone = info.has_block or RenderTree.isStandaloneAnchor(el, self.frame);
                if (standalone) {
                    try self.closeBlock();
                    self.tight += 1;
                }
                if (self.after_anchor) self.pending_space = true;
                const prev_href = self.href;
                if (href) |h| {
                    self.link += 1;
                    // Absolute, like markdown: the PDF's link annotations
                    // point outside the document.
                    self.href = URL.resolve(self.arena, self.frame.base(), h, .{ .encoding = self.frame.charset }) catch h;
                }

                const epilogue: Epilogue = .{ .anchor = .{
                    .linked = href != null,
                    .prev_href = prev_href,
                    .standalone = standalone,
                } };
                if (info.has_visible) {
                    return self.openContent(el, boxed, epilogue);
                }
                try self.renderText(label.?);
                return self.close(epilogue);
            },
            .slot => return self.open(self.tree.slotted(el.as(Slot)), .none),
            .td, .th => {
                if (self.has_content) {
                    self.pending_space = true;
                    self.muted += 1;
                    try self.appendWord("|");
                    self.muted -= 1;
                    self.pending_space = true;
                }
                if (tag == .th) self.bold += 1;
                return self.openContent(el, boxed, .{ .cell = tag == .th });
            },
            else => {},
        }

        if (isBlockTag(tag)) try self.closeBlock();

        switch (tag) {
            .b, .strong => self.bold += 1,
            .i, .em, .dfn => self.italic += 1,
            .ins => self.underline += 1,
            .s, .del => self.strike += 1,
            .code => self.mono += 1,
            else => {},
        }
        return self.openContent(el, boxed, .{ .element = tag });
    }

    // Finish the element after renderElement has written the children
    fn close(self: *Builder, epilogue: Epilogue) Error!void {
        switch (epilogue) {
            .none => {},
            .block => try self.closeBlock(),
            .pre => |prev| {
                self.pre_node = prev;
                try self.closeBlock();
            },
            .list => |pushed| {
                try self.closeBlock();
                if (pushed) self.list_depth -= 1;
            },
            .list_item => |stray| {
                try self.closeBlock();
                self.pending_marker = "";
                if (stray) self.list_depth = 0;
            },
            .blockquote => {
                try self.closeBlock();
                self.quote_depth -= 1;
            },
            .anchor => |anchor| {
                if (anchor.linked) {
                    self.link -= 1;
                    self.href = anchor.prev_href;
                }
                if (anchor.standalone) {
                    try self.closeBlock();
                    self.tight -= 1;
                } else {
                    self.after_anchor = true;
                }
            },
            .cell => |header| {
                if (header) self.bold -= 1;
                self.pending_space = true;
            },
            .element => |tag| {
                switch (tag) {
                    .b, .strong => self.bold -= 1,
                    .i, .em, .dfn => self.italic -= 1,
                    .ins => self.underline -= 1,
                    .s, .del => self.strike -= 1,
                    .code => self.mono -= 1,
                    else => {},
                }
                if (isBlockTag(tag)) try self.closeBlock();
            },
        }
    }
};

// Tags that get a block of their own, beyond the ones CSS calls blocks.
fn isBlockTag(tag: Element.Tag) bool {
    return tag.isBlock() or switch (tag) {
        .tr, .dt, .dd, .details, .summary, .caption, .legend, .option, .textarea => true,
        else => false,
    };
}

// The layout render: a box for every element the page's layout places on its
// own, where layout.zig puts it, with the text of the inline content in it.
// Layout has no positions for the text on a line, so an element's inline
// text starts at its box's top-left corner and wraps at its width; text
// after a block child starts below that child.
pub fn collectBoxes(arena: Allocator, state: RenderTree.State, opts: Opts, frame: *Frame) ![]const LpBox {
    var collector: BoxCollector = .{
        .frame = frame,
        .arena = arena,
        .tree = .{ .frame = frame, .state = state },
        .box_flags = if (opts.outline) BOX_OUTLINE else 0,
        .colors = opts.colors,
    };
    try collector.layers.append(arena, .{ .level = 0 });
    const root = state.root;
    if (root.is(Element)) |el| {
        // A node's render starts at its own corner
        collector.origin_x = el.horizontalPosition(frame);
        collector.origin_y = page_layout.boxTop(el, el.ownerFrame(frame) orelse frame);
    } else if (opts.height != 0 and opts.clip == null) {
        // One viewport: the one scrolled to
        collector.origin_x = @floatFromInt(frame.window.getScrollX());
        collector.origin_y = @floatFromInt(frame.window.getScrollY());
    }
    try collector.render(root, @floatFromInt(opts.width));
    return collector.paintOrder();
}

// Iterative else large trees will stackoverflow
const BoxCollector = struct {
    frame: *Frame,
    arena: Allocator,
    tree: RenderTree,
    origin_x: f64 = 0,
    origin_y: f64 = 0,
    // Of an element's box; the text after a block child never has any
    box_flags: u32,

    boxes: std.ArrayList(LpBox) = .empty,
    // Content still to render, followed by what closes the element.
    stack: std.ArrayList(Open) = .empty,
    // The text being collected for each open box, innermost last.
    segments: std.ArrayList(Segment) = .empty,
    // The segments' unfinished spans and the text of their unfinished span,
    // stacked like the segments are: only the innermost one grows.
    spans: std.ArrayList(LpSpan) = .empty,
    text: std.ArrayList(u8) = .empty,

    // Inline style nesting.
    bold: u8 = 0,
    italic: u8 = 0,
    link: u8 = 0,
    mono: u8 = 0,
    pre: u8 = 0,
    hidden: bool = false,

    colors: bool,
    canvas: u32 = 0, // root/body's background
    layers: std.ArrayList(Layer) = .empty,
    painting: Painting = .{},

    const Error = Allocator.Error;

    // What an element passes on to its content of how it paints
    const Painting = struct {
        // 0xRRGGBB, null for the renderer's default
        color: ?u32 = null,
        opacity: f64 = 1,
        // In `layers`: the one the content is in, and that of the innermost
        // stacking context, which positioned boxes go in
        layer: u32 = 0,
        context: u32 = 0,
        // What the overflow of the boxes above leaves visible, for a box in
        // the flow and for an absolutely positioned one
        clip: Clip = .{},
        absolute_clip: Clip = .{},
    };

    const Clip = struct {
        left: f32 = -std.math.inf(f32),
        top: f32 = -std.math.inf(f32),
        right: f32 = std.math.inf(f32),
        bottom: f32 = std.math.inf(f32),
    };

    const Layer = struct {
        // Among its siblings: twice the z-index, FLOAT between -1 and the flow
        level: i64,
        own: std.ArrayList(LpBox) = .empty, // the background and borders of the box that makes the layer
        backgrounds: std.ArrayList(LpBox) = .empty,
        boxes: std.ArrayList(u32) = .empty,
        children: std.ArrayList(u32) = .empty,

        const FLOAT = -1;
    };

    const Open = struct {
        iter: RenderTree.Slotted,
        close: Close,
    };

    const Close = union(enum) {
        none,
        // an element folded into its box's text
        inline_element: InlineClose,
        box: BoxClose,
    };

    const InlineClose = struct {
        style: Style,
        // The parent's, restored
        hidden: bool,
        painting: Painting,
    };

    const BoxClose = struct {
        style: Style,
        hidden: bool,
        painting: Painting,
        // A block: the text after it goes below it
        breaks: bool,
        index: u32,
    };

    const Style = packed struct {
        bold: bool = false,
        italic: bool = false,
        link: bool = false,
        mono: bool = false,
        pre: bool = false,

        fn of(el: *Element, tag: Element.Tag) Style {
            return .{
                .bold = switch (tag) {
                    .b, .strong, .th, .h1, .h2, .h3, .h4, .h5, .h6 => true,
                    else => false,
                },
                .italic = switch (tag) {
                    .i, .em, .dfn => true,
                    else => false,
                },
                .link = tag == .a and el.getAttributeInterned("href") != null,
                .mono = switch (tag) {
                    .code, .kbd, .samp => true,
                    else => false,
                },
                .pre = tag == .pre,
            };
        }
    };

    // The inline text of one box, up to the next block child. Text after
    // that goes in a box of its own (without an outline), below the child.
    const Segment = struct {
        // In `boxes`; null until text arrives
        box: ?u32,
        x: f32,
        width: f32,
        // Where a new box for the text starts
        next_y: f32,
        font_size: f32,
        // Where its own start in the collector's `spans` and `text`
        spans_start: u32,
        text_start: u32,
        text_flags: u32 = 0,
        text_color: u32 = 0,
        pending_space: bool = false,
    };

    fn render(self: *BoxCollector, root: *Node, width: f32) Error!void {
        try self.segments.append(self.arena, .{ .box = null, .x = 0, .width = width, .next_y = 0, .font_size = 16, .spans_start = 0, .text_start = 0 });
        switch (root._type) {
            .document, .document_fragment => try self.open(.init(self.tree.children(root, false)), .none),
            else => if (self.tree.classify(root, .{})) |child| try self.renderChild(child),
        }

        while (self.stack.items.len > 0) {
            // renderChild can grow the stack, so we can't re-use top on continue
            const top = &self.stack.items[self.stack.items.len - 1];
            if (top.iter.next()) |child| {
                try self.renderChild(child);
                continue;
            }
            try self.close(self.stack.pop().?.close);
        }
        try self.endSegment(self.segment());
    }

    fn open(self: *BoxCollector, iter: RenderTree.Slotted, close_with: Close) Error!void {
        return self.stack.append(self.arena, .{ .iter = iter, .close = close_with });
    }

    fn segment(self: *BoxCollector) *Segment {
        return &self.segments.items[self.segments.items.len - 1];
    }

    fn renderChild(self: *BoxCollector, child: RenderTree.Child) Error!void {
        if (child.separated) self.segment().pending_space = true;
        switch (child.what) {
            .element => |display| try self.renderElement(child.node.as(Element), display, child.hidden),
            .text => |text| try self.renderText(text),
        }
    }

    fn renderElement(self: *BoxCollector, el: *Element, display: StyleManager.Display, hidden: bool) Error!void {
        const tag = el.getTag();
        switch (tag) {
            .br => return self.append(self.segment(), "\n"),
            .slot => return self.open(self.tree.slotted(el.as(Slot)), .none),
            else => {},
        }
        const owner = el.ownerFrame(self.frame) orelse self.frame;
        const style_manager = &owner._style_manager;
        const role = style_manager.flowRole(el);
        if (role == .none) {
            return;
        }
        const style: Style = .of(el, tag);
        const content = self.tree.content(el, display == .flex or display == .grid);
        const parent_hidden = self.hidden;
        self.hidden = hidden;
        const parent_painting = self.painting;
        if (self.colors) {
            self.painting.color = self.textColor(el, tag, style, style_manager);
        }

        // An item of a column flex or a one-column grid is blockified,
        // whatever its display: a block of its own (flowRole and alongside
        // read its own display)
        const stacked = role == .line and isStackedItem(el, style_manager);

        // Lays out as a box of its own: a block, a positioned box, a flex
        // row's item or a table cell, a grid item, a replaced element
        const owns_box = role != .line or stacked or isReplaced(tag) or switch (style_manager.alongside(el)) {
            .row, .grid, .float => true,
            .block, .line => false,
        };
        if (owns_box == false) {
            self.applyStyle(style, 1);
            return self.open(.init(content), .{ .inline_element = .{ .style = style, .hidden = parent_hidden, .painting = parent_painting } });
        }

        const breaks = role == .block or stacked;
        if (breaks) {
            try self.endSegment(self.segment());
        }
        const x = finite(el.horizontalPosition(self.frame) - self.origin_x);
        const y = finite(page_layout.boxTop(el, owner) - self.origin_y);
        const width = finite(page_layout.boxWidth(el, owner));
        const font_size = finite(style_manager.computedFontSize(el));
        var flags = self.box_flags;
        if (self.hidden) {
            // Still laid out, so its box keeps its place, but nothing paints
            flags &= ~BOX_OUTLINE;
        }
        if (tag == .img) {
            // An image's alt stands in for its pixels, so it stays inside
            // them, as in a broken image Chrome sizes
            flags |= BOX_CLIP;
        }
        const clips = style_manager.overflowClipAxes(el);
        if (clips.x or clips.y) {
            // Only the lines that fit its height
            flags |= BOX_CLIP_LINES;
        }
        if (style_manager.whiteSpace(el).wrap == false) {
            flags |= BOX_NOWRAP;
        }
        const height = finite(page_layout.boxHeight(el, owner));
        const text_width = finite(page_layout.innerWidth(el, owner));
        const text_height = finite(page_layout.innerHeight(el, owner));
        const border_left, const border_top = try self.paintBox(el, tag, .{ .left = x, .top = y, .right = x + width, .bottom = y + height }, clips, owner);
        const text_x = @max(border_left, finite(page_layout.contentStart(el, .width, owner)));
        // Off the top border only as far as there's room for a line
        const room = @max(0, height - font_size * text_measure.LINE_HEIGHT);
        const text_y = @max(@min(border_top, room), finite(page_layout.contentStart(el, .height, owner)));
        const index = try self.addBox(.{
            .x = x,
            .y = y,
            .width = width,
            .height = height,
            .spans = &.{},
            .spans_len = 0,
            .font_size = font_size,
            .flags = flags,
            .text_x = text_x,
            .text_y = text_y,
            .text_width = text_width,
            .text_height = text_height,
        });
        try self.segments.append(self.arena, .{
            .box = index,
            .x = x + text_x,
            .width = text_width,
            .next_y = y,
            .font_size = font_size,
            .spans_start = @intCast(self.spans.items.len),
            .text_start = @intCast(self.text.items.len),
        });

        self.applyStyle(style, 1);
        if (tag == .img) {
            if (el.getAttributeInterned("alt")) |alt| {
                self.italic += 1;
                try self.renderText(alt);
                self.italic -= 1;
            }
        }
        return self.open(.init(content), .{ .box = .{ .style = style, .hidden = parent_hidden, .painting = parent_painting, .breaks = breaks, .index = index } });
    }

    fn addBox(self: *BoxCollector, box: LpBox) Error!u32 {
        const index: u32 = @intCast(self.boxes.items.len);
        try self.boxes.append(self.arena, box);
        try self.layers.items[self.painting.layer].boxes.append(self.arena, index);
        return index;
    }

    // Puts the element in its layer, with its background, and has its content
    // clipped to its overflow. Returns its left and top border's widths.
    fn paintBox(self: *BoxCollector, el: *Element, tag: Element.Tag, rect: Clip, clips: Element.ScrollAxes, owner: *Frame) Error![2]f32 {
        const painting = &self.painting;
        const style_manager = &owner._style_manager;
        const facts = style_manager.hitFacts(el);
        const positioned = facts.positioned();

        const opacity = if (self.colors) self.ownOpacity(el, style_manager) else 1;
        painting.opacity *= opacity;

        const z: StyleManager.ZIndex = if (positioned or style_manager.isFlexOrGridItem(el)) style_manager.zIndex(el) else .auto;
        const is_context = z != .auto or opacity < 1 or self.isTransformed(el, style_manager);
        const above_flow = positioned or is_context;
        const own_layer = above_flow or facts.line == .float;
        if (own_layer) {
            const level: i64 = if (above_flow == false) Layer.FLOAT else if (z == .auto) 0 else 2 * @as(i64, @backingInt(z));
            const parent = if (above_flow) painting.context else painting.layer;
            painting.layer = @intCast(self.layers.items.len);
            try self.layers.append(self.arena, .{ .level = level });
            try self.layers.items[parent].children.append(self.arena, painting.layer);
            if (is_context) {
                painting.context = painting.layer;
            }
        }

        if (positioned) switch (facts.position) {
            .fixed => painting.clip = .{},
            .absolute => painting.clip = painting.absolute_clip,
            else => {},
        };

        var borders: [2]f32 = .{ 0, 0 };
        if (self.colors) {
            const background = self.backgroundColor(el, style_manager);
            const layer = &self.layers.items[painting.layer];
            const under = if (own_layer) &layer.own else &layer.backgrounds;
            if (background != 0 and self.hidden == false and self.takeCanvas(el, tag, background, owner) == false) {
                try self.fill(under, rect, background);
            }
            if (self.hidden == false) {
                borders = try self.paintBorders(el, rect, under, owner);
            }
        }

        // The root's and the body's overflow are the viewport's
        if (tag != .html and tag != .body) {
            painting.clip = intersect(painting.clip, .{
                .left = if (clips.x) rect.left else -std.math.inf(f32),
                .right = if (clips.x) rect.right else std.math.inf(f32),
                .top = if (clips.y) rect.top else -std.math.inf(f32),
                .bottom = if (clips.y) rect.bottom else std.math.inf(f32),
            });
        }
        if (positioned) {
            painting.absolute_clip = painting.clip;
        }
        return borders;
    }

    fn fill(self: *BoxCollector, under: *std.ArrayList(LpBox), rect: Clip, argb: u32) Error!void {
        const shown = intersect(rect, self.painting.clip);
        if (shown.right <= shown.left or shown.bottom <= shown.top) {
            return;
        }
        try under.append(self.arena, .{
            .x = shown.left,
            .y = shown.top,
            .width = shown.right - shown.left,
            .height = shown.bottom - shown.top,
            .spans = &.{},
            .spans_len = 0,
            .font_size = 0,
            .flags = 0,
            .background = argb,
        });
    }

    // Layout doesn't model borders, so they're drawn inside the box, solid
    // whatever their style.
    fn paintBorders(self: *BoxCollector, el: *Element, rect: Clip, under: *std.ArrayList(LpBox), owner: *Frame) Error![2]f32 {
        const top, const top_color = self.border(el, "top", owner);
        const right, const right_color = self.border(el, "right", owner);
        const bottom, const bottom_color = self.border(el, "bottom", owner);
        const left, const left_color = self.border(el, "left", owner);
        if (top + right + bottom + left == 0) {
            return .{ 0, 0 };
        }

        // A box too small for them grows (a line made of an empty box), but
        // not one with no size at all, which is how triangles are made.
        var outer = rect;
        if (rect.right > rect.left) {
            outer.bottom = @max(rect.bottom, rect.top + top + bottom);
        }
        if (rect.bottom > rect.top) {
            outer.right = @max(rect.right, rect.left + left + right);
        }
        const inner: Clip = .{ .left = outer.left + left, .top = outer.top + top, .right = outer.right - right, .bottom = outer.bottom - bottom };
        for (
            [_]Clip{
                .{ .left = outer.left, .top = outer.top, .right = outer.right, .bottom = inner.top },
                .{ .left = inner.right, .top = inner.top, .right = outer.right, .bottom = inner.bottom },
                .{ .left = outer.left, .top = inner.bottom, .right = outer.right, .bottom = outer.bottom },
                .{ .left = outer.left, .top = inner.top, .right = inner.left, .bottom = inner.bottom },
            },
            [_]u32{ top_color, right_color, bottom_color, left_color },
        ) |side, argb| {
            if (argb != 0) {
                try self.fill(under, side, argb);
            }
        }
        return .{ left, top };
    }

    // A side's width in px and its color
    fn border(self: *BoxCollector, el: *Element, comptime side: []const u8, owner: *Frame) struct { f32, u32 } {
        const style_manager = &owner._style_manager;
        const line = self.declared(el, @field(properties.Id, "border-" ++ side ++ "-style"), style_manager) orelse return .{ 0, 0 };
        if (lengths.isNoLine(line) or isCssWide(line)) {
            return .{ 0, 0 };
        }
        const id = @field(properties.Id, "border-" ++ side ++ "-width");
        const width = self.declared(el, id, style_manager) orelse "medium";
        const ctx: LengthContext = .{ .owner = owner, .arena = self.arena, .element = el, .box = el, .style_manager = style_manager };
        const computed = lengths.computed(self.arena, id, if (isCssWide(width)) "medium" else width, Cascade.grammarMode(id, owner), ctx) catch return .{ 0, 0 };
        const px = std.fmt.parseFloat(f32, std.mem.cutSuffix(u8, computed, "px") orelse return .{ 0, 0 }) catch return .{ 0, 0 };
        const value = self.declared(el, @field(properties.Id, "border-" ++ side ++ "-color"), style_manager) orelse "currentcolor";
        return .{ if (std.math.isFinite(px)) @max(0, px) else 0, self.fillColor(if (isCssWide(value)) "currentcolor" else value) };
    }

    fn isCssWide(value: []const u8) bool {
        for ([_][]const u8{ "initial", "inherit", "unset", "revert", "revert-layer" }) |keyword| {
            if (std.ascii.eqlIgnoreCase(value, keyword)) return true;
        }
        return false;
    }

    fn intersect(a: Clip, b: Clip) Clip {
        return .{
            .left = @max(a.left, b.left),
            .top = @max(a.top, b.top),
            .right = @min(a.right, b.right),
            .bottom = @min(a.bottom, b.bottom),
        };
    }

    // The root element's background covers the whole canvas, and the body's
    // does when the root has none.
    fn takeCanvas(self: *BoxCollector, el: *Element, tag: Element.Tag, background: u32, owner: *Frame) bool {
        if (self.tree.state.root._type != .document or owner != self.frame or self.canvas != 0) {
            return false;
        }
        const root = if (tag == .body) el.asNode().parentNode() orelse return false else el.asNode();
        const above = root.parentNode() orelse return false;
        if (above._type != .document) {
            return false;
        }
        self.canvas = background;
        return true;
    }

    // 0xRRGGBB. Its alpha is left out, and transparent text gets the color
    // around it: the PNG keeps it readable.
    fn textColor(self: *BoxCollector, el: *Element, tag: Element.Tag, style: Style, style_manager: *StyleManager) ?u32 {
        const inherited = self.painting.color;
        const initial: ?u32 = if (style.link) LINK_COLOR else switch (tag) {
            .button, .input, .select, .textarea => null,
            else => inherited,
        };
        const value = self.declared(el, .color, style_manager) orelse return initial;
        if (std.ascii.eqlIgnoreCase(value, "initial")) {
            return null;
        }
        if (std.ascii.eqlIgnoreCase(value, "revert")) {
            return initial;
        }
        const rgba = parseRGBA(value) orelse return inherited;
        return if (rgba.a == 0) inherited else pack(rgba) & 0xffffff;
    }

    // 0xAARRGGBB, with the element's opacity in the alpha; 0 for none.
    fn backgroundColor(self: *BoxCollector, el: *Element, style_manager: *StyleManager) u32 {
        return self.fillColor(self.declared(el, .@"background-color", style_manager) orelse return 0);
    }

    fn fillColor(self: *BoxCollector, value: []const u8) u32 {
        var rgba = parseRGBA(value) orelse blk: {
            if (std.ascii.eqlIgnoreCase(value, "currentcolor") == false) {
                return 0;
            }
            const text = self.painting.color orelse 0;
            break :blk RGBA{ .r = @truncate(text >> 16), .g = @truncate(text >> 8), .b = @truncate(text) };
        };
        rgba.a = @intFromFloat(@round(@as(f64, @floatFromInt(rgba.a)) * self.painting.opacity));
        return if (rgba.a == 0) 0 else pack(rgba);
    }

    // Only backgrounds take it: text that fades in on scroll is content.
    fn ownOpacity(self: *BoxCollector, el: *Element, style_manager: *StyleManager) f64 {
        const value = self.declared(el, .opacity, style_manager) orelse return 1;
        const percent = std.mem.endsWith(u8, value, "%");
        const number = std.fmt.parseFloat(f64, if (percent) value[0 .. value.len - 1] else value) catch return 1;
        if (std.math.isNan(number)) {
            return 1;
        }
        return std.math.clamp(if (percent) number / 100 else number, 0, 1);
    }

    fn isTransformed(self: *BoxCollector, el: *Element, style_manager: *StyleManager) bool {
        if (self.colors == false or style_manager.mayTranslate(el) == false) {
            return false;
        }
        for ([_]properties.Id{ .transform, .translate }) |id| {
            const value = self.declared(el, id, style_manager) orelse continue;
            if (std.ascii.eqlIgnoreCase(value, "none") == false and isCssWide(value) == false) {
                return true;
            }
        }
        return false;
    }

    fn declared(self: *BoxCollector, el: *Element, id: properties.Id, style_manager: *StyleManager) ?[]const u8 {
        const value = style_manager.cascadedValue(self.arena, el, id) orelse return null;
        return std.mem.trim(u8, value, &std.ascii.whitespace);
    }

    fn pack(rgba: RGBA) u32 {
        return @as(u32, rgba.a) << 24 | @as(u32, rgba.r) << 16 | @as(u32, rgba.g) << 8 | rgba.b;
    }

    // The boxes, layer by layer: the background of the box that makes it,
    // the layers below its flow, its backgrounds, its floats, its text, the
    // layers above.
    fn paintOrder(self: *BoxCollector) Error![]const LpBox {
        const Step = struct {
            layer: u32,
            next_child: u32 = 0,
            stage: enum { below, floats, above } = .below,
        };
        const arena = self.arena;
        const layers = self.layers.items;
        var out: std.ArrayList(LpBox) = try .initCapacity(arena, self.boxes.items.len + 1);
        if (self.canvas != 0) {
            out.appendAssumeCapacity(.{ .x = 0, .y = 0, .width = 0, .height = 0, .spans = &.{}, .spans_len = 0, .font_size = 0, .flags = BOX_CANVAS, .background = self.canvas });
        }

        var steps: std.ArrayList(Step) = .empty;
        try steps.append(arena, .{ .layer = 0 });
        while (steps.items.len > 0) {
            const step = &steps.items[steps.items.len - 1];
            const layer = &layers[step.layer];
            const children = layer.children.items;
            if (step.stage == .below and step.next_child == 0) {
                try out.appendSlice(arena, layer.own.items);
                // Stable: tree order within a level
                std.mem.sort(u32, children, layers, struct {
                    fn lessThan(all: []const Layer, a: u32, b: u32) bool {
                        return all[a].level < all[b].level;
                    }
                }.lessThan);
            }
            if (step.next_child < children.len) {
                const child = children[step.next_child];
                const level = layers[child].level;
                const ready = switch (step.stage) {
                    .below => level < Layer.FLOAT,
                    .floats => level == Layer.FLOAT,
                    .above => true,
                };
                if (ready) {
                    step.next_child += 1;
                    try steps.append(arena, .{ .layer = child });
                    continue;
                }
            }
            switch (step.stage) {
                .below => {
                    try out.appendSlice(arena, layer.backgrounds.items);
                    step.stage = .floats;
                },
                .floats => {
                    for (layer.boxes.items) |index| {
                        try out.append(arena, self.boxes.items[index]);
                    }
                    step.stage = .above;
                },
                .above => _ = steps.pop(),
            }
        }
        return out.items;
    }

    fn isStackedItem(el: *Element, style_manager: *StyleManager) bool {
        const parent = style_manager.boxParent(el) orelse return false;
        return switch (style_manager.display(parent)) {
            .flex, .grid => style_manager.childFlow(parent) == .block,
            .none, .other => false,
        };
    }

    fn close(self: *BoxCollector, close_with: Close) Error!void {
        switch (close_with) {
            .none => {},
            .inline_element => |inline_el| {
                self.applyStyle(inline_el.style, -1);
                self.hidden = inline_el.hidden;
                self.painting = inline_el.painting;
            },
            .box => |b| {
                self.applyStyle(b.style, -1);
                self.hidden = b.hidden;
                try self.endSegment(self.segment());
                self.painting = b.painting;
                _ = self.segments.pop();
                if (b.breaks) {
                    const child = self.boxes.items[b.index];
                    self.segment().next_y = child.y + child.height;
                }
            },
        }
    }

    fn applyStyle(self: *BoxCollector, style: Style, comptime delta: i2) void {
        inline for (.{ "bold", "italic", "link", "mono", "pre" }) |name| {
            if (@field(style, name)) {
                if (delta > 0) {
                    @field(self, name) += 1;
                } else {
                    @field(self, name) -= 1;
                }
            }
        }
    }

    fn currentFlags(self: *const BoxCollector) u32 {
        var flags: u32 = 0;
        if (self.bold > 0) flags |= SPAN_BOLD;
        if (self.italic > 0) flags |= SPAN_ITALIC;
        if (self.link > 0) flags |= SPAN_UNDERLINE;
        if (self.painting.color != null) flags |= SPAN_HAS_COLOR;
        if (self.mono > 0 or self.pre > 0) flags |= SPAN_MONO;
        if (self.hidden) flags |= SPAN_HIDDEN;
        return flags;
    }

    fn renderText(self: *BoxCollector, text: []const u8) Error!void {
        if (text.len == 0) return;
        const seg = self.segment();
        if (self.pre > 0) {
            return self.append(seg, text);
        }
        if (isAllWhitespace(text)) {
            seg.pending_space = true;
            return;
        }
        if (std.ascii.isWhitespace(text[0])) {
            seg.pending_space = true;
        }
        var it = std.mem.tokenizeAny(u8, text, " \t\n\r");
        while (it.next()) |word| {
            if (seg.pending_space and (self.text.items.len > seg.text_start or self.spans.items.len > seg.spans_start)) {
                // In the run before it, so a link's underline doesn't
                // start at the gap
                try self.text.append(self.arena, ' ');
            }
            try self.append(seg, word);
            seg.pending_space = true;
        }
        seg.pending_space = std.ascii.isWhitespace(text[text.len - 1]);
    }

    fn append(self: *BoxCollector, seg: *Segment, text: []const u8) Error!void {
        if (seg.box == null) {
            // Text after a block child: a box of its own below it
            seg.box = try self.addBox(.{
                .x = seg.x,
                .y = seg.next_y,
                .width = seg.width,
                .height = 0,
                .spans = &.{},
                .spans_len = 0,
                .font_size = seg.font_size,
                .flags = 0,
                .text_width = seg.width,
            });
        }
        const flags = self.currentFlags();
        const text_color = self.painting.color orelse 0;
        if (self.text.items.len > seg.text_start and (flags != seg.text_flags or text_color != seg.text_color)) {
            try self.flushSpan(seg);
        }
        seg.text_flags = flags;
        seg.text_color = text_color;
        try self.text.appendSlice(self.arena, text);
    }

    fn flushSpan(self: *BoxCollector, seg: *Segment) Error!void {
        if (self.text.items.len == seg.text_start) return;
        const copy = try self.arena.dupe(u8, self.text.items[seg.text_start..]);
        try self.spans.append(self.arena, .{
            .text = copy.ptr,
            .len = copy.len,
            .flags = seg.text_flags,
            .color = seg.text_color,
            .href = "",
            .href_len = 0,
        });
        self.text.shrinkRetainingCapacity(seg.text_start);
    }

    // Hands the segment's text to its box; more text starts a new box.
    fn endSegment(self: *BoxCollector, seg: *Segment) Error!void {
        try self.flushSpan(seg);
        if (seg.box) |index| {
            if (self.spans.items.len > seg.spans_start) {
                const spans = try self.arena.dupe(LpSpan, self.spans.items[seg.spans_start..]);
                const b = &self.boxes.items[index];
                b.spans = spans.ptr;
                b.spans_len = spans.len;
            }
        }
        self.spans.shrinkRetainingCapacity(seg.spans_start);
        seg.box = null;
        seg.pending_space = false;
    }

    // The Rust side refuses a box with a non-finite edge
    fn finite(value: f64) f32 {
        const v: f32 = @floatCast(value);
        return if (std.math.isFinite(v)) v else 0;
    }

    fn isReplaced(tag: Element.Tag) bool {
        return switch (tag) {
            .img, .input, .textarea, .select, .button, .iframe, .video, .audio, .canvas, .svg, .object, .embed => true,
            else => false,
        };
    }
};

const testing = @import("../testing.zig");
test "browser.screenshot: rust abi matches" {
    var got: LpAbi = undefined;
    lp_render_abi(&got);

    const expected: LpAbi = .{
        .size = @sizeOf(LpAbi),

        .span_size = @sizeOf(LpSpan),
        .span_align = @alignOf(LpSpan),
        .span_text = @offsetOf(LpSpan, "text"),
        .span_len = @offsetOf(LpSpan, "len"),
        .span_flags = @offsetOf(LpSpan, "flags"),
        .span_color = @offsetOf(LpSpan, "color"),
        .span_href = @offsetOf(LpSpan, "href"),
        .span_href_len = @offsetOf(LpSpan, "href_len"),

        .block_size = @sizeOf(LpBlock),
        .block_align = @alignOf(LpBlock),
        .block_spans = @offsetOf(LpBlock, "spans"),
        .block_spans_len = @offsetOf(LpBlock, "spans_len"),
        .block_marker = @offsetOf(LpBlock, "marker"),
        .block_marker_len = @offsetOf(LpBlock, "marker_len"),
        .block_kind = @offsetOf(LpBlock, "kind"),
        .block_level = @offsetOf(LpBlock, "level"),
        .block_list_depth = @offsetOf(LpBlock, "list_depth"),
        .block_quote_depth = @offsetOf(LpBlock, "quote_depth"),
        .block_flags = @offsetOf(LpBlock, "flags"),

        .box_size = @sizeOf(LpBox),
        .box_align = @alignOf(LpBox),
        .box_x = @offsetOf(LpBox, "x"),
        .box_y = @offsetOf(LpBox, "y"),
        .box_width = @offsetOf(LpBox, "width"),
        .box_height = @offsetOf(LpBox, "height"),
        .box_spans = @offsetOf(LpBox, "spans"),
        .box_spans_len = @offsetOf(LpBox, "spans_len"),
        .box_font_size = @offsetOf(LpBox, "font_size"),
        .box_flags = @offsetOf(LpBox, "flags"),
        .box_outline = BOX_OUTLINE,
        .box_clip = BOX_CLIP,
        .box_nowrap = BOX_NOWRAP,
        .box_clip_lines = BOX_CLIP_LINES,
        .box_background = @offsetOf(LpBox, "background"),
        .box_canvas = BOX_CANVAS,
        .box_text_x = @offsetOf(LpBox, "text_x"),
        .box_text_y = @offsetOf(LpBox, "text_y"),
        .box_text_width = @offsetOf(LpBox, "text_width"),
        .box_text_height = @offsetOf(LpBox, "text_height"),

        .opts_size = @sizeOf(LpRenderOpts),
        .opts_align = @alignOf(LpRenderOpts),
        .opts_width = @offsetOf(LpRenderOpts, "width"),
        .opts_height = @offsetOf(LpRenderOpts, "height"),
        .opts_clip_x = @offsetOf(LpRenderOpts, "clip_x"),
        .opts_clip_y = @offsetOf(LpRenderOpts, "clip_y"),
        .opts_clip_w = @offsetOf(LpRenderOpts, "clip_w"),
        .opts_clip_h = @offsetOf(LpRenderOpts, "clip_h"),
        .opts_scale = @offsetOf(LpRenderOpts, "scale"),
        .opts_flags = @offsetOf(LpRenderOpts, "flags"),

        .layout_sizeof = @sizeOf(LpLayout),
        .layout_alignof = @alignOf(LpLayout),
        .layout_height = @offsetOf(LpLayout, "height"),
        .layout_pre_pad = @offsetOf(LpLayout, "pre_pad"),
        .layout_quote_indent = @offsetOf(LpLayout, "quote_indent"),
        .layout_rule_color = @offsetOf(LpLayout, "rule_color"),
        .layout_pre_bg = @offsetOf(LpLayout, "pre_bg"),
        .layout_blocks = @offsetOf(LpLayout, "blocks"),
        .layout_blocks_len = @offsetOf(LpLayout, "blocks_len"),
        .layout_lines = @offsetOf(LpLayout, "lines"),
        .layout_lines_len = @offsetOf(LpLayout, "lines_len"),
        .layout_runs = @offsetOf(LpLayout, "runs"),
        .layout_runs_len = @offsetOf(LpLayout, "runs_len"),
        .layout_glyphs = @offsetOf(LpLayout, "glyphs"),
        .layout_glyphs_len = @offsetOf(LpLayout, "glyphs_len"),
        .layout_clusters = @offsetOf(LpLayout, "clusters"),
        .layout_clusters_len = @offsetOf(LpLayout, "clusters_len"),
        .layout_fonts = @offsetOf(LpLayout, "fonts"),
        .layout_fonts_len = @offsetOf(LpLayout, "fonts_len"),
        .lblock_sizeof = @sizeOf(LpLayoutBlock),
        .lblock_alignof = @alignOf(LpLayoutBlock),
        .lblock_x = @offsetOf(LpLayoutBlock, "x"),
        .lblock_y = @offsetOf(LpLayoutBlock, "y"),
        .lblock_quote_x = @offsetOf(LpLayoutBlock, "quote_x"),
        .lblock_lines = @offsetOf(LpLayoutBlock, "lines"),
        .lblock_lines_len = @offsetOf(LpLayoutBlock, "lines_len"),
        .lblock_marker_line = @offsetOf(LpLayoutBlock, "marker_line"),
        .lblock_kind = @offsetOf(LpLayoutBlock, "kind"),
        .lblock_quote_bars = @offsetOf(LpLayoutBlock, "quote_bars"),
        .line_sizeof = @sizeOf(LpLine),
        .line_alignof = @alignOf(LpLine),
        .line_x = @offsetOf(LpLine, "x"),
        .line_top = @offsetOf(LpLine, "top"),
        .line_bottom = @offsetOf(LpLine, "bottom"),
        .line_runs = @offsetOf(LpLine, "runs"),
        .line_runs_len = @offsetOf(LpLine, "runs_len"),
        .line_clusters = @offsetOf(LpLine, "clusters"),
        .line_clusters_len = @offsetOf(LpLine, "clusters_len"),
        .run_sizeof = @sizeOf(LpRun),
        .run_alignof = @alignOf(LpRun),
        .run_font = @offsetOf(LpRun, "font"),
        .run_size = @offsetOf(LpRun, "size"),
        .run_skew = @offsetOf(LpRun, "skew"),
        .run_color = @offsetOf(LpRun, "color"),
        .run_offset = @offsetOf(LpRun, "offset"),
        .run_baseline = @offsetOf(LpRun, "baseline"),
        .run_advance = @offsetOf(LpRun, "advance"),
        .run_glyphs = @offsetOf(LpRun, "glyphs"),
        .run_glyphs_len = @offsetOf(LpRun, "glyphs_len"),
        .run_underline = @offsetOf(LpRun, "underline"),
        .run_strike = @offsetOf(LpRun, "strike"),
        .deco_sizeof = @sizeOf(LpDecoration),
        .deco_alignof = @alignOf(LpDecoration),
        .deco_enabled = @offsetOf(LpDecoration, "enabled"),
        .deco_offset = @offsetOf(LpDecoration, "offset"),
        .deco_size = @offsetOf(LpDecoration, "size"),
        .deco_color = @offsetOf(LpDecoration, "color"),
        .glyph_sizeof = @sizeOf(LpGlyph),
        .glyph_alignof = @alignOf(LpGlyph),
        .glyph_id = @offsetOf(LpGlyph, "id"),
        .glyph_x = @offsetOf(LpGlyph, "x"),
        .glyph_y = @offsetOf(LpGlyph, "y"),
        .glyph_advance = @offsetOf(LpGlyph, "advance"),
        .cluster_sizeof = @sizeOf(LpCluster),
        .cluster_alignof = @alignOf(LpCluster),
        .cluster_font = @offsetOf(LpCluster, "font"),
        .cluster_glyph = @offsetOf(LpCluster, "glyph"),
        .cluster_text_start = @offsetOf(LpCluster, "text_start"),
        .cluster_text_len = @offsetOf(LpCluster, "text_len"),
        .cluster_x = @offsetOf(LpCluster, "x"),
        .cluster_advance = @offsetOf(LpCluster, "advance"),
        .cluster_flags = @offsetOf(LpCluster, "flags"),
        .font_sizeof = @sizeOf(LpFont),
        .font_alignof = @alignOf(LpFont),
        .font_data = @offsetOf(LpFont, "data"),
        .font_data_len = @offsetOf(LpFont, "data_len"),
        .font_index = @offsetOf(LpFont, "index"),
        .font_name = @offsetOf(LpFont, "name"),
        .font_name_len = @offsetOf(LpFont, "name_len"),
        .font_mono = @offsetOf(LpFont, "mono"),
        .layout_none = LAYOUT_NONE,
        .cluster_ligature_start = CLUSTER_LIGATURE_START,
        .cluster_ligature_cont = CLUSTER_LIGATURE_CONT,
        .span_bold = SPAN_BOLD,
        .span_italic = SPAN_ITALIC,
        .span_underline = SPAN_UNDERLINE,
        .span_mono = SPAN_MONO,
        .span_strike = SPAN_STRIKE,
        .span_has_color = SPAN_HAS_COLOR,
        .span_hidden = SPAN_HIDDEN,

        .block_heading = @backingInt(LpBlock.Kind.heading),
        .block_pre = @backingInt(LpBlock.Kind.pre),
        .block_rule = @backingInt(LpBlock.Kind.rule),
        .block_tight = BLOCK_TIGHT,

        .render_measure_only = RENDER_MEASURE_ONLY,

        .rc_ok = @intCast(RC_OK),
        .rc_write_refused = @intCast(RC_WRITE_REFUSED),
        .rc_invalid = @intCast(RC_INVALID),
        .rc_no_raster = @intCast(RC_NO_RASTER),
        .rc_encode_failed = @intCast(RC_ENCODE_FAILED),
        .rc_panic = @intCast(RC_PANIC),
    };

    // Size first: a field present on only one side of LpAbi itself shifts
    // everything after it, and the per-field loop would just report noise.
    try testing.expectEqual(expected.size, got.size);
    inline for (@typeInfo(LpAbi).@"struct".field_names) |field_name| {
        testing.expectEqual(@field(expected, field_name), @field(got, field_name)) catch |err| {
            std.debug.print("rust/zig abi mismatch on {s}\n", .{field_name});
            return err;
        };
    }
}

test "browser.screenshot: png signature and dimensions" {
    defer testing.test_session.closeAllPages();
    const out = try testPng("<h1>Title</h1><p>Hello <b>world</b> <a href='/x'>link</a></p>", 640);

    try testing.expectEqual(true, out.len > 100);
    try testing.expectEqual("\x89PNG\r\n\x1a\n", out[0..8]);
    // IHDR width/height are big-endian at offsets 16 and 20.
    try testing.expectEqual(640, std.mem.readInt(u32, out[16..20], .big));
    const height = std.mem.readInt(u32, out[20..24], .big);
    // Two blocks plus margins.
    try testing.expectEqual(true, height > 60 and height < 200);
}

test "browser.screenshot: fixed height, clip and scale" {
    defer testing.test_session.closeAllPages();
    const frame = try testing.createFrame();
    frame.url = "http://localhost/";
    const doc = frame.window._document;
    const div = try doc.createElement("div", null, frame);
    try Frame.parse.htmlAsChildren(frame, div.asNode(), "<p>one</p><p>two</p><p>three</p>");

    var aw: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const content_height = try png(testing.arena_allocator, .{ .root = div.asNode() }, .{ .width = 300, .height = 50, .scale = 2.0 }, &aw.writer, frame);
    try testing.expectEqual(true, content_height > 50);
    try testing.expectEqual(600, std.mem.readInt(u32, aw.written()[16..20], .big));
    try testing.expectEqual(100, std.mem.readInt(u32, aw.written()[20..24], .big));

    try testing.expectEqual(content_height, try contentHeight(frame.call_arena, div.asNode(), 300, .reader, frame));

    aw.clearRetainingCapacity();
    _ = try png(frame.call_arena, .{ .root = div.asNode() }, .{
        .width = 300,
        .clip = .{ .x = 10, .y = 10, .width = 100, .height = 40 },
    }, &aw.writer, frame);
    try testing.expectEqual(100, std.mem.readInt(u32, aw.written()[16..20], .big));
    try testing.expectEqual(40, std.mem.readInt(u32, aw.written()[20..24], .big));
}

test "browser.screenshot: a clip past the viewport extends the strip" {
    defer testing.test_session.closeAllPages();
    const frame = try testing.createFrame();
    frame.url = "http://localhost/";
    const doc = frame.window._document;
    const div = try doc.createElement("div", null, frame);
    try Frame.parse.htmlAsChildren(frame, div.asNode(), "<p>one</p><p>two</p><p>three</p><p>four</p><p>five</p><p>six</p>");

    const full = try contentHeight(testing.arena_allocator, div.asNode(), 300, .reader, frame);
    try testing.expectEqual(true, full > 100);

    var aw: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    _ = try png(frame.call_arena, .{ .root = div.asNode() }, .{
        .width = 300,
        .height = 100,
        .clip = .{ .x = 0, .y = 0, .width = 300, .height = @floatFromInt(full) },
    }, &aw.writer, frame);
    try testing.expectEqual(300, std.mem.readInt(u32, aw.written()[16..20], .big));
    try testing.expectEqual(full, std.mem.readInt(u32, aw.written()[20..24], .big));

    // Never past the content, so an absurd probe resolves to the full page
    // instead of a 1e8-tall raster.
    aw.clearRetainingCapacity();
    _ = try png(testing.arena_allocator, .{ .root = div.asNode() }, .{
        .width = 300,
        .height = 100,
        .clip = .{ .x = 0, .y = 0, .width = 300, .height = 1e8 },
    }, &aw.writer, frame);
    try testing.expectEqual(full, std.mem.readInt(u32, aw.written()[20..24], .big));
}

test "browser.screenshot: raster is bounded" {
    defer testing.test_session.closeAllPages();
    const frame = try testing.createFrame();
    frame.url = "http://localhost/";
    const doc = frame.window._document;
    const div = try doc.createElement("div", null, frame);
    try Frame.parse.htmlAsChildren(frame, div.asNode(), "<p>hello</p>");

    var aw: std.Io.Writer.Allocating = .init(testing.arena_allocator);

    _ = try png(testing.arena_allocator, .{ .root = div.asNode() }, .{ .width = 300000, .height = 8 }, &aw.writer, frame);
    try testing.expectEqual(16384, std.mem.readInt(u32, aw.written()[16..20], .big));
    try testing.expectEqual(8, std.mem.readInt(u32, aw.written()[20..24], .big));

    aw.clearRetainingCapacity();
    _ = try png(testing.arena_allocator, .{ .root = div.asNode() }, .{ .width = 8, .height = 100000 }, &aw.writer, frame);
    try testing.expectEqual(8, std.mem.readInt(u32, aw.written()[16..20], .big));
    try testing.expectEqual(16384, std.mem.readInt(u32, aw.written()[20..24], .big));
}

test "browser.screenshot: a refused write fails the capture" {
    defer testing.test_session.closeAllPages();
    testing.silenceLog(&.{.browser});
    const frame = try testing.createFrame();
    frame.url = "http://localhost/";
    const doc = frame.window._document;
    const div = try doc.createElement("div", null, frame);
    try Frame.parse.htmlAsChildren(frame, div.asNode(), "<p>hello</p>");

    // Far too small for the PNG, so the sink refuses partway through. That
    // has to surface as an error and not as a truncated image.
    var buf: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try testing.expectError(error.WriteFailed, png(testing.arena_allocator, .{ .root = div.asNode() }, .{ .width = 300 }, &w, frame));
}

test "browser.screenshot: json streams base64" {
    defer testing.test_session.closeAllPages();
    const frame = try testing.createFrame();
    frame.url = "http://localhost/";
    const doc = frame.window._document;
    const div = try doc.createElement("div", null, frame);
    try Frame.parse.htmlAsChildren(frame, div.asNode(), "<p>hello</p>");

    const prepared = try preparePng(testing.arena_allocator, .{ .root = div.asNode() }, .{ .width = 200 }, frame);

    var raw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer raw.deinit();
    _ = try prepared.write(&raw.writer);

    var json: std.Io.Writer.Allocating = .init(testing.allocator);
    defer json.deinit();
    try std.json.Stringify.value(.{ .data = prepared }, .{}, &json.writer);

    const enc = std.base64.standard.Encoder;
    const expected = try testing.allocator.alloc(u8, enc.calcSize(raw.written().len) + 11);
    defer testing.allocator.free(expected);
    @memcpy(expected[0..9], "{\"data\":\"");
    _ = enc.encode(expected[9 .. expected.len - 2], raw.written());
    @memcpy(expected[expected.len - 2 ..], "\"}");
    try testing.expectString(expected, json.written());
    try testing.expectString(expected[9 .. expected.len - 2], try prepared.base64Alloc(testing.arena_allocator));
}

test "browser.screenshot: block extraction" {
    defer testing.test_session.closeAllPages();
    const frame = try testing.createFrame();
    frame.url = "http://localhost/";
    const doc = frame.window._document;
    const div = try doc.createElement("div", null, frame);
    try Frame.parse.htmlAsChildren(frame, div.asNode(),
        \\<h2> Head  ing </h2>
        \\<p>Some <b>bold <i>both</i></b> text <a href="/l">a link</a><span> tail</span></p>
        \\<ul><li>one</li><li><p>two</p><ol><li>nested</li></ol></li></ul>
        \\<blockquote>quote</blockquote>
        \\<pre>  keep
        \\   this</pre>
        \\<hr>
        \\<div><img alt="a picture"><span></span></div>
        \\<table><tr><th>A</th><td>B</td></tr><tr><td>C</td></tr></table>
        \\<div>   </div>
    );

    var builder: Builder = .{ .arena = testing.arena_allocator, .frame = frame, .tree = .{ .frame = frame, .state = .{ .root = div.asNode() } } };
    try builder.render(div.asNode());
    try builder.closeBlock();

    const blocks = builder.blocks.items;
    try testing.expectEqual(11, blocks.len);

    const S = struct {
        fn text(b: LpBlock, arena: Allocator) ![]const u8 {
            var out: std.ArrayList(u8) = .empty;
            for (b.spans[0..b.spans_len]) |s| try out.appendSlice(arena, s.text[0..s.len]);
            return out.items;
        }
    };
    const arena = testing.arena_allocator;

    try testing.expectEqual(.heading, blocks[0].kind);
    try testing.expectEqual(2, blocks[0].level);
    try testing.expectEqual("Head ing", try S.text(blocks[0], arena));

    try testing.expectEqual(.paragraph, blocks[1].kind);
    try testing.expectEqual("Some bold both text a link tail", try S.text(blocks[1], arena));
    try testing.expectEqual(6, blocks[1].spans_len);
    try testing.expectEqual("Some ", blocks[1].spans[0].text[0..blocks[1].spans[0].len]);
    try testing.expectEqual(SPAN_BOLD, blocks[1].spans[1].flags);
    try testing.expectEqual("bold ", blocks[1].spans[1].text[0..blocks[1].spans[1].len]);
    try testing.expectEqual(SPAN_BOLD | SPAN_ITALIC, blocks[1].spans[2].flags);
    try testing.expectEqual("both", blocks[1].spans[2].text[0..blocks[1].spans[2].len]);
    try testing.expectEqual(0, blocks[1].spans[3].flags);
    try testing.expectEqual(" text ", blocks[1].spans[3].text[0..blocks[1].spans[3].len]);
    try testing.expectEqual(SPAN_UNDERLINE | SPAN_HAS_COLOR, blocks[1].spans[4].flags);
    try testing.expectEqual(LINK_COLOR, blocks[1].spans[4].color);
    try testing.expectEqual("a link", blocks[1].spans[4].text[0..blocks[1].spans[4].len]);
    try testing.expectEqual("http://localhost/l", blocks[1].spans[4].href[0..blocks[1].spans[4].href_len]);
    try testing.expectEqual(0, blocks[1].spans[3].href_len);
    try testing.expectEqual(" tail", blocks[1].spans[5].text[0..blocks[1].spans[5].len]);
    try testing.expectEqual(0, blocks[1].spans[5].href_len);

    try testing.expectEqual("one", try S.text(blocks[2], arena));
    try testing.expectEqual(1, blocks[2].list_depth);
    try testing.expectEqual("•", blocks[2].marker[0..blocks[2].marker_len]);
    try testing.expectEqual("two", try S.text(blocks[3], arena));
    try testing.expectEqual("•", blocks[3].marker[0..blocks[3].marker_len]);
    try testing.expectEqual("nested", try S.text(blocks[4], arena));
    try testing.expectEqual(2, blocks[4].list_depth);
    try testing.expectEqual("1.", blocks[4].marker[0..blocks[4].marker_len]);

    try testing.expectEqual("quote", try S.text(blocks[5], arena));
    try testing.expectEqual(1, blocks[5].quote_depth);
    try testing.expectEqual(0, blocks[5].list_depth);

    try testing.expectEqual(.pre, blocks[6].kind);
    try testing.expectEqual("  keep\n   this", try S.text(blocks[6], arena));
    try testing.expectEqual(.rule, blocks[7].kind);
    try testing.expectEqual("a picture", try S.text(blocks[8], arena));
    try testing.expectEqual(SPAN_ITALIC | SPAN_HAS_COLOR, blocks[8].spans[0].flags);
    try testing.expectEqual("A | B", try S.text(blocks[9], arena));
    try testing.expectEqual(SPAN_BOLD, blocks[9].spans[0].flags);
    try testing.expectEqual("C", try S.text(blocks[10], arena));
}

test "browser.screenshot: adjacent anchors" {
    defer testing.test_session.closeAllPages();
    const frame = try testing.createFrame();
    frame.url = "http://localhost/";
    const doc = frame.window._document;
    const div = try doc.createElement("div", null, frame);
    // Inside <p> (not a layout block) so markdown's standalone rule doesn't
    // apply and the anchors flow inline.
    try Frame.parse.htmlAsChildren(frame, div.asNode(),
        \\<p><a href="/a">Log In</a><a href="/b">Sign Up</a><b>!</b> see <a href="/c">this</a>.</p>
    );

    var builder: Builder = .{ .arena = testing.arena_allocator, .frame = frame, .tree = .{ .frame = frame, .state = .{ .root = div.asNode() } } };
    try builder.render(div.asNode());
    try builder.closeBlock();
    const blocks = builder.blocks.items;
    try testing.expectEqual(1, blocks.len);
    var out: std.ArrayList(u8) = .empty;
    for (blocks[0].spans[0..blocks[0].spans_len]) |sp| try out.appendSlice(testing.arena_allocator, sp.text[0..sp.len]);
    try testing.expectString("Log In Sign Up! see this.", out.items);
}

test "browser.screenshot: standalone anchors get their own block" {
    defer testing.test_session.closeAllPages();
    const frame = try testing.createFrame();
    frame.url = "http://localhost/";
    const doc = frame.window._document;
    const div = try doc.createElement("div", null, frame);
    try Frame.parse.htmlAsChildren(frame, div.asNode(),
        \\<nav><a href="/a">bsky</a><a href="/b">rss</a></nav>
        \\<div><a href="/p"><h3>Post title</h3><span>Aug 04</span></a></div>
        \\<p>inline <a href="/x">link</a> here</p>
    );

    var builder: Builder = .{ .arena = testing.arena_allocator, .frame = frame, .tree = .{ .frame = frame, .state = .{ .root = div.asNode() } } };
    try builder.render(div.asNode());
    try builder.closeBlock();
    const blocks = builder.blocks.items;
    try testing.expectEqual(5, blocks.len);
    try testing.expectString("bsky", blocks[0].spans[0].text[0..blocks[0].spans[0].len]);
    try testing.expectEqual(BLOCK_TIGHT, blocks[0].flags);
    try testing.expectString("rss", blocks[1].spans[0].text[0..blocks[1].spans[0].len]);
    try testing.expectEqual(.heading, blocks[2].kind);
    try testing.expectString("Post title", blocks[2].spans[0].text[0..blocks[2].spans[0].len]);
    try testing.expectEqual(SPAN_UNDERLINE | SPAN_HAS_COLOR, blocks[2].spans[0].flags);
    try testing.expectString("Aug 04", blocks[3].spans[0].text[0..blocks[3].spans[0].len]);
    try testing.expectEqual(3, blocks[4].spans_len);
    try testing.expectEqual(0, blocks[4].flags);
}

test "browser.screenshot: shadow dom and slots" {
    defer testing.test_session.closeAllPages();
    const frame = try testing.createFrame();
    frame.url = "http://localhost/";
    const doc = frame.window._document;
    const div = try doc.createElement("div", null, frame);
    try div.setHTMLUnsafe(
        \\<x-host><template shadowrootmode="open"><p>shadow <slot></slot></p></template>light</x-host>
    , null, frame);

    var builder: Builder = .{ .arena = testing.arena_allocator, .frame = frame, .tree = .{ .frame = frame, .state = .{ .root = div.asNode() } } };
    try builder.render(div.asNode());
    try builder.closeBlock();
    const blocks = builder.blocks.items;
    try testing.expectEqual(1, blocks.len);
    try testing.expectEqual(1, blocks[0].spans_len);
    try testing.expectEqual("shadow light", blocks[0].spans[0].text[0..blocks[0].spans[0].len]);
}

test "browser.screenshot: inline aria-hidden is cut, block containers kept" {
    defer testing.test_session.closeAllPages();
    const frame = try testing.createFrame();
    frame.url = "http://localhost/";
    const doc = frame.window._document;
    const div = try doc.createElement("div", null, frame);
    try Frame.parse.htmlAsChildren(frame, div.asNode(),
        \\<p>before</p>
        \\<p style="display:none">inline</p>
        \\<div hidden><p>attribute</p></div>
        \\<p aria-hidden="true">aria</p>
        \\<span aria-hidden="TRUE">aria caps</span>
        \\<span style="display:inline-block" aria-hidden="true">icon lig</span>
        \\<div aria-hidden="true"><span>kept child</span></div>
        \\<p aria-hidden="false">aria false</p>
        \\<details><summary>Summary</summary><p>collapsed</p></details><dialog><p>closed dialog</p></dialog><p>after</p>
    );
    try testing.expectString("before\naria\nkept child\naria false\nSummary\nafter", try collectLines(div.asNode(), frame));

    // The root is exempt, so a shot scoped to a hidden subtree still renders it.
    const modal = try doc.createElement("div", null, frame);
    try Frame.parse.htmlAsChildren(frame, modal.asNode(),
        \\<div style="display:none"><p>dialog text</p><p hidden>nested hidden</p></div>
    );
    try testing.expectString("dialog text", try collectLines(modal.asNode().firstChild().?, frame));
}

test "browser.screenshot: flex and grid items are separated" {
    defer testing.test_session.closeAllPages();
    const frame = try testing.createFrame();
    frame.url = "http://localhost/";
    const doc = frame.window._document;
    const div = try doc.createElement("div", null, frame);
    try Frame.parse.htmlAsChildren(frame, div.asNode(),
        \\<a href="/p" style="display:flex">Title<b>Aug 04 2026</b></a>
        \\<div style="display:grid"><span>a</span><span>b</span> <span style="display:none">x</span><span>c</span></div>
        \\<div style="display:inline-flex"> lead <b>x</b> tail </div>
        \\<div style="display:flex"><div>a</div><div>b</div></div>
        \\<p>Title<b>date</b></p>
    );
    try testing.expectString(
        \\Title Aug 04 2026
        \\a b c
        \\lead x tail
        \\a
        \\b
        \\Titledate
    , try collectLines(div.asNode(), frame));
}

test "browser.screenshot: flex from a stylesheet" {
    var page = try testing.pageTest("markdown_flex.html", .{});
    defer page.close();
    const frame = page.frame().?;
    try testing.expectString("Title Aug 04 2026\nTitledate", try collectLines(frame.window._document.asNode(), frame));
}

// The text of each block on its own line: what renders, not how.
fn collectLines(node: *Node, frame: *Frame) ![]const u8 {
    const arena = testing.arena_allocator;
    const blocks = try collect(arena, .{ .root = node }, frame);
    var out: std.ArrayList(u8) = .empty;
    for (blocks, 0..) |b, i| {
        if (i > 0) try out.append(arena, '\n');
        for (b.spans[0..b.spans_len]) |sp| try out.appendSlice(arena, sp.text[0..sp.len]);
    }
    return out.items;
}

fn testPng(html: []const u8, width: u32) ![]const u8 {
    const frame = try testing.createFrame();
    frame.url = "http://localhost/";

    const doc = frame.window._document;
    const div = try doc.createElement("div", null, frame);
    try Frame.parse.htmlAsChildren(frame, div.asNode(), html);

    var aw: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    _ = try png(testing.arena_allocator, .{ .root = div.asNode() }, .{ .width = width }, &aw.writer, frame);
    return aw.written();
}

test "browser.screenshot: collect honours strip flags" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    const doc = frame.window._document;
    const div = try doc.createElement("div", null, frame);
    try Frame.parse.htmlAsChildren(frame, div.asNode(),
        \\<nav><p>menu</p></nav><p>Body text</p><img alt="pic"><footer><p>legal</p></footer>
    );

    const arena = testing.arena_allocator;

    const all = try collect(arena, .{ .root = div.asNode() }, frame);
    try testing.expectEqual(4, all.len);

    const stripped = try collect(arena, .{ .root = div.asNode(), .strip = .{ .shell = true, .ui = true } }, frame);
    try testing.expectEqual(1, stripped.len);
    try testing.expectEqual("Body text", try blockText(stripped[0], arena));
}

test "browser.screenshot: collect omits visibility:hidden text while keeping structure" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    const doc = frame.window._document;
    const div = try doc.createElement("div", null, frame);
    try Frame.parse.htmlAsChildren(frame, div.asNode(),
        \\<p>line1<br style="visibility:hidden">line2</p>
        \\<ol><li>one</li><li style="visibility:hidden">two</li><li>three</li></ol>
        \\<div style="visibility:hidden">gone<p style="visibility:visible">back</p></div>
        \\<p><b style="visibility:hidden"><span style="visibility:visible">bold</span></b></p>
    );

    const arena = testing.arena_allocator;
    const blocks = try collect(arena, .{ .root = div.asNode() }, frame);
    try testing.expectEqual(5, blocks.len);
    try testing.expectEqual("line1\nline2", try blockText(blocks[0], arena));
    try testing.expectEqual("1.", blocks[1].marker[0..blocks[1].marker_len]);
    try testing.expectEqual("one", try blockText(blocks[1], arena));
    try testing.expectEqual("3.", blocks[2].marker[0..blocks[2].marker_len]);
    try testing.expectEqual("three", try blockText(blocks[2], arena));
    try testing.expectEqual("back", try blockText(blocks[3], arena));
    try testing.expectEqual("bold", try blockText(blocks[4], arena));
    try testing.expectEqual(SPAN_BOLD, blocks[4].spans[0].flags);
}

test "browser.screenshot: deep nesting doesn't overflow the native stack" {
    defer testing.test_session.closeAllPages();
    const frame = try testing.createFrame();

    // <div>, not an inline tag: the inline style counters are u8, and nesting
    // one 256 deep overflows them long before the walk is the problem.
    const depth = 50_000;
    const doc = frame.window._document;
    const innermost = (try doc.createElement("div", null, frame)).asNode();
    _ = try innermost.appendChild(try doc.createTextNode("deep"), frame);

    var top = innermost;
    for (1..depth) |_| {
        const parent = (try doc.createElement("div", null, frame)).asNode();
        _ = try parent.appendChild(top, frame);
        top = parent;
    }

    const blocks = try collect(testing.arena_allocator, .{ .root = top }, frame);
    try testing.expectEqual(1, blocks.len);
    try testing.expectEqual(1, blocks[0].spans_len);
    try testing.expectEqual("deep", blocks[0].spans[0].text[0..blocks[0].spans[0].len]);
}

fn layoutTestBody(frame: *Frame, html: []const u8) !*Node {
    const doc = frame.document;
    const root = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(root, frame);
    const body = (try doc.createElement("body", null, frame)).asNode();
    _ = try root.appendChild(body, frame);
    try Frame.parse.htmlAsChildren(frame, body, html);
    return body;
}

fn blockText(b: LpBlock, arena: Allocator) ![]const u8 {
    return spansText(b.spans[0..b.spans_len], arena);
}

fn boxText(b: LpBox, arena: Allocator) ![]const u8 {
    return spansText(b.spans[0..b.spans_len], arena);
}

fn spansText(spans: []const LpSpan, arena: Allocator) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (spans) |span| {
        try out.appendSlice(arena, span.text[0..span.len]);
    }
    return out.items;
}

test "browser.screenshot: layout boxes sit where the layout puts them" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const body = try layoutTestBody(frame,
        \\<div style="height: 40px">one</div><p style="width: 100px">two <b>words</b></p><div><span>before</span><p>mid</p>after</div>
    );
    const browser = frame.page.session.browser;
    browser.setViewportOverride(.{ .width = 400, .height = 300, .scale = 1 });
    defer browser.setViewportOverride(null);

    const arena = testing.arena_allocator;
    const boxes = try collectBoxes(arena, .{ .root = frame.document.asNode() }, .{ .width = 400, .mode = .layout, .outline = true }, frame);

    // html, body, div, p, div, p, and the text after the inner p
    try testing.expectEqual(7, boxes.len);

    const first = body.firstChild().?.as(Element);
    const p = first.asNode().nextSibling().?.as(Element);
    const wrapper = p.asNode().nextSibling().?.as(Element);
    const inner_p = wrapper.asNode().firstChild().?.nextSibling().?.as(Element);
    for ([_]*Element{ first, p, wrapper, inner_p }, [_]usize{ 2, 3, 4, 5 }) |el, i| {
        const b = boxes[i];
        try testing.expectEqual(BOX_OUTLINE, b.flags);
        try testing.expectEqual(@as(f32, @floatCast(page_layout.boxTop(el, frame))), b.y);
        try testing.expectEqual(@as(f32, @floatCast(el.horizontalPosition(frame))), b.x);
        try testing.expectEqual(@as(f32, @floatCast(page_layout.boxWidth(el, frame))), b.width);
        try testing.expectEqual(@as(f32, @floatCast(page_layout.boxHeight(el, frame))), b.height);
    }
    // Below body's 8px margin, the 40px div and its own 16px margin
    try testing.expectEqual(64, boxes[3].y);
    try testing.expectEqual(100, boxes[3].width);

    try testing.expectEqual("one", try boxText(boxes[2], arena));
    try testing.expectEqual("two words", try boxText(boxes[3], arena));
    try testing.expectEqual(SPAN_BOLD, boxes[3].spans[1].flags);
    // The inline text before a block stays in its parent's box...
    try testing.expectEqual("before", try boxText(boxes[4], arena));
    try testing.expectEqual("mid", try boxText(boxes[5], arena));
    // ...the text after it goes below it, unoutlined
    try testing.expectEqual(0, boxes[6].flags);
    try testing.expectEqual(boxes[5].y + boxes[5].height, boxes[6].y);
    try testing.expectEqual("after", try boxText(boxes[6], arena));
}

test "browser.screenshot: layout boxes keep visibility:hidden in place, unpainted" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    _ = try layoutTestBody(frame,
        \\<div style="visibility: hidden">gone <p style="visibility: visible">back</p></div><p>a <span style="visibility: hidden">b</span> c</p>
    );
    const arena = testing.arena_allocator;
    const boxes = try collectBoxes(arena, .{ .root = frame.document.asNode() }, .{ .width = 400, .mode = .layout, .outline = true }, frame);

    // html, body, div, its visible p, the p
    try testing.expectEqual(5, boxes.len);
    try testing.expectEqual(0, boxes[2].flags);
    try testing.expectEqual(SPAN_HIDDEN, boxes[2].spans[0].flags);
    try testing.expectEqual(BOX_OUTLINE, boxes[3].flags);
    try testing.expectEqual("back", try boxText(boxes[3], arena));
    try testing.expectEqual(0, boxes[3].spans[0].flags);

    // The hidden word keeps its room on the line
    try testing.expectEqual("a b c", try boxText(boxes[4], arena));
    try testing.expectEqual(3, boxes[4].spans_len);
    try testing.expectEqual(0, boxes[4].spans[0].flags);
    try testing.expectEqual(SPAN_HIDDEN, boxes[4].spans[1].flags);
    try testing.expectEqual(0, boxes[4].spans[2].flags);
}

test "browser.screenshot: layout boxes of a one-column grid's inline items" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const body = try layoutTestBody(frame,
        \\<pre><code style="display: grid"><span>one two</span>
        \\<span>three</span></code></pre>
    );
    const arena = testing.arena_allocator;
    const boxes = try collectBoxes(arena, .{ .root = frame.document.asNode() }, .{ .width = 400, .mode = .layout }, frame);

    // html, body, pre, code, and a box per line, at the row the grid puts it
    try testing.expectEqual(6, boxes.len);
    const code = body.firstChild().?.firstChild().?;
    const first = code.firstChild().?.as(Element);
    const second = code.lastChild().?.as(Element);
    try testing.expectEqual("one two", try boxText(boxes[4], arena));
    try testing.expectEqual(@as(f32, @floatCast(page_layout.boxTop(first, frame))), boxes[4].y);
    try testing.expectEqual("three", try boxText(boxes[5], arena));
    try testing.expectEqual(@as(f32, @floatCast(page_layout.boxTop(second, frame))), boxes[5].y);
    try testing.expectEqual(true, boxes[5].y > boxes[4].y);
    // A <pre>'s lines break only at their newlines
    try testing.expectEqual(BOX_NOWRAP, boxes[4].flags);
    try testing.expectEqual(0, boxes[1].flags);
}

test "browser.screenshot: layout png" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    _ = try layoutTestBody(frame, "<div style='height: 500px'>tall</div><p>below</p>");

    var aw: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    const height = try png(testing.arena_allocator, .{ .root = frame.document.asNode() }, .{ .width = 320, .mode = .layout }, &aw.writer, frame);
    try testing.expectEqual("\x89PNG\r\n\x1a\n", aw.written()[0..8]);
    try testing.expectEqual(320, std.mem.readInt(u32, aw.written()[16..20], .big));
    // Down to the bottom of the last box
    try testing.expectEqual(true, height > 500);
    try testing.expectEqual(height, std.mem.readInt(u32, aw.written()[20..24], .big));
    try testing.expectEqual(height, try contentHeight(testing.arena_allocator, frame.document.asNode(), 320, .layout, frame));
}

test "browser.screenshot: layout png draws an img's alt only inside its box" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const body = try layoutTestBody(frame, "");
    const Render = struct {
        frame: *Frame,
        body: *Node,

        fn draw(self: @This(), html: []const u8) ![]const u8 {
            while (self.body.firstChild()) |child| {
                _ = try self.body.removeChild(child, self.frame);
            }
            try Frame.parse.htmlAsChildren(self.frame, self.body, html);
            var aw: std.Io.Writer.Allocating = .init(testing.arena_allocator);
            _ = try png(testing.arena_allocator, .{ .root = self.frame.document.asNode() }, .{ .width = 320, .mode = .layout }, &aw.writer, self.frame);
            return aw.written();
        }
    };
    const render: Render = .{ .frame = frame, .body = body };

    // Too small for a glyph: nothing of the alt is drawn
    const blank_small = try render.draw("<img style='width: 5px; height: 5px'>");
    const small = try render.draw("<img alt='Karl Seguin' style='width: 5px; height: 5px'>");
    try testing.expectEqual(true, std.mem.eql(u8, blank_small, small));

    const blank_big = try render.draw("<img style='width: 200px; height: 40px'>");
    const big = try render.draw("<img alt='Karl Seguin' style='width: 200px; height: 40px'>");
    try testing.expectEqual(false, std.mem.eql(u8, blank_big, big));

    const boxes = try collectBoxes(testing.arena_allocator, .{ .root = frame.document.asNode() }, .{ .width = 320, .mode = .layout }, frame);
    try testing.expectEqual(BOX_CLIP, boxes[boxes.len - 1].flags);
}

test "browser.screenshot: layout png clips a box's text to its overflow" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const body = try layoutTestBody(frame, "");
    const Render = struct {
        frame: *Frame,
        body: *Node,

        fn draw(self: @This(), html: []const u8) ![]const u8 {
            while (self.body.firstChild()) |child| {
                _ = try self.body.removeChild(child, self.frame);
            }
            try Frame.parse.htmlAsChildren(self.frame, self.body, html);
            var aw: std.Io.Writer.Allocating = .init(testing.arena_allocator);
            _ = try png(testing.arena_allocator, .{ .root = self.frame.document.asNode() }, .{ .width = 320, .mode = .layout }, &aw.writer, self.frame);
            return aw.written();
        }
    };
    const render: Render = .{ .frame = frame, .body = body };

    // A screen-reader-only heading (GitHub's .sr-only) paints nothing
    // (after a tall div, so the raster reaches past the 1px box)
    const tall = "<div style='height: 200px'></div>";
    const sr_only = "position: absolute; top: 0; width: 1px; height: 1px; overflow: hidden";
    const blank = try render.draw(tall ++ "<h2 style='" ++ sr_only ++ "'></h2>");
    const hidden = try render.draw(tall ++ "<h2 style='" ++ sr_only ++ "'><span>Folders and files</span></h2>");
    try testing.expectEqual(true, std.mem.eql(u8, blank, hidden));

    const boxes = try collectBoxes(testing.arena_allocator, .{ .root = frame.document.asNode() }, .{ .width = 320, .mode = .layout }, frame);
    try testing.expectEqual(BOX_CLIP_LINES, boxes[boxes.len - 1].flags);

    // A line that fits the height is drawn whole, past the right edge
    const nowrap = "position: absolute; top: 0; width: 10px; height: 40px; overflow: hidden; white-space: nowrap";
    const blank_line = try render.draw(tall ++ "<div style='" ++ nowrap ++ "'></div>");
    const short = try render.draw(tall ++ "<div style='" ++ nowrap ++ "'>add make</div>");
    const long = try render.draw(tall ++ "<div style='" ++ nowrap ++ "'>add make fmt</div>");
    try testing.expectEqual(false, std.mem.eql(u8, blank_line, short));
    try testing.expectEqual(false, std.mem.eql(u8, short, long));

    // Without the overflow, the text spills out of the box and paints
    const shown = try render.draw(tall ++ "<h2 style='position: absolute; top: 0; width: 1px; height: 1px'><span>Folders and files</span></h2>");
    try testing.expectEqual(false, std.mem.eql(u8, blank, shown));
}

test "browser.screenshot: --render-font faces fill what DejaVu lacks" {
    defer testing.test_session.closeAllPages();
    const frame = try testing.createFrame();
    const doc = frame.window._document;
    const div = try doc.createElement("div", null, frame);
    try Frame.parse.htmlAsChildren(frame, div.asNode(), "<p>A日</p>");

    const font = try testFallbackFont(testing.arena_allocator);
    const files = [_]LpFontFile{.{ .data = font.ptr, .data_len = font.len }};
    const r = try Renderer.init(&files);
    defer r.deinit();

    const blocks = try collect(testing.arena_allocator, .{ .root = div.asNode() }, frame);
    var l = try layout(r, blocks, 400, 0);
    defer l.deinit();

    // "A" stays DejaVu; 日 goes to the fallback, named for the PDF.
    const clusters = l.clusters();
    try testing.expectEqual(2, clusters.len);
    const fonts = l.fonts();
    const dejavu = fonts[clusters[0].font];
    try testing.expectEqual("DejaVuSans", dejavu.name[0..dejavu.name_len]);
    const fallback = fonts[clusters[1].font];
    try testing.expectEqual("LPTest-Regular", fallback.name[0..fallback.name_len]);
    try testing.expectEqual(@intFromPtr(font.ptr), @intFromPtr(fallback.data));
    try testing.expectEqual(1, clusters[1].glyph);
}

test "browser.screenshot: Fonts maps --render-font files" {
    testing.silenceLog(&.{.app});
    try testing.expectError(error.InvalidArgument, Fonts.load(testing.allocator, &.{"src/rust/render/fonts/missing.ttf"}));

    var fonts: Fonts = try .load(testing.allocator, &.{ "src/rust/render/fonts/DejaVuSans.ttf", "src/rust/render/fonts/DejaVuSansMono.ttf" });
    defer fonts.deinit(testing.allocator);
    try testing.expectEqual(2, fonts.files.len);
    const data = fonts.files[0].data[0..fonts.files[0].data_len];
    try testing.expectEqual(759720, data.len);
    try testing.expectEqual(0x00010000, std.mem.readInt(u32, data[0..4], .big));
}

/// A minimal TrueType font: one square glyph, mapped from U+65E5 (日),
/// which DejaVu doesn't cover. Family "LPTest", PostScript "LPTest-Regular".
pub fn testFallbackFont(arena: Allocator) ![]const u8 {
    const Table = struct { tag: *const [4]u8, data: []const u8 };
    const B = struct {
        fn build(a: Allocator, comptime f: fn (*std.Io.Writer) anyerror!void) ![]const u8 {
            var aw: std.Io.Writer.Allocating = .init(a);
            try f(&aw.writer);
            return aw.written();
        }
        fn u16s(w: *std.Io.Writer, values: []const u16) !void {
            for (values) |v| try w.writeInt(u16, v, .big);
        }
    };

    const os2 = try B.build(arena, struct {
        fn f(w: *std.Io.Writer) !void {
            // version 4: avg width, weight 400, width 5, then zeros up to the
            // typo/win metrics and the cap height.
            try B.u16s(w, &.{ 4, 1000, 400, 5 });
            try w.splatByteAll(0, 68 - 8);
            try B.u16s(w, &.{ 800, @bitCast(@as(i16, -200)), 0, 800, 200 });
            try w.splatByteAll(0, 88 - 78);
            try B.u16s(w, &.{ 800, 0, 0, 0 });
        }
    }.f);
    const cmap = try B.build(arena, struct {
        fn f(w: *std.Io.Writer) !void {
            // One (3, 1) format 4 subtable: 0x65E5 → gid 1, then the 0xFFFF
            // terminator segment.
            try B.u16s(w, &.{ 0, 1, 3, 1, 0, 12 });
            try B.u16s(w, &.{ 4, 32, 0, 4, 4, 1, 0 });
            try B.u16s(w, &.{ 0x65E5, 0xFFFF, 0, 0x65E5, 0xFFFF });
            try B.u16s(w, &.{ 1 -% @as(u16, 0x65E5), 1, 0, 0 });
        }
    }.f);
    const glyf = try B.build(arena, struct {
        fn f(w: *std.Io.Writer) !void {
            // gid 0 is empty; gid 1 a 800x800 square, four on-curve points
            // as 16-bit deltas, padded to 36.
            try B.u16s(w, &.{ 1, 100, 0, 900, 800, 3, 0 });
            try w.splatByteAll(1, 4);
            try B.u16s(w, &.{ 100, 0, 800, 0 });
            try B.u16s(w, &.{ 0, 800, 0, @bitCast(@as(i16, -800)) });
            try w.splatByteAll(0, 2);
        }
    }.f);
    const head = try B.build(arena, struct {
        fn f(w: *std.Io.Writer) !void {
            try B.u16s(w, &.{ 1, 0, 1, 0, 0, 0, 0x5F0F, 0x3CF5, 0x000B, 1000 });
            try w.splatByteAll(0, 16);
            // bbox, macStyle, lowestRecPPEM, direction hint, long loca, format
            try B.u16s(w, &.{ 0, 0, 1000, 800, 0, 8, 2, 1, 0 });
        }
    }.f);
    const hhea = try B.build(arena, struct {
        fn f(w: *std.Io.Writer) !void {
            try B.u16s(w, &.{ 1, 0, 800, @bitCast(@as(i16, -200)), 0, 1000, 0, 0, 1000, 1, 0, 0 });
            try w.splatByteAll(0, 10);
            try B.u16s(w, &.{2});
        }
    }.f);
    const hmtx = try B.build(arena, struct {
        fn f(w: *std.Io.Writer) !void {
            try B.u16s(w, &.{ 500, 0, 1000, 100 });
        }
    }.f);
    const loca = try B.build(arena, struct {
        fn f(w: *std.Io.Writer) !void {
            for ([_]u32{ 0, 0, 36 }) |o| try w.writeInt(u32, o, .big);
        }
    }.f);
    const maxp = try B.build(arena, struct {
        fn f(w: *std.Io.Writer) !void {
            try B.u16s(w, &.{ 1, 0, 2, 4, 1, 0, 0, 2 });
            try w.splatByteAll(0, 16);
        }
    }.f);
    const name = try B.build(arena, struct {
        fn f(w: *std.Io.Writer) !void {
            // Family (1) and PostScript (6) names, UTF-16BE.
            const family = "LPTest";
            const ps = "LPTest-Regular";
            try B.u16s(w, &.{ 0, 2, 6 + 2 * 12 });
            try B.u16s(w, &.{ 3, 1, 0x409, 1, family.len * 2, 0 });
            try B.u16s(w, &.{ 3, 1, 0x409, 6, ps.len * 2, family.len * 2 });
            for (family ++ ps) |c| try w.writeInt(u16, c, .big);
        }
    }.f);
    const post = try B.build(arena, struct {
        fn f(w: *std.Io.Writer) !void {
            try B.u16s(w, &.{ 3, 0, 0, 0, @bitCast(@as(i16, -100)), 50 });
            try w.splatByteAll(0, 20);
        }
    }.f);

    // Sorted by tag, as the directory requires.
    const tables = [_]Table{
        .{ .tag = "OS/2", .data = os2 },
        .{ .tag = "cmap", .data = cmap },
        .{ .tag = "glyf", .data = glyf },
        .{ .tag = "head", .data = head },
        .{ .tag = "hhea", .data = hhea },
        .{ .tag = "hmtx", .data = hmtx },
        .{ .tag = "loca", .data = loca },
        .{ .tag = "maxp", .data = maxp },
        .{ .tag = "name", .data = name },
        .{ .tag = "post", .data = post },
    };
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try B.u16s(w, &.{ 1, 0, tables.len, 128, 3, tables.len * 16 - 128 });
    var offset: u32 = 12 + tables.len * 16;
    for (tables) |t| {
        try w.writeAll(t.tag);
        try w.writeInt(u32, 0, .big);
        try w.writeInt(u32, offset, .big);
        try w.writeInt(u32, @intCast(t.data.len), .big);
        offset += @intCast(std.mem.alignForward(usize, t.data.len, 4));
    }
    for (tables) |t| {
        try w.writeAll(t.data);
        try w.splatByteAll(0, std.mem.alignForward(usize, t.data.len, 4) - t.data.len);
    }
    return aw.written();
}

// The backgrounds and texts of a layout render, in paint order
fn paintedBoxes(frame: *Frame, arena: Allocator) ![]const u8 {
    const boxes = try collectBoxes(arena, .{ .root = frame.document.asNode() }, .{ .width = 400, .mode = .layout }, frame);
    var out: std.Io.Writer.Allocating = .init(arena);
    for (boxes) |b| {
        if (b.flags & BOX_CANVAS != 0) {
            try out.writer.print("canvas {x:0>8}\n", .{b.background});
        } else if (b.background != 0) {
            try out.writer.print("{x:0>8} {d},{d} {d}x{d}\n", .{ b.background, b.x, b.y, b.width, b.height });
        }
        for (b.spans[0..b.spans_len]) |span| {
            try out.writer.print("{s}", .{span.text[0..span.len]});
            if (span.flags & SPAN_HAS_COLOR != 0) {
                try out.writer.print("|{x:0>6}", .{span.color});
            }
            try out.writer.writeByte('\n');
        }
    }
    return out.written();
}

fn expectPainted(expected: []const u8, body_style: []const u8, html: []const u8) !void {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const body = try layoutTestBody(frame, html);
    try body.as(Element).setAttributeSafe(comptime .wrap("style"), .wrap(body_style), frame);
    try testing.expectEqual(expected, try paintedBoxes(frame, testing.arena_allocator));
}

test "browser.screenshot: layout backgrounds" {
    try expectPainted(
        \\canvas ff101820
        \\ffff0000 0,0 100x20
        \\ff0000ff 0,30 40x10
        \\8000ff00 0,20 50x10
        \\
    , "margin: 0; background: #101820",
        \\<div style="width: 100px; height: 20px; background: red"></div>
        \\<div style="width: 50px; height: 10px; background-color: lime; opacity: 0.5"></div>
        \\<div style="width: 40px; height: 10px; color: blue; background-color: currentcolor"></div>
        \\<div style="height: 10px; background: red; visibility: hidden"></div>
        \\<div style="height: 10px; opacity: 0"><p style="margin: 0; height: 5px; background: red"></p></div>
    );
}

test "browser.screenshot: layout borders" {
    try expectPainted(
        \\ffadd8e6 0,0 100x30
        \\ff000080 0,0 100x2
        \\ff000080 98,2 2x26
        \\ff000080 0,28 100x2
        \\ff000080 0,2 2x26
        \\ff008000 0,29 100x1
        \\ffcccccc 0,30 100x1
        \\boxed
        \\line|008000
        \\
    , "margin: 0",
        \\<div style="width: 100px; height: 30px; background: lightblue; border: 2px solid navy">boxed</div>
        \\<div style="position: absolute; top: 0; left: 300px; border: 5px solid transparent; border-top-color: red; width: 0; height: 0"></div>
        \\<div style="width: 100px; height: 30px; margin-top: -30px; color: green; border-bottom: thin dashed; border-left: 4px none red">line</div>
        \\<hr style="width: 100px; height: 0; margin: 0; border: 0; border-top: 1px solid #ccc">
    );
}

test "browser.screenshot: layout text starts inside the padding" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    _ = try layoutTestBody(frame,
        \\<div style="width: 100px; padding: 5px 10px 5px 20px">before<p style="margin: 0">mid</p>after</div>
    );
    const arena = testing.arena_allocator;
    const boxes = try collectBoxes(arena, .{ .root = frame.document.asNode() }, .{ .width = 400, .mode = .layout }, frame);
    // html, body, div, p, and the text after the p
    try testing.expectEqual(5, boxes.len);
    try testing.expectEqual(130, boxes[2].width);
    try testing.expectEqual(20, boxes[2].text_x);
    try testing.expectEqual(5, boxes[2].text_y);
    try testing.expectEqual(100, boxes[2].text_width);
    try testing.expectEqual(boxes[3].x, boxes[4].x);
    try testing.expectEqual(100, boxes[4].text_width);
}

test "browser.screenshot: layout text stays off the borders" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    _ = try layoutTestBody(frame,
        \\<div style="height: 60px; border: 3px solid">room</div><div style="border: 3px solid; overflow: hidden">no room</div><div style="padding: 10px; border: 3px solid">padded</div>
    );
    const arena = testing.arena_allocator;
    const boxes = try collectBoxes(arena, .{ .root = frame.document.asNode() }, .{ .width = 400, .mode = .layout }, frame);
    const texts = boxes[boxes.len - 3 ..];
    try testing.expectEqual("room", try boxText(texts[0], arena));
    for (texts, [_]f32{ 3, 3, 10 }) |b, x| {
        try testing.expectEqual(x, b.text_x);
    }
    try testing.expectEqual(3, texts[0].text_y);
    // The line still fits, or the overflow would drop it
    try testing.expectEqual(true, texts[1].text_y + 16 * text_measure.LINE_HEIGHT <= texts[1].height);
    try testing.expectEqual(10, texts[2].text_y);
}

test "browser.screenshot: layout png keeps a line whole in a box sized to it" {
    const Render = struct {
        fn draw(style: []const u8) ![]const u8 {
            const frame = try testing.createFrame();
            defer testing.test_session.closeAllPages();
            const body = try layoutTestBody(frame, "<button>Buy</button><p style='height: 100px'></p>");
            try body.firstChild().?.as(Element).setAttributeSafe(comptime .wrap("style"), .wrap(style), frame);
            var aw: std.Io.Writer.Allocating = .init(testing.arena_allocator);
            _ = try png(testing.arena_allocator, .{ .root = frame.document.asNode() }, .{ .width = 320, .mode = .layout }, &aw.writer, frame);
            return aw.written();
        }
    };
    // Our glyphs are a little wider than layout's estimate of them
    try testing.expectEqual(true, std.mem.eql(u8, try Render.draw(""), try Render.draw("white-space: nowrap")));
    try testing.expectEqual(true, std.mem.eql(u8, try Render.draw("padding: 40px 0"), try Render.draw("padding: 40px 0; white-space: nowrap")));
}

test "browser.screenshot: layout text colors" {
    try expectPainted(
        \\one |ff0000
        \\two |0000ff
        \\three|ff0000
        \\link|1a0dab
        \\own|008000
        \\same|ff0000
        \\clear|ff0000
        \\button
        \\
    , "margin: 0; color: red",
        \\<div>one <span style="color: blue">two</span> three</div>
        \\<div><a href="/a">link</a></div>
        \\<div><a href="/a" style="color: green">own</a></div>
        \\<div><a href="/a" style="color: inherit">same</a></div>
        \\<div style="color: transparent">clear</div>
        \\<button>button</button>
    );
}

test "browser.screenshot: layout paint order" {
    // z-index: -1 below the flow, a float above its backgrounds, then the
    // text, then what's positioned
    try expectPainted(
        \\ff000001 0,0 10x10
        \\ff000002 0,0 400x20
        \\ff000003 0,0 30x10
        \\text
        \\ff000004 0,0 10x10
        \\ff000005 0,0 10x10
        \\inside
        \\ff000006 0,0 10x10
        \\
    , "margin: 0",
        \\<div style="position: absolute; top: 0; left: 0; z-index: 2; width: 10px; height: 10px; background: #000006"></div>
        \\<div style="position: absolute; top: 0; left: 0; width: 10px; height: 10px; background: #000004"></div>
        \\<div style="position: absolute; top: 0; left: 0; z-index: 1; width: 10px; height: 10px; background: #000005"><div style="position: relative; z-index: 9">inside</div></div>
        \\<div style="float: left; width: 30px; height: 10px; background: #000003"></div>
        \\<div style="width: 400px; height: 20px; background: #000002">text</div>
        \\<div style="position: absolute; top: 0; left: 0; z-index: -1; width: 10px; height: 10px; background: #000001"></div>
    );
}

test "browser.screenshot: layout stacking contexts without a position" {
    // A flex item's z-index
    try expectPainted(
        \\ff000002 50,0 100x10
        \\ff000001 0,0 100x10
        \\over
        \\
    , "margin: 0",
        \\<div style="display: flex">
        \\<div style="width: 100px; height: 10px; flex-shrink: 0; z-index: 2; background: #000001">over</div>
        \\<div style="width: 100px; height: 10px; flex-shrink: 0; margin-left: -50px; background: #000002"></div>
        \\</div>
    );
    // A negative z-index stays inside an opacity or a transform
    const inside = "width: 100px; height: 10px; background: #000001\"><div style=\"position: relative; z-index: -1; width: 10px; height: 10px; background: #000002\">in</div></div>";
    try expectPainted(
        \\80000001 0,0 100x10
        \\80000002 0,0 10x10
        \\in
        \\
    , "margin: 0", "<div style=\"opacity: 0.5; " ++ inside);
    try expectPainted(
        \\ff000001 0,0 100x10
        \\ff000002 0,0 10x10
        \\in
        \\
    , "margin: 0", "<div style=\"transform: scale(1); " ++ inside);
    try expectPainted(
        \\ff000002 0,0 10x10
        \\in
        \\ff000001 0,0 100x10
        \\
    , "margin: 0", "<div style=\"transform: none; " ++ inside);
}

test "browser.screenshot: layout backgrounds stay inside the overflow above them" {
    try expectPainted(
        \\ff000001 0,0 400x30
        \\ff000003 0,0 20x90
        \\
    , "margin: 0",
        \\<div style="width: 400px; height: 30px; overflow: hidden">
        \\<div style="height: 100px; background: #000001"></div>
        \\<div style="height: 50px; background: #000002"></div>
        \\<div style="position: absolute; top: 0; left: 0; width: 20px; height: 90px; background: #000003"></div>
        \\</div>
        \\<div style="height: 0; overflow: hidden"><div style="height: 80px; background: #000004"></div></div>
    );
}

test "browser.screenshot: layout png keeps text legible" {
    const Render = struct {
        fn draw(html: []const u8) ![]const u8 {
            const frame = try testing.createFrame();
            defer testing.test_session.closeAllPages();
            _ = try layoutTestBody(frame, html);
            var aw: std.Io.Writer.Allocating = .init(testing.arena_allocator);
            _ = try png(testing.arena_allocator, .{ .root = frame.document.asNode() }, .{ .width = 320, .mode = .layout }, &aw.writer, frame);
            return aw.written();
        }
    };
    // White text on the white left by an image that isn't drawn
    const plain = try Render.draw("<div>hero</div>");
    try testing.expectEqual(true, std.mem.eql(u8, plain, try Render.draw("<div style='color: white; background: url(a.png)'>hero</div>")));
    try testing.expectEqual(false, std.mem.eql(u8, plain, try Render.draw("<div style='color: #999'>hero</div>")));

    // Faint text stays as the page has it, but not an image's alt
    const alt = "<div style='background: black; color: COLOR'><img alt='hero' style='width: 200px; height: 40px'></div>";
    const faint = "<div style='background: black; color: COLOR'>hero</div>";
    const Color = struct {
        fn set(comptime html: []const u8, comptime value: []const u8) []const u8 {
            const at = comptime std.mem.indexOfScalar(u8, html, 'C').?;
            return html[0..at] ++ value ++ html[at + "COLOR".len ..];
        }
    };
    try testing.expectEqual(true, std.mem.eql(u8, try Render.draw(Color.set(alt, "white")), try Render.draw(Color.set(alt, "#333"))));
    try testing.expectEqual(false, std.mem.eql(u8, try Render.draw(Color.set(faint, "white")), try Render.draw(Color.set(faint, "#333"))));

    // What's behind it is a sibling's
    const sibling = "<div style='position: absolute; top: 0; left: 0; width: 320px; height: 60px; background: #111'></div><div style='position: absolute; top: 0; left: 0; ";
    const text = "'>hero</div>";
    const white = try Render.draw(sibling ++ "color: white" ++ text);
    try testing.expectEqual(true, std.mem.eql(u8, white, try Render.draw(sibling ++ "color: #111" ++ text)));
    try testing.expectEqual(true, std.mem.eql(u8, white, try Render.draw(sibling ++ text)));
}
