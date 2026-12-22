//! What a tab shows in place of a page it cannot: a title, why, and one
//! or two buttons, in the toolkit's look over the page's place. The page
//! under it can no longer change or take input.

const std = @import("std");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Id = ui.Id;
const Rect = ui.Rect;

pub const Notice = struct {
    title: []const u8,
    message: []const u8,
    /// In gray under the message, such as what the server said.
    detail: []const u8 = "",
    /// The first is what Return does.
    buttons: []const []const u8,
};

/// Draws and handles `n` over `r`; returns the button chosen.
pub fn pass(u: *ui.Context, r: Rect, n: Notice) ?usize {
    const m = u.theme.metrics;
    const pal = &u.theme.palette;
    u.cursor = .default;
    if (u.painting()) u.fill(r, pal.gray);
    const w = @max(120, @min(r.w - 48, @divTrunc(480 * m.row_height, 20)));
    const text_h = u.wrapHeight(null, w, n.message);
    const detail_h = if (n.detail.len > 0) u.wrapHeight(null, w, n.detail) + 8 else 0;
    const h = m.line_height + 8 + text_h + detail_h + 16 + m.button_height;
    var y = r.y + @max(16, @divTrunc(r.h - h, 3));
    const x = r.x + @divTrunc(r.w - w, 2);
    u.label(.{ .x = x, .y = y, .w = w, .h = m.line_height }, n.title, .{ .font = u.theme.fonts.bold });
    y += m.line_height + 8;
    u.label(.{ .x = x, .y = y, .w = w, .h = text_h }, n.message, .{ .wrap = true });
    y += text_h;
    if (detail_h > 0) {
        u.label(.{ .x = x, .y = y + 8, .w = w, .h = detail_h - 8 }, n.detail, .{ .wrap = true, .color = pal.dark_gray });
        y += detail_h;
    }
    y += 16;
    var chosen: ?usize = null;
    var bx = x + 4;
    for (n.buttons, 0..) |label, i| {
        const bw = u.buttonWidth(label, 84);
        if (u.button(Id.of("notice", i), .{ .x = bx, .y = y, .w = bw, .h = m.button_height }, label, .{})) chosen = i;
        bx += bw + 8;
    }
    if (u.event == .key and u.event.key.key == .enter and u.focus == null) chosen = 0;
    // The page under it sees nothing of the pass.
    if (u.event != .motion) u.event = .none;
    return chosen;
}
