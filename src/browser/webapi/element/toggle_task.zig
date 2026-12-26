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

//! The toggle event a details or a dialog queues when it opens or closes.
//! Changes made before it fires fold into it: it keeps the first old state
//! and takes the last new one.
//! https://html.spec.whatwg.org/multipage/interactive-elements.html#queue-a-details-toggle-event-task

const Frame = @import("../../Frame.zig");
const Element = @import("../Element.zig");
const ToggleEvent = @import("../event/ToggleEvent.zig");

pub const ToggleTask = struct {
    pending: bool = false,
    old_open: bool = false,
    new_open: bool = false,

    pub fn queue(self: *ToggleTask, el: *Element, old_open: bool, new_open: bool, frame: *Frame) !void {
        self.new_open = new_open;
        if (self.pending) return;
        // A frameless document (DOMParser) runs no events
        const owner = el.ownerFrame(frame) orelse return;
        self.pending = true;
        self.old_open = old_open;
        try owner.queueElementEvent(el.as(Element.Html), .toggle);
    }

    pub fn fire(self: *ToggleTask, el: *Element, frame: *Frame) !void {
        if (!self.pending) return;
        self.pending = false;
        const event = (try ToggleEvent.initTrusted(comptime .wrap("toggle"), .{
            .oldState = state(self.old_open),
            .newState = state(self.new_open),
        }, frame)).asEvent();
        try frame._event_manager.dispatch(el.asEventTarget(), event);
    }
};

fn state(open: bool) []const u8 {
    return if (open) "open" else "closed";
}
