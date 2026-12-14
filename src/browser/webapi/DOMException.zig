// Copyright (C) 2023-2025  Lightpanda (Selecy SAS)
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
const js = @import("../js/js.zig");
const Page = @import("../Page.zig");

const DOMException = @This();

_code: Code = .none,
_custom_name: ?[]const u8 = null,
_custom_message: ?[]const u8 = null,

pub fn init(message: ?[]const u8, name: ?[]const u8) DOMException {
    // If name is provided, try to map it to a legacy code
    const code = if (name) |n| Code.fromName(n) else .none;
    return .{
        ._code = code,
        ._custom_name = name,
        ._custom_message = message,
    };
}
pub fn fromError(err: anyerror) ?DOMException {
    return switch (err) {
        error.SyntaxError => .{ ._code = .syntax_error },
        error.InvalidCharacterError => .{ ._code = .invalid_character_error },
        error.NotFound => .{ ._code = .not_found },
        error.NotSupported => .{ ._code = .not_supported },
        error.HierarchyError => .{ ._code = .hierarchy_error },
        error.IndexSizeError => .{ ._code = .index_size_error },
        error.InvalidStateError => .{ ._code = .invalid_state_error },
        error.WrongDocument => .{ ._code = .wrong_document_error },
        error.NoModificationAllowed => .{ ._code = .no_modification_allowed_error },
        error.InUseAttribute => .{ ._code = .inuse_attribute_error },
        error.InvalidModification => .{ ._code = .invalid_modification_error },
        error.NamespaceError => .{ ._code = .namespace_error },
        error.InvalidAccess => .{ ._code = .invalid_access_error },
        error.TypeMismatch => .{ ._code = .type_mismatch_error },
        error.SecurityError => .{ ._code = .security_error },
        error.NetworkError => .{ ._code = .network_error },
        error.AbortError => .{ ._code = .abort_error },
        error.URLMismatch => .{ ._code = .url_mismatch_error },
        error.QuotaExceeded => .{ ._code = .quota_exceeded_error },
        error.TimeoutError => .{ ._code = .timeout_error },
        error.InvalidNodeType => .{ ._code = .invalid_node_type_error },
        error.DataClone => .{ ._code = .data_clone_error },
        error.InvalidAccessError => .{ ._code = .invalid_access_error },
        error.OperationError => .{ ._code = .operation_error },
        error.DataError => .{ ._code = .data_error },
        error.ConstraintError => .{ ._code = .constraint_error },
        error.VersionError => .{ ._code = .version_error },
        error.TransactionInactiveError => .{ ._code = .transaction_inactive_error },
        error.ReadOnlyError => .{ ._code = .read_only_error },
        error.NotAllowedError => .{ ._code = .not_allowed_error },
        else => null,
    };
}

fn getCode(self: *const DOMException) u8 {
    return switch (self._code) {
        // no legacy numeric code
        .operation_error, .data_error, .constraint_error, .version_error, .transaction_inactive_error, .read_only_error, .not_allowed_error => 0,
        else => @backingInt(self._code),
    };
}

pub fn getName(self: *const DOMException) []const u8 {
    if (self._custom_name) |name| {
        return name;
    }

    return switch (self._code) {
        .none => "Error",
        .index_size_error => "IndexSizeError",
        .hierarchy_error => "HierarchyRequestError",
        .wrong_document_error => "WrongDocumentError",
        .invalid_character_error => "InvalidCharacterError",
        .no_modification_allowed_error => "NoModificationAllowedError",
        .not_found => "NotFoundError",
        .not_supported => "NotSupportedError",
        .inuse_attribute_error => "InUseAttributeError",
        .invalid_state_error => "InvalidStateError",
        .syntax_error => "SyntaxError",
        .invalid_modification_error => "InvalidModificationError",
        .namespace_error => "NamespaceError",
        .invalid_access_error => "InvalidAccessError",
        .type_mismatch_error => "TypeMismatchError",
        .security_error => "SecurityError",
        .network_error => "NetworkError",
        .abort_error => "AbortError",
        .url_mismatch_error => "URLMismatchError",
        .quota_exceeded_error => "QuotaExceededError",
        .timeout_error => "TimeoutError",
        .invalid_node_type_error => "InvalidNodeTypeError",
        .data_clone_error => "DataCloneError",
        .operation_error => "OperationError",
        .data_error => "DataError",
        .constraint_error => "ConstraintError",
        .version_error => "VersionError",
        .transaction_inactive_error => "TransactionInactiveError",
        .read_only_error => "ReadOnlyError",
        .not_allowed_error => "NotAllowedError",
    };
}

