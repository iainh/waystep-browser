//! What a blank tab the browser opened shows: the sites visited most, as
//! a grid of tiles in order of use (`History.topSites`), each with its
//! icon, title and host. A click opens the site's page in the tab.

const std = @import("std");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Id = ui.Id;
const Rect = ui.Rect;
const History = @import("history.zig").History;
const Favicons = @import("favicons.zig").Favicons;
const hostOf = @import("script_dialog.zig").hostOf;

/// The most tiles shown.
pub const max_sites = 12;

/// Draws and handles the page over `r`, the page's place, with icons
/// `icon_px` pixels square, or a letter in `letter_font`. Returns the
/// address of the tile clicked.
pub fn pass(u: *ui.Context, r: Rect, h: *const History, favicons: *Favicons, icon_px: i32, letter_font: *toolkit.font.WMFont) ?[]const u8 {
    const pal = &u.theme.palette;
    const f = u.theme.fonts.normal;
    const m = u.theme.metrics;
    u.cursor = .default;
    u.fill(r, pal.gray);
    var idx: [max_sites]usize = undefined;
    const sites = h.topSites(&idx);
    var chosen: ?[]const u8 = null;
    if (sites.len == 0) {
        const s = "The sites you visit most will be shown here.";
        u.text(f, r.x + @divTrunc(r.w - ui.textWidth(f, s), 2), r.y + @divTrunc(r.h, 3), pal.dark_gray, s);
    } else {
        const gap = 12;
        const tile_w = 10 * m.row_height;
        const tile_h = icon_px + 2 * m.line_height;
        const fit_cols: usize = @intCast(@max(1, @divTrunc(r.w - 2 * gap + gap, tile_w + gap)));
        const cols = @min(fit_cols, 4, sites.len);
        const rows = (sites.len + cols - 1) / cols;
        const grid_w = @as(i32, @intCast(cols)) * (tile_w + gap) - gap;
        const grid_h = @as(i32, @intCast(rows)) * (tile_h + gap) - gap;
        const x0 = r.x + @divTrunc(r.w - grid_w, 2);
        const y0 = r.y + @max(gap, @divTrunc(r.h - grid_h, 3));
        const heading = "Most visited";
        u.text(u.theme.fonts.bold, x0, @max(r.y + 4, y0 - m.line_height - 8), pal.black, heading);
        for (sites, 0..) |i, k| {
            const e = h.entries.items[i];
            const t: Rect = .{
                .x = x0 + @as(i32, @intCast(k % cols)) * (tile_w + gap),
                .y = y0 + @as(i32, @intCast(k / cols)) * (tile_h + gap),
                .w = tile_w,
                .h = tile_h,
            };
            if (t.y > r.y + r.h) break;
            if (u.button(Id.of("start-site", i), t, "", .{})) chosen = e.uri;
            // Pushed in a pixel while pressed, as the face is.
            const d: i32 = @intFromBool(u.active == Id.of("start-site", i) and t.contains(u.pointer));
            var host = hostOf(e.uri);
            if (std.ascii.startsWithIgnoreCase(host, "www.")) host = host[4..];
            const ix = t.x + 8 + d;
            const iy = t.y + @divTrunc(t.h - icon_px, 2) + d;
            if (favicons.get(e.uri)) |img| {
                u.image(img, .{ .x = ix, .y = iy, .w = icon_px, .h = icon_px });
            } else if (host.len > 0 and u.painting()) {
                // Its host's first letter in a rounded square, for a site
                // without an icon.
                const cv = u.canvas();
                const corners = ui.look.Corners.save(cv, ix, iy, icon_px, icon_px);
                u.fill(.{ .x = ix, .y = iy, .w = icon_px, .h = icon_px }, pal.dark_gray);
                corners.round(cv, pal.dark_gray);
                const letter = [1]u8{std.ascii.toUpper(host[0])};
                const bf = letter_font;
                u.text(bf, ix + @divTrunc(icon_px - ui.textWidth(bf, &letter), 2), iy + @divTrunc(icon_px - @as(i32, @intCast(bf.height)), 2), pal.white, &letter);
            }
            const tx = ix + icon_px + 8;
            const tw = t.x + t.w - 8 - tx;
            const ty = t.y + @divTrunc(t.h - 2 * m.line_height, 2) + d;
            var buf: [256]u8 = undefined;
            u.text(f, tx, ty, pal.black, ui.fit(f, if (e.title.len > 0) e.title else host, tw, &buf));
            u.text(f, tx, ty + m.line_height, pal.dark_gray, ui.fit(f, host, tw, &buf));
        }
    }
    // Nothing under the page sees its input.
    if (u.event != .motion) u.event = .none;
    return chosen;
}
