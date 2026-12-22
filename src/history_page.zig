//! The history page, over the page shown: every page visited, latest
//! first, under a field that searches their titles and addresses. A
//! click opens a page, a middle click in a tab of its own, and Delete
//! forgets the one chosen.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Id = ui.Id;
const Rect = ui.Rect;
const history = @import("history.zig");
const History = history.History;
const Favicons = @import("favicons.zig").Favicons;
const Image = toolkit.raster.Image;

const gpa = std.heap.c_allocator;

pub const field_id = Id.of("history-search", 0);

const ranges = [_][]const u8{ "The last hour", "The last day", "The last week", "Everything" };
const seconds = [_]i64{ 3600, 86400, 7 * 86400 };

pub const Page = struct {
    field: ui.TextField,
    st: ui.Context.ListState = .{},
    /// The entries listed, for what is typed, and the history they are
    /// of (`History.changes`).
    found: []usize = &.{},
    changes: ?u32 = null,
    range: usize = 0,

    pub fn init(u: *const ui.Context) Page {
        return .{ .field = ui.TextField.init(u.theme.fonts.normal, .{ .h = u.theme.metrics.field_height }) };
    }

    pub fn deinit(p: *Page) void {
        p.field.deinit(gpa);
        gpa.free(p.found);
    }

    pub const Outcome = union(enum) {
        none,
        close,
        /// Entries of the history.
        open: usize,
        open_tab: usize,
    };

    fn refresh(p: *Page, h: *const History) void {
        const list = h.search(gpa, p.field.text.items) catch return;
        gpa.free(p.found);
        p.found = list;
        p.changes = h.changes;
        if (p.st.selected) |s| if (s >= list.len) {
            p.st.selected = if (list.len > 0) list.len - 1 else null;
        };
    }

    /// Draws and handles it over `r`, the page's place; `plain` is the
    /// icon of a page that has none.
    pub fn pass(p: *Page, u: *ui.Context, r: Rect, h: *History, icons: *Favicons, plain: ?*Image, now: i64) !Outcome {
        const pal = &u.theme.palette;
        const m = u.theme.metrics;
        const bh = m.button_height;
        u.cursor = .default;
        if (u.painting()) u.fill(r, pal.gray);
        var out: Outcome = .none;
        // The heading, the search field and Close.
        var x = r.x + 12;
        const y = r.y + 12;
        if (u.painting()) u.text(u.theme.fonts.bold, x, y + @divTrunc(bh - m.line_height, 2), pal.black, "History");
        x += ui.textWidth(u.theme.fonts.bold, "History") + 16;
        const close_w = u.buttonWidth("Close", 70);
        const right = r.x + r.w - 12 - close_w;
        if (u.button(Id.of("history-close", 0), .{ .x = right, .y = y, .w = close_w, .h = bh }, "Close", .{})) out = .close;
        // Delete in the list forgets the page chosen; the field has the
        // other keys.
        if (u.event == .key and u.focus != field_id) switch (u.event.key.key) {
            .delete => if (p.st.selected) |s| if (s < p.found.len) {
                h.forget(h.entries.items[p.found[s]].uri);
                u.event = .none;
                u.changed = true;
            },
            else => {},
        };
        const field: Rect = .{ .x = x, .y = y + @divTrunc(bh - m.field_height, 2), .w = @max(60, right - 12 - x), .h = m.field_height };
        switch (try u.textField(field_id, &p.field, field, .{ .placeholder = "Search the history" })) {
            .edited => {
                p.changes = null;
                p.st = .{};
            },
            .submitted => if (p.found.len > 0) {
                out = .{ .open = p.found[p.st.selected orelse 0] };
            },
            .none => {},
        }
        if (p.changes != h.changes) p.refresh(h);

        // Clear at the foot, the list between.
        const foot = r.y + r.h - 12 - bh;
        const pw = u.popUpWidth(&ranges, 100);
        _ = try u.popUp(Id.of("history-range", 0), .{ .x = r.x + 12, .y = foot, .w = pw, .h = bh }, &p.range, .{ .items = &ranges });
        const clear_w = u.buttonWidth("Clear", 70);
        if (u.button(Id.of("history-clear", 0), .{ .x = r.x + 12 + pw + 8, .y = foot, .w = clear_w, .h = bh }, "Clear", .{ .enabled = h.entries.items.len > 0 })) {
            if (p.range < seconds.len) h.clearSince(now - seconds[p.range]) else h.clear();
            p.refresh(h);
            u.changed = true;
        }
        const top = y + bh + 12;
        const box: Rect = .{ .x = r.x + 12, .y = top, .w = r.w - 24, .h = foot - 12 - top };
        const row_h = m.line_height + 8;
        // A middle click opens the row under it, chosen or not.
        const middle = u.event == .press and u.event.press.button == c.BTN_MIDDLE and box.contains(u.pointer);
        if (middle) u.event = .none;
        const rows: Rows = .{ .p = p, .h = h, .icons = icons, .plain = plain, .now = now };
        const res = u.list(Id.of("history", 0), box, p.found.len, &p.st, rows, .{ .row_height = row_h });
        if (p.found.len == 0 and u.painting()) {
            const s = if (h.entries.items.len == 0) "No pages visited" else "No pages found";
            const f = u.theme.fonts.normal;
            u.text(f, box.x + @divTrunc(box.w - ui.textWidth(f, s), 2), box.y + 24, pal.dark_gray, s);
        }
        if (middle) {
            const i = p.st.top + @as(usize, @intCast(@max(0, @divTrunc(u.pointer.y - box.y - 2, row_h))));
            if (i < p.found.len) out = .{ .open_tab = p.found[i] };
        }
        if (res.clicked) if (p.st.selected) |s| if (s < p.found.len) {
            out = .{ .open = p.found[s] };
        };
        if (u.event == .key) switch (u.event.key.key) {
            .escape => out = .close,
            .enter => if (p.st.selected) |s| if (s < p.found.len) {
                out = .{ .open = p.found[s] };
            },
            else => {},
        };
        // Nothing under the page sees its input.
        if (u.event != .motion) u.event = .none;
        return out;
    }

    const Rows = struct {
        p: *const Page,
        h: *const History,
        icons: *Favicons,
        plain: ?*Image,
        now: i64,

        /// The page's icon and title, its address in gray, and when it
        /// was visited at the right end.
        pub fn drawRow(d: @This(), u: *ui.Context, row: ui.Context.Row) void {
            const e = d.h.entries.items[d.p.found[row.index]];
            const f = u.theme.fonts.normal;
            const pal = &u.theme.palette;
            const r = row.rect;
            const ty = r.y + @divTrunc(r.h - @as(i32, @intCast(f.height)), 2);
            if (d.icons.get(e.uri) orelse d.plain) |img| u.image(img, .{ .x = r.x + 6, .y = r.y + @divTrunc(r.h - 16, 2), .w = 16, .h = 16 });
            var when_buf: [32]u8 = undefined;
            const when = whenText(e.last, d.now, &when_buf);
            const ww = ui.textWidth(f, when);
            u.text(f, r.x + r.w - 8 - ww, ty, pal.dark_gray, when);
            const x = r.x + 28;
            const room = r.x + r.w - 16 - ww - x;
            var buf: [256]u8 = undefined;
            const title = ui.fit(f, if (e.title.len > 0) e.title else e.uri, @divTrunc(room * 3, 5), &buf);
            u.text(f, x, ty, pal.black, title);
            if (e.title.len == 0) return;
            const tw = ui.textWidth(f, title) + 12;
            u.text(f, x + tw, ty, pal.dark_gray, ui.fit(f, history.bare(e.uri), room - tw, &buf));
        }
    };
};

/// When `t` was, as told at `now`: the time today, the day this week,
/// else the date.
fn whenText(t: i64, now: i64, buf: []u8) []const u8 {
    var then: c.struct_tm = undefined;
    var today: c.struct_tm = undefined;
    const tt: c.time_t = @intCast(t);
    const nn: c.time_t = @intCast(now);
    if (c.localtime_r(&tt, &then) == null or c.localtime_r(&nn, &today) == null) return "";
    const format: [*:0]const u8 = if (then.tm_year == today.tm_year and then.tm_yday == today.tm_yday)
        "%H:%M"
    else if (t <= now and now - t < 6 * 86400) "%a %H:%M" else "%Y-%m-%d";
    return buf[0..c.strftime(buf.ptr, buf.len, format, &then)];
}
