//! WebKit's platform over WayStep's toolkit: the hooks behind
//! wpe_platform.c's classes. A `Platform` serves one toolkit window, and
//! each tab's WPEView is a `Page` in an embedded surface of it. Only the
//! page shown is mapped; the window's input over it is passed on to it.
//! A view WebKit puts in a toplevel itself, as it does the Web
//! Inspector's, is shown in a toolkit window of its own (`Window`).

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const client = toolkit.client;
const ui = toolkit.ui;

const gpa = std.heap.c_allocator;

/// The key a WPEView's Page is kept under, as its object data.
const page_key = "waystep-page";

pub const Platform = struct {
    disp: *client.Display,
    win: *client.Surface,
    hooks: c.WaystepWPEHooks,
    display: *c.WPEDisplay = undefined,
    screen: *c.WPEScreen = undefined,
    keymap: ?*c.WPEKeymap = null,
    /// The compositor's device, made the first time WebKit asks; null
    /// inside when it takes no dmabufs, so WebKit renders to memory.
    drm: ?*c.WPEDRMDevice = null,
    drm_known: bool = false,
    pages: std.ArrayList(*Page) = .empty,
    /// The page shown.
    active: ?*Page = null,
    /// A page shown over it, such as an add-on's pop-up, and where.
    popup: ?*Page = null,
    popup_rect: ui.Rect = .{},
    /// Pages shown over it below the pop-up, such as an add-on's page a
    /// web page frames (see `showOverlay`), bottom first.
    overlays: std.ArrayList(*Page) = .empty,
    /// The overlay that has the keyboard instead of the page shown.
    keyboard: ?*Page = null,
    /// Where pages go in the window, laid out, and the scale they render
    /// at.
    rect: ui.Rect = .{},
    scale: f64 = 0,
    /// The page that covers the screen, or will once the window does, as
    /// a video or a game does, and who is told when one begins or stops.
    full: ?*Page = null,
    full_changed: ?struct { ctx: *anyopaque, f: *const fn (ctx: *anyopaque) void } = null,
    /// What pages last put on the clipboard, while it is still there.
    copied: ?*const anyopaque = null,
    /// The windows WebKit opened, such as the Web Inspector's.
    windows: std.ArrayList(*Window) = .empty,

    /// Ties a new platform to `win`; `self` must stay where it is.
    pub fn init(self: *Platform, disp: *client.Display, win: *client.Surface) !void {
        self.* = .{
            .disp = disp,
            .win = win,
            .hooks = .{
                .ctx = self,
                .toplevel_created = toplevelCreated,
                .toplevel_resize = toplevelResize,
                .toplevel_set_title = toplevelSetTitle,
                .screen = getScreen,
                .drm_device = drmDevice,
                .buffer_formats = bufferFormats,
                .keymap = getKeymap,
                .render_buffer = renderBuffer,
                .set_cursor = setCursor,
                .view_toplevel_changed = viewToplevelChanged,
                .toplevel_set_fullscreen = toplevelSetFullscreen,
                .clipboard_read = clipboardRead,
                .clipboard_set = clipboardSet,
            },
        };
        self.screen = c.waystep_wpe_screen_new(1) orelse return error.NoScreen;
        self.display = c.waystep_wpe_display_new(&self.hooks) orelse return error.NoDisplay;
        // Views come without a toplevel: a `Page` gives a tab's view its
        // own, so a view WebKit puts in one itself is a window it opened.
        _ = c.wpe_settings_set_boolean(c.wpe_display_get_settings(self.display), c.WPE_SETTING_CREATE_VIEWS_WITH_A_TOPLEVEL, 0, c.WPE_SETTINGS_SOURCE_APPLICATION, null);
        // Pages' scrollbars stay shown, as the toolkit's scrollers do.
        _ = c.wpe_settings_set_boolean(c.wpe_display_get_settings(self.display), c.WPE_SETTING_OVERLAY_SCROLLBARS, 0, c.WPE_SETTINGS_SOURCE_APPLICATION, null);
        // WPE defaults to slight hinting. Unhinted outlines let Skia keep
        // fractional advances when the page is scaled to device pixels.
        _ = c.wpe_settings_set_byte(c.wpe_display_get_settings(self.display), c.WPE_SETTING_FONT_HINTING_STYLE, c.WPE_SETTINGS_HINTING_STYLE_NONE, c.WPE_SETTINGS_SOURCE_APPLICATION, null);
        var err: ?*c.GError = null;
        if (c.wpe_display_connect(self.display, &err) == 0) {
            if (err) |e| c.g_error_free(e);
            return error.ConnectFailed;
        }
        disp.selection_changed = .{ .ctx = self, .f = selectionChanged };
        selectionChanged(self);
    }

    /// Gives pages the desktop's font, a Pango name such as "Noto Sans
    /// 10", for their system-ui family. WebKit's web processes take it
    /// when they start, so it is set before any page loads.
    pub fn setFont(self: *Platform, pango: []const u8) void {
        const z = gpa.dupeSentinel(u8, pango, 0) catch return;
        defer gpa.free(z);
        _ = c.wpe_settings_set_string(c.wpe_display_get_settings(self.display), c.WPE_SETTING_FONT_NAME, z.ptr, c.WPE_SETTINGS_SOURCE_APPLICATION, null);
    }

    /// Puts pages at `r` of the window, laid out, at the window's scale,
    /// telling WebKit when either changed. Pages not shown are sized
    /// too, so they are ready when they are.
    pub fn place(self: *Platform, r: ui.Rect) void {
        if (self.active) |p| p.embed.place(r);
        const scale: f64 = self.win.scale();
        if (scale != self.scale) {
            self.scale = scale;
            c.wpe_screen_set_scale(self.screen, scale);
            for (self.pages.items) |p| if (p.toplevel) |t| c.wpe_toplevel_scale_changed(t, scale);
        }
        if (std.meta.eql(r, self.rect)) return;
        self.rect = r;
        if (r.w <= 0 or r.h <= 0) return;
        for (self.pages.items) |p| p.resize();
    }

    /// Shows `page` over the page shown at `r`, laid out, as a pop-up
    /// is: it renders at that size, and the input over it is its own.
    pub fn showPopup(self: *Platform, page: *Page, r: ui.Rect) void {
        const first = self.popup != page;
        self.popup = page;
        self.popup_rect = r;
        self.showOver(page, r);
        if (first) {
            if (self.keyboardPage()) |k| c.wpe_view_focus_out(k.view);
            c.wpe_view_focus_in(page.view);
        }
    }

    /// Shows `page`, a floating one (see `Page.floating`), over the page
    /// shown at `r`, laid out, below the pop-up: an add-on's page drawn
    /// where a web page frames it. The pointer over it is its own; the
    /// keyboard is once it is pressed or `giveKeyboard` gives it.
    pub fn showOverlay(self: *Platform, page: *Page, r: ui.Rect) void {
        if (r.w <= 0 or r.h <= 0) return self.hideOverlay(page);
        if (std.mem.indexOfScalar(*Page, self.overlays.items, page) == null) self.overlays.append(gpa, page) catch return;
        self.showOver(page, r);
    }

    /// Takes `page` off the page shown, if it is shown over it.
    pub fn hideOverlay(self: *Platform, page: *Page) void {
        const i = std.mem.indexOfScalar(*Page, self.overlays.items, page) orelse return;
        _ = self.overlays.orderedRemove(i);
        if (self.keyboard == page) self.giveKeyboard(null);
        page.leave();
        page.held = 0;
        page.keys = .empty;
        page.over = .{};
        page.embed.place(.{});
        Page.onFrame(page, 0);
    }

    /// Gives the keyboard to overlay `page`, or back to the page shown.
    pub fn giveKeyboard(self: *Platform, page: ?*Page) void {
        if (self.keyboard == page) return;
        if (page) |p| if (std.mem.indexOfScalar(*Page, self.overlays.items, p) == null) return;
        const had = self.keyboardPage();
        self.keyboard = page;
        if (!self.win.focused or self.popup != null) return;
        if (had) |h| c.wpe_view_focus_out(h.view);
        if (self.keyboardPage()) |k| c.wpe_view_focus_in(k.view);
    }

    /// The page keys go to, the pop-up aside: an overlay given it, else
    /// the page shown.
    fn keyboardPage(self: *const Platform) ?*Page {
        return self.keyboard orelse self.active;
    }

    /// Renders `page` at `r` and shows it there once it has drawn a
    /// frame that size (see `renderBuffer`), so a frame of another size
    /// is never stretched to fit.
    fn showOver(self: *Platform, page: *Page, r: ui.Rect) void {
        if (std.meta.eql(r, page.over)) return;
        const first = page.over.w <= 0;
        page.over = r;
        if (page.toplevel) |t| c.wpe_toplevel_resized(t, r.w, r.h);
        c.wpe_view_resized(page.view, r.w, r.h);
        if (page.shown) |b| if (self.fits(b, r)) {
            page.embed.place(r);
            if (first) if (c.wpe_buffer_get_user_data(b)) |data| page.embed.attach(@as(*Wrapped, @ptrCast(@alignCast(data))).wl);
        };
        if (first) c.wpe_view_map(page.view);
    }

    /// Whether buffer `b` is drawn for `r` of the window, at the scale
    /// pages render at, give or take rounding.
    fn fits(self: *const Platform, b: *c.WPEBuffer, r: ui.Rect) bool {
        const s = if (self.scale > 0) self.scale else 1;
        const dw = @as(f64, @floatFromInt(c.wpe_buffer_get_width(b))) - @as(f64, @floatFromInt(r.w)) * s;
        const dh = @as(f64, @floatFromInt(c.wpe_buffer_get_height(b))) - @as(f64, @floatFromInt(r.h)) * s;
        return @abs(dw) < 2 and @abs(dh) < 2;
    }

    /// Hides the pop-up; its page is the caller's to destroy.
    pub fn hidePopup(self: *Platform) void {
        const p = self.popup orelse return;
        p.leave();
        p.over = .{};
        p.embed.place(.{});
        self.popup = null;
        self.popup_rect = .{};
    }

    /// Runs `f` as if `p`, shown over the page, were the page shown,
    /// where it is.
    fn asPage(self: *Platform, p: *Page, comptime R: type, f: anytype, args: anytype) R {
        const a = self.active;
        const r = self.rect;
        self.active = p;
        self.rect = p.over;
        defer {
            self.active = a;
            self.rect = r;
        }
        return @call(.auto, f, .{self} ++ args);
    }

    /// The window's input, for the pop-up: false when it is not over
    /// it, or there is none.
    pub fn popupInput(self: *Platform, ev: client.Input) bool {
        const p = self.popup orelse return false;
        return self.asPage(p, bool, pageInput, .{ev});
    }

    pub fn popupPrecise(self: *Platform, ev: client.Precise) void {
        const p = self.popup orelse return;
        self.asPage(p, void, pagePrecise, .{ev});
    }

    pub fn popupCursor(self: *Platform) ?ui.Context.Cursor {
        const p = self.popup orelse return null;
        return self.asPage(p, ?ui.Context.Cursor, cursor, .{});
    }

    /// The overlay at (x, y) of the window, the one holding the pointer
    /// first, then the topmost.
    fn overlayAt(self: *const Platform, x: i32, y: i32) ?*Page {
        for (self.overlays.items) |p| if (p.held != 0) return p;
        var i = self.overlays.items.len;
        while (i > 0) {
            i -= 1;
            const p = self.overlays.items[i];
            const r = p.over;
            if (x >= r.x and y >= r.y and x < r.x + r.w and y < r.y + r.h) return p;
        }
        return null;
    }

    /// The window's input, for the overlays: true when one took it.
    fn overlayInput(self: *Platform, ev: client.Input) bool {
        if (self.overlays.items.len == 0 and self.keyboard == null) return false;
        switch (ev) {
            .motion => |m| {
                const over = self.overlayAt(m.x, m.y);
                for (self.overlays.items) |p| if (p != over) p.leave();
                const p = over orelse return false;
                // The page under it loses the pointer, as under a frame.
                if (self.active) |a| a.leave();
                return self.asPage(p, bool, pageInput, .{ev});
            },
            .press => |b| {
                const p = self.overlayAt(b.x, b.y) orelse {
                    // A press on the page takes the keyboard back.
                    self.giveKeyboard(null);
                    return false;
                };
                self.giveKeyboard(p);
                return self.asPage(p, bool, pageInput, .{ev});
            },
            .release => |r| {
                const p = self.overlayAt(r.x, r.y) orelse return false;
                return self.asPage(p, bool, pageInput, .{ev});
            },
            .scroll => |s| return self.overlayAt(s.x, s.y) != null,
            .key => {
                const p = self.keyboard orelse return false;
                return self.asPage(p, bool, pageInput, .{ev});
            },
            .leave => {
                for (self.overlays.items) |p| {
                    _ = self.asPage(p, bool, pageInput, .{ev});
                }
                return false;
            },
            .focus => return false,
        }
    }
    /// Whether (x, y) of the window is over the pop-up.
    pub fn overPopup(self: *const Platform, x: i32, y: i32) bool {
        const p = self.popup orelse return false;
        if (p.held != 0) return true;
        const r = self.popup_rect;
        return x >= r.x and y >= r.y and x < r.x + r.w and y < r.y + r.h;
    }

    /// A page that renders while never shown, such as an add-on's
    /// background page: mapped, so it runs as a visible page does.
    pub fn runHidden(_: *Platform, page: *Page) void {
        c.wpe_view_map(page.view);
    }

    /// Shows `page` instead of the page shown, or no page when null; the
    /// one hidden is unmapped, so WebKit stops drawing it.
    pub fn show(self: *Platform, page: ?*Page) void {
        if (self.active == page) return;
        if (self.active) |old| {
            old.leave();
            old.held = 0;
            old.embed.place(.{});
            // No frame callback comes for a hidden surface: WebKit would
            // wait for one before drawing the page again.
            Page.onFrame(old, 0);
            c.wpe_view_focus_out(old.view);
            c.wpe_view_unmap(old.view);
            old.keys = .empty;
        }
        self.active = page;
        const p = page orelse return;
        p.embed.place(self.rect);
        // Its last frame, until WebKit draws another.
        if (p.shown) |b| if (c.wpe_buffer_get_user_data(b)) |data| {
            if (self.rect.w > 0 and self.rect.h > 0) p.embed.attach(@as(*Wrapped, @ptrCast(@alignCast(data))).wl);
        };
        c.wpe_view_map(p.view);
    }

    /// The page shown gains or loses the keyboard.
    pub fn focus(self: *Platform, on: bool) void {
        self.tellStates();
        const p = self.keyboardPage() orelse return;
        if (on) c.wpe_view_focus_in(p.view) else c.wpe_view_focus_out(p.view);
    }

    /// Tells every page whether its window is active, and the one that
    /// covers the screen that it does.
    fn tellStates(self: *Platform) void {
        for (self.pages.items) |p| if (p.toplevel) |t| c.wpe_toplevel_state_changed(t, self.state(p == self.full));
    }

    fn state(self: *const Platform, full: bool) c.WPEToplevelState {
        return @as(c.WPEToplevelState, if (self.win.focused) c.WPE_TOPLEVEL_STATE_ACTIVE else 0) |
            @as(c.WPEToplevelState, if (full and self.win.fullscreen) c.WPE_TOPLEVEL_STATE_FULLSCREEN else 0);
    }

    /// The window began or stopped covering the screen: the page that
    /// asked for it is told, and one still covering it that it no longer
    /// does.
    pub fn fullscreened(self: *Platform) void {
        if (!self.win.fullscreen) return self.endFullscreen();
        self.tellStates();
    }

    /// Takes the page that covers the screen back to its place.
    pub fn endFullscreen(self: *Platform) void {
        if (self.full == null) return;
        self.full = null;
        // WebKit then has the page leave, which finds it has left.
        self.tellStates();
        if (self.full_changed) |h| h.f(h.ctx);
    }

    /// Whether the pointer at (x, y) of the window belongs to the page
    /// shown.
    pub fn owns(self: *const Platform, x: i32, y: i32) bool {
        const p = self.active orelse return false;
        if (p.held != 0) return true;
        const r = self.rect;
        return x >= r.x and y >= r.y and x < r.x + r.w and y < r.y + r.h;
    }

    /// The pointer's look the page under the pointer asks for, if it is
    /// over one.
    pub fn cursor(self: *const Platform) ?ui.Context.Cursor {
        for (self.overlays.items) |o| if (o.pointer_in) return o.cursor;
        const p = self.active orelse return null;
        return if (p.pointer_in) p.cursor else null;
    }

    // ---- input ----

    /// Passes the window's input on to the page shown, or to a page shown
    /// over it; returns false for input that is not theirs.
    pub fn input(self: *Platform, ev: client.Input) bool {
        if (self.overlayInput(ev)) return true;
        return self.pageInput(ev);
    }

    fn pageInput(self: *Platform, ev: client.Input) bool {
        const p = self.active orelse return false;
        const v = p.view;
        switch (ev) {
            .motion => |m| {
                if (!self.owns(m.x, m.y)) {
                    p.leave();
                    return false;
                }
                const x = self.px(m.x, self.rect.x);
                const y = self.px(m.y, self.rect.y);
                if (!p.pointer_in) {
                    p.pointer_in = true;
                    send(c.wpe_event_pointer_move_new(c.WPE_EVENT_POINTER_ENTER, v, c.WPE_INPUT_SOURCE_MOUSE, 0, p.modifiers(), x, y, 0, 0), v);
                }
                send(c.wpe_event_pointer_move_new(c.WPE_EVENT_POINTER_MOVE, v, c.WPE_INPUT_SOURCE_MOUSE, now(), p.modifiers(), x, y, 0, 0), v);
            },
            .leave => {
                // A pop-up took the pointer with buttons held, as the
                // page's own menus do: their releases go to it, so the
                // page is told they went up, or a link pressed stays
                // :active.
                for (1..6) |n| if (p.held & buttonMask(@intCast(n)) != 0) {
                    send(c.wpe_event_pointer_button_new(c.WPE_EVENT_POINTER_UP, v, c.WPE_INPUT_SOURCE_MOUSE, now(), p.modifiers(), @intCast(n), -1, -1, 0), v);
                };
                p.held = 0;
                p.leave();
                return false;
            },
            .press => |b| {
                if (!self.owns(b.x, b.y)) return false;
                const n = button(b.button);
                const x = self.px(b.x, self.rect.x);
                const y = self.px(b.y, self.rect.y);
                // Every event is stamped by one clock: releases and
                // motion carry no compositor time.
                const t = now();
                const count = c.wpe_view_compute_press_count(v, x, y, n, t);
                p.held |= buttonMask(n);
                send(c.wpe_event_pointer_button_new(c.WPE_EVENT_POINTER_DOWN, v, c.WPE_INPUT_SOURCE_MOUSE, t, p.modifiers(), n, x, y, count), v);
            },
            .release => |r| {
                if (!self.owns(r.x, r.y)) return false;
                const n = button(r.button);
                p.held &= ~buttonMask(n);
                send(c.wpe_event_pointer_button_new(c.WPE_EVENT_POINTER_UP, v, c.WPE_INPUT_SOURCE_MOUSE, now(), p.modifiers(), n, self.px(r.x, self.rect.x), self.px(r.y, self.rect.y), 0), v);
            },
            // The page scrolls by `Precise.axis` instead.
            .scroll => |s| return self.owns(s.x, s.y),
            .key => |k| {
                if (k.code < p.keys.capacity()) p.keys.set(k.code);
                send(c.wpe_event_keyboard_new(c.WPE_EVENT_KEYBOARD_KEY_DOWN, v, c.WPE_INPUT_SOURCE_KEYBOARD, now(), p.modifiers(), k.code + 8, k.sym), v);
            },
            .focus => |on| self.focus(on),
        }
        return true;
    }

    /// Key releases and exact scrolling, for the page shown or a page
    /// shown over it.
    pub fn precise(self: *Platform, ev: client.Precise) void {
        switch (ev) {
            .key_release => |k| if (self.keyboard) |p| if (k.code < p.keys.capacity() and p.keys.isSet(k.code)) {
                return self.asPage(p, void, pagePrecise, .{ev});
            },
            .axis => |a| if (self.overlayAt(a.x, a.y)) |p| return self.asPage(p, void, pagePrecise, .{ev}),
        }
        self.pagePrecise(ev);
    }

    fn pagePrecise(self: *Platform, ev: client.Precise) void {
        const p = self.active orelse return;
        const v = p.view;
        switch (ev) {
            .key_release => |k| if (k.code < p.keys.capacity() and p.keys.isSet(k.code)) {
                p.keys.unset(k.code);
                send(c.wpe_event_keyboard_new(c.WPE_EVENT_KEYBOARD_KEY_UP, v, c.WPE_INPUT_SOURCE_KEYBOARD, now(), p.modifiers(), k.code + 8, k.sym), v);
            },
            .axis => |a| {
                if (!self.owns(a.x, a.y)) return;
                const x = self.px(a.x, self.rect.x);
                const y = self.px(a.y, self.rect.y);
                const source: c.WPEInputSource = switch (a.source) {
                    .finger => c.WPE_INPUT_SOURCE_TOUCHPAD,
                    .continuous => c.WPE_INPUT_SOURCE_TRACKPOINT,
                    else => c.WPE_INPUT_SOURCE_MOUSE,
                };
                // WebKit takes deltas the other way round: positive
                // scrolls up and left, as WPE's own Wayland platform
                // sends them.
                const e = if (a.notches_x != 0 or a.notches_y != 0)
                    c.wpe_event_scroll_new(v, source, now(), p.modifiers(), @floatFromInt(-a.notches_x), @floatFromInt(-a.notches_y), 0, 0, x, y)
                else if (a.dx != 0 or a.dy != 0 or a.stop_x or a.stop_y)
                    c.wpe_event_scroll_new(v, source, now(), p.modifiers(), -a.dx, -a.dy, 1, @intFromBool(a.dx == 0 and a.dy == 0), x, y)
                else
                    return;
                send(e, v);
            },
        }
    }

    /// A window coordinate, laid out, on the page.
    fn px(_: *const Platform, v: i32, origin: i32) f64 {
        return @floatFromInt(v - origin);
    }

    // ---- the hooks ----

    fn of(ctx: ?*anyopaque) *Platform {
        return @ptrCast(@alignCast(ctx));
    }

    /// A new view's toplevel starts at the pages' size and scale.
    fn toplevelCreated(ctx: ?*anyopaque, toplevel: ?*c.WPEToplevel) callconv(.c) void {
        const self = of(ctx);
        const t = toplevel orelse return;
        if (self.scale > 0) c.wpe_toplevel_scale_changed(t, self.scale);
        if (self.rect.w > 0 and self.rect.h > 0) c.wpe_toplevel_resized(t, self.rect.w, self.rect.h);
        c.wpe_toplevel_state_changed(t, self.state(false));
    }

    /// Pages may not resize the window. A toplevel with no view yet is a
    /// window WebKit is opening, which takes the size it asks for.
    fn toplevelResize(_: ?*anyopaque, toplevel: ?*c.WPEToplevel, width: c_int, height: c_int) callconv(.c) c.gboolean {
        const t = toplevel orelse return 0;
        if (c.wpe_toplevel_get_n_views(t) > 0) return 0;
        c.wpe_toplevel_resized(t, width, height);
        return 1;
    }

    /// The browser's window is named after the tab shown, by the browser;
    /// a window WebKit opened takes the title it gives.
    fn toplevelSetTitle(ctx: ?*anyopaque, toplevel: ?*c.WPEToplevel, title: [*c]const u8) callconv(.c) void {
        const self = of(ctx);
        for (self.windows.items) |w| if (w.page.toplevel == toplevel) w.surface.setTitle(std.mem.span(title));
    }

    /// A view WebKit put in a toplevel, which no page holds, opens a
    /// window.
    fn viewToplevelChanged(ctx: ?*anyopaque, view: ?*c.WPEView) callconv(.c) void {
        const v = view orelse return;
        if (pageOf(v) != null or c.wpe_view_get_toplevel(v) == null) return;
        Window.open(of(ctx), v) catch |err| std.log.err("opening a window for WebKit: {t}", .{err});
    }

    /// The page shown may cover the screen; the browser hides the rest of
    /// its window (`full_changed`) and has it cover the screen if it does
    /// not yet.
    fn toplevelSetFullscreen(ctx: ?*anyopaque, toplevel: ?*c.WPEToplevel, on: c.gboolean) callconv(.c) c.gboolean {
        const self = of(ctx);
        const p = self.active orelse return 0;
        if (p.toplevel != toplevel) return 0;
        if ((on != 0) == (self.full == p)) return 1;
        if (on == 0) {
            self.endFullscreen();
            return 1;
        }
        self.full = p;
        if (self.full_changed) |h| h.f(h.ctx);
        self.tellStates();
        return 1;
    }

    // ---- the clipboard ----

    /// How long another program may take to send what a page pastes.
    const paste_ms = 1000;

    fn clipboardRead(ctx: ?*anyopaque, format: [*c]const u8) callconv(.c) ?*c.GBytes {
        const data = of(ctx).disp.readSelectionNow(std.mem.span(format), paste_ms) orelse return null;
        defer gpa.free(data);
        return c.g_bytes_new(data.ptr, data.len);
    }

    /// A page copied: the desktop's clipboard takes it in every format it
    /// comes in.
    fn clipboardSet(ctx: ?*anyopaque, formats: ?*c.GPtrArray, content: ?*c.WPEClipboardContent) callconv(.c) void {
        const self = of(ctx);
        const list = formats orelse return;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var items: std.ArrayList(client.PayloadItem) = .empty;
        for (0..list.*.len) |i| {
            const mime: [*:0]const u8 = @ptrCast(list.*.pdata[i]);
            const stream = c.g_memory_output_stream_new_resizable() orelse return;
            defer c.g_object_unref(stream);
            if (c.wpe_clipboard_content_serialize(content, mime, stream) == 0) continue;
            _ = c.g_output_stream_close(stream, null, null);
            const m: *c.GMemoryOutputStream = @ptrCast(stream);
            const n = c.g_memory_output_stream_get_data_size(m);
            const data = if (c.g_memory_output_stream_get_data(m)) |d| @as([*]const u8, @ptrCast(d))[0..n] else "";
            items.append(a, .{ .mime = std.mem.span(mime), .data = a.dupe(u8, data) catch return }) catch return;
        }
        if (items.items.len == 0) return;
        self.disp.setSelection(.{ .items = items.items });
        self.copied = self.disp.selection_source;
    }

    /// The desktop's clipboard changed: unless a page's own copy did it,
    /// pages read it from there.
    fn selectionChanged(ctx: *anyopaque) void {
        const self = of(ctx);
        const source: ?*const anyopaque = self.disp.selection_source;
        if (source != null and source == self.copied) return;
        self.copied = null;
        const types = self.disp.selectionTypes();
        var names: std.ArrayList([*c]const u8) = .empty;
        defer {
            for (names.items) |n| c.g_free(@ptrCast(@constCast(n)));
            names.deinit(gpa);
        }
        for (types) |t| names.append(gpa, c.g_strndup(t.ptr, t.len)) catch return;
        c.waystep_wpe_clipboard_foreign(c.waystep_wpe_display_clipboard(self.display), @ptrCast(names.items.ptr), names.items.len);
    }

    fn getScreen(ctx: ?*anyopaque) callconv(.c) ?*c.WPEScreen {
        return of(ctx).screen;
    }

    fn drmDevice(ctx: ?*anyopaque) callconv(.c) ?*c.WPEDRMDevice {
        const self = of(ctx);
        if (!self.drm_known) {
            self.drm_known = true;
            if (self.disp.dmabufFeedback()) |fb| self.drm = deviceOf(fb.main_device);
        }
        return self.drm;
    }

    /// The compositor's dmabuf formats, its preferred tranches first.
    fn bufferFormats(ctx: ?*anyopaque) callconv(.c) ?*c.WPEBufferFormats {
        const self = of(ctx);
        const fb = self.disp.dmabufFeedback() orelse return null;
        const main = drmDevice(ctx) orelse return null;
        const builder = c.wpe_buffer_formats_builder_new(main) orelse return null;
        for (fb.tranches) |t| {
            const dev = if (t.device == fb.main_device) null else deviceOf(t.device);
            defer if (dev) |d| c.wpe_drm_device_unref(d);
            c.wpe_buffer_formats_builder_append_group(builder, dev, if (t.scanout) c.WPE_BUFFER_FORMAT_USAGE_SCANOUT else c.WPE_BUFFER_FORMAT_USAGE_RENDERING);
            for (t.formats) |f| c.wpe_buffer_formats_builder_append_format(builder, f.fourcc, f.modifier);
        }
        return c.wpe_buffer_formats_builder_end(builder);
    }

    /// The toolkit's keymap, so WebKit reads keys as the compositor lays
    /// them out.
    fn getKeymap(ctx: ?*anyopaque) callconv(.c) ?*c.WPEKeymap {
        const self = of(ctx);
        if (self.keymap) |k| return k;
        const k = c.wpe_keymap_xkb_new() orelse return null;
        self.keymap = k;
        const xkb = self.disp.keymap orelse return k;
        const text = c.xkb_keymap_get_as_string(xkb, c.XKB_KEYMAP_FORMAT_TEXT_V1) orelse return k;
        defer c.free(text);
        const len = std.mem.len(text) + 1;
        const fd = c.memfd_create("waystep-browser-keymap", c.MFD_CLOEXEC);
        if (fd < 0) return k;
        if (c.write(fd, text, len) != len) {
            _ = c.close(fd);
            return k;
        }
        // It takes the descriptor and closes it.
        c.wpe_keymap_xkb_update(@ptrCast(k), c.XKB_KEYMAP_FORMAT_TEXT_V1, fd, @intCast(len));
        return k;
    }

    fn setCursor(_: ?*anyopaque, view: ?*c.WPEView, name: [*c]const u8) callconv(.c) void {
        const p = pageOf(view) orelse return;
        const pl = p.platform;
        p.cursor = cursorNamed(if (name) |n| std.mem.span(n) else "default");
        if ((pl.active == p or p.over.w > 0) and p.pointer_in) pl.win.setCursor(p.cursor);
    }

    fn renderBuffer(ctx: ?*anyopaque, view: ?*c.WPEView, buffer: ?*c.WPEBuffer, err: [*c][*c]c.GError) callconv(.c) c.gboolean {
        const self = of(ctx);
        const v = view orelse return 0;
        const b = buffer orelse return 0;
        const wl = self.wrap(v, b) orelse {
            c.g_set_error_literal(err, c.wpe_view_error_quark(), c.WPE_VIEW_ERROR_RENDER_FAILED, "Failed to render buffer: can't make a Wayland buffer for it");
            return 0;
        };
        const p = pageOf(v) orelse return 0;
        // A window WebKit opened shows its page itself, from its first
        // frame.
        const pl = p.platform;
        if (pl != self and pl.active == null) {
            pl.show(p);
            pl.focus(pl.win.focused);
        }
        const over = p.over.w > 0 and p.over.h > 0;
        // A frame drawn for a size a page shown over the page no longer
        // has is passed over: the one for its new size comes next.
        const stale = over and !pl.fits(b, p.over);
        if (stale or (!over and (pl.active != p or pl.rect.w <= 0 or pl.rect.h <= 0))) {
            // Hidden: WebKit may go on.
            c.wpe_view_buffer_rendered(v, b);
            c.wpe_view_buffer_released(v, b);
            return 1;
        }
        _ = c.g_object_ref(b);
        if (p.shown) |old| c.g_object_unref(old);
        p.shown = b;
        p.awaiting_frame = true;
        if (over) p.embed.place(p.over);
        p.embed.attach(wl);
        return 1;
    }

    // ---- showing frames ----

    /// A wl_buffer made for a WPEBuffer, kept on it as its user data.
    const Wrapped = struct {
        /// The view the buffer is for, until it is gone (a weak pointer).
        view: ?*c.WPEView,
        buffer: *c.WPEBuffer,
        wl: *c.struct_wl_buffer,
        /// A shared-memory copy's pixels, mapped.
        shm: []align(std.heap.page_size_min) u8 = &.{},

        fn destroy(data: ?*anyopaque) callconv(.c) void {
            const w: *Wrapped = @ptrCast(@alignCast(data));
            if (w.view) |v| c.g_object_remove_weak_pointer(@ptrCast(v), @ptrCast(&w.view));
            c.wl_buffer_destroy(w.wl);
            if (w.shm.len > 0) _ = c.munmap(w.shm.ptr, w.shm.len);
            gpa.destroy(w);
        }

        const listener: c.struct_wl_buffer_listener = .{ .release = onRelease };

        fn onRelease(data: ?*anyopaque, _: ?*c.struct_wl_buffer) callconv(.c) void {
            const w: *Wrapped = @ptrCast(@alignCast(data));
            const v = w.view orelse return;
            // A hidden page's last frame stays its own, to show again as
            // it is: WebKit draws nothing new for a page that did not
            // change. It is released once a frame replaces it.
            if (pageOf(v)) |p| if (p.shown == w.buffer and p.platform.active != p and p.over.w <= 0) return;
            c.wpe_view_buffer_released(v, w.buffer);
        }
    };

    /// `b`'s wl_buffer, made the first time it is shown; a shared-memory
    /// buffer's pixels are copied each time.
    fn wrap(self: *Platform, view: *c.WPEView, b: *c.WPEBuffer) ?*c.struct_wl_buffer {
        if (c.wpe_buffer_get_user_data(b)) |data| {
            const w: *Wrapped = @ptrCast(@alignCast(data));
            if (w.shm.len > 0) copyPixels(w.shm, b);
            return w.wl;
        }
        const width = c.wpe_buffer_get_width(b);
        const height = c.wpe_buffer_get_height(b);
        const w = gpa.create(Wrapped) catch return null;
        w.* = .{ .view = view, .buffer = b, .wl = undefined };
        if (isA(b, c.wpe_buffer_dma_buf_get_type())) {
            const d: *c.WPEBufferDMABuf = @ptrCast(b);
            var planes: [4]client.Dmabuf.Plane = undefined;
            const n = @min(c.wpe_buffer_dma_buf_get_n_planes(d), planes.len);
            for (planes[0..n], 0..) |*p, i| p.* = .{
                .fd = c.wpe_buffer_dma_buf_get_fd(d, @intCast(i)),
                .offset = c.wpe_buffer_dma_buf_get_offset(d, @intCast(i)),
                .stride = c.wpe_buffer_dma_buf_get_stride(d, @intCast(i)),
            };
            w.wl = self.disp.dmabufBuffer(width, height, c.wpe_buffer_dma_buf_get_format(d), c.wpe_buffer_dma_buf_get_modifier(d), planes[0..n]) orelse {
                gpa.destroy(w);
                return null;
            };
        } else if (isA(b, c.wpe_buffer_shm_get_type())) {
            const s: *c.WPEBufferSHM = @ptrCast(b);
            if (c.wpe_buffer_shm_get_format(s) != c.WPE_PIXEL_FORMAT_ARGB8888) {
                gpa.destroy(w);
                return null;
            }
            const stride: i32 = @intCast(c.wpe_buffer_shm_get_stride(s));
            const made = self.shmBuffer(width, height, stride) orelse {
                gpa.destroy(w);
                return null;
            };
            w.wl = made.wl;
            w.shm = made.data;
            copyPixels(w.shm, b);
        } else {
            gpa.destroy(w);
            return null;
        }
        c.g_object_add_weak_pointer(@ptrCast(view), @ptrCast(&w.view));
        _ = c.wl_buffer_add_listener(w.wl, &Wrapped.listener, w);
        c.wpe_buffer_set_user_data(b, w, Wrapped.destroy);
        return w.wl;
    }

    fn shmBuffer(self: *Platform, width: i32, height: i32, stride: i32) ?struct { wl: *c.struct_wl_buffer, data: []align(std.heap.page_size_min) u8 } {
        const size: usize = @intCast(stride * height);
        const fd = c.memfd_create("waystep-browser-page", c.MFD_CLOEXEC);
        if (fd < 0) return null;
        defer _ = c.close(fd);
        if (c.ftruncate(fd, @intCast(size)) != 0) return null;
        const p = c.mmap(null, size, c.PROT_READ | c.PROT_WRITE, c.MAP_SHARED, fd, 0);
        if (p == c.MAP_FAILED) return null;
        const data = @as([*]align(std.heap.page_size_min) u8, @ptrCast(@alignCast(p)))[0..size];
        const pool = c.wl_shm_create_pool(self.disp.shm.?, fd, @intCast(size)) orelse {
            _ = c.munmap(p, size);
            return null;
        };
        defer c.wl_shm_pool_destroy(pool);
        const wl = c.wl_shm_pool_create_buffer(pool, 0, width, height, stride, c.WL_SHM_FORMAT_ARGB8888) orelse {
            _ = c.munmap(p, size);
            return null;
        };
        return .{ .wl = wl, .data = data };
    }

    fn copyPixels(dst: []u8, b: *c.WPEBuffer) void {
        const bytes = c.wpe_buffer_shm_get_data(@ptrCast(b)) orelse return;
        var len: usize = 0;
        const src: [*]const u8 = @ptrCast(c.g_bytes_get_data(bytes, &len) orelse return);
        const n = @min(len, dst.len);
        @memcpy(dst[0..n], src[0..n]);
    }
};

