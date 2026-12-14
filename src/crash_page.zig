//! What a tab shows when its page's web process ended: why, and a
//! Reload button that starts the page again in a new one. It covers the
//! page's last frame, which can no longer change or take input.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Id = ui.Id;
const Rect = ui.Rect;

/// Draws and handles the page for `reason` over `r`, the page's place.
/// Returns true when Reload was asked for, by its button or Return.
pub fn pass(u: *ui.Context, r: Rect, reason: c.WebKitWebProcessTerminationReason, page_uri: []const u8) bool {
    const m = u.theme.metrics;
    const pal = &u.theme.palette;
    u.cursor = .default;
    u.fill(r, pal.gray);
    const w = @max(120, @min(r.w - 48, @divTrunc(480 * m.row_height, 20)));
    const title = if (reason == c.WEBKIT_WEB_PROCESS_EXCEEDED_MEMORY_LIMIT) "This page used too much memory" else "This page crashed";
    var buf: [512]u8 = undefined;
    const what = if (page_uri.len > 0) page_uri else "This page";
    const message = std.fmt.bufPrint(&buf, "{s} stopped, so it cannot be shown or used. Reload it to start it again.", .{what}) catch "Reload the page to start it again.";
    const text_h = u.wrapHeight(null, w, message);
    const h = m.line_height + 8 + text_h + 16 + m.button_height;
    var y = r.y + @max(16, @divTrunc(r.h - h, 3));
    const x = r.x + @divTrunc(r.w - w, 2);
    u.text(u.theme.fonts.bold, x + 4, y, pal.black, title);
    y += m.line_height + 8;
    u.label(.{ .x = x, .y = y, .w = w, .h = text_h }, message, .{ .wrap = true });
    y += text_h + 16;
    const bw = u.buttonWidth("Reload", 84);
    var reload = u.button(Id.of("crash-reload", 0), .{ .x = x + 4, .y = y, .w = bw, .h = m.button_height }, "Reload", .{});
    if (u.event == .key and u.event.key.key == .enter and u.focus == null) reload = true;
    // The dead page sees nothing of the pass.
    if (u.event != .motion) u.event = .none;
    return reload;
}
