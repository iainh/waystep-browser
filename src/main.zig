//! waystep-browser, phase 0: one web page in a window, on WPE WebKit's
//! built-in Wayland platform. It proves WPE WebKit renders under WayStep
//! before the browser moves onto WayStep's toolkit.
//!
//!   waystep-browser [URL]
//!
//! Ctrl+Q or closing the window quits.

const std = @import("std");
const c = @import("c");

const default_uri = "https://wpewebkit.org";

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const uri: [:0]const u8 = if (args.len > 1) args[1] else default_uri;

    const loop = c.g_main_loop_new(null, 0) orelse return error.NoMainLoop;
    defer c.g_main_loop_unref(loop);

    const web_view: *c.WebKitWebView = @ptrCast(@alignCast(c.g_object_new(c.webkit_web_view_get_type(), @as(?*const u8, null)) orelse return error.NoWebView));
    defer c.g_object_unref(web_view);

    const view = c.webkit_web_view_get_wpe_view(web_view);
    connect(view, "closed", &onClosed, loop);
    connect(view, "event", &onEvent, loop);
    connect(web_view, "notify::title", &onTitle, null);

    c.webkit_web_view_load_uri(web_view, uri.ptr);
    c.g_main_loop_run(loop);
}

fn connect(instance: anytype, signal: [:0]const u8, handler: anytype, data: ?*anyopaque) void {
    _ = c.g_signal_connect_data(instance, signal.ptr, @ptrCast(handler), data, null, 0);
}

fn onClosed(_: *c.WPEView, loop: *c.GMainLoop) callconv(.c) void {
    c.g_main_loop_quit(loop);
}

fn onEvent(_: *c.WPEView, event: *c.WPEEvent, loop: *c.GMainLoop) callconv(.c) c.gboolean {
    if (c.wpe_event_get_event_type(event) == c.WPE_EVENT_KEYBOARD_KEY_DOWN and
        c.wpe_event_get_modifiers(event) & c.WPE_MODIFIER_KEYBOARD_CONTROL != 0 and
        c.wpe_event_keyboard_get_keyval(event) == c.WPE_KEY_q)
    {
        c.g_main_loop_quit(loop);
        return 1;
    }
    return 0;
}

/// Names the window after the page.
fn onTitle(web_view: *c.WebKitWebView, _: *c.GParamSpec, _: ?*anyopaque) callconv(.c) void {
    const toplevel = c.wpe_view_get_toplevel(c.webkit_web_view_get_wpe_view(web_view)) orelse return;
    c.wpe_toplevel_set_title(toplevel, c.webkit_web_view_get_title(web_view));
}