/// One tab's WPEView, in an embedded surface of its own, hidden while
/// another tab is shown.
pub const Page = struct {
    platform: *Platform,
    view: *c.WPEView,
    toplevel: ?*c.WPEToplevel,
    embed: *client.Embedded,
    /// The buffer shown, told rendered at the next frame callback.
    shown: ?*c.WPEBuffer = null,
    awaiting_frame: bool = false,
    /// The pointer's look WebKit asked for, shown while over the page.
    cursor: ui.Context.Cursor = .default,
    pointer_in: bool = false,
    /// Where it shows over the page shown, as the pop-up or an overlay;
    /// empty when it does not.
    over: ui.Rect = .{},
    /// It shows over the page shown, at a size of its own, so it is not
    /// sized with the pages.
    floating: bool = false,
    /// Buttons held that were pressed on the page: it gets the pointer
    /// until they are let go.
    held: u32 = 0,
    /// The keys pressed on the page (by evdev code): it is told of their
    /// release, and of no other key's.
    keys: std.bit_set.StaticBitSet(768) = .empty,

    /// A page for `view`, hidden until `Platform.show`. A view not in a
    /// toplevel is put in one of its own.
    pub fn create(platform: *Platform, view: *c.WPEView) !*Page {
        const own = if (c.wpe_view_get_toplevel(view) == null) c.wpe_display_create_toplevel(platform.display, 1) orelse return error.NoToplevel else null;
        // The view holds it.
        defer if (own) |t| c.g_object_unref(t);
        const embed = try platform.win.embed();
        errdefer embed.destroy();
        const p = try gpa.create(Page);
        errdefer gpa.destroy(p);
        p.* = .{ .platform = platform, .view = view, .toplevel = c.wpe_view_get_toplevel(view), .embed = embed };
        try platform.pages.append(gpa, p);
        embed.frame = .{ .ctx = p, .f = onFrame };
        c.g_object_set_data(@ptrCast(view), page_key, p);
        // Joining it, once its page is known, as no window WebKit opened.
        if (own) |t| {
            c.wpe_view_set_toplevel(view, t);
            p.toplevel = t;
        }
        p.resize();
        // A view is mapped as it joins its toplevel.
        c.wpe_view_unmap(view);
        return p;
    }

    /// Hides the page and forgets it; the web view is the caller's to
    /// release.
    pub fn destroy(p: *Page) void {
        const pl = p.platform;
        if (pl.popup == p) pl.hidePopup();
        pl.hideOverlay(p);
        if (pl.full == p) pl.endFullscreen();
        if (pl.active == p) {
            p.leave();
            pl.active = null;
        }
        for (pl.pages.items, 0..) |x, i| if (x == p) {
            _ = pl.pages.orderedRemove(i);
            break;
        };
        c.g_object_set_data(@ptrCast(p.view), page_key, null);
        c.wpe_view_focus_out(p.view);
        c.wpe_view_unmap(p.view);
        p.embed.destroy();
        if (p.shown) |b| c.g_object_unref(b);
        gpa.destroy(p);
    }

    fn resize(p: *Page) void {
        if (p.floating) return;
        const r = p.platform.rect;
        if (r.w <= 0 or r.h <= 0) return;
        if (p.toplevel) |t| c.wpe_toplevel_resized(t, r.w, r.h);
        c.wpe_view_resized(p.view, r.w, r.h);
    }

    fn leave(p: *Page) void {
        if (!p.pointer_in) return;
        p.pointer_in = false;
        send(c.wpe_event_pointer_move_new(c.WPE_EVENT_POINTER_LEAVE, p.view, c.WPE_INPUT_SOURCE_MOUSE, 0, p.modifiers(), -1, -1, 0, 0), p.view);
    }

    fn modifiers(p: *const Page) c.WPEModifiers {
        const m = p.platform.disp.mods;
        var r: c.WPEModifiers = 0;
        if (m.shift) r |= c.WPE_MODIFIER_KEYBOARD_SHIFT;
        if (m.ctrl) r |= c.WPE_MODIFIER_KEYBOARD_CONTROL;
        if (m.alt) r |= c.WPE_MODIFIER_KEYBOARD_ALT;
        return r | p.held;
    }

    /// The compositor is ready for another frame: the one shown was.
    fn onFrame(ctx: *anyopaque, _: u32) void {
        const p: *Page = @ptrCast(@alignCast(ctx));
        if (!p.awaiting_frame) return;
        p.awaiting_frame = false;
        if (p.shown) |b| c.wpe_view_buffer_rendered(p.view, b);
    }
};

