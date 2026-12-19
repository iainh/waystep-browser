//! The Settings window: a window of its own beside the browser's, with
//! a list of sections down its left side (General, Search, Privacy and,
//! but in a private window, Add-ons) and the one chosen beside it. Each
//! change is kept as it is made. Escape or Ctrl+W closes it and Ctrl+Q
//! quits. In a private window it shows the settings but changes none.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const client = toolkit.client;
const Id = ui.Id;
const Rect = ui.Rect;
const main = @import("main.zig");
const App = main.App;
const settings = @import("settings.zig");
const addons_page = @import("addons_page.zig");
const downloads = @import("downloads.zig");
const icons = @import("icons.zig");
const clipboard = @import("clipboard.zig");

const gpa = std.heap.c_allocator;

pub const Section = enum { general, search, privacy, addons };
const titles = [_][]const u8{ "General", "Search", "Privacy", "Add-ons" };
const section_icons = [_]icons.Name{ .@"preferences-system", .@"system-search", .@"preferences-system-privacy", .@"package-x-generic" };

const side_w = 150;

pub const Window = struct {
    app: *App,
    win: *client.Surface,
    ui: ui.Context,
    section: Section,
    page: settings.Page,
    addons: addons_page.Page,
    /// The text field a paste is on its way to.
    paste_into: ?Id = null,

    /// Opens it at `section`.
    pub fn open(app: *App, section: Section) !*Window {
        const w = try gpa.create(Window);
        errdefer gpa.destroy(w);
        w.* = .{
            .app = app,
            .win = undefined,
            .ui = try ui.Context.init(gpa, app.lib, app.font_cfg),
            .section = section,
            .page = undefined,
            .addons = undefined,
        };
        errdefer w.ui.deinit();
        w.page = try settings.Page.init(gpa, &w.ui, &app.settings);
        errdefer w.page.deinit(gpa);
        w.addons = try addons_page.Page.init(gpa, &w.ui);
        errdefer w.addons.deinit(gpa);
        if (section == .addons and app.addons == null) w.section = .general;
        w.win = try app.disp.window(.{
            .ctx = w,
            .paint = paint,
            .overlay = overlay,
            .ui = &w.ui,
            .input = input,
            .close = close,
        }, "Browser Settings", "waystep-browser", 700, 520);
        w.win.setMinSize(560, 420);
        // Placed over the browser's window, as its dialog.
        w.win.setParent(app.win);
        return w;
    }

    /// Shows `section` and brings the window forward.
    pub fn raise(w: *Window, section: Section) void {
        w.show(section);
        w.app.disp.activate(w.win);
    }

    fn show(w: *Window, section: Section) void {
        if (section == .addons and w.app.addons == null) return;
        w.section = section;
        w.app.settings_section = section;
        w.ui.focus = null;
        w.win.redraw();
    }

    pub fn redraw(w: *Window) void {
        w.win.redraw();
    }

    fn pass(w: *Window) !void {
        const u = &w.ui;
        const app = w.app;
        const pal = &u.theme.palette;
        const f = u.theme.fonts.normal;
        // Each section's icon before its title.
        const ip: i32 = @intCast(app.section_icons.px);
        const lh = @max(u.theme.metrics.line_height, ip) + 10;
        // The sections, down the left side.
        const side: Rect = .{ .w = side_w, .h = w.win.height };
        u.fill(side, pal.white);
        u.fill(.{ .x = side.w - 1, .h = side.h, .w = 1 }, pal.outline);
        const n: usize = if (app.addons != null) titles.len else titles.len - 1;
        for (titles[0..n], 0..) |t, i| {
            const row: Rect = .{ .x = 0, .y = 8 + @as(i32, @intCast(i)) * lh, .w = side.w - 1, .h = lh };
            if (@intFromEnum(w.section) == i) u.fill(row, pal.menu_highlight);
            var tx = row.x + 14;
            if (app.section_icons.get(section_icons[i], true)) |img| {
                u.image(img, .{ .x = tx, .y = row.y + @divTrunc(lh - ip, 2), .w = ip, .h = ip });
                tx += ip + 8;
            }
            u.text(f, tx, row.y + @divTrunc(lh - @as(i32, @intCast(f.height)), 2), pal.black, t);
            if (u.event == .press and row.contains(u.pointer)) {
                w.show(@enumFromInt(i));
                u.event = .none;
            }
        }
        const area: Rect = .{ .x = side.w, .w = w.win.width - side.w, .h = w.win.height };
        switch (w.section) {
            .addons => {
                const e = app.addons orelse return;
                const out = try w.addons.pass(u, area, e, app.updates, app.pending_install, &app.settings.update_addons);
                if (out == .close) return app.disp.closeLater(w.win);
                app.addonsOutcome(&w.addons, out);
            },
            else => |s| {
                const def = downloads.defaultDir();
                defer if (def) |d| gpa.free(d);
                const sec: settings.Section = switch (s) {
                    .general => .general,
                    .search => .search,
                    else => .privacy,
                };
                const out = try w.page.pass(u, area, sec, &app.settings, def orelse "", app.private);
                if (out == .close) return app.disp.closeLater(w.win);
                app.settingsOutcome(&w.page, out);
            },
        }
    }

    fn paint(ctx: *anyopaque, p: *ui.Paint) ?Rect {
        const w: *Window = @ptrCast(@alignCast(ctx));
        w.ui.begin(.none, p.surface());
        w.pass() catch |err| std.log.err("drawing the settings: {t}", .{err});
        w.ui.end();
        w.ui.changed = false;
        return null;
    }

    fn overlay(ctx: *anyopaque, p: *ui.Paint) ?Rect {
        const w: *Window = @ptrCast(@alignCast(ctx));
        return w.ui.overlay(p.surface());
    }

    fn input(ctx: *anyopaque, ev: client.Input) void {
        const w: *Window = @ptrCast(@alignCast(ctx));
        const u = &w.ui;
        if (ev == .key and ev.key.mods.ctrl and !ev.key.mods.shift) switch (ev.key.sym) {
            c.XKB_KEY_q => return w.app.disp.quit(),
            c.XKB_KEY_w => return w.app.disp.closeLater(w.win),
            else => {},
        };
        if (ev == .key) if (clipboard.op(ev.key.sym, ev.key.mods)) |o| if (w.focusedField() != null) return w.clipboardOp(o);
        const e = client.uiEvent(u, ev) orelse return w.win.redraw();
        u.begin(e, null);
        w.pass() catch |err| std.log.err("handling input in the settings: {t}", .{err});
        u.end();
        w.win.redrawAfter(u, e);
    }

    /// The text field with the keyboard, if any.
    fn focusedField(w: *Window) ?*ui.TextField {
        const f = w.ui.focus orelse return null;
        if (f == settings.home_id) return &w.page.home;
        if (f == settings.folder_id) return &w.page.folder;
        if (f == addons_page.path_id) return &w.addons.path;
        return null;
    }

    /// Does `o` in the text field with the keyboard. In a private window
    /// the settings' fields only copy, as they change nothing.
    fn clipboardOp(w: *Window, o: clipboard.Op) void {
        const id = w.ui.focus orelse return;
        const t = w.focusedField() orelse return;
        if (o != .copy and w.app.private and id != addons_page.path_id) return;
        switch (o) {
            .copy, .cut => if (clipboard.copy(w.app.disp, t, o == .cut)) w.edited(id),
            .paste, .paste_go => {
                w.paste_into = id;
                clipboard.read(w.app.disp, w.app, onPaste);
            },
        }
    }

    /// Does what an edit of field `id` does, after a cut or a paste: the
    /// home page is kept at once; the download folder, as when typed, on
    /// Return or when it loses the keyboard.
    fn edited(w: *Window, id: Id) void {
        if (id == settings.home_id) {
            w.page.homeEdited(&w.app.settings);
            w.app.settingsOutcome(&w.page, .changed);
        }
        w.win.redraw();
    }

    /// The window may have closed by the time the text arrives, so this
    /// finds it again through the browser.
    fn onPaste(ctx: ?*anyopaque, data: []const u8) void {
        const app: *App = @ptrCast(@alignCast(ctx.?));
        const w = app.settings_window orelse return;
        const id = w.paste_into orelse return;
        w.paste_into = null;
        if (data.len == 0 or w.ui.focus != id) return;
        const t = w.focusedField() orelse return;
        t.paste(gpa, data) catch return;
        w.edited(id);
    }

    fn close(ctx: *anyopaque) void {
        const w: *Window = @ptrCast(@alignCast(ctx));
        const app = w.app;
        // An install not answered is not made.
        if (app.pending_install) |st| st.discard();
        app.pending_install = null;
        w.win.destroy();
        w.page.deinit(gpa);
        w.addons.deinit(gpa);
        w.ui.deinit();
        gpa.destroy(w);
        app.settings_window = null;
    }
};
