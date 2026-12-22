//! What a tab shows when its page's web process ended: why, and a
//! Reload button that starts the page again in a new one.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const notice = @import("notice.zig");

/// Draws and handles the page for `reason` over `r`, the page's place.
/// Returns true when Reload was asked for, by its button or Return.
pub fn pass(u: *ui.Context, r: ui.Rect, reason: c.WebKitWebProcessTerminationReason, page_uri: []const u8) bool {
    var buf: [512]u8 = undefined;
    const what = if (page_uri.len > 0) page_uri else "This page";
    return notice.pass(u, r, .{
        .title = if (reason == c.WEBKIT_WEB_PROCESS_EXCEEDED_MEMORY_LIMIT) "This page used too much memory" else "This page crashed",
        .message = std.fmt.bufPrint(&buf, "{s} stopped, so it cannot be shown or used. Reload it to start it again.", .{what}) catch "Reload the page to start it again.",
        .buttons = &.{"Reload"},
    }) != null;
}