/// A window WebKit opened itself, such as the Web Inspector's: its view
/// fills a toolkit window of its own, which has the keyboard and pointer
/// as a tab's page has its part of the browser's window. It closes when
/// WebKit lets the view go; closing it tells WebKit to.
const Window = struct {
    owner: *Platform,
    surface: *client.Surface,
    /// The window's own, sharing the owner's WebKit display.
    platform: Platform,
    page: *Page,

    fn open(owner: *Platform, view: *c.WPEView) !void {
        var width: c_int = 0;
        var height: c_int = 0;
        c.wpe_toplevel_get_size(c.wpe_view_get_toplevel(view), &width, &height);
        const w = try gpa.create(Window);
        errdefer gpa.destroy(w);
        w.* = .{ .owner = owner, .surface = undefined, .platform = undefined, .page = undefined };
        // Named by WebKit once it is open.
        w.surface = try owner.disp.window(.{
            .ctx = w,
            .paint = paint,
            .input = input,
            .precise = precise,
            .close = close,
        }, "Web Inspector", "waystep-browser", if (width > 0) width else 800, if (height > 0) height else 600);
        errdefer w.surface.destroy();
        w.surface.setMinSize(320, 240);
        w.platform = .{ .disp = owner.disp, .win = w.surface, .hooks = owner.hooks, .display = owner.display, .screen = owner.screen };
        w.page = try Page.create(&w.platform, view);
        errdefer w.page.destroy();
        try owner.windows.append(gpa, w);
        c.g_object_weak_ref(@ptrCast(view), viewGone, w);
        // It renders out of sight until its first frame (see
        // `renderBuffer`), so the window is not black meanwhile.
        w.platform.runHidden(w.page);
    }

    /// WebKit let the view go, as it does closing the inspector.
    fn viewGone(data: ?*anyopaque, _: ?*c.GObject) callconv(.c) void {
        of(data.?).destroy();
    }

    fn destroy(w: *Window) void {
        const ws = &w.owner.windows;
        for (ws.items, 0..) |x, i| if (x == w) {
            _ = ws.swapRemove(i);
            break;
        };
        w.page.destroy();
        w.platform.pages.deinit(gpa);
        w.surface.destroy();
        gpa.destroy(w);
    }

    fn of(ctx: *anyopaque) *Window {
        return @ptrCast(@alignCast(ctx));
    }

    /// The page fills the window; until it has drawn, the window is
    /// white, as the inspector is.
    fn paint(ctx: *anyopaque, p: *ui.Paint) ?ui.Rect {
        const w = of(ctx);
        const r: ui.Rect = .{ .w = w.surface.width, .h = w.surface.height };
        w.platform.place(r);
        p.canvas().fill(r, ui.Color.gray(255));
        return null;
    }

    fn input(ctx: *anyopaque, ev: client.Input) void {
        const w = of(ctx);
        // The keys that toggle the inspector in the browser's window close
        // it from its own.
        if (ev == .key and !ev.key.mods.alt and (ev.key.sym == c.XKB_KEY_F12 or (ev.key.mods.ctrl and ev.key.sym == c.XKB_KEY_I)))
            return close(w);
        if (w.platform.input(ev)) if (w.platform.cursor()) |cur| w.surface.setCursor(cur);
    }

    fn precise(ctx: *anyopaque, ev: client.Precise) void {
        of(ctx).platform.precise(ev);
    }

    fn close(ctx: *anyopaque) void {
        const w = of(ctx);
        const owner = w.owner;
        c.wpe_view_closed(w.page.view);
        // WebKit kept the view: the window goes anyway.
        for (owner.windows.items) |x| if (x == w) {
            c.g_object_weak_unref(@ptrCast(w.page.view), viewGone, w);
            return w.destroy();
        };
    }
};

