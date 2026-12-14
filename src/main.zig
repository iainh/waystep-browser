//! waystep-browser, phase 2: one web page in a WayStep toolkit window.
//! A toolbar with Back, Forward, Reload and an address field sits over
//! the page, which WebKit renders into an embedded surface below the
//! window (src/platform.zig).
//!
//!   waystep-browser [URL]
//!
//! Ctrl+L goes to the address field, Ctrl+Q or closing the window quits.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Id = ui.Id;
const Rect = ui.Rect;
const client = toolkit.client;
const Platform = @import("platform.zig").Platform;
const GLibLoop = @import("glib_loop.zig").GLibLoop;

const gpa = std.heap.c_allocator;

const default_uri = "https://wpewebkit.org";
const address_id = Id.of("address", 0);

const App = struct {
    disp: *client.Display,
    win: *client.Surface,
    ui: ui.Context,
    lib: *toolkit.font.Library,
    glib: GLibLoop = undefined,
    platform: Platform = undefined,
    web_view: *c.WebKitWebView = undefined,
    address: ui.TextField,

    fn toolbarHeight(app: *const App) i32 {
        return app.ui.theme.metrics.button_height + 8;
    }

    /// Lays out and handles the toolbar, and places the page under it.
    fn pass(app: *App) !void {
        const u = &app.ui;
        const w = app.win.width;
        const h = app.win.height;
        const bar = app.toolbarHeight();
        u.fill(.{ .x = 0, .y = 0, .w = w, .h = bar }, u.theme.palette.gray);
        const bh = u.theme.metrics.button_height;
        const y = @divTrunc(bar - bh, 2);
        var x: i32 = 4;
        const wv = app.web_view;
        inline for (.{ .{ "Back", 0 }, .{ "Forward", 1 }, .{ "Reload", 2 } }) |b| {
            const bw = u.buttonWidth(b[0], 60);
            const enabled = switch (b[1]) {
                0 => c.webkit_web_view_can_go_back(wv) != 0,
                1 => c.webkit_web_view_can_go_forward(wv) != 0,
                else => true,
            };
            if (u.button(Id.of(b[0], 0), .{ .x = x, .y = y, .w = bw, .h = bh }, b[0], .{ .enabled = enabled })) switch (b[1]) {
                0 => c.webkit_web_view_go_back(wv),
                1 => c.webkit_web_view_go_forward(wv),
                else => c.webkit_web_view_reload(wv),
            };
            x += bw + 4;
        }
        const fh = u.theme.metrics.field_height;
        const field: Rect = .{ .x = x, .y = @divTrunc(bar - fh, 2), .w = w - x - 4, .h = fh };
        if (try u.textField(address_id, &app.address, field, .{ .placeholder = "Address" }) == .submitted) {
            try app.load(app.address.text.items);
            u.focus = null;
        }
        app.platform.place(.{ .x = 0, .y = bar, .w = w, .h = h - bar });
    }

    fn load(app: *App, text: []const u8) !void {
        const t = std.mem.trim(u8, text, " \t");
        if (t.len == 0) return;
        const has_scheme = std.mem.indexOf(u8, t, "://") != null or std.mem.startsWith(u8, t, "about:") or std.mem.startsWith(u8, t, "data:");
        const uri = try std.fmt.allocPrintSentinel(gpa, "{s}{s}", .{ if (has_scheme) "" else "https://", t }, 0);
        defer gpa.free(uri);
        c.webkit_web_view_load_uri(app.web_view, uri.ptr);
    }

    /// Keys go to the page unless a toolbar control has the keyboard.
    fn pageHasKeyboard(app: *const App) bool {
        return app.ui.focus == null;
    }

    // ---- the window's callbacks ----

    fn paint(ctx: *anyopaque, p: *ui.Paint) ?Rect {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.ui.begin(.none, p.surface());
        app.pass() catch |e| std.log.err("drawing the window: {t}", .{e});
        app.ui.end();
        app.ui.changed = false;
        return null;
    }

    fn overlay(ctx: *anyopaque, p: *ui.Paint) ?Rect {
        const app: *App = @ptrCast(@alignCast(ctx));
        return app.ui.overlay(p.surface());
    }

    fn input(ctx: *anyopaque, ev: client.Input) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        const u = &app.ui;
        switch (ev) {
            .key => |k| {
                if (k.mods.ctrl and !k.mods.alt) switch (k.sym) {
                    c.XKB_KEY_q => return app.disp.quit(),
                    c.XKB_KEY_l => {
                        u.focus = address_id;
                        app.address.select(0, app.address.text.items.len);
                        app.win.redraw();
                        return;
                    },
                    else => {},
                };
                if (app.pageHasKeyboard()) {
                    _ = app.platform.input(ev);
                    return;
                }
            },
            .focus => |on| {
                app.platform.focus(on and app.pageHasKeyboard());
                return;
            },
            .press => |p| if (app.platform.owns(p.x, p.y)) {
                // A click on the page gives it the keyboard.
                if (u.focus != null) {
                    u.focus = null;
                    app.platform.focus(true);
                    app.win.redraw();
                }
                _ = app.platform.input(ev);
                return;
            },
            else => if (app.platform.input(ev)) {
                app.win.setCursor(app.platform.cursor);
                return;
            },
        }
        const had_focus = u.focus;
        const e: ui.Event = switch (ev) {
            .motion => |m| blk: {
                u.pointer = .{ .x = m.x, .y = m.y };
                break :blk .motion;
            },
            .leave => blk: {
                u.pointer = .{ .x = -1, .y = -1 };
                break :blk .motion;
            },
            .press => |p| .{ .press = .{ .button = p.button, .time = p.time } },
            .release => |r| .{ .release = r.button },
            .scroll => |s| .{ .scroll = s.steps },
            .key => |k| .{ .key = .{ .key = .fromKeysym(k.sym, k.utf8), .mods = k.mods } },
            .focus => unreachable,
        };
        u.begin(e, null);
        app.pass() catch |err| std.log.err("handling input: {t}", .{err});
        u.end();
        if (u.focus != had_focus) app.platform.focus(app.win.focused and app.pageHasKeyboard());
        if (u.changed or e != .motion) app.win.redraw();
        u.changed = false;
    }

    fn precise(ctx: *anyopaque, ev: client.Precise) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        if (ev == .key_release and !app.pageHasKeyboard()) return;
        app.platform.precise(ev);
    }

    fn onClose(ctx: *anyopaque) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.disp.quit();
    }

    // ---- the web view's signals ----

    fn onUri(wv: *c.WebKitWebView, _: *c.GParamSpec, app: *App) callconv(.c) void {
        if (app.ui.focus == address_id) return;
        const uri = c.webkit_web_view_get_uri(wv) orelse return;
        app.address.setText(gpa, std.mem.span(uri)) catch {};
        app.win.redraw();
    }

    fn onTitle(wv: *c.WebKitWebView, _: *c.GParamSpec, app: *App) callconv(.c) void {
        const title = c.webkit_web_view_get_title(wv);
        app.win.setTitle(if (title != null and title[0] != 0) std.mem.span(title) else "Web Browser");
    }

    /// Back and Forward change with the history.
    fn onLoadChanged(_: *c.WebKitWebView, _: c.WebKitLoadEvent, app: *App) callconv(.c) void {
        app.win.redraw();
    }
};

