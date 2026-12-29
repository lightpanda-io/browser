// Copyright (C) 2023-2026 Lightpanda (Selecy SAS)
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

//! libc capabilities that `std.c` doesn't declare.

const std = @import("std");
const builtin = @import("builtin");
const is_windows = builtin.os.tag == .windows;

const c = struct {
    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, override: c_int) c_int;
    extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    /// Windows' C runtime; an empty `value` removes the variable.
    extern "c" fn _putenv_s(name: [*:0]const u8, value: [*:0]const u8) c_int;
    /// Windows' C runtime; where its `environ` is. Null inside until the
    /// runtime first needs it, as for a `getenv`.
    extern "c" fn __p__environ() *?[*:null]?[*:0]u8;
};

/// On Windows an empty `value` removes the variable: its C runtime can't
/// hold one that is set and empty.
pub fn setenv(name: [*:0]const u8, value: [*:0]const u8, override: c_int) c_int {
    if (is_windows) {
        if (override == 0 and std.c.getenv(name) != null) return 0;
        return c._putenv_s(name, value);
    }
    return c.setenv(name, value, override);
}

pub fn unsetenv(name: [*:0]const u8) c_int {
    if (is_windows) {
        return c._putenv_s(name, "");
    }
    return c.unsetenv(name);
}

/// The C runtime's live environment, the one `getenv` and `setenv` work on.
/// Not to be kept: `setenv` can free the array and its entries.
pub fn environ() [*:null]const ?[*:0]const u8 {
    if (is_windows) {
        const empty: [*:null]const ?[*:0]const u8 = &.{};
        // Makes the runtime build it.
        _ = std.c.getenv("PATH");
        return c.__p__environ().* orelse empty;
    }
    return std.c.environ;
}
