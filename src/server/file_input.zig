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

const Page = @import("../browser/Page.zig");
const Factory = @import("../browser/Factory.zig");
const File = @import("../browser/webapi/File.zig");
const Blob = @import("../browser/webapi/Blob.zig");
const Input = @import("../browser/webapi/element/html/Input.zig");

const Allocator = std.mem.Allocator;

// Cap matches Chrome's effective per-file limit; large enough for realistic
// uploads, small enough to avoid runaway reads from a misbehaving driver.
const MAX_FILE_BYTES: usize = 100 * 1024 * 1024;

// Loads the files a driver picked for an <input type=file> (CDP
// DOM.setFileInputFiles, BiDi input.setFiles). The returned slice is allocated
// on `allocator`; the Files are at refcount 0, so the caller hands them to
// Input.selectFiles, which takes ownership, even when it fails. If a path fails
// to load, the Files already created are released.
pub fn loadFromDisk(allocator: Allocator, page: *Page, paths: []const []const u8) ![]*File {
    const files = try allocator.alloc(*File, paths.len);
    errdefer allocator.free(files);

    var created: usize = 0;
    errdefer for (files[0..created]) |f| f.deinit(page);
    for (paths, files) |path, *file| {
        file.* = try fileFromDiskPath(page, path);
        created += 1;
    }
    return files;
}

fn fileFromDiskPath(page: *Page, path: []const u8) !*File {
    // Mirrors File.init: a Blob and File sharing one reference-counted arena,
    // but read the bytes straight off disk into it (single copy, no JS parts).
    const arena = try page.getArena(.large, "File");
    errdefer arena.release();

    const data = try std.Io.Dir.cwd().readFileAlloc(lp.io, path, arena.allocator(), .limited(MAX_FILE_BYTES));
    const stat = try std.Io.Dir.cwd().statFile(lp.io, path, .{});
    const basename = std.fs.path.basename(path);

    const file = try Factory.chainedWithAllocator(arena.allocator(), .{
        Blob{
            ._rc = .{},
            ._arena = arena,
            ._type = undefined,
            ._slice = data,
            ._mime = mimeFromExtension(basename),
        },
        File{
            ._proto = undefined,
            ._name = try arena.dupe(u8, basename),
            ._last_modified = stat.mtime.toMilliseconds(),
        },
    });
    file._proto._type = .{ .file = file };
    return file;
}

fn mimeFromExtension(name: []const u8) []const u8 {
    const dot = std.mem.findScalarLast(u8, name, '.') orelse return "application/octet-stream";
    if (dot + 1 >= name.len) return "application/octet-stream";
    var buf: [16]u8 = undefined;
    const ext_raw = name[dot + 1 ..];
    if (ext_raw.len > buf.len) return "application/octet-stream";
    const ext = std.ascii.lowerString(buf[0..ext_raw.len], ext_raw);

    const Map = std.StaticStringMap([]const u8);
    const map = Map.initComptime(.{
        .{ "txt", "text/plain" },
        .{ "html", "text/html" },
        .{ "htm", "text/html" },
        .{ "css", "text/css" },
        .{ "js", "text/javascript" },
        .{ "json", "application/json" },
        .{ "xml", "application/xml" },
        .{ "pdf", "application/pdf" },
        .{ "png", "image/png" },
        .{ "jpg", "image/jpeg" },
        .{ "jpeg", "image/jpeg" },
        .{ "gif", "image/gif" },
        .{ "webp", "image/webp" },
        .{ "svg", "image/svg+xml" },
        .{ "csv", "text/csv" },
        .{ "zip", "application/zip" },
    });
    return map.get(ext) orelse "application/octet-stream";
}

const testing = @import("../testing.zig");
test "file_input: selectFiles releases the files when it fails" {
    const page = try testing.pageTest("bidi/input_file.html", .{});
    defer page.close();
    const frame = page.frame().?;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const f = try tmp.dir.createFile(lp.io, "a.txt", .{ .truncate = true });
        defer f.close(lp.io);
        try f.writeStreamingAll(lp.io, "aaa");
    }
    const path = try testing.tmpPath(&tmp, "a.txt");

    // Not a file input: selectFiles fails before the FileList holds the files.
    // The test runner reports a leak if they aren't released.
    const input = frame.document.getElementById("txt").?.as(Input);
    const files = try loadFromDisk(testing.arena_allocator, frame.page, &.{path});
    try testing.expectError(error.InvalidStateError, input.selectFiles(files, frame));
}
