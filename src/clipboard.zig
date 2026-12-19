//! The clipboard for the browser's text fields. The toolkit's text field
//! reports its clipboard keys and leaves them to its caller, as it does
//! not know the display; each window maps its focused field here, and
//! runs what an edit of that field does once a paste arrives.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const client = toolkit.client;

const gpa = std.heap.c_allocator;

pub const Op = enum { copy, cut, paste, paste_go };

/// What key `sym` with `mods` asks of a text field: Control-C, X and V,
/// Control-Insert, Shift-Insert and Shift-Delete, and Control-Shift-V to
/// paste and go. Null for any other key.
pub fn op(sym: u32, mods: client.Mods) ?Op {
    if (mods.alt) return null;
    return switch (sym) {
        c.XKB_KEY_c, c.XKB_KEY_C => if (mods.ctrl) .copy else null,
        c.XKB_KEY_x, c.XKB_KEY_X => if (mods.ctrl) .cut else null,
        c.XKB_KEY_v, c.XKB_KEY_V => if (mods.ctrl) (if (mods.shift) .paste_go else .paste) else null,
        c.XKB_KEY_Insert, c.XKB_KEY_KP_Insert => if (mods.ctrl and !mods.shift) .copy else if (mods.shift and !mods.ctrl) .paste else null,
        c.XKB_KEY_Delete, c.XKB_KEY_KP_Delete => if (mods.shift and !mods.ctrl) .cut else null,
        else => null,
    };
}

/// Puts `t`'s selection on the clipboard, and takes it out of the field
/// when `cut`. Returns whether the field's text changed.
pub fn copy(disp: *client.Display, t: *ui.TextField, cut: bool) bool {
    const s = t.selectedText();
    if (s.len == 0) return false;
    disp.setSelection(.{ .items = &.{
        .{ .mime = "text/plain;charset=utf-8", .data = s },
        .{ .mime = "text/plain", .data = s },
        .{ .mime = "UTF8_STRING", .data = s },
    } });
    if (!cut) return false;
    t.replaceSelection(gpa, "") catch return false;
    return true;
}

/// Reads the clipboard's text: `done(ctx, text)` gets it once it arrives,
/// or "" when there is none.
pub fn read(disp: *client.Display, ctx: ?*anyopaque, done: *const fn (ctx: ?*anyopaque, data: []const u8) void) void {
    const utf8 = "text/plain;charset=utf-8";
    disp.readSelection(if (disp.selectionHas(utf8)) utf8 else "text/plain", ctx, done);
}

/// Whether the clipboard has text to paste.
pub fn hasText(disp: *const client.Display) bool {
    return disp.ownsSelection() or disp.selectionHas("text/plain;charset=utf-8") or disp.selectionHas("text/plain");
}

test "the clipboard keys, and only they" {
    const t = std.testing;
    try t.expectEqual(Op.copy, op(c.XKB_KEY_c, .{ .ctrl = true }).?);
    try t.expectEqual(Op.cut, op(c.XKB_KEY_x, .{ .ctrl = true }).?);
    try t.expectEqual(Op.paste, op(c.XKB_KEY_v, .{ .ctrl = true }).?);
    // Shift turns V into V's capital, which pastes and goes.
    try t.expectEqual(Op.paste_go, op(c.XKB_KEY_V, .{ .ctrl = true, .shift = true }).?);
    try t.expectEqual(Op.copy, op(c.XKB_KEY_Insert, .{ .ctrl = true }).?);
    try t.expectEqual(Op.paste, op(c.XKB_KEY_Insert, .{ .shift = true }).?);
    try t.expectEqual(Op.cut, op(c.XKB_KEY_Delete, .{ .shift = true }).?);
    // Typing, Delete, and the keys with Alt are the field's own.
    try t.expect(op(c.XKB_KEY_v, .{}) == null);
    try t.expect(op(c.XKB_KEY_Delete, .{}) == null);
    try t.expect(op(c.XKB_KEY_c, .{ .ctrl = true, .alt = true }) == null);
    try t.expect(op(c.XKB_KEY_Insert, .{}) == null);
}