fn getMessage(self: *const DOMException) []const u8 {
    if (self._custom_message) |msg| {
        return msg;
    }
    return switch (self._code) {
        .none => "",
        .index_size_error => "Index or size is negative or greater than the allowed amount",
        .hierarchy_error => "The operation would yield an incorrect node tree",
        .wrong_document_error => "The object is in the wrong document",
        .invalid_character_error => "The string contains invalid characters",
        .no_modification_allowed_error => "The object can not be modified",
        .not_found => "The object can not be found here",
        .not_supported => "The operation is not supported",
        .inuse_attribute_error => "The attribute already in use",
        .invalid_state_error => "The object is in an invalid state",
        .syntax_error => "The string did not match the expected pattern",
        .invalid_modification_error => "The object can not be modified in this way",
        .namespace_error => "The operation is not allowed by Namespaces in XML",
        .invalid_access_error => "The object does not support the operation or argument",
        .type_mismatch_error => "The type of an object was incompatible with the expected type of the parameter associated to the object",
        .security_error => "The operation is insecure",
        .network_error => "A network error occurred",
        .abort_error => "The operation was aborted",
        .url_mismatch_error => "The given URL does not match another URL",
        .quota_exceeded_error => "The quota has been exceeded",
        .timeout_error => "The operation timed out",
        .invalid_node_type_error => "The supplied node is incorrect or has an incorrect ancestor for this operation",
        .data_clone_error => "The object can not be cloned",
        .operation_error => "The operation failed for an operation-specific reason",
        .data_error => "Data provided to an operation does not meet requirements",
        .constraint_error => "A mutation operation in the transaction failed because a constraint was not satisfied",
        .version_error => "An attempt was made to open a database using a lower version than the existing version",
        .transaction_inactive_error => "A request was placed against a transaction which is currently not active, or which is finished",
        .read_only_error => "A mutation operation was attempted in a read-only transaction",
        .not_allowed_error => "The request is not allowed in the current context",
    };
}

pub fn toString(self: *const DOMException, exec: *js.Execution) ![]const u8 {
    const msg = blk: {
        if (self._custom_message) |msg| {
            break :blk msg;
        }
        switch (self._code) {
            .none => return "Error",
            else => break :blk self.getMessage(),
        }
    };
    return exec.local_arena.print("{s}: {s}", .{ self.getName(), msg });
}

pub fn structuredSerialize(self: *const DOMException, writer: *js.StructuredWriter) !void {
    try writer.writeBytes(self.getName());
    try writer.writeBytes(self.getMessage());
}

pub fn structuredDeserialize(reader: *js.StructuredReader, _: *Page) !DOMException {
    // Owned by a by-value instance, see Context.identity_arena.
    const arena = reader.local.ctx.identity_arena;
    const name = try arena.dupe(u8, try reader.readBytes());
    const message = try arena.dupe(u8, try reader.readBytes());
    return init(message, name);
}

const Code = enum(u8) {
    none = 0,
    index_size_error = 1,
    hierarchy_error = 3,
    wrong_document_error = 4,
    invalid_character_error = 5,
    no_modification_allowed_error = 7,
    not_found = 8,
    not_supported = 9,
    inuse_attribute_error = 10,
    invalid_state_error = 11,
    syntax_error = 12,
    invalid_modification_error = 13,
    namespace_error = 14,
    invalid_access_error = 15,
    type_mismatch_error = 17,
    security_error = 18,
    network_error = 19,
    abort_error = 20,
    url_mismatch_error = 21,
    quota_exceeded_error = 22,
    timeout_error = 23,
    invalid_node_type_error = 24,
    data_clone_error = 25,
    /// Defined by WebCrypto; no legacy code, exposed via name only.
    data_error = 0xFE,
    /// Defined by WebCrypto; no legacy code, exposed via name only.
    operation_error = 0xFF,
    /// Defined by IndexedDB; no legacy code, exposed via name only.
    constraint_error = 0xFD,
    /// Defined by IndexedDB; no legacy code, exposed via name only.
    version_error = 0xFC,
    /// Defined by IndexedDB; no legacy code, exposed via name only.
    transaction_inactive_error = 0xFB,
    /// Defined by IndexedDB; no legacy code, exposed via name only.
    read_only_error = 0xFA,
    /// No legacy code, exposed via name only.
    not_allowed_error = 0xF9,

    /// Maps a standard error name to its legacy code
    /// Returns .none (code 0) for non-legacy error names
    fn fromName(name: []const u8) Code {
        const lookup = std.StaticStringMap(Code).initComptime(.{
            .{ "IndexSizeError", .index_size_error },
            .{ "HierarchyRequestError", .hierarchy_error },
            .{ "WrongDocumentError", .wrong_document_error },
            .{ "InvalidCharacterError", .invalid_character_error },
            .{ "NoModificationAllowedError", .no_modification_allowed_error },
            .{ "NotFoundError", .not_found },
            .{ "NotSupportedError", .not_supported },
            .{ "InUseAttributeError", .inuse_attribute_error },
            .{ "InvalidStateError", .invalid_state_error },
            .{ "SyntaxError", .syntax_error },
            .{ "InvalidModificationError", .invalid_modification_error },
            .{ "NamespaceError", .namespace_error },
            .{ "InvalidAccessError", .invalid_access_error },
            .{ "TypeMismatchError", .type_mismatch_error },
            .{ "SecurityError", .security_error },
            .{ "NetworkError", .network_error },
            .{ "AbortError", .abort_error },
            .{ "URLMismatchError", .url_mismatch_error },
            .{ "QuotaExceededError", .quota_exceeded_error },
            .{ "TimeoutError", .timeout_error },
            .{ "InvalidNodeTypeError", .invalid_node_type_error },
            .{ "DataCloneError", .data_clone_error },
            .{ "OperationError", .operation_error },
            .{ "DataError", .data_error },
            .{ "ConstraintError", .constraint_error },
            .{ "VersionError", .version_error },
            .{ "TransactionInactiveError", .transaction_inactive_error },
            .{ "ReadOnlyError", .read_only_error },
            .{ "NotAllowedError", .not_allowed_error },
        });
        return lookup.get(name) orelse .none;
    }
};

