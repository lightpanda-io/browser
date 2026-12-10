// Copyright (C) 2023-2026 Lightpanda (Selecy SAS)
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

const lp = @import("lightpanda");

const js = @import("../../js/js.zig");
const PageGroup = @import("../../PageGroup.zig");
const Frame = @import("../../Frame.zig");

const Event = @import("../Event.zig");

const FormData = @import("../net/FormData.zig");

const String = lp.String;

/// https://developer.mozilla.org/en-US/docs/Web/API/FormDataEvent
const FormDataEvent = @This();

pub const Proto = Event;

_proto: *Event,
_form_data: ?*FormData = null,

const Options = Event.inheritOptions(FormDataEvent, struct {
    formData: ?*FormData = null,
});

pub fn init(typ: []const u8, maybe_options: Options, frame: *Frame) !*FormDataEvent {
    const arena = try frame.getArena(.tiny, "FormDataEvent");
    errdefer arena.release();
    const type_string = try String.init(arena.allocator(), typ, .{});
    return initWithTrusted(arena, type_string, maybe_options, false, frame);
}

pub fn initTrusted(typ: String, _opts: ?Options, frame: *Frame) !*FormDataEvent {
    const arena = try frame.getArena(.tiny, "FormDataEvent.trusted");
    errdefer arena.release();
    return initWithTrusted(arena, typ, _opts, true, frame);
}

fn initWithTrusted(arena: *lp.Arena, typ: String, maybe_options: ?Options, trusted: bool, frame: *Frame) !*FormDataEvent {
    const options = maybe_options orelse Options{};

    const event = try frame._factory.event(
        arena,
        typ,
        FormDataEvent{
            ._proto = undefined,
            ._form_data = options.formData,
        },
    );

    Event.populatePrototypes(event, options, trusted);

    // Hold a ref on the FormData so it outlives this event even if its JS
    // wrapper is collected first; released in deinit.
    if (options.formData) |form_data| {
        form_data.acquireRef();
    }
    return event;
}

pub fn deinit(self: *FormDataEvent, group: *PageGroup) void {
    if (self._form_data) |form_data| {
        form_data.releaseRef(group);
    }
}

pub fn asEvent(self: *FormDataEvent) *Event {
    return self._proto;
}

fn getFormData(self: *const FormDataEvent) ?*FormData {
    return self._form_data;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(FormDataEvent);

    pub const Meta = struct {
        pub const name = "FormDataEvent";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const constructor = bridge.constructor(FormDataEvent.init, .{});
    pub const formData = bridge.accessor(FormDataEvent.getFormData, null, .{});
};
