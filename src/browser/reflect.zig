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

//! Reused metaprogramming routines.

const js = @import("js/js.zig");
const PageGroup = @import("PageGroup.zig");

// The prototype ("parent") type of T, as declared by its `pub const Proto`.
// This decl is the single source of truth for prototype-chain discovery.
pub fn Proto(comptime T: type) ?type {
    if (!@hasDecl(T, "Proto")) {
        return null;
    }

    if (@hasField(T, "_proto")) {
        // If the field also has a _proto field, it must be the same type: a
        // *Parent, or a Parent when T embeds it
        const F = @FieldType(T, "_proto");
        if (F != *T.Proto and F != T.Proto and F != void) {
            @compileError(@typeName(T) ++ ": _proto field and Proto decl disagree");
        }
    }
    return T.Proto;
}

// Gets the Parent of child.
// HtmlElement.of(script) -> *HTMLElement
pub fn Struct(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .pointer => |ptr| ptr.child,
        .@"struct" => T,
        .void => T,
        else => unreachable,
    };
}

pub const RefOp = enum { acquire, release };

// Calls acquireRef/releaseRef on the most specific type in value's _type chain
// that declares one.
pub fn refMostSpecific(value: anytype, comptime op: RefOp, group: *PageGroup) bool {
    const T = Struct(@TypeOf(value));
    if (comptime @hasField(T, "_type")) {
        switch (@typeInfo(@TypeOf(value._type))) {
            // A bare-tag _type: the type maps each tag to a chain member.
            .@"enum" => if (comptime @hasDecl(T, "Subtype")) {
                switch (value._type) {
                    inline else => |tag| {
                        const S = T.Subtype(tag);
                        if (S != T and refMostSpecific(value.subtype(S), op, group)) {
                            return true;
                        }
                    },
                }
            },
            .@"union" => switch (value._type) {
                inline else => |*child| switch (@typeInfo(@TypeOf(child.*))) {
                    .pointer => if (refMostSpecific(child.*, op, group)) {
                        return true;
                    },
                    .@"struct" => if (refMostSpecific(child, op, group)) {
                        return true;
                    },
                    else => {},
                },
            },
            else => {},
        }
    }
    if (comptime !@hasDecl(T, "acquireRef")) {
        return false;
    }
    switch (op) {
        .acquire => value.acquireRef(),
        .release => _ = value.releaseRef(group),
    }
    return true;
}

/// Returns whether function type `F` returns a `js.Promise`, possibly wrapped
/// in an error union.
pub fn returnsPromise(comptime F: type) bool {
    const R = @typeInfo(F).@"fn".return_type orelse return false;
    const payload = switch (@typeInfo(R)) {
        .error_union => |eu| eu.payload,
        else => R,
    };
    return payload == js.Promise;
}