pub const JsApi = struct {
    pub const bridge = js.Bridge(DOMException);

    pub const Meta = struct {
        pub const name = "DOMException";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const constructor = bridge.constructor(struct {
        fn constructor(m_: ?js.NullableString, n_: ?js.NullableString, exec: *const js.Execution) !DOMException {
            return init(
                if (m_) |m| try exec.dupeString(m.value) else null,
                if (n_) |n| try exec.dupeString(n.value) else null,
            );
        }
    }.constructor, .{});

    pub const code = bridge.accessor(DOMException.getCode, null, .{});
    pub const name = bridge.accessor(DOMException.getName, null, .{});
    pub const message = bridge.accessor(DOMException.getMessage, null, .{});
    pub const toString = bridge.function(DOMException.toString, .{});

    // Legacy error code constants (on both prototype and constructor)
    pub const INDEX_SIZE_ERR = bridge.property(1, .{ .template = true });
    pub const DOMSTRING_SIZE_ERR = bridge.property(2, .{ .template = true });
    pub const HIERARCHY_REQUEST_ERR = bridge.property(3, .{ .template = true });
    pub const WRONG_DOCUMENT_ERR = bridge.property(4, .{ .template = true });
    pub const INVALID_CHARACTER_ERR = bridge.property(5, .{ .template = true });
    pub const NO_DATA_ALLOWED_ERR = bridge.property(6, .{ .template = true });
    pub const NO_MODIFICATION_ALLOWED_ERR = bridge.property(7, .{ .template = true });
    pub const NOT_FOUND_ERR = bridge.property(8, .{ .template = true });
    pub const NOT_SUPPORTED_ERR = bridge.property(9, .{ .template = true });
    pub const INUSE_ATTRIBUTE_ERR = bridge.property(10, .{ .template = true });
    pub const INVALID_STATE_ERR = bridge.property(11, .{ .template = true });
    pub const SYNTAX_ERR = bridge.property(12, .{ .template = true });
    pub const INVALID_MODIFICATION_ERR = bridge.property(13, .{ .template = true });
    pub const NAMESPACE_ERR = bridge.property(14, .{ .template = true });
    pub const INVALID_ACCESS_ERR = bridge.property(15, .{ .template = true });
    pub const VALIDATION_ERR = bridge.property(16, .{ .template = true });
    pub const TYPE_MISMATCH_ERR = bridge.property(17, .{ .template = true });
    pub const SECURITY_ERR = bridge.property(18, .{ .template = true });
    pub const NETWORK_ERR = bridge.property(19, .{ .template = true });
    pub const ABORT_ERR = bridge.property(20, .{ .template = true });
    pub const URL_MISMATCH_ERR = bridge.property(21, .{ .template = true });
    pub const QUOTA_EXCEEDED_ERR = bridge.property(22, .{ .template = true });
    pub const TIMEOUT_ERR = bridge.property(23, .{ .template = true });
    pub const INVALID_NODE_TYPE_ERR = bridge.property(24, .{ .template = true });
    pub const DATA_CLONE_ERR = bridge.property(25, .{ .template = true });
};

const testing = @import("../../testing.zig");
test "WebApi: DOMException" {
    try testing.htmlRunner("domexception.html", .{});
}