fn pageOf(view: ?*c.WPEView) ?*Page {
    const v = view orelse return null;
    return @ptrCast(@alignCast(c.g_object_get_data(@ptrCast(v), page_key)));
}

fn send(e: ?*c.WPEEvent, v: *c.WPEView) void {
    const ev = e orelse return;
    c.wpe_view_event(v, ev);
    c.wpe_event_unref(ev);
}

fn isA(obj: anytype, t: c.GType) bool {
    return c.g_type_check_instance_is_a(@ptrCast(obj), t) != 0;
}

/// Milliseconds on the monotonic clock, as Wayland's event times are.
fn now() u32 {
    return @truncate(@as(u64, @intCast(@divTrunc(c.g_get_monotonic_time(), 1000))));
}

/// A WPE button number for an evdev button code.
fn button(code: u32) u32 {
    return switch (code) {
        c.BTN_LEFT => c.WPE_BUTTON_PRIMARY,
        c.BTN_MIDDLE => c.WPE_BUTTON_MIDDLE,
        c.BTN_RIGHT => c.WPE_BUTTON_SECONDARY,
        else => code -% c.BTN_MOUSE +% 1,
    };
}

fn buttonMask(b: u32) u32 {
    return if (b >= 1 and b <= 5) @as(u32, c.WPE_MODIFIER_POINTER_BUTTON1) << @intCast(b - 1) else 0;
}

