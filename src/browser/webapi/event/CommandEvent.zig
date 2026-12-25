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

const lp = @import("lightpanda");

const js = @import("../../js/js.zig");
const Frame = @import("../../Frame.zig");

const Event = @import("../Event.zig");
const Node = @import("../Node.zig");
const Element = @import("../Element.zig");
const Document = @import("../Document.zig");

const String = lp.String;

/// https://html.spec.whatwg.org/multipage/interaction.html#commandevent
/// Fired at a button's commandfor target when the button is activated.
const CommandEvent = @This();

pub const Proto = Event;

_proto: *Event,
_command: []const u8 = "",
_source: ?*Element = null,

const CommandEventOptions = struct {
    command: []const u8 = "",
    source: ?*Element = null,
};

const Options = Event.inheritOptions(CommandEvent, CommandEventOptions);

pub fn init(typ: []const u8, opts_: ?Options, frame: *Frame) !*CommandEvent {
    const arena = try frame.getArena("CommandEvent");
    errdefer arena.release();
    const type_string = try String.init(arena.allocator(), typ, .{});
    return initWithTrusted(arena, type_string, opts_, false, frame);
}

pub fn initTrusted(typ: String, opts_: ?Options, frame: *Frame) !*CommandEvent {
    const arena = try frame.getArena("CommandEvent.trusted");
    errdefer arena.release();
    return initWithTrusted(arena, typ, opts_, true, frame);
}

fn initWithTrusted(arena: *lp.Arena, typ: String, opts_: ?Options, trusted: bool, frame: *Frame) !*CommandEvent {
    const opts = opts_ orelse Options{};

    const event = try frame._factory.event(
        arena,
        typ,
        CommandEvent{
            ._proto = undefined,
            ._command = if (opts.command.len > 0) try arena.dupe(u8, opts.command) else "",
            ._source = opts.source,
        },
    );

    Event.populatePrototypes(event, opts, trusted);
    return event;
}

pub fn asEvent(self: *CommandEvent) *Event {
    return self._proto;
}

fn getCommand(self: *const CommandEvent) []const u8 {
    return self._command;
}

// The source retargeted against the current target, so that a button in a
// shadow tree shows as its host outside it; after dispatch (no current
// target), against the document.
fn getSource(self: *CommandEvent) ?*Element {
    const source = self._source orelse return null;
    const scope: ?*Node = if (self._proto._current_target) |target| target.is(Node) else null;
    return Document.retarget(source, scope);
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(CommandEvent);

    pub const Meta = struct {
        pub const name = "CommandEvent";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const constructor = bridge.constructor(CommandEvent.init, .{});
    pub const source = bridge.accessor(CommandEvent.getSource, null, .{});
    pub const command = bridge.accessor(CommandEvent.getCommand, null, .{});
};
