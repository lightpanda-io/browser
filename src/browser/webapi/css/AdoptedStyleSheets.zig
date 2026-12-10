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

const js = @import("../../js/js.zig");
const Frame = @import("../../Frame.zig");

const Document = @import("../Document.zig");

const CSSStyleSheet = @import("CSSStyleSheet.zig");

// document.adoptedStyleSheets / shadowRoot.adoptedStyleSheets. They follow
// the root's own styleSheets in its cascade.
//
// Chrome's is an ObservableArray: push/splice on it apply. Ours takes only
// assignment (`root.adoptedStyleSheets = [...]`); a push changes the array
// JS holds and nothing else, until it's assigned back.
const AdoptedStyleSheets = @This();

_sheets: std.ArrayList(*CSSStyleSheet) = .empty,

// What the getter returns, the same array until the next assignment
_array: ?js.Object.Global = null,

pub fn items(self: *const AdoptedStyleSheets) []const *CSSStyleSheet {
    return self._sheets.items;
}

pub fn get(self: *AdoptedStyleSheets, frame: *Frame) !js.Object.Global {
    if (self._array) |array| {
        return array;
    }
    const arr = frame.js.local.?.newArray(@intCast(self._sheets.items.len));
    for (self._sheets.items, 0..) |sheet, i| {
        _ = try arr.set(@intCast(i), sheet, .{});
    }
    self._array = try arr.toObject().persist();
    return self._array.?;
}

/// `document` is the root's node document. Dirties its cascade when the
/// list changes.
pub fn set(self: *AdoptedStyleSheets, sheets: []const *CSSStyleSheet, document: *Document, frame: *Frame) !void {
    // Like an ObservableArray assignment: the list empties, then takes the
    // sheets one by one, stopping at one it can't adopt.
    var valid: usize = 0;
    while (valid < sheets.len) : (valid += 1) {
        const sheet = sheets[valid];
        if (sheet._constructed == false or sheet._constructor_document != document) {
            break;
        }
    }
    const adopted = sheets[0..valid];
    self._array = null;
    if (std.mem.eql(*CSSStyleSheet, self._sheets.items, adopted) == false) {
        // Dropped ones leave the cascade with this rebuild
        for (self._sheets.items) |sheet| {
            sheet._adoptions -= 1;
        }
        self._sheets.clearRetainingCapacity();
        try self._sheets.appendSlice(frame.page_arena, adopted);
        for (adopted) |sheet| {
            sheet._adoptions += 1;
        }
        if (document._frame) |owner| {
            owner._style_manager.sheetModified();
        }
    }
    if (valid != sheets.len) {
        return error.NotAllowedError;
    }
}

/// A shadow root moving to another document drops its adopted sheets: they
/// can only be its node document's. Whether it had any.
pub fn clear(self: *AdoptedStyleSheets) bool {
    self._array = null;
    if (self._sheets.items.len == 0) {
        return false;
    }
    for (self._sheets.items) |sheet| {
        sheet._adoptions -= 1;
    }
    self._sheets.clearRetainingCapacity();
    return true;
}

/// How many times the list holds `sheet`.
pub fn count(self: *const AdoptedStyleSheets, sheet: *const CSSStyleSheet) u32 {
    var n: u32 = 0;
    for (self._sheets.items) |s| {
        if (s == sheet) {
            n += 1;
        }
    }
    return n;
}