/// The DRM device for a dev_t, or null.
fn deviceOf(dev: u64) ?*c.WPEDRMDevice {
    var d: c.drmDevicePtr = null;
    if (c.drmGetDeviceFromDevId(@intCast(dev), 0, &d) != 0) return null;
    defer c.drmFreeDevice(&d);
    const has_primary = d.*.available_nodes & (1 << c.DRM_NODE_PRIMARY) != 0;
    const has_render = d.*.available_nodes & (1 << c.DRM_NODE_RENDER) != 0;
    if (!has_primary) return null;
    return c.wpe_drm_device_new(d.*.nodes[c.DRM_NODE_PRIMARY], if (has_render) d.*.nodes[c.DRM_NODE_RENDER] else null);
}

/// The toolkit's pointer shape for a CSS cursor name.
pub fn cursorNamed(name: []const u8) ui.Context.Cursor {
    for (std.enums.values(ui.Context.Cursor)) |cur| {
        if (std.mem.eql(u8, cur.name(), name)) return cur;
    }
    return .default;
}

test cursorNamed {
    try std.testing.expectEqual(ui.Context.Cursor.text, cursorNamed("text"));
    try std.testing.expectEqual(ui.Context.Cursor.col_resize, cursorNamed("col-resize"));
    try std.testing.expectEqual(ui.Context.Cursor.nwse_resize, cursorNamed("nwse-resize"));
    try std.testing.expectEqual(ui.Context.Cursor.none, cursorNamed("none"));
    try std.testing.expectEqual(ui.Context.Cursor.default, cursorNamed("url(x.png)"));
}

test button {
    try std.testing.expectEqual(@as(u32, 1), button(c.BTN_LEFT));
    try std.testing.expectEqual(@as(u32, 3), button(c.BTN_RIGHT));
    try std.testing.expectEqual(@as(u32, 2), button(c.BTN_MIDDLE));
}
