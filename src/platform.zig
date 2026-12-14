//! WebKit's platform over WayStep's toolkit: the hooks behind
//! wpe_platform.c's classes. One `Platform` shows one WPEView in an
//! embedded surface of one toolkit window, and passes the window's input
//! over the page on to it.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const client = toolkit.client;
const ui = toolkit.ui;

const gpa = std.heap.c_allocator;
const log = std.log.scoped(.platform);

pub const Platform = struct {
    disp: *client.Display,
    win: *client.Surface,
    page: *client.Embedded,
    hooks: c.WaystepWPEHooks,
    display: *c.WPEDisplay = undefined,
    screen: *c.WPEScreen = undefined,
    keymap: ?*c.WPEKeymap = null,
    /// The compositor's device, made the first time WebKit asks; null
    /// inside when it takes no dmabufs, so WebKit renders to memory.
    drm: ?*c.WPEDRMDevice = null,
    drm_known: bool = false,
    toplevel: ?*c.WPEToplevel = null,
    view: ?*c.WPEView = null,
    /// The buffer shown, told rendered at the next frame callback.
    shown: ?*c.WPEBuffer = null,
    awaiting_frame: bool = false,
    /// The page's place in the window, laid out, and the scale it renders at.
    rect: ui.Rect = .{},
    scale: f64 = 0,
    /// The pointer's look WebKit asked for, shown while over the page.
    cursor: ui.Context.Cursor = .default,
    pointer_in: bool = false,
    /// Buttons held that were pressed on the page: it gets the pointer
    /// until they are let go.
    held: u32 = 0,

    /// Ties a new platform to `win`; `self` must stay where it is.
    pub fn init(self: *Platform, disp: *client.Display, win: *client.Surface) !void {
        self.* = .{
            .disp = disp,
            .win = win,
            .page = try win.embed(),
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
            },
        };
        self.page.frame = .{ .ctx = self, .f = onFrame };
        self.screen = c.waystep_wpe_screen_new(1) orelse return error.NoScreen;
        self.display = c.waystep_wpe_display_new(&self.hooks) orelse return error.NoDisplay;
        var err: ?*c.GError = null;
        if (c.wpe_display_connect(self.display, &err) == 0) {
            if (err) |e| c.g_error_free(e);
            return error.ConnectFailed;
        }
    }

    /// Shows `view`, the web view's, sized to the page's place.
    pub fn setView(self: *Platform, view: *c.WPEView) void {
        self.view = view;
        if (self.rect.w > 0 and self.rect.h > 0) c.wpe_view_resized(view, self.rect.w, self.rect.h);
        if (self.win.focused) c.wpe_view_focus_in(view);
    }

    /// Puts the page at `r` of the window, laid out, at the window's
    /// scale, telling WebKit when either changed.
    pub fn place(self: *Platform, r: ui.Rect) void {
        self.page.place(r);
        const scale: f64 = self.win.scale();
        if (scale != self.scale) {
            self.scale = scale;
            c.wpe_screen_set_scale(self.screen, scale);
            if (self.toplevel) |t| c.wpe_toplevel_scale_changed(t, scale);
        }
        if (std.meta.eql(r, self.rect)) return;
        self.rect = r;
        if (r.w <= 0 or r.h <= 0) return;
        if (self.toplevel) |t| c.wpe_toplevel_resized(t, r.w, r.h);
        if (self.view) |v| c.wpe_view_resized(v, r.w, r.h);
    }

    /// The window gained or lost the keyboard.
    pub fn focus(self: *Platform, on: bool) void {
        if (self.toplevel) |t| c.wpe_toplevel_state_changed(t, if (on) c.WPE_TOPLEVEL_STATE_ACTIVE else 0);
        const v = self.view orelse return;
        if (on) c.wpe_view_focus_in(v) else c.wpe_view_focus_out(v);
    }

    /// Whether the pointer at (x, y) of the window belongs to the page.
    pub fn owns(self: *const Platform, x: i32, y: i32) bool {
        if (self.held != 0) return true;
        const r = self.rect;
        return x >= r.x and y >= r.y and x < r.x + r.w and y < r.y + r.h;
    }

    // ---- input ----

    /// Passes the window's input on to the page; returns false for input
    /// that is not the page's.
    pub fn input(self: *Platform, ev: client.Input) bool {
        const v = self.view orelse return false;
        const mods = self.modifiers();
        switch (ev) {
            .motion => |m| {
                if (!self.owns(m.x, m.y)) {
                    self.leave();
                    return false;
                }
                const x = self.px(m.x, self.rect.x);
                const y = self.px(m.y, self.rect.y);
                if (!self.pointer_in) {
                    self.pointer_in = true;
                    send(c.wpe_event_pointer_move_new(c.WPE_EVENT_POINTER_ENTER, v, c.WPE_INPUT_SOURCE_MOUSE, 0, mods, x, y, 0, 0), v);
                }
                send(c.wpe_event_pointer_move_new(c.WPE_EVENT_POINTER_MOVE, v, c.WPE_INPUT_SOURCE_MOUSE, now(), mods, x, y, 0, 0), v);
            },
            .leave => {
                self.held = 0;
                self.leave();
                return false;
            },
            .press => |p| {
                if (!self.owns(p.x, p.y)) return false;
                const b = button(p.button);
                const x = self.px(p.x, self.rect.x);
                const y = self.px(p.y, self.rect.y);
                // Every event is stamped by one clock: releases and
                // motion carry no compositor time.
                const t = now();
                const count = c.wpe_view_compute_press_count(v, x, y, b, t);
                self.held |= buttonMask(b);
                send(c.wpe_event_pointer_button_new(c.WPE_EVENT_POINTER_DOWN, v, c.WPE_INPUT_SOURCE_MOUSE, t, self.modifiers(), b, x, y, count), v);
            },
            .release => |r| {
                if (!self.owns(r.x, r.y)) return false;
                const b = button(r.button);
                self.held &= ~buttonMask(b);
                send(c.wpe_event_pointer_button_new(c.WPE_EVENT_POINTER_UP, v, c.WPE_INPUT_SOURCE_MOUSE, now(), self.modifiers(), b, self.px(r.x, self.rect.x), self.px(r.y, self.rect.y), 0), v);
            },
            // The page scrolls by `Precise.axis` instead.
            .scroll => |s| return self.owns(s.x, s.y),
            .key => |k| send(c.wpe_event_keyboard_new(c.WPE_EVENT_KEYBOARD_KEY_DOWN, v, c.WPE_INPUT_SOURCE_KEYBOARD, now(), mods, k.code + 8, k.sym), v),
            .focus => |on| self.focus(on),
        }
        return true;
    }

    /// Key releases and exact scrolling, for the page.
    pub fn precise(self: *Platform, ev: client.Precise) void {
        const v = self.view orelse return;
        switch (ev) {
            .key_release => |k| send(c.wpe_event_keyboard_new(c.WPE_EVENT_KEYBOARD_KEY_UP, v, c.WPE_INPUT_SOURCE_KEYBOARD, now(), self.modifiers(), k.code + 8, k.sym), v),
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
                    c.wpe_event_scroll_new(v, source, now(), self.modifiers(), @floatFromInt(-a.notches_x), @floatFromInt(-a.notches_y), 0, 0, x, y)
                else if (a.dx != 0 or a.dy != 0 or a.stop_x or a.stop_y)
                    c.wpe_event_scroll_new(v, source, now(), self.modifiers(), -a.dx, -a.dy, 1, @intFromBool(a.dx == 0 and a.dy == 0), x, y)
                else
                    return;
                send(e, v);
            },
        }
    }

    fn leave(self: *Platform) void {
        if (!self.pointer_in) return;
        self.pointer_in = false;
        const v = self.view orelse return;
        send(c.wpe_event_pointer_move_new(c.WPE_EVENT_POINTER_LEAVE, v, c.WPE_INPUT_SOURCE_MOUSE, 0, self.modifiers(), -1, -1, 0, 0), v);
    }

    fn modifiers(self: *const Platform) c.WPEModifiers {
        const m = self.disp.mods;
        var r: c.WPEModifiers = 0;
        if (m.shift) r |= c.WPE_MODIFIER_KEYBOARD_SHIFT;
        if (m.ctrl) r |= c.WPE_MODIFIER_KEYBOARD_CONTROL;
        if (m.alt) r |= c.WPE_MODIFIER_KEYBOARD_ALT;
        return r | self.held;
    }

    /// A window coordinate, laid out, on the page.
    fn px(_: *const Platform, v: i32, origin: i32) f64 {
        return @floatFromInt(v - origin);
    }

    // ---- the hooks ----

    fn of(ctx: ?*anyopaque) *Platform {
        return @ptrCast(@alignCast(ctx));
    }

    fn toplevelCreated(ctx: ?*anyopaque, toplevel: ?*c.WPEToplevel) callconv(.c) void {
        const self = of(ctx);
        const t = toplevel orelse return;
        self.toplevel = t;
        if (self.scale > 0) c.wpe_toplevel_scale_changed(t, self.scale);
        if (self.rect.w > 0 and self.rect.h > 0) c.wpe_toplevel_resized(t, self.rect.w, self.rect.h);
        c.wpe_toplevel_state_changed(t, if (self.win.focused) c.WPE_TOPLEVEL_STATE_ACTIVE else 0);
    }

    /// Pages may not resize the window.
    fn toplevelResize(_: ?*anyopaque, _: ?*c.WPEToplevel, _: c_int, _: c_int) callconv(.c) c.gboolean {
        return 0;
    }

    fn toplevelSetTitle(ctx: ?*anyopaque, _: ?*c.WPEToplevel, title: [*c]const u8) callconv(.c) void {
        if (title) |t| of(ctx).win.setTitle(std.mem.span(t));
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

    fn setCursor(ctx: ?*anyopaque, _: ?*c.WPEView, name: [*c]const u8) callconv(.c) void {
        const self = of(ctx);
        self.cursor = cursorNamed(if (name) |n| std.mem.span(n) else "default");
        if (self.pointer_in) self.win.setCursor(self.cursor);
    }

    // ---- showing frames ----

    /// A wl_buffer made for a WPEBuffer, kept on it as its user data.
    const Wrapped = struct {
        platform: *Platform,
        buffer: *c.WPEBuffer,
        wl: *c.struct_wl_buffer,
        /// A shared-memory copy's pixels, mapped.
        shm: []align(std.heap.page_size_min) u8 = &.{},

        fn destroy(data: ?*anyopaque) callconv(.c) void {
            const w: *Wrapped = @ptrCast(@alignCast(data));
            c.wl_buffer_destroy(w.wl);
            if (w.shm.len > 0) _ = c.munmap(w.shm.ptr, w.shm.len);
            gpa.destroy(w);
        }

        const listener: c.struct_wl_buffer_listener = .{ .release = onRelease };

        fn onRelease(data: ?*anyopaque, _: ?*c.struct_wl_buffer) callconv(.c) void {
            const w: *Wrapped = @ptrCast(@alignCast(data));
            if (w.platform.view) |v| c.wpe_view_buffer_released(v, w.buffer);
        }
    };

    fn renderBuffer(ctx: ?*anyopaque, view: ?*c.WPEView, buffer: ?*c.WPEBuffer, err: [*c][*c]c.GError) callconv(.c) c.gboolean {
        const self = of(ctx);
        const v = view orelse return 0;
        const b = buffer orelse return 0;
        const wl = self.wrap(b) orelse {
            c.g_set_error_literal(err, c.wpe_view_error_quark(), c.WPE_VIEW_ERROR_RENDER_FAILED, "Failed to render buffer: can't make a Wayland buffer for it");
            return 0;
        };
        if (self.rect.w <= 0 or self.rect.h <= 0) {
            // Hidden: WebKit may go on.
            c.wpe_view_buffer_rendered(v, b);
            c.wpe_view_buffer_released(v, b);
            return 1;
        }
        _ = c.g_object_ref(b);
        if (self.shown) |old| c.g_object_unref(old);
        self.shown = b;
        self.awaiting_frame = true;
        self.page.attach(wl);
        return 1;
    }

    /// `b`'s wl_buffer, made the first time it is shown; a shared-memory
    /// buffer's pixels are copied each time.
    fn wrap(self: *Platform, b: *c.WPEBuffer) ?*c.struct_wl_buffer {
        if (c.wpe_buffer_get_user_data(b)) |data| {
            const w: *Wrapped = @ptrCast(@alignCast(data));
            if (w.shm.len > 0) copyPixels(w.shm, b);
            return w.wl;
        }
        const width = c.wpe_buffer_get_width(b);
        const height = c.wpe_buffer_get_height(b);
        const w = gpa.create(Wrapped) catch return null;
        w.* = .{ .platform = self, .buffer = b, .wl = undefined };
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

    /// The compositor is ready for another frame: the one shown was.
    fn onFrame(ctx: *anyopaque, _: u32) void {
        const self: *Platform = @ptrCast(@alignCast(ctx));
        if (!self.awaiting_frame) return;
        self.awaiting_frame = false;
        const v = self.view orelse return;
        if (self.shown) |b| c.wpe_view_buffer_rendered(v, b);
    }
};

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
    try std.testing.expectEqual(ui.Context.Cursor.default, cursorNamed("none"));
}

test button {
    try std.testing.expectEqual(@as(u32, 1), button(c.BTN_LEFT));
    try std.testing.expectEqual(@as(u32, 3), button(c.BTN_RIGHT));
    try std.testing.expectEqual(@as(u32, 2), button(c.BTN_MIDDLE));
}