fn connect(instance: anytype, signal: [:0]const u8, handler: anytype, data: ?*anyopaque) void {
    _ = c.g_signal_connect_data(instance, signal.ptr, @ptrCast(handler), data, null, 0);
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const uri: []const u8 = if (args.len > 1) args[1] else default_uri;

    const app = try gpa.create(App);
    const home = init.environ_map.get("HOME") orelse "/";
    const cfg = toolkit.gtk_settings.fontConfig(gpa, init.io, init.environ_map, home) orelse ui.FontConfig{};
    const lib = try gpa.create(toolkit.font.Library);
    lib.* = try toolkit.font.Library.init(gpa, .{});
    const u = try ui.Context.init(gpa, lib, cfg);
    app.* = .{
        .disp = undefined,
        .win = undefined,
        .ui = u,
        .lib = lib,
        .address = ui.TextField.init(u.theme.fonts.normal, .{ .h = u.theme.metrics.field_height }),
    };
    app.disp = try client.Display.connect();
    app.win = try app.disp.window(.{
        .ctx = app,
        .paint = App.paint,
        .overlay = App.overlay,
        .ui = &app.ui,
        .input = App.input,
        .precise = App.precise,
        .close = App.onClose,
    }, "Web Browser", "waystep-browser", 1024, 768);
    app.win.setMinSize(320, 240);
    try app.glib.attach(app.disp);
    try app.platform.init(app.disp, app.win);

    app.web_view = @ptrCast(@alignCast(c.g_object_new(c.webkit_web_view_get_type(), "display", app.platform.display, @as(?*const u8, null)) orelse return error.NoWebView));
    app.platform.setView(c.webkit_web_view_get_wpe_view(app.web_view) orelse return error.NoWebView);
    connect(app.web_view, "notify::uri", &App.onUri, app);
    connect(app.web_view, "notify::title", &App.onTitle, app);
    connect(app.web_view, "load-changed", &App.onLoadChanged, app);
    try app.load(uri);
    app.disp.run();
}

test {
    _ = @import("platform.zig");
}
