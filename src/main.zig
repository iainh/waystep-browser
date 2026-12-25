//! waystep-browser: web pages in tabs in a WayStep toolkit window. A row
//! of tabs and a toolbar with Back, Forward, Reload (Stop while a page
//! loads), an address field with a bookmark star and the app menu, which
//! F10 also opens and which holds Bookmarks and History, with icons
//! from the icon theme (src/icons.zig),
//! sit over the page shown, which WebKit renders into a surface below
//! the window (src/platform.zig). The address field completes from the
//! pages visited (src/history.zig). A page's context menu and <select>
//! options are toolkit menus (src/menu.zig); its alert, confirm and
//! prompt dialogs are drawn over it (src/script_dialog.zig), as is the
//! dialog that edits a bookmark (src/bookmark_editor.zig). Find in
//! page and the downloads (src/downloads.zig) have bars along the foot.
//! A tab whose page crashed offers to reload it (src/crash_page.zig).
//! One that cannot be loaded says why (src/load_error.zig). Sites ask
//! for what they need the user's word for in a bar over the page
//! (src/notice.zig, src/permissions.zig), and for a name and password in
//! a dialog (src/auth_dialog.zig). Files are chosen, notifications sent
//! and a second start handed over through D-Bus (src/desktop.zig).
//! A blank tab shows the sites visited most (src/start_page.zig), and
//! the history page every one (src/history_page.zig).
//! The Settings window (src/settings_window.zig) sets session restore,
//! the home page, the search engine, the zoom level pages open at,
//! text-only zoom, JavaScript and the download folder (src/settings.zig),
//! and manages the add-ons (src/addons_page.zig). With Kagi as the
//! search engine, a Session Link signs pages into it, the address field
//! lists its suggestions, and the menus summarize and translate pages,
//! links and the words selected with it (src/kagi.zig). What another browser
//! running saves to the settings reaches this one too.
//!
//!   waystep-browser [--new-window] [--private] [URL...]
//!
//! Ctrl+T opens a tab, Ctrl+W closes one, Ctrl+Shift+T opens it again,
//! Ctrl+Tab and Ctrl+Page Down go to the next, Ctrl+Shift+Tab and
//! Ctrl+Page Up to the one before, and Ctrl+1 to Ctrl+9 to one by its
//! place. Alt+Left and Alt+Right go back and forward, Ctrl+R and F5
//! reload. Ctrl+L goes to the address field, Ctrl+D bookmarks the page (the
//! app menu's Bookmarks lists them, src/bookmarks.zig), Ctrl+F finds in it, Ctrl+=,
//! Ctrl+- and Ctrl+0 zoom, Ctrl+, opens the Settings window, and Ctrl+Q or
//! closing the window quits.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Id = ui.Id;
const Rect = ui.Rect;
const client = toolkit.client;
const platform_mod = @import("platform.zig");
const Platform = platform_mod.Platform;
const Page = platform_mod.Page;
const GLibLoop = @import("glib_loop.zig").GLibLoop;
const url = @import("url.zig");
const history_mod = @import("history.zig");
const History = history_mod.History;
const menu = toolkit.menu;
const script_dialog = @import("script_dialog.zig");
const ScriptDialog = script_dialog.ScriptDialog;
const Downloads = @import("downloads.zig").Downloads;
const Bookmarks = @import("bookmarks.zig").Bookmarks;
const Bookmark = @import("bookmarks.zig").Bookmark;
const crash_page = @import("crash_page.zig");
const start_page = @import("start_page.zig");
const icons = @import("icons.zig");
const bookmark_editor = @import("bookmark_editor.zig");
const Favicons = @import("favicons.zig").Favicons;
const session = @import("session.zig");
const discard = @import("discard.zig");
const desktop = @import("desktop.zig");
const permissions = @import("permissions.zig");
const LoadError = @import("load_error.zig").LoadError;
const auth_dialog = @import("auth_dialog.zig");
const AuthDialog = auth_dialog.AuthDialog;
const history_page = @import("history_page.zig");
const settings = @import("settings.zig");
const addons = @import("addons.zig");
const blocker_mod = @import("blocker.zig");
const address_bar = @import("address_bar.zig");
const addons_page = @import("addons_page.zig");
const addon_updates = @import("addon_updates.zig");
const settings_window = @import("settings_window.zig");
const kagi = @import("kagi.zig");

const gpa = std.heap.c_allocator;

const address_id = Id.of("address", 0);
/// The tabs over the page, which holds the toolbar and, in a well under
/// it, the web view.
const page_tabs: ui.tabs.Options = .{ .inset = 4, .new_button = true, .asks = true };
/// How many closed tabs Ctrl+Shift+T can open again.
const max_closed = 20;
/// How long a tab's microphone or camera stays on it after the page
/// stops recording, so even a moment's recording is seen.
const capture_linger_us = 3 * std.time.us_per_s;
/// How many pages the History menu lists.
const max_history_menu = 15;
/// The Bookmarks menu's Edit This Bookmark entry, past any 1 + i.
const edit_page = 1 << 28;
/// The History menu's Downloads and Show All History entries.
const show_downloads = edit_page + 1;
const show_history = edit_page + 3;
/// The Bookmarks menu's New Folder entry.
const new_folder = edit_page + 2;
/// The app menu's Bookmarks and History submenus: their menus' entries,
/// moved up into ranges of their own, past the app menu's own.
const app_bookmarks = 1 << 29;
const app_history = 2 << 29;
/// The app menu's History entry, whose submenu Ctrl+H opens.
const app_menu_history = 5;
/// The app menu's own entries.
const AppAction = enum(usize) { new_tab, new_window, private_window, fullscreen, downloads, addons, settings, zoom_in, zoom_out, zoom_reset, save, find, source, kagi_summarize, kagi_translate, quit, bar_always, bar_start_page, bar_never };
/// The entries of a bookmark's or folder's menu on the bookmarks toolbar.
const BookmarkAction = enum(usize) { open, open_tab, edit, left, right, new_folder, delete };

/// A folder on the bookmarks bar a drag is held over, and its button.
const Spring = struct { e: usize, under: Rect };
/// How long a drag is held over a folder before it opens.
const spring_ms = 500;
/// The entries of a tab's menu, and of the strip's after them.
const TabAction = enum(usize) { new_tab, reload, duplicate, pin, mute, close, close_others, close_right, reopen };
/// How many pages the Back and Forward buttons' menus list.
const max_steps = 15;
const AddressAction = enum(usize) { cut, copy, paste, paste_go, delete, select_all };
const find_id = Id.of("find", 0);
/// The most matches find in page counts.
const max_matches = 1000;
const zoom_steps = settings.zoom_steps;

/// The zoom level after `level`, one step up or down, held at the ends.
fn zoomStep(level: f64, up: bool) f64 {
    if (up) {
        for (zoom_steps) |z| if (z > level + 0.001) return z;
        return zoom_steps[zoom_steps.len - 1];
    }
    var i = zoom_steps.len;
    while (i > 0) {
        i -= 1;
        if (zoom_steps[i] < level - 0.001) return zoom_steps[i];
    }
    return zoom_steps[0];
}

/// A page that shows `data`, the source of the page at `uri`, as text.
fn sourcePage(a: std.mem.Allocator, uri: []const u8, data: []const u8) ![:0]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "<!doctype html><meta charset=utf-8><title>Source of ");
    try escapeHtml(a, &out, uri);
    try out.appendSlice(a, "</title><pre style=\"white-space:pre-wrap;overflow-wrap:anywhere;margin:8px;font:13px monospace\">");
    try escapeHtml(a, &out, data);
    try out.appendSlice(a, "</pre>");
    return out.toOwnedSliceSentinel(a, 0);
}

fn escapeHtml(a: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |ch| switch (ch) {
        '&' => try out.appendSlice(a, "&amp;"),
        '<' => try out.appendSlice(a, "&lt;"),
        '>' => try out.appendSlice(a, "&gt;"),
        0 => {},
        else => try out.append(a, ch),
    };
}

test sourcePage {
    const s = try sourcePage(std.testing.allocator, "https://a.org/?x=<1>", "<p>a &amp; b</p></pre><script>");
    defer std.testing.allocator.free(s);
    try std.testing.expect(std.mem.indexOf(u8, s, "<title>Source of https://a.org/?x=&lt;1&gt;</title>") != null);
    try std.testing.expect(std.mem.endsWith(u8, s, "&lt;p&gt;a &amp;amp; b&lt;/p&gt;&lt;/pre&gt;&lt;script&gt;</pre>"));
}

test zoomStep {
    try std.testing.expectEqual(@as(f64, 1.1), zoomStep(1, true));
    try std.testing.expectEqual(@as(f64, 0.9), zoomStep(1, false));
    // Between steps: to the next one either way.
    try std.testing.expectEqual(@as(f64, 1.2), zoomStep(1.15, true));
    try std.testing.expectEqual(@as(f64, 1.1), zoomStep(1.15, false));
    try std.testing.expectEqual(@as(f64, 3), zoomStep(3, true));
    try std.testing.expectEqual(@as(f64, 0.3), zoomStep(0.3, false));
}

/// The find bar, along the foot of the window.
const Find = struct {
    open: bool = false,
    field: ui.TextField,
    /// What the last search of the page shown came to.
    result: union(enum) { none, found: u32, not_found } = .none,
};

const Step = enum { fresh, next, previous };

/// What a page asks for, in a bar over it until the user answers.
const Ask = struct {
    what: union(enum) {
        permission: struct { request: *c.WebKitPermissionRequest, kinds: [2]permissions.Kind, n: usize },
        /// To open an address in another program.
        open: struct { uri: [:0]u8, program: []u8 },
    },
    /// Whose page it is.
    origin: [:0]u8,

    /// Answers it and lets it go.
    fn finish(a: Ask, yes: bool) void {
        switch (a.what) {
            .permission => |p| {
                if (yes) c.webkit_permission_request_allow(p.request) else c.webkit_permission_request_deny(p.request);
                c.g_object_unref(p.request);
            },
            .open => |o| {
                if (yes) {
                    var err: ?*c.GError = null;
                    if (c.g_app_info_launch_default_for_uri(o.uri.ptr, null, &err) == 0) if (err) |e| {
                        std.log.err("opening {s}: {s}", .{ o.uri, std.mem.span(e.message) });
                        c.g_error_free(e);
                    };
                }
                gpa.free(o.uri);
                gpa.free(o.program);
            },
        }
        gpa.free(a.origin);
    }
};

/// A page's notification on the desktop.
const WebNote = struct {
    note: *c.WebKitNotification,
    tab: i32,
    /// The notification service's id for it, 0 until it says.
    id: u32 = 0,
    serial: u32,
};

/// A tab closed, to open again as it was.
const Closed = struct { tab: session.Tab, index: usize, arena: std.heap.ArenaAllocator };

/// One web page in the window.
pub const Tab = struct {
    app: *App,
    web_view: *c.WebKitWebView,
    page: *Page,
    /// Its id for add-ons, the same for its life.
    id: i32 = 0,
    /// The add-ons' hold on it.
    view: ?*addons.View = null,
    /// The page's alert, confirm or prompt waiting for an answer.
    dialog: ?*ScriptDialog = null,
    /// Why the page's web process ended, until the page loads again,
    /// and the address and title it had: WebKit forgets them.
    crashed: ?struct {
        reason: c.WebKitWebProcessTerminationReason,
        uri: []u8,
        title: []u8,
    } = null,
    /// Why the page did not load, until another does. An empty page is in
    /// its place in the tab's history (`alternate` while that loads).
    failed: ?LoadError = null,
    alternate: bool = false,
    /// The name and password a server asks for.
    auth: ?*AuthDialog = null,
    /// The name last given to one.
    auth_name: []u8 = &.{},
    /// What the page asks for, the first in the bar over it.
    asks: std.ArrayList(Ask) = .empty,
    /// Kept small before the other tabs.
    pinned: bool = false,
    /// A tab from last time not shown yet: it loads once it is.
    asleep: ?struct { tab: session.Tab, arena: std.heap.ArenaAllocator } = null,
    /// Opened blank by the browser, not by a page, so it shows the start
    /// page while it has no address.
    start: bool = false,
    /// When it was last shown, in GLib's monotonic microseconds, while
    /// another tab is; null while it shows.
    hidden_since: ?i64 = null,
    /// When it last stopped playing sound.
    quiet_since: ?i64 = null,
    /// Its title or icon changed while it was hidden, as a mail page's
    /// count of unread messages does: it works for the user out of sight.
    changed_hidden: bool = false,
    /// When its page finished loading; null while it loads.
    loaded_at: ?i64 = null,
    /// It shares its web process with another view: one it opened, or
    /// one that opened it. Ending that process for it would end the
    /// other's too.
    shares_process: bool = false,
    /// Its page is being asked whether the user typed into it, before it
    /// is unloaded, and when it last answered yes: it is asked again only
    /// a while later.
    unloading: bool = false,
    edited_at: ?i64 = null,
    /// Whether the page records from the microphone and the camera, by
    /// `Device`, and when it last stopped, as their marks on its tab
    /// linger for `capture_linger_us` after; and the timer that takes the
    /// marks away.
    capture: [2]struct { on: bool = false, stopped: ?i64 = null } = .{ .{}, .{} },
    linger_timer: c_uint = 0,

    /// Whether it shows the start page (src/start_page.zig).
    fn showsStart(t: *const Tab) bool {
        return t.start and t.crashed == null and t.failed == null and t.uri().len == 0;
    }

    /// Whether the page is kept from input: it waits for its dialog's
    /// answer, or it is not there.
    fn blocked(t: *const Tab) bool {
        return t.dialog != null or t.auth != null or t.crashed != null or t.failed != null;
    }

    /// Another page loads in place of the one that failed to.
    fn forgetFailure(t: *Tab) void {
        if (t.failed) |e| e.deinit();
        t.failed = null;
    }

    fn forgetAuth(t: *Tab) void {
        const a = t.auth orelse return;
        t.auth = null;
        _ = c.g_signal_handlers_disconnect_matched(a.request, c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, t);
        a.destroy();
    }

    fn denyAsks(t: *Tab) void {
        for (t.asks.items) |a| a.finish(false);
        t.asks.clearRetainingCapacity();
    }

    /// Whether the page makes sound, or would if it were not muted.
    pub fn sound(t: *const Tab) @FieldType(ui.tabs.Mark, "sound") {
        if (c.webkit_web_view_get_is_muted(t.web_view) != 0) return .muted;
        return if (c.webkit_web_view_is_playing_audio(t.web_view) != 0) .playing else .none;
    }

    pub const Device = enum { microphone, camera };

    /// Whether the page records from `d`, muted or not, now.
    fn records(t: *const Tab, d: Device) bool {
        return switch (d) {
            .microphone => c.webkit_web_view_get_microphone_capture_state(t.web_view),
            .camera => c.webkit_web_view_get_camera_capture_state(t.web_view),
        } != c.WEBKIT_MEDIA_CAPTURE_STATE_NONE;
    }

    /// Whether its tab shows `d`: while the page records from it, and for
    /// a moment after, so even a moment's recording is seen.
    pub fn marks(t: *const Tab, d: Device, now: i64) bool {
        const k = t.capture[@intFromEnum(d)];
        if (k.on) return true;
        return if (k.stopped) |s| now - s < capture_linger_us else false;
    }

    /// Its title or icon changed: while it is hidden, and a while after
    /// its page loaded (when its icon may still be coming), the page did
    /// so for the user to see from another tab.
    fn changedHidden(t: *Tab) void {
        const loaded = t.loaded_at orelse return;
        if (t.hidden_since != null and c.g_get_monotonic_time() - loaded > discard.settle_us) t.changed_hidden = true;
    }

    /// Takes the marks away when the first of those lingering should go.
    fn armLinger(t: *Tab, now: i64) void {
        if (t.linger_timer != 0) _ = c.g_source_remove(t.linger_timer);
        t.linger_timer = 0;
        var next: ?i64 = null;
        for (t.capture) |k| if (!k.on) if (k.stopped) |s| if (s + capture_linger_us > now) {
            next = @min(next orelse s + capture_linger_us, s + capture_linger_us);
        };
        const at = next orelse return;
        t.linger_timer = c.g_timeout_add(@intCast(@divTrunc(at - now + 999, 1000)), &onLinger, t);
    }

    fn onLinger(data: ?*anyopaque) callconv(.c) c.gboolean {
        const t: *Tab = @ptrCast(@alignCast(data.?));
        t.linger_timer = 0;
        t.armLinger(c.g_get_monotonic_time());
        t.app.win.redraw();
        return 0;
    }

    /// The page's origin, such as "https://example.org"; the caller frees
    /// it. Null for a page that has none.
    fn origin(t: *const Tab) ?[:0]u8 {
        return originOf(t.uri());
    }

    /// What opens the tab again as it is, in `a`.
    fn saved(t: *const Tab, a: std.mem.Allocator) !session.Tab {
        if (t.asleep) |s| return .{ .uri = try a.dupeSentinel(u8, s.tab.uri, 0), .title = try a.dupe(u8, s.tab.title), .state = try a.dupe(u8, s.tab.state), .pinned = t.pinned };
        var out: session.Tab = .{ .uri = try a.dupeSentinel(u8, t.uri(), 0), .title = try a.dupe(u8, t.title()), .pinned = t.pinned };
        const st = c.webkit_web_view_get_session_state(t.web_view) orelse return out;
        defer c.webkit_web_view_session_state_unref(st);
        const bytes = c.webkit_web_view_session_state_serialize(st) orelse return out;
        defer c.g_bytes_unref(bytes);
        var n: usize = 0;
        const data = c.g_bytes_get_data(bytes, &n);
        if (data != null) out.state = try a.dupe(u8, @as([*]const u8, @ptrCast(data))[0..n]);
        return out;
    }

    /// The page is loading again, in a new process.
    fn recovered(t: *Tab) void {
        const k = t.crashed orelse return;
        t.crashed = null;
        gpa.free(k.uri);
        gpa.free(k.title);
    }

    /// What its tab and the window are called.
    pub fn title(t: *const Tab) []const u8 {
        if (t.crashed) |k| return k.title;
        if (t.failed) |e| return e.title;
        if (t.asleep) |s| return if (s.tab.title.len > 0) s.tab.title else s.tab.uri;
        const s = c.webkit_web_view_get_title(t.web_view);
        if (s != null and s[0] != 0) return std.mem.span(s);
        const u = c.webkit_web_view_get_uri(t.web_view);
        if (u != null and u[0] != 0 and !std.mem.eql(u8, std.mem.span(u), "about:blank")) return std.mem.span(u);
        return "New Tab";
    }

    /// Whether its page came over TLS from a server the browser trusts
    /// without being told to.
    fn trusted(t: *const Tab) bool {
        if (t.failed) |e| return e.certificate == null;
        if (t.asleep != null) return true;
        var errors: c.GTlsCertificateFlags = 0;
        return c.webkit_web_view_get_tls_info(t.web_view, null, &errors) == 0 or errors == 0;
    }

    /// Its address as the field shows it: empty for a blank page.
    pub fn uri(t: *const Tab) []const u8 {
        if (t.crashed) |k| return k.uri;
        if (t.failed) |e| return e.uri;
        if (t.asleep) |s| return s.tab.uri;
        const u = c.webkit_web_view_get_uri(t.web_view);
        if (u == null or std.mem.eql(u8, std.mem.span(u), "about:blank")) return "";
        return std.mem.span(u);
    }
};

pub const App = struct {
    disp: *client.Display,
    win: *client.Surface,
    ui: ui.Context,
    lib: *toolkit.font.Library,
    glib: GLibLoop = undefined,
    platform: Platform = undefined,
    tabs: std.ArrayList(*Tab) = .empty,
    current: usize = 0,
    /// The tabs closed, the last at the end.
    closed: std.ArrayList(Closed) = .empty,
    /// The file the open tabs are kept in as they change, but in a
    /// private window or one beside the browser's first, and the timer
    /// that writes it soon.
    session_path: ?[:0]const u8 = null,
    session_timer: c_uint = 0,
    /// What the user said sites may do.
    permissions: permissions.Permissions,
    /// Whether the answer to what a page asks is kept.
    remember: bool = true,
    /// The pages' notifications on the desktop.
    notes: std.ArrayList(WebNote) = .empty,
    note_serial: u32 = 0,
    /// What lets the window come forward for a click on a notification.
    note_token: ?[:0]u8 = null,
    /// A line said over the page for a while.
    toast: ?[]u8 = null,
    toast_timer: c_uint = 0,
    /// The page shown had the window cover the screen, which ends with it.
    page_fullscreen: bool = false,
    /// The toolbar shows while the window covers the screen, as the
    /// pointer went to its top edge.
    reveal: bool = false,
    /// The history page shows over the page.
    history_page: ?history_page.Page = null,
    tab_state: ui.tabs.State = .{},
    address: ui.TextField,
    address_rect: Rect = .{},
    /// Whether the address field had the keyboard in the last pass, to
    /// show the address whole when it gets it.
    address_focused: bool = false,
    /// The height of the toolbar's buttons and address field: a third
    /// more than the theme's buttons, as the window is used through them
    /// most.
    bar_h: i32,
    /// Where the menu button is, for F10's and Ctrl+H's menus.
    app_menu_rect: Rect = .{},
    history: History,
    bookmarks: Bookmarks,
    icons: icons.Icons,
    /// The letters the start page draws for sites without an icon.
    letter_font: *toolkit.font.WMFont,
    /// The Settings window's section icons, larger than the toolbar's.
    section_icons: icons.Icons,
    /// The pages' icons, for the tabs and the bookmarks.
    favicons: Favicons = undefined,
    /// The dialog editing a bookmark, over the page.
    editor: ?bookmark_editor.Editor = null,
    /// The address of the link under the pointer in the page shown,
    /// told in a bubble at the foot of the page.
    hover_link: ?[]u8 = null,
    /// The link a page's context menu was opened on, for Bookmark Link.
    context_link: ?struct { uri: []u8, title: []u8 } = null,
    /// A private window: pages keep their cookies and storage in memory,
    /// and nothing it visits or downloads is written down.
    private: bool = false,
    /// The network session its pages use.
    net: *c.WebKitNetworkSession = undefined,
    /// The downloads page shows over the page.
    downloads_page: bool = false,
    settings: settings.Settings,
    /// What every page is allowed to do, from the settings; shared by
    /// all the tabs.
    web_settings: *c.WebKitSettings = undefined,
    /// The bookmark being dragged along the bookmarks toolbar, from it or
    /// from a menu it opened.
    bar_drag: ?usize = null,
    /// The folder on the bar the drag is held over, which opens after
    /// `spring_ms`, and the one whose menu it opened to drop in.
    spring: ?Spring = null,
    spring_timer: c_uint = 0,
    drop_menu: ?usize = null,
    /// What the address field suggests, listed under it.
    completion: address_bar.List = .{},
    home: ?[]const u8,
    find: Find,
    downloads: Downloads = undefined,
    menus: menu.Menus,
    /// What the open menu is for: a page's context menu, whose items are
    /// held until one is chosen, or a <select>'s options.
    menu_for: union(enum) {
        none,
        context: std.ArrayList(*c.WebKitContextMenuItem),
        option: *c.WebKitOptionMenu,
        /// The Bookmarks menu: entry 0 bookmarks the page, `edit_page`
        /// edits its bookmark, `new_folder` adds a folder, and 1 + i
        /// opens bookmark i.
        bookmarks,
        /// The menu of a bookmark or folder on the bookmarks toolbar.
        bookmark: usize,
        /// The menu at the end of the toolbar: an `AppAction`, or an entry
        /// of its Bookmarks or History submenu.
        app,
        /// The address field's menu: an `AddressAction`.
        address,
        /// A tab's menu, by the tab's id, or the strip's: a `TabAction`.
        tab: ?i32,
        /// The Back or Forward button's: how far to go, less than 0 back,
        /// from `max_steps`.
        steps,
        /// The padlock's: a permission's kind, by three, and what it is
        /// to be: ask, allow or block.
        site,
    } = .none,
    /// While a pass paints: its paint, and a script dialog's rectangle
    /// once the window under it is flushed.
    paint_to: ?*ui.Paint = null,
    dialog_rect: ?Rect = null,
    /// The add-ons, but in a private window.
    addons: ?*addons.Engine = null,
    /// The blocker of ads and trackers.
    blocker: ?*blocker_mod.Blocker = null,
    next_tab_id: i32 = 1,
    /// The id of the tab shown, for tabs.onActivated.
    shown_tab: i32 = 0,
    /// The Settings window, while it is open, and the section it last
    /// showed.
    settings_window: ?*settings_window.Window = null,
    settings_section: settings_window.Section = .general,
    /// The fonts, for the Settings window's.
    font_cfg: ui.FontConfig = .{},
    /// Finds and fetches add-ons' updates, and add-ons from the web.
    updates: ?*addon_updates.Updates = null,
    /// An add-on unpacked that the Add-ons page asks to install.
    pending_install: ?*addons.Staged = null,
    /// Asks the search engine what to suggest in the address field; none
    /// in a private window, whose typing stays in it.
    suggester: ?*kagi.Suggester = null,

    pub fn tab(app: *const App) *Tab {
        return app.tabs.items[app.current];
    }

    // ---- tabs ----

    /// A new tab loading `uri`, or opened by `related`'s page, after the
    /// current tab when a page opened it and at the end otherwise.
    pub fn newTab(app: *App, uri: ?[:0]const u8, related: ?*c.WebKitWebView) !*Tab {
        const t = try app.makeTab(related);
        t.start = uri == null and related == null;
        // A blank page still draws, so the tab is not left black. A
        // page's window loads what its opener asks for.
        if (related == null) c.webkit_web_view_load_uri(t.web_view, if (uri) |u| u.ptr else "about:blank");
        return t;
    }

    /// A tab as `saved` kept it, at the end, which loads once it is shown.
    fn sleepingTab(app: *App, s: session.Tab) !*Tab {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const copy: session.Tab = .{ .uri = try a.dupeSentinel(u8, s.uri, 0), .title = try a.dupe(u8, s.title), .state = try a.dupe(u8, s.state), .pinned = s.pinned };
        const t = try app.makeTab(null);
        t.pinned = s.pinned;
        t.asleep = .{ .tab = copy, .arena = arena };
        return t;
    }

    /// Loads a tab from last time, with the pages behind and ahead of it.
    fn wake(_: *App, t: *Tab) void {
        var s = t.asleep orelse return;
        t.asleep = null;
        defer s.arena.deinit();
        if (s.tab.state.len > 0) {
            const bytes = c.g_bytes_new(s.tab.state.ptr, s.tab.state.len);
            defer c.g_bytes_unref(bytes);
            if (c.webkit_web_view_session_state_new(bytes)) |st| {
                defer c.webkit_web_view_session_state_unref(st);
                c.webkit_web_view_restore_session_state(t.web_view, st);
                if (c.webkit_back_forward_list_get_current_item(c.webkit_web_view_get_back_forward_list(t.web_view))) |item|
                    return c.webkit_web_view_go_to_back_forward_list_item(t.web_view, item);
            }
        }
        c.webkit_web_view_load_uri(t.web_view, s.tab.uri.ptr);
    }

    /// How many tabs are pinned: those before the others.
    fn pinnedCount(app: *const App) usize {
        for (app.tabs.items, 0..) |t, i| if (!t.pinned) return i;
        return app.tabs.items.len;
    }

    /// A tab whose web view has loaded nothing.
    fn makeTab(app: *App, related: ?*c.WebKitWebView) !*Tab {
        // Each tab has its own content manager, which carries the
        // add-ons' scripts.
        const ucm = c.webkit_user_content_manager_new();
        defer c.g_object_unref(ucm);
        addPageScripts(ucm orelse return error.NoContentManager);
        if (app.blocker) |b| b.attach(ucm.?);
        errdefer if (app.blocker) |b| b.detach(ucm.?);
        const wv: *c.WebKitWebView = @ptrCast(@alignCast(if (related) |r|
            // It shares its display with the related view.
            c.g_object_new(c.webkit_web_view_get_type(), "related-view", r, "settings", app.web_settings, "user-content-manager", ucm, @as(?*const u8, null))
        else
            c.g_object_new(c.webkit_web_view_get_type(), "display", app.platform.display, "network-session", app.net, "settings", app.web_settings, "user-content-manager", ucm, @as(?*const u8, null)) orelse return error.NoWebView));
        errdefer c.g_object_unref(wv);
        const t = try gpa.create(Tab);
        errdefer gpa.destroy(t);
        t.* = .{ .app = app, .web_view = wv, .page = try Page.create(&app.platform, c.webkit_web_view_get_wpe_view(wv) orelse return error.NoWebView) };
        errdefer t.page.destroy();
        const at = if (related != null and app.tabs.items.len > 0) @max(app.current + 1, app.pinnedCount()) else app.tabs.items.len;
        try app.tabs.insert(gpa, at, t);
        if (at <= app.current and app.tabs.items.len > 1) app.current += 1;
        connect(wv, "notify::uri", &onUri, t);
        connect(wv, "notify::title", &onTitle, t);
        connect(wv, "notify::page-icons", &onPageIcons, t);
        connect(wv, "notify::estimated-load-progress", &onProgress, t);
        connect(wv, "mouse-target-changed", &onMouseTarget, t);
        connect(wv, "load-changed", &onLoadChanged, t);
        connect(wv, "load-failed", &onLoadFailed, t);
        connect(wv, "create", &onCreate, t);
        connect(wv, "ready-to-show", &onReadyToShow, t);
        connect(wv, "close", &onClose, t);
        connect(wv, "context-menu", &onContextMenu, t);
        connect(wv, "show-option-menu", &onShowOptionMenu, t);
        connect(wv, "script-dialog", &onScriptDialog, t);
        connect(wv, "decide-policy", &onDecidePolicy, t);
        connect(wv, "web-process-terminated", &onWebProcessTerminated, t);
        connect(wv, "load-failed-with-tls-errors", &onUntrusted, t);
        connect(wv, "authenticate", &onAuthenticate, t);
        connect(wv, "permission-request", &onPermissionRequest, t);
        connect(wv, "query-permission-state", &onQueryPermission, t);
        connect(wv, "run-file-chooser", &onRunFileChooser, t);
        connect(wv, "show-notification", &onShowNotification, t);
        connect(wv, "notify::is-playing-audio", &onSound, t);
        connect(wv, "notify::is-muted", &onSound, t);
        connect(wv, "notify::microphone-capture-state", &onCapture, t);
        connect(wv, "notify::camera-capture-state", &onCapture, t);
        t.shares_process = related != null;
        t.hidden_since = c.g_get_monotonic_time();
        t.id = app.next_tab_id;
        app.next_tab_id += 1;
        if (app.addons) |e| addons.attachTab(e, t, related) catch |err| std.log.warn("add-ons cannot reach a tab: {t}", .{err});
        const fc = c.webkit_web_view_get_find_controller(wv);
        connect(fc, "counted-matches", &onCountedMatches, t);
        connect(fc, "failed-to-find-text", &onFailedToFind, t);
        c.webkit_web_view_set_zoom_level(wv, app.settings.zoomLevel());
        app.sessionChanged();
        app.win.redraw();
        return t;
    }

    pub fn indexOf(app: *const App, t: *const Tab) ?usize {
        for (app.tabs.items, 0..) |x, i| if (x == t) return i;
        return null;
    }

    /// Shows tab `i`.
    pub fn select(app: *App, i: usize) void {
        app.downloads_page = false;
        app.dropHistoryPage();
        app.setHoverLink("");
        app.current = i;
        const t = app.tab();
        // The others are hidden from now, those hidden already since
        // they were.
        const now = c.g_get_monotonic_time();
        for (app.tabs.items) |o| if (o != t and o.hidden_since == null) {
            o.hidden_since = now;
        };
        t.hidden_since = null;
        t.changed_hidden = false;
        // Another tab's page does not keep the screen.
        if (app.platform.full) |p| if (p != t.page) app.platform.endFullscreen();
        app.wake(t);
        app.sessionChanged();
        app.menus.close();
        // A prompt the tab shows has the keyboard.
        app.dropDialogFocus();
        if (t.auth) |a| app.ui.focus = a.firstField();
        if (t.dialog) |d| if (d.kind == c.WEBKIT_SCRIPT_DIALOG_PROMPT) {
            app.ui.focus = script_dialog.field_id;
        };
        app.platform.show(t.page);
        app.platform.focus(app.win.focused and app.pageHasKeyboard());
        // The find bar searches the page shown, and only it is lit.
        for (app.tabs.items) |o| if (o != t) c.webkit_find_controller_search_finish(c.webkit_web_view_get_find_controller(o.web_view));
        app.find.result = .none;
        if (app.find.open) app.search(.fresh);
        app.address.setText(gpa, t.uri()) catch {};
        app.closeCompletion();
        app.updateTitle();
        app.win.redraw();
        if (t.id != app.shown_tab) {
            const prev = app.shown_tab;
            app.shown_tab = t.id;
            if (app.addons) |e| addons.tabActivated(e, t, if (prev != 0 and addons.tabById(e, prev) != null) prev else null);
        }
    }

    /// Closes tab `i`, and the window with its last tab.
    pub fn closeTab(app: *App, i: usize) void {
        app.menus.close();
        const t = app.tabs.items[i];
        if (app.platform.full == t.page) app.platform.endFullscreen();
        _ = app.tabs.orderedRemove(i);
        // Kept for Ctrl+Shift+T, the oldest forgotten past the last few.
        if (t.uri().len > 0) app.keepClosed(t, i) catch {};
        _ = c.g_signal_handlers_disconnect_matched(t.web_view, c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, t);
        _ = c.g_signal_handlers_disconnect_matched(c.webkit_web_view_get_find_controller(t.web_view), c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, t);
        if (t.dialog) |d| d.finish(false);
        t.forgetAuth();
        gpa.free(t.auth_name);
        t.denyAsks();
        t.asks.deinit(gpa);
        t.forgetFailure();
        if (t.asleep) |*s| s.arena.deinit();
        if (t.linger_timer != 0) _ = c.g_source_remove(t.linger_timer);
        var k: usize = 0;
        while (k < app.notes.items.len) if (app.notes.items[k].tab == t.id) app.dropNote(k) else {
            k += 1;
        };
        app.sessionChanged();
        if (app.addons) |e| addons.detachTab(e, t);
        if (app.blocker) |b| b.detach(c.webkit_web_view_get_user_content_manager(t.web_view).?);
        t.recovered();
        t.page.destroy();
        c.g_object_unref(t.web_view);
        gpa.destroy(t);
        if (app.tabs.items.len == 0) return app.disp.quit();
        // Another tab than the one shown: the page over it stays.
        if (i != app.current) {
            if (i < app.current) app.current -= 1;
            return app.win.redraw();
        }
        if (app.current >= app.tabs.items.len) app.current -|= 1;
        app.select(app.current);
    }

    /// Ctrl+W: closes the tab shown, but for a pinned one, which the key
    /// never closes by mistake: it shows the first tab not pinned instead.
    /// Its menu's Close Tab still closes it.
    fn closeShownTab(app: *App) void {
        if (!app.tab().pinned) return app.closeTab(app.current);
        const n = app.pinnedCount();
        if (n < app.tabs.items.len) app.select(n);
    }

    // ---- unloading hidden tabs (src/discard.zig) ----

    const UnloadReason = enum { hidden, memory };

    /// Whether `t` may be unloaded for `why`, hidden for at least
    /// `hidden` microseconds by `now`: shown in no window, from a page the
    /// browser can load again as it was, and doing nothing for the user
    /// that unloading would stop.
    fn mayUnload(app: *App, t: *Tab, why: UnloadReason, hidden: i64, now: i64) bool {
        const since = t.hidden_since orelse return false;
        if (now - since < hidden or t == app.tab() or t.asleep != null or t.unloading) return false;
        if (t.edited_at) |e| if (now - e < discard.quiet_us) return false;
        // An add-on's page shares its process with the add-on, and a
        // page with the page it opened or that opened it.
        const u = t.uri();
        if (u.len == 0 or std.mem.startsWith(u8, u, addons.scheme ++ ":") or t.shares_process) return false;
        // The user keeps a pinned tab at hand. A page loading has nothing
        // to come back to yet, and one waiting on the user would lose
        // what it asks.
        if (t.pinned or t.blocked() or t.asks.items.len > 0 or c.webkit_web_view_is_loading(t.web_view) != 0) return false;
        // The user would hear or see it stop.
        if (c.webkit_web_view_is_playing_audio(t.web_view) != 0) return false;
        if (t.quiet_since) |q| if (now - q < discard.quiet_us) return false;
        if (t.capture[0].on or t.capture[1].on or c.webkit_web_view_get_display_capture_state(t.web_view) != c.WEBKIT_MEDIA_CAPTURE_STATE_NONE) return false;
        // The Web Inspector may be looking at it.
        if (app.platform.windows.items.len > 0) return false;
        if (why == .hidden) {
            // Changing its title or icon, as a count of unread mail does,
            // or able to notify, it works for the user out of sight.
            if (t.changed_hidden) return false;
            if (t.origin()) |o| {
                defer gpa.free(o);
                if (app.permissions.get(o, .notifications) == .allow) return false;
            }
        }
        return true;
    }

    fn onUnloadCheck(data: ?*anyopaque) callconv(.c) c.gboolean {
        const app: *App = @ptrCast(@alignCast(data.?));
        app.unloadHiddenTabs();
        return 1;
    }

    /// Unloads the tabs hidden as long as the settings say; and while the
    /// system is short of memory, the one seen least lately. That is one
    /// at a time, as its memory comes back only once its process ends,
    /// and the next check sees whether more is needed.
    fn unloadHiddenTabs(app: *App) void {
        const now = c.g_get_monotonic_time();
        var oldest: ?*Tab = null;
        for (app.tabs.items) |t| if (app.mayUnload(t, .memory, discard.pressure_hidden_us, now)) {
            if (oldest == null or t.hidden_since.? < oldest.?.hidden_since.?) oldest = t;
        };
        if (oldest) |t| if (discard.systemMemoryShort()) app.askToUnload(t, .memory);
        const after = app.settings.unloadAfter() orelse return;
        for (app.tabs.items) |t| if (app.mayUnload(t, .hidden, after, now)) app.askToUnload(t, .hidden);
    }

    const UnloadAsk = struct { app: *App, tab: i32, why: UnloadReason };

    /// Whether the user changed a field of the page, or is editing it: what
    /// they typed would be lost. Only the top frame's are seen.
    const edits_script =
        \\(() => {
        \\  for (const e of document.querySelectorAll('input, textarea')) {
        \\    if (e.type === 'checkbox' || e.type === 'radio') { if (e.checked !== e.defaultChecked) return true; }
        \\    else if (!['hidden', 'submit', 'button', 'reset', 'image', 'file'].includes(e.type) && e.value !== e.defaultValue) return true;
        \\  }
        \\  for (const s of document.querySelectorAll('select:not([multiple])')) {
        \\    const d = [...s.options].findIndex(o => o.defaultSelected);
        \\    if (s.selectedIndex !== Math.max(d, 0)) return true;
        \\  }
        \\  return document.activeElement?.isContentEditable === true;
        \\})()
    ;

    /// Asks `t`'s page whether the user typed into it, and unloads it if
    /// not, and if it still may be.
    fn askToUnload(app: *App, t: *Tab, why: UnloadReason) void {
        const a = gpa.create(UnloadAsk) catch return;
        a.* = .{ .app = app, .tab = t.id, .why = why };
        t.unloading = true;
        c.webkit_web_view_evaluate_javascript(t.web_view, edits_script, edits_script.len, "waystep-unload", null, null, &onEditsAnswer, a);
    }

    fn onEditsAnswer(src: ?*c.GObject, res: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
        const a: *UnloadAsk = @ptrCast(@alignCast(data.?));
        defer gpa.destroy(a);
        const app = a.app;
        var err: ?*c.GError = null;
        const v = c.webkit_web_view_evaluate_javascript_finish(@ptrCast(src), res, &err);
        // What cannot be asked, as with JavaScript off, may have edits.
        const edited = if (v) |x| c.jsc_value_to_boolean(x) != 0 else true;
        if (v) |x| c.g_object_unref(x);
        if (err) |x| c.g_error_free(x);
        const t = for (app.tabs.items) |x| {
            if (x.id == a.tab) break x;
        } else return;
        t.unloading = false;
        const now = c.g_get_monotonic_time();
        if (edited) {
            t.edited_at = now;
            return;
        }
        if (!app.mayUnload(t, a.why, 0, now)) return;
        app.unload(t, a.why, now);
    }

    /// Puts `t` to sleep as a tab from last time is, and ends its page's
    /// process; shown, it loads again where it was.
    fn unload(app: *App, t: *Tab, why: UnloadReason, now: i64) void {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        const s = t.saved(arena.allocator()) catch return arena.deinit();
        t.asleep = .{ .tab = s, .arena = arena };
        switch (why) {
            .hidden => std.log.info("unloaded {s}, hidden for {d} minutes", .{ s.uri, @divTrunc(now - t.hidden_since.?, std.time.us_per_min) }),
            .memory => std.log.info("unloaded {s}, as memory is short", .{s.uri}),
        }
        c.webkit_web_view_terminate_web_process(t.web_view);
        app.win.redraw();
    }

    fn keepClosed(app: *App, t: *const Tab, i: usize) !void {
        var k: Closed = .{ .tab = undefined, .index = i, .arena = .init(gpa) };
        errdefer k.arena.deinit();
        k.tab = try t.saved(k.arena.allocator());
        if (app.closed.items.len == max_closed) {
            var old = app.closed.orderedRemove(0);
            old.arena.deinit();
        }
        try app.closed.append(gpa, k);
    }

    /// Ctrl+Shift+T: opens the tab closed last again, where it was, with
    /// the pages behind and ahead of it.
    fn reopenTab(app: *App) void {
        var k = app.closed.pop() orelse return;
        defer k.arena.deinit();
        const t = app.sleepingTab(k.tab) catch return;
        const n = app.pinnedCount();
        const last = app.tabs.items.len - 1;
        app.moveTab(last, if (t.pinned) @min(k.index, n, last) else std.math.clamp(k.index, @min(n, last), last));
        app.select(app.indexOf(t).?);
    }

    /// Puts tab `from` in `to`'s place; the one shown stays so.
    pub fn moveTab(app: *App, from: usize, to: usize) void {
        if (from == to) return;
        const shown = app.tab();
        const t = app.tabs.orderedRemove(from);
        app.tabs.insertAssumeCapacity(to, t);
        app.current = app.indexOf(shown).?;
        app.sessionChanged();
        if (app.addons) |e| addons.tabMoved(e, t, from, to);
        app.win.redraw();
    }

    /// Ctrl+Shift+Page Up and Page Down: moves the tab shown among those
    /// pinned as it is.
    fn shiftTab(app: *App, right: bool) void {
        const i = app.current;
        const to = if (right) i + 1 else i -% 1;
        if (to >= app.tabs.items.len or app.tabs.items[to].pinned != app.tab().pinned) return;
        app.moveTab(i, to);
    }

    /// Pins a tab after those pinned, or puts it back before the others.
    fn setPinned(app: *App, t: *Tab, on: bool) void {
        if (t.pinned == on) return;
        const i = app.indexOf(t) orelse return;
        const n = app.pinnedCount();
        t.pinned = on;
        app.moveTab(i, if (on) n else n - 1);
        app.sessionChanged();
        app.win.redraw();
    }

    /// Opens a copy of `t` after it, with the pages behind and ahead.
    fn duplicateTab(app: *App, t: *Tab) void {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var s = t.saved(arena.allocator()) catch return;
        if (s.uri.len == 0) return app.openBlank();
        s.pinned = false;
        const nt = app.sleepingTab(s) catch return;
        app.moveTab(app.tabs.items.len - 1, @max((app.indexOf(t) orelse return) + 1, app.pinnedCount()));
        app.select(app.indexOf(nt).?);
    }

    fn toggleMute(app: *App, t: *Tab) void {
        c.webkit_web_view_set_is_muted(t.web_view, @intFromBool(c.webkit_web_view_get_is_muted(t.web_view) == 0));
        app.win.redraw();
    }

    // ---- the session ----

    /// A tab opened, closed, moved or went to another page: the file that
    /// opens them again is written soon.
    fn sessionChanged(app: *App) void {
        if (app.session_path == null or app.session_timer != 0) return;
        app.session_timer = c.g_timeout_add(1000, &onSessionTimer, app);
    }

    fn onSessionTimer(data: ?*anyopaque) callconv(.c) c.gboolean {
        const app: *App = @ptrCast(@alignCast(data));
        app.session_timer = 0;
        app.saveSession();
        return 0;
    }

    /// Keeps the tabs for the next start; none when the last was closed,
    /// or when the settings say not to open them, so turning that back on
    /// brings back nothing old.
    fn saveSession(app: *App) void {
        const path = app.session_path orelse return;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var list: std.ArrayList(session.Tab) = .empty;
        var current: usize = 0;
        if (app.settings.restore) for (app.tabs.items, 0..) |t, i| {
            if (t.uri().len == 0) continue;
            if (i == app.current) current = list.items.len;
            list.append(a, t.saved(a) catch return) catch return;
        };
        const data = session.write(a, list.items, current) catch return;
        history_mod.writeFile(gpa, path, data);
    }

    /// The tab `step` tabs on, round the ends.
    fn cycle(app: *App, step: isize) void {
        const n: isize = @intCast(app.tabs.items.len);
        app.select(@intCast(@mod(@as(isize, @intCast(app.current)) + step, n)));
    }

    fn updateTitle(app: *App) void {
        if (!app.private) return app.win.setTitle(app.tab().title());
        var buf: [512]u8 = undefined;
        const t = app.tab().title();
        app.win.setTitle(std.fmt.bufPrint(&buf, "{s} (Private)", .{t[0..@min(t.len, 480)]}) catch t);
    }

    /// Ctrl+Shift+N: a private window, in a browser of its own, so it
    /// shares nothing with this one.
    fn openPrivate(app: *App) void {
        app.spawn("--private");
    }

    /// Ctrl+N: another window, in a browser of its own beside this one,
    /// whose tabs are not kept for the next start.
    fn openWindow(app: *App) void {
        app.spawn("--new-window");
    }

    fn spawn(_: *App, how: [*:0]const u8) void {
        var argv = [_:null]?[*:0]const u8{ "/proc/self/exe", how };
        var err: ?*c.GError = null;
        if (c.g_spawn_async(null, @ptrCast(&argv), null, c.G_SPAWN_DEFAULT, null, null, null, &err) == 0) {
            if (err) |e| {
                std.log.err("opening a window: {s}", .{std.mem.span(e.message)});
                c.g_error_free(e);
            }
        }
    }

    // ---- the address field ----

    fn load(app: *App, text: []const u8) !void {
        const uri = try url.fromEntry(gpa, text, app.home, app.settings.searchPrefix()) orelse return;
        defer gpa.free(uri);
        app.loadUri(uri);
    }

    pub fn loadUri(app: *App, uri: [:0]const u8) void {
        app.closeDownloads();
        app.closeHistoryPage();
        c.webkit_web_view_load_uri(app.tab().web_view, uri.ptr);
        // As WebKit has it, such as with the "/" of a site's front page,
        // so the field can shorten it.
        const now = app.tab().uri();
        app.address.setText(gpa, if (now.len > 0) now else uri) catch {};
        app.closeCompletion();
        app.ui.focus = null;
        app.platform.focus(app.win.focused and app.pageHasKeyboard());
    }

    /// Lists what the field's text completes to. When `may_fill`,
    /// autofill completes the text, selecting what it adds.
    fn updateCompletion(app: *App, may_fill: bool) void {
        var tabs: [64]address_bar.Tab = undefined;
        const co = &app.completion;
        co.update(app.address.text.items, may_fill, app.suggestionSources(&tabs));
        if (co.fill) |f| {
            app.address.setText(gpa, f.text) catch {};
            app.address.select(co.typed.items.len, f.text.len);
        }
        // Words to search for, not an address, are asked about.
        if (app.suggester) |sg| {
            if (co.top) {
                sg.clear();
            } else if (app.settings.suggestPrefix()) |prefix| if (co.n > 0 and co.rows[0].kind == .search) {
                sg.request(prefix, co.rows[0].title);
            };
        }
        app.win.redraw();
    }

    /// The search engine's suggestions came: the list shows them.
    fn onSuggestions(ctx: *anyopaque) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        var tabs: [64]address_bar.Tab = undefined;
        app.completion.refresh(app.suggestionSources(&tabs));
        app.win.redraw();
    }

    /// Lists the sites visited most under the field.
    fn showTop(app: *App) void {
        var tabs: [64]address_bar.Tab = undefined;
        app.completion.showTop(app.suggestionSources(&tabs));
        app.win.redraw();
    }

    /// Where the address field's suggestions come from, with the other
    /// tabs' pages in `tabs`.
    fn suggestionSources(app: *App, tabs: *[64]address_bar.Tab) address_bar.Sources {
        var n: usize = 0;
        for (app.tabs.items, 0..) |t, i| {
            if (i == app.current or n == tabs.len or t.uri().len == 0) continue;
            tabs[n] = .{ .uri = t.uri(), .title = t.title(), .index = i };
            n += 1;
        }
        return .{
            .history = &app.history,
            .bookmarks = app.bookmarks.items.items,
            .tabs = tabs[0..n],
            .engine = settings.engines[app.settings.engine].name,
            .search_prefix = app.settings.searchPrefix(),
            .suggestions = if (app.suggester) |sg| (if (app.settings.suggestPrefix() != null) sg.list else &.{}) else &.{},
            .home = app.home,
            .now = c.time(null),
        };
    }

    // ---- the address field's clipboard ----

    /// Loads the clipboard's text as though it were typed in the address
    /// field and Return pressed.
    fn pasteAndGo(app: *App) void {
        const utf8 = "text/plain;charset=utf-8";
        app.disp.readSelection(if (app.disp.selectionHas(utf8)) utf8 else "text/plain", app, onPasteGo);
    }

    fn onPasteGo(ctx: ?*anyopaque, data: []const u8) void {
        const app: *App = @ptrCast(@alignCast(ctx.?));
        if (std.mem.trim(u8, data, " \t\r\n").len == 0 or app.tabs.items.len == 0) return;
        app.load(data) catch {};
    }

    /// The address field's menu, at `at`: the clipboard's commands,
    /// Paste & Go and Select All.
    fn openAddressMenu(app: *App, at: ui.Point) void {
        app.menus.close();
        app.closeCompletion();
        const a = app.menus.alloc();
        const sel = app.address.selection();
        const some = sel.end > sel.start;
        const paste = app.disp.ownsSelection() or app.disp.selectionHas("text/plain;charset=utf-8") or app.disp.selectionHas("text/plain");
        const items = a.dupe(menu.Item, &.{
            .{ .label = "Cut", .id = @intFromEnum(AddressAction.cut), .enabled = some },
            .{ .label = "Copy", .id = @intFromEnum(AddressAction.copy), .enabled = some },
            .{ .label = "Paste", .id = @intFromEnum(AddressAction.paste), .enabled = paste },
            .{ .label = "Paste & Go", .id = @intFromEnum(AddressAction.paste_go), .enabled = paste },
            .{ .label = "Delete", .id = @intFromEnum(AddressAction.delete), .enabled = some },
            .{ .separator = true },
            .{ .label = "Select All", .id = @intFromEnum(AddressAction.select_all), .enabled = app.address.text.items.len > 0 },
        }) catch return;
        app.menu_for = .address;
        app.menus.open(app.win, .{ .anchor = .{ at.x, at.y, 1, 1 } }, items, 0, null, app.menuTarget());
    }

    /// Whether the field's last edit typed at the end of the text as it
    /// was typed, which autofill may then complete: not a deletion, nor
    /// an edit within it.
    fn typedAtEnd(app: *const App) bool {
        const t = app.address.text.items;
        const sel = app.address.selection();
        const typed = app.completion.typed.items;
        return sel.start == t.len and sel.end == t.len and t.len > typed.len and std.mem.startsWith(u8, t, typed);
    }

    fn closeCompletion(app: *App) void {
        if (app.suggester) |sg| sg.clear();
        if (!app.completion.open) return;
        app.completion.close();
        app.win.redraw();
    }

    /// Takes row `i` of the list: loads its page or search, or shows the
    /// tab it is open in.
    fn choose(app: *App, i: usize) void {
        const r = app.completion.rows[i];
        if (r.kind == .tab) {
            app.closeCompletion();
            app.ui.focus = null;
            if (r.tab < app.tabs.items.len) app.select(r.tab);
            return;
        }
        const z = gpa.dupeSentinel(u8, r.uri, 0) catch return;
        defer gpa.free(z);
        app.loadUri(z);
    }

    /// Keys go to the page unless a toolbar control has the keyboard or
    /// the page waits for its dialog's answer.
    pub fn pageHasKeyboard(app: *const App) bool {
        return app.ui.focus == null and (app.tabs.items.len == 0 or !app.pageBlocked());
    }

    /// Whether the page shown is kept from input: by its own dialog or
    /// crash, or by the bookmark editor, the downloads or the start page
    /// over it.
    fn pageBlocked(app: *const App) bool {
        return app.editor != null or app.downloads_page or app.history_page != null or app.tab().blocked() or app.tab().showsStart();
    }

    // ---- laying out ----

    /// Lays out and handles the tabs and the toolbar, and places the page
    /// under them.
    fn pass(app: *App) !void {
        const u = &app.ui;
        const pal = &u.theme.palette;
        if (app.chromeHidden()) {
            const all: Rect = .{ .w = app.win.width, .h = app.win.height };
            if (u.painting()) u.fill(all, pal.black);
            return app.contents(all);
        }
        // The downloads along the foot, under the tabs' page.
        const dl_h = app.downloads.height(u);
        const area = app.tabBar(.{ .w = app.win.width, .h = app.win.height - dl_h });
        // Its last tab closed: the window is going.
        if (app.tabs.items.len == 0) return;

        // The toolbar, at the top of the page.
        const bh = app.bar_h;
        const y = area.y;
        var x: i32 = area.x;
        const wv = app.tab().web_view;
        const loading = c.webkit_web_view_is_loading(wv) != 0 and app.tab().crashed == null;
        // A right click lists the pages to go to.
        inline for (.{ .{ "Back", icons.Name.@"go-previous", false }, .{ "Forward", icons.Name.@"go-next", true } }) |b| {
            const br: Rect = .{ .x = x, .y = y, .w = bh, .h = bh };
            const can = if (b[2]) c.webkit_web_view_can_go_forward(wv) != 0 else c.webkit_web_view_can_go_back(wv) != 0;
            if (u.event == .press and u.event.press.button == c.BTN_RIGHT and br.contains(u.pointer)) {
                u.event = .none;
                if (can) app.openStepsMenu(br, b[2]);
            }
            if (app.iconButton(Id.of(b[0], 0), br, b[1], b[0], can)) if (b[2]) app.goForward() else app.goBack();
            x += bh + 2;
        }
        // Reload, or Stop while the page loads.
        if (loading) {
            if (app.iconButton(Id.of("Stop", 0), .{ .x = x, .y = y, .w = bh, .h = bh }, .@"process-stop", "Stop", true)) c.webkit_web_view_stop_loading(wv);
        } else if (app.iconButton(Id.of("Reload", 0), .{ .x = x, .y = y, .w = bh, .h = bh }, .@"view-refresh", "Reload", true)) app.reload(false);
        x += bh + 2;
        // Home, when the settings name a home page.
        if (app.settings.home_page.len > 0) {
            if (app.iconButton(Id.of("Home", 0), .{ .x = x, .y = y, .w = bh, .h = bh }, .@"go-home", "Home", true)) app.goHome();
            x += bh + 2;
        }
        x += 2;
        // The zoom level, when it is not the one pages open at; a click
        // puts it back.
        const level = c.webkit_web_view_get_zoom_level(wv);
        if (@abs(level - app.settings.zoomLevel()) > 0.001) {
            var zb: [16]u8 = undefined;
            const s = std.fmt.bufPrint(&zb, "{d}%", .{@as(i64, @intFromFloat(@round(level * 100)))}) catch "";
            const bw = u.buttonWidth(s, 50);
            if (u.button(Id.of("zoom", 0), .{ .x = x, .y = y, .w = bw, .h = bh }, s, .{})) app.zoom(.reset);
            x += bw + 4;
        }
        // The blocker's switch for the site, before the app menu, when the
        // page is a site's and blocking is on.
        const shield_w: i32 = if (app.blocker) |b| blk: {
            const site = blocker_mod.hostOf(app.tab().uri());
            if (!b.enabled or site.len == 0) break :blk 0;
            const on = !b.siteAllowed(site);
            const r: Rect = .{ .x = area.x + area.w - 2 * bh - 2, .y = y, .w = bh, .h = bh };
            if (app.iconButton(Id.of("blocker", 0), r, if (on) .@"security-high" else .@"security-low", if (on) "◆" else "◇", true)) {
                _ = b.toggleSite(app.tab().uri());
                c.webkit_web_view_reload(wv);
            }
            break :blk bh + 2;
        } else 0;
        // The add-ons' buttons, between the address field and the shield.
        const actions_w = shield_w + app.actionButtons(area.x + area.w - bh - 2 - shield_w, y);
        // The app menu, at the end, opening on the press as menus do.
        {
            const r: Rect = .{ .x = area.x + area.w - bh, .y = y, .w = bh, .h = bh };
            app.app_menu_rect = r;
            if (u.button(Id.of("app-menu", 0), r, "≡", .{ .menu = true, .icon = app.icons.get(.@"open-menu", true), .icon_size = @intCast(app.icons.px) })) app.openAppMenu(null);
        }
        const field: Rect = .{ .x = x, .y = y, .w = area.x + area.w - bh - 4 - actions_w - x, .h = bh };
        app.address_rect = field;
        const page_uri = app.tab().uri();
        // A padlock at the start of the field, open for a page not sent
        // over TLS; one that did not load has none, unless for its
        // certificate. The text field starts a little under it, painting only
        // past it, so its own left edge and corners never show, not even
        // on a scaled output, where their curves are drawn after the
        // fills; the field's well is then drawn around both.
        const unloaded = if (app.tab().failed) |e| e.certificate == null else false;
        const lock: ?icons.Name = if (unloaded) null else if (std.mem.startsWith(u8, page_uri, "https://"))
            (if (app.tab().trusted()) .@"channel-secure-symbolic" else .@"channel-insecure-symbolic")
        else if (std.mem.startsWith(u8, page_uri, "http://")) .@"channel-insecure-symbolic" else null;
        const lock_room = bh - 8;
        const lock_w: i32 = if (lock != null) lock_room else 0;
        // The star at the end of the field, lit when the page is
        // bookmarked; a click bookmarks it or removes its bookmark. Only its
        // icon shows, until the pointer is over it. The text stops short
        // of it, by as much as it starts short of the padlock.
        const under = ui.look.Corners.radius + 1;
        const star_n = bh - 6;
        const star: Rect = .{ .x = field.x + field.w - 3 - star_n, .y = field.y + 3, .w = star_n, .h = star_n };
        const star_w = field.x + field.w - star.x + under;
        const corners = if (u.painting()) ui.look.Corners.save(u.canvas(), field.x, field.y, field.w, field.h) else null;
        if (u.painting()) u.fill(.{ .x = field.x + field.w - star_w, .y = field.y, .w = star_w, .h = field.h }, pal.white);
        {
            const marked = page_uri.len > 0 and app.bookmarks.find(page_uri) != null;
            const icon: icons.Name = if (marked) .@"starred-symbolic" else .@"non-starred-symbolic";
            if (u.button(Id.of("star", 0), star, if (marked) "★" else "☆", .{ .flat = true, .enabled = page_uri.len > 0, .icon = app.icons.get(icon, page_uri.len > 0), .icon_size = @intCast(app.icons.px) })) app.toggleBookmark();
        }
        // The field's text, the part a press goes to.
        const text_r: Rect = .{ .x = field.x, .y = field.y, .w = field.w - star_w, .h = field.h };
        // A press in the field, which has taken the keyboard from it
        // already: whether the field had it is asked of the pass before.
        // As in GTK, a click puts the cursor where it lands, and only
        // the keys that give the field the keyboard select all of it.
        // A press on the padlock tells of the site and what it may do.
        if (lock != null and u.event == .press and u.event.press.button == c.BTN_LEFT and
            (Rect{ .x = field.x, .y = field.y, .w = lock_w, .h = field.h }).contains(u.pointer))
        {
            u.event = .none;
            app.openSiteMenu(.{ .x = field.x, .y = field.y, .w = lock_w, .h = field.h });
        }
        const pressed = u.event == .press and text_r.contains(u.pointer);
        if (pressed) {
            const p = u.event.press;
            const on_text = u.pointer.x >= field.x + lock_w;
            if (p.button == c.BTN_LEFT and on_text) {
                // The field takes it; a first click also lists the sites
                // visited most.
                if (!app.address_focused) {
                    app.platform.focus(false);
                    app.showTop();
                }
            } else if (p.button == c.BTN_RIGHT) {
                // It keeps the selection for its menu.
                u.event = .none;
                u.focus = address_id;
                app.platform.focus(false);
                app.openAddressMenu(u.pointer);
            }
        }
        // The address without "https://" while the field does not have
        // the keyboard, and whole once it does. Not while a press in it
        // is under way, which leaves the keyboard with no one until the
        // field takes it back.
        if (!(pressed and u.event == .press)) {
            const short = address_bar.trimmed(page_uri);
            const t = app.address.text.items;
            const focused = u.focus == address_id;
            if (focused and !app.address_focused and short.len < page_uri.len and std.mem.eql(u8, t, short)) {
                const sel = app.address.selection();
                const all = sel.start == 0 and sel.end == t.len and t.len > 0;
                const anchor = app.address.anchor;
                const cursor = app.address.cursor;
                const view = app.address.view_position;
                app.address.setText(gpa, page_uri) catch {};
                if (all) {
                    app.address.select(0, page_uri.len);
                    app.address.view_position = 0;
                } else {
                    // The cursor where a click put it, in the whole
                    // address, scrolled past "https://" so the text stays
                    // where it was under the pointer. Its end is the
                    // whole address's, after any "/" shortened away.
                    const off = std.mem.indexOf(u8, page_uri, short) orelse 0;
                    app.address.select(
                        if (anchor == short.len) page_uri.len else anchor + off,
                        if (cursor == short.len) page_uri.len else cursor + off,
                    );
                    app.address.view_position = view + off;
                }
            } else if (!focused and short.len < page_uri.len and std.mem.eql(u8, t, page_uri)) {
                app.address.setText(gpa, short) catch {};
            }
            app.address_focused = focused;
        }
        const had_focus = u.focus == address_id;
        const lead: i32 = if (lock != null) under else 0;
        const held = if (corners != null) u.surface.?.canvas else null;
        if (held) |cv| u.surface.?.canvas = cv.within(.{ .x = field.x + lock_w, .y = field.y, .w = text_r.w - lock_w, .h = field.h });
        const result = try u.textField(address_id, &app.address, .{ .x = field.x + lock_w - lead, .y = field.y, .w = text_r.w - lock_w + lead + under, .h = field.h }, .{ .placeholder = "Search or enter address" });
        if (held) |cv| u.surface.?.canvas = cv;
        switch (result) {
            .submitted => {
                if (app.completion.open) if (app.completion.highlighted) |i| return app.choose(i);
                try app.load(app.address.text.items);
            },
            .edited => app.updateCompletion(app.typedAtEnd()),
            .none => {},
        }
        if (had_focus and u.focus != address_id) app.closeCompletion();
        if (corners) |k| {
            const cv = u.canvas();
            const focused = u.focus == address_id;
            if (lock) |l| {
                u.fill(.{ .x = field.x, .y = field.y, .w = lock_w, .h = field.h }, pal.white);
                const n: i32 = @max(16, @divTrunc(bh, 2));
                if (app.icons.get(l, true)) |img| u.image(img, .{ .x = field.x + @divTrunc(lock_w - n, 2) + 2, .y = field.y + @divTrunc(field.h - n, 2), .w = n, .h = n });
            }
            ui.look.well(cv, pal, field, focused);
            k.round(cv, if (focused) pal.focus else pal.outline);
        }
        // How far the page has loaded, along the foot of the field.
        if (loading and u.painting()) {
            const p = c.webkit_web_view_get_estimated_load_progress(wv);
            const w: i32 = @intFromFloat(@as(f64, @floatFromInt(field.w - 4)) * std.math.clamp(p, 0.05, 1));
            u.fill(.{ .x = field.x + 2, .y = field.y + field.h - 4, .w = w, .h = 2 }, pal.focus);
        }
        app.completion.place(field, app.bar_h, lock_room, lock_room - (ui.look.Corners.radius + 1) + app.address.offsetWidth() + 1);
        // A right click on the toolbar, but in the address field, which
        // has its own menu: when the bookmarks toolbar shows.
        if (u.event == .press and u.event.press.button == c.BTN_RIGHT and
            (Rect{ .x = area.x, .y = y, .w = area.w, .h = bh }).contains(u.pointer))
        {
            u.event = .none;
            app.openToolbarMenu(u.pointer, false);
        }
        // The web page in a well, then the find bar on its foot.
        // The bookmarks toolbar, when there are bookmarks and the settings
        // show it here. Each bar has an etched line above it and 2 pixels
        // either side, so its buttons sit midway between that line and
        // the next one or the page; `top` is where the next line goes.
        var top = y + bh + 2;
        var page_top = top + 2;
        const th = u.theme.metrics.button_height;
        const bar_shown = switch (app.settings.bookmarks_bar) {
            .always => true,
            .start_page => app.tab().showsStart(),
            .never => false,
        };
        if (bar_shown and app.bookmarks.items.items.len > 0) {
            etchedLine(u, area.x, top, area.w);
            app.bookmarksBar(.{ .x = area.x, .y = top + 4, .w = area.w, .h = th });
            top += th + 6;
            page_top = top;
        }
        // What the page asks for, over it.
        if (app.tab().asks.items.len > 0) {
            etchedLine(u, area.x, top, area.w);
            app.askBar(.{ .x = area.x, .y = top + 4, .w = area.w, .h = th });
            if (app.tabs.items.len == 0) return;
            top += th + 6;
            page_top = top;
        }
        top = page_top;
        const find_h = if (app.find.open) th + 8 else 0;
        const well: Rect = .{ .x = area.x, .y = top, .w = area.w, .h = @max(2, area.y + area.h - top - find_h) };
        if (u.painting()) u.canvas().outline(well, pal.outline);
        if (app.find.open) try app.findBar(.{ .x = well.x, .y = well.y + well.h - 1, .w = well.w, .h = find_h + 1 });
        if (dl_h > 0) app.downloads.bar(u, .{ .x = 0, .y = app.win.height - dl_h, .w = app.win.width, .h = dl_h });
        try app.contents(.{ .x = well.x + 1, .y = well.y + 1, .w = well.w - 2, .h = well.h - 2 });
    }

    /// A line between the bars at the top of the window, `w` wide from (x,
    /// y), as between a menu's groups.
    fn etchedLine(u: *ui.Context, x: i32, y: i32, w: i32) void {
        u.fill(.{ .x = x, .y = y, .w = w, .h = 1 }, u.theme.palette.shade);
        u.fill(.{ .x = x, .y = y + 1, .w = w, .h = 1 }, u.theme.palette.white);
    }

    /// The page at `place`, or what the window shows in its stead or over
    /// it: a dialog, the downloads, the history, or why there is no page.
    fn contents(app: *App, place: Rect) !void {
        const u = &app.ui;
        // The downloads, crash and start pages are the window's own, drawn
        // where the page would be, which is hidden: an add-on's pop-up
        // shows over them.
        const start = app.tab().showsStart() and app.tab().dialog == null and app.editor == null;
        const covered = app.downloads_page or app.history_page != null or app.tab().crashed != null or app.tab().failed != null or start;
        const shown: ?*platform_mod.Page = if (covered) null else app.tab().page;
        if (app.platform.active != shown) {
            app.platform.show(shown);
            app.platform.focus(app.win.focused and app.pageHasKeyboard());
        }
        app.platform.place(place);
        // Add-on pages a page frames, where its policy keeps them out.
        if (app.addons) |e| addons.placeOverlays(e, if (shown != null and app.tab().dialog == null) app.tab() else null, app.platform.rect);

        if (app.downloads_page) {
            // Instead of the page and its dialogs.
            if (app.downloads.page(u, app.platform.rect)) app.closeDownloads();
            return;
        }
        if (app.history_page) |*h| {
            switch (try h.pass(u, app.platform.rect, &app.history, &app.favicons, app.icons.get(.@"text-html", true), c.time(null))) {
                .none => {},
                .close => app.closeHistoryPage(),
                .open => |i| if (gpa.dupeSentinel(u8, app.history.entries.items[i].uri, 0)) |z| {
                    defer gpa.free(z);
                    app.loadUri(z);
                } else |_| {},
                .open_tab => |i| app.openInTab(app.history.entries.items[i].uri),
            }
            return;
        }
        if (app.tab().crashed) |k| {
            if (crash_page.pass(u, app.platform.rect, k.reason, k.uri)) c.webkit_web_view_reload(app.tab().web_view);
        } else if (app.tab().failed) |*e| switch (e.pass(u, app.platform.rect)) {
            .none => {},
            .retry => app.reload(false),
            .leave => if (c.webkit_web_view_can_go_back(app.tab().web_view) != 0) app.goBack() else c.webkit_web_view_load_uri(app.tab().web_view, "about:blank"),
            .trust => app.trustCertificate(),
        };
        if (start) {
            const r = app.platform.rect;
            if (start_page.pass(u, r, &app.history, &app.favicons, @intCast(app.favicons.px), app.letter_font)) |site| {
                const z = try gpa.dupeSentinel(u8, site, 0);
                defer gpa.free(z);
                c.webkit_web_view_load_uri(app.tab().web_view, z.ptr);
            }
        }
        if (app.tab().dialog) |d| {
            const r = d.bounds(u, app.platform.rect);
            if (u.painting() and app.paint_to != null) app.dialog_rect = r;
            switch (try d.pass(u, r)) {
                .none => {},
                .ok => app.answer(true),
                .cancel => app.answer(false),
            }
        } else if (app.tab().auth) |a| {
            const r = a.bounds(u, app.platform.rect);
            if (u.painting() and app.paint_to != null) app.dialog_rect = r;
            const answer_ = try a.pass(u, r);
            if (answer_ != .none) app.answerAuth(app.tab(), answer_ == .ok);
        } else if (app.tab().crashed == null) if (app.editor) |*ed| {
            // Over the page, as a page's dialog is.
            const r = ed.bounds(u, app.platform.rect);
            if (u.painting() and app.paint_to != null) app.dialog_rect = r;
            switch (try ed.pass(u, r, &app.bookmarks)) {
                .none => {},
                .save => app.saveEdit(),
                .cancel => app.closeEditor(),
            }
        };
    }

    /// Whether only the page shows, as the window covers the screen: the
    /// toolbar comes back while the pointer is at the top or something of
    /// the window's own has the keyboard.
    fn chromeHidden(app: *const App) bool {
        if (!app.win.fullscreen and app.platform.full == null) return false;
        if (app.platform.full != null) return true;
        return !app.reveal and app.ui.focus == null and app.ui.menu == null and !app.menus.isOpen() and !app.find.open;
    }

    /// A toolbar button showing theme icon `icon`, or `label` when no
    /// theme draws it. Returns true when it is clicked.
    fn iconButton(app: *App, id: Id, r: Rect, icon: icons.Name, label: []const u8, enabled: bool) bool {
        return app.ui.button(id, r, label, .{ .enabled = enabled, .icon = app.icons.get(icon, enabled), .icon_size = @intCast(app.icons.px) });
    }

    /// The size of the icons on the bookmarks bar.
    fn faviconSize(app: *const App) i32 {
        return @intCast(app.favicons.px / 2);
    }

    /// What the page shown asks for first, in `r`, with the buttons that
    /// answer it and whether to keep the answer.
    fn askBar(app: *App, r: Rect) void {
        const u = &app.ui;
        const f = u.theme.fonts.normal;
        const t = app.tab();
        const a = t.asks.items[0];
        var right = r.x + r.w;
        var answered: ?bool = null;
        const labels: [2][]const u8 = if (a.what == .permission) .{ "Allow", "Block" } else .{ "Open", "Cancel" };
        for (labels, 0..) |label, i| {
            const w = u.buttonWidth(label, 70);
            right -= w;
            if (u.button(Id.of("ask", i), .{ .x = right, .y = r.y, .w = w, .h = r.h }, label, .{})) answered = i == 0;
            right -= 4;
        }
        // A private window keeps nothing.
        const keeps = a.what == .permission and !app.private;
        if (keeps) {
            const w = u.checkWidth("Remember");
            right -= w + 8;
            _ = u.checkBox(Id.of("ask-remember", 0), .{ .x = right, .y = r.y, .w = w, .h = r.h }, "Remember", &app.remember);
        }
        if (u.painting()) {
            var text_buf: [512]u8 = undefined;
            var buf: [256]u8 = undefined;
            const host = script_dialog.hostOf(a.origin);
            const who = if (host.len > 0) host else "This page";
            const text = switch (a.what) {
                .permission => |p| if (p.n == 2)
                    std.fmt.bufPrint(&text_buf, "{s} wants to {s} and microphone.", .{ who, p.kinds[0].wish() })
                else
                    std.fmt.bufPrint(&text_buf, "{s} wants to {s}.", .{ who, p.kinds[0].wish() }),
                .open => |o| std.fmt.bufPrint(&text_buf, "{s} wants to open a link in {s}.", .{ who, o.program }),
            } catch who;
            u.text(f, r.x + 6, r.y + @divTrunc(r.h - @as(i32, @intCast(f.height)), 2), u.theme.palette.black, ui.fit(f, text, right - r.x - 12, &buf));
        }
        const yes = answered orelse return;
        _ = t.asks.orderedRemove(0);
        if (a.what == .permission and keeps and app.remember) for (a.what.permission.kinds[0..a.what.permission.n]) |k|
            app.permissions.set(a.origin, k, if (yes) .allow else .block);
        a.finish(yes);
        app.win.redraw();
    }

    /// The find bar in `r`: the text to find, Previous and Next, how many
    /// matches there are, and Close.
    fn findBar(app: *App, r: Rect) !void {
        const u = &app.ui;
        const pal = &u.theme.palette;
        const f = u.theme.fonts.normal;
        const bh = u.theme.metrics.button_height;
        const fh = u.theme.metrics.field_height;
        u.fill(r, pal.gray);
        u.fill(.{ .x = r.x, .y = r.y, .w = r.w, .h = 1 }, pal.outline);
        const y = r.y + 4;
        var x = r.x + 4;
        const fw = std.math.clamp(r.w - 420, 80, 260);
        // Shift+Return finds the one before.
        const shift = u.event == .key and u.event.key.mods.shift;
        switch (try u.textField(find_id, &app.find.field, .{ .x = x, .y = y + @divTrunc(bh - fh, 2), .w = fw, .h = fh }, .{ .placeholder = "Find in page" })) {
            .submitted => app.search(if (shift) .previous else .next),
            .edited => app.search(.fresh),
            .none => {},
        }
        x += fw + 4;
        const any = app.find.field.text.items.len > 0;
        inline for (.{ .{ "Previous", Step.previous }, .{ "Next", Step.next } }) |b| {
            const bw = u.buttonWidth(b[0], 60);
            if (u.button(Id.of(b[0], 1), .{ .x = x, .y = y, .w = bw, .h = bh }, b[0], .{ .enabled = any })) app.search(b[1]);
            x += bw + 4;
        }
        const close_w = u.buttonWidth("Close", 60);
        var buf: [64]u8 = undefined;
        const status: []const u8 = switch (app.find.result) {
            .none => "",
            .not_found => "Not found",
            .found => |n| if (n == 1) "1 match" else if (n > max_matches) "More than 1000 matches" else std.fmt.bufPrint(&buf, "{d} matches", .{n}) catch "",
        };
        var fit_buf: [256]u8 = undefined;
        u.text(f, x + 8, y + @divTrunc(bh - @as(i32, @intCast(f.height)), 2), pal.black, ui.fit(f, status, r.x + r.w - close_w - 16 - x, &fit_buf));
        if (u.button(Id.of("find-close", 0), .{ .x = r.x + r.w - 4 - close_w, .y = y, .w = close_w, .h = bh }, "Close", .{})) app.closeFind();
    }

    /// Shows the find bar with its text chosen, ready to type over.
    fn openFind(app: *App) void {
        app.find.open = true;
        app.ui.focus = find_id;
        app.find.field.select(0, app.find.field.text.items.len);
        app.closeCompletion();
        app.platform.focus(false);
        app.search(.fresh);
        app.win.redraw();
    }

    fn closeFind(app: *App) void {
        app.find.open = false;
        app.find.result = .none;
        c.webkit_find_controller_search_finish(c.webkit_web_view_get_find_controller(app.tab().web_view));
        if (app.ui.focus == find_id) app.ui.focus = null;
        app.platform.focus(app.win.focused and app.pageHasKeyboard());
        app.win.redraw();
    }

    /// F3 and Ctrl+G: the next match, or the one before; the bar opens
    /// when it is closed.
    fn findStep(app: *App, back: bool) void {
        if (!app.find.open) return app.openFind();
        app.search(if (back) .previous else .next);
    }

    /// Searches the page shown for the find bar's text, ignoring case and
    /// round the end: afresh, which lights every match and counts them,
    /// or on to the next or the one before.
    fn search(app: *App, step: Step) void {
        const fc = c.webkit_web_view_get_find_controller(app.tab().web_view);
        const s = app.find.field.text.items;
        app.win.redraw();
        if (s.len == 0) {
            c.webkit_find_controller_search_finish(fc);
            app.find.result = .none;
            return;
        }
        if (step != .fresh) {
            // The page's search is for other text, or was finished.
            const cur = c.webkit_find_controller_get_search_text(fc);
            if (cur == null or !std.mem.eql(u8, std.mem.span(cur), s)) return app.search(.fresh);
        }
        switch (step) {
            .fresh => {
                const z = gpa.dupeSentinel(u8, s, 0) catch return;
                defer gpa.free(z);
                const opts: u32 = @intCast(c.WEBKIT_FIND_OPTIONS_CASE_INSENSITIVE | c.WEBKIT_FIND_OPTIONS_WRAP_AROUND);
                c.webkit_find_controller_search(fc, z.ptr, opts, max_matches);
                c.webkit_find_controller_count_matches(fc, z.ptr, opts, max_matches);
            },
            .next => c.webkit_find_controller_search_next(fc),
            .previous => c.webkit_find_controller_search_previous(fc),
        }
    }

    /// Ctrl+H: the app menu with its History submenu open, as Right
    /// opens it from the keyboard.
    fn openHistory(app: *App) void {
        app.openAppMenu(app_menu_history);
        _ = app.menus.key(c.XKB_KEY_Right);
    }

    /// The History menu's entries, in `a`, their ids moved up by `base`.
    fn historyItems(app: *App, a: std.mem.Allocator, base: usize) ![]menu.Item {
        var idx: [max_history_menu]usize = undefined;
        const list = app.history.recent(&idx);
        const items = try a.alloc(menu.Item, @max(list.len, 1) + 6);
        if (list.len == 0) items[0] = .{ .label = "No pages visited", .enabled = false };
        const f = app.ui.theme.fonts.normal;
        for (list, 0..) |i, k| {
            const e = app.history.entries.items[i];
            const buf = try a.create([256]u8);
            items[k] = .{
                .label = ui.fit(f, if (e.title.len > 0) e.title else e.uri, 360, buf),
                .id = base + 1 + i,
                .icon = app.favicons.get(e.uri) orelse app.icons.get(.@"text-html", true),
            };
        }
        items[items.len - 4] = .{ .separator = true };
        items[items.len - 3] = .{ .label = "Clear History", .id = base, .enabled = list.len > 0 };
        items[items.len - 2] = .{ .separator = true };
        items[items.len - 1] = .{ .label = "Downloads", .id = base + show_downloads, .key = "Ctrl+J" };
        items[items.len - 5] = .{ .label = "Show All History", .id = base + show_history, .key = "Ctrl+Shift+H" };
        items[items.len - 6] = .{ .separator = true };
        return items;
    }

    /// The Bookmarks menu's entries, in `a`, their ids moved up by `base`.
    fn bookmarksItems(app: *App, a: std.mem.Allocator, base: usize) ![]menu.Item {
        const uri = app.tab().uri();
        const marked = app.bookmarks.find(uri) != null;
        const head = [_]menu.Item{
            .{ .label = "Bookmark This Page", .id = base, .enabled = uri.len > 0, .check = marked },
            .{ .label = "Edit This Bookmark…", .id = base + edit_page, .enabled = marked },
            .{ .label = "New Folder…", .id = base + new_folder },
            .{ .separator = true },
        };
        const none = [_]menu.Item{.{ .label = "No bookmarks", .enabled = false }};
        const list = try app.bookmarkEntries(a, 0, base);
        return std.mem.concat(a, menu.Item, &.{ &head, if (list.len == 0) &none else list });
    }

    /// Menu entries, in `a`, for the bookmarks and folders on the bar
    /// from entry `from` on, a folder's in its submenu; entry i's id is
    /// `base` + 1 + i.
    fn bookmarkEntries(app: *App, a: std.mem.Allocator, from: usize, base: usize) ![]menu.Item {
        return app.entriesBetween(a, from, app.bookmarks.items.items.len, base);
    }

    /// The menu entries, in `a`, of what folder `f` holds, ids as
    /// `bookmarkEntries` gives them.
    fn folderItems(app: *App, a: std.mem.Allocator, f: usize, base: usize) ![]menu.Item {
        const stop = app.bookmarks.end(f);
        // Its id is the folder's, so a drag dropped on it goes in.
        if (stop == f + 1) return a.dupe(menu.Item, &.{.{ .label = "Empty", .enabled = false, .id = base + 1 + f }});
        return app.entriesBetween(a, f + 1, stop, base);
    }

    /// The menu entries of the entries side by side from `from` to `stop`.
    fn entriesBetween(app: *App, a: std.mem.Allocator, from: usize, stop: usize, base: usize) error{OutOfMemory}![]menu.Item {
        const bm = &app.bookmarks;
        var items: std.ArrayList(menu.Item) = .empty;
        var i = from;
        while (i < stop) : (i = bm.end(i)) {
            var it = try app.bookmarkItem(a, i, base);
            if (bm.items.items[i].folder) it.sub = try app.folderItems(a, i, base);
            try items.append(a, it);
        }
        return items.items;
    }

    /// Entry `i`'s menu entry, with its icon and its name fit to a menu of
    /// a sensible width.
    fn bookmarkItem(app: *App, a: std.mem.Allocator, i: usize, base: usize) !menu.Item {
        const b = app.bookmarks.items.items[i];
        const buf = try a.create([256]u8);
        return .{ .label = ui.fit(app.ui.theme.fonts.normal, if (b.title.len > 0) b.title else b.uri, 360, buf), .id = base + 1 + i, .icon = app.barIcon(b), .drags = true };
    }

    /// The app menu, below its button, with entry `highlighted` lit: what
    /// the shortcuts do, in Firefox's groups.
    fn openAppMenu(app: *App, highlighted: ?usize) void {
        app.menus.close();
        app.closeCompletion();
        const under = app.app_menu_rect;
        const a = app.menus.alloc();
        const t = app.tab();
        const has_page = t.uri().len > 0 and t.crashed == null;
        var zb: [32]u8 = undefined;
        const level = c.webkit_web_view_get_zoom_level(t.web_view);
        const reset = std.fmt.bufPrint(&zb, "Reset Zoom ({d}%)", .{@as(i64, @intFromFloat(@round(level * 100)))}) catch "Reset Zoom";
        const head = [_]menu.Item{
            .{ .label = "New Tab", .id = @intFromEnum(AppAction.new_tab), .key = "Ctrl+T" },
            .{ .label = "New Window", .id = @intFromEnum(AppAction.new_window), .key = "Ctrl+N" },
            .{ .label = "New Private Window", .id = @intFromEnum(AppAction.private_window), .key = "Ctrl+Shift+N" },
            .{ .separator = true },
            .{ .label = "Bookmarks", .sub = app.bookmarksItems(a, app_bookmarks) catch return },
            .{ .label = "History", .sub = app.historyItems(a, app_history) catch return },
            .{ .label = "Downloads", .id = @intFromEnum(AppAction.downloads), .key = "Ctrl+J" },
            .{ .label = "Add-ons", .id = @intFromEnum(AppAction.addons), .key = "Ctrl+Shift+A", .enabled = app.addons != null },
            .{ .label = "Settings", .id = @intFromEnum(AppAction.settings), .key = "Ctrl+," },
            .{ .separator = true },
            .{ .label = "Zoom In", .id = @intFromEnum(AppAction.zoom_in), .key = "Ctrl+=" },
            .{ .label = "Zoom Out", .id = @intFromEnum(AppAction.zoom_out), .key = "Ctrl+-" },
            .{ .label = a.dupe(u8, reset) catch return, .id = @intFromEnum(AppAction.zoom_reset), .key = "Ctrl+0" },
            .{ .label = "Full Screen", .id = @intFromEnum(AppAction.fullscreen), .key = "Ctrl+Shift+F", .check = app.win.fullscreen },
            .{ .label = "Bookmarks Toolbar", .sub = a.dupe(menu.Item, &app.barItems(false)) catch return },
            .{ .separator = true },
            .{ .label = "Save Page", .id = @intFromEnum(AppAction.save), .key = "Ctrl+S", .enabled = has_page },
            .{ .label = "Find in Page…", .id = @intFromEnum(AppAction.find), .key = "Ctrl+F" },
            .{ .label = "View Page Source", .id = @intFromEnum(AppAction.source), .key = "Ctrl+U", .enabled = has_page },
        };
        // What Kagi does with the page, while it is the search engine.
        const with_kagi = [_]menu.Item{
            .{ .separator = true },
            .{ .label = "Summarize Page with Kagi", .id = @intFromEnum(AppAction.kagi_summarize), .enabled = has_page },
            .{ .label = "Translate Page with Kagi", .id = @intFromEnum(AppAction.kagi_translate), .enabled = has_page },
        };
        const tail = [_]menu.Item{
            .{ .separator = true },
            .{ .label = "Quit", .id = @intFromEnum(AppAction.quit), .key = "Ctrl+Q" },
        };
        const items = std.mem.concat(a, menu.Item, &.{ &head, if (app.settings.usesKagi()) &with_kagi else &.{}, &tail }) catch return;
        app.menu_for = .app;
        app.menus.open(app.win, .{ .anchor = .{ under.x, under.y + under.h, under.w, 1 }, .end = true }, items, 0, highlighted, app.menuTarget());
    }

    /// The app menu's entries choosing when the bookmarks toolbar shows,
    /// the one chosen checked, `indent`ed under a group's title. A
    /// private window shows them but changes none, as its Settings do.
    fn barItems(app: *const App, indent: bool) [3]menu.Item {
        var items: [3]menu.Item = undefined;
        for (&items, settings.bar_names, 0..) |*it, name, i| it.* = .{
            .label = name,
            .id = @intFromEnum(AppAction.bar_always) + i,
            .check = @intFromEnum(app.settings.bookmarks_bar) == i,
            .enabled = !app.private,
            .indent = indent,
        };
        return items;
    }

    /// The menu of a right click on the toolbar, at `at`: when the
    /// bookmarks toolbar shows, after New Folder… when it is `on_bar`.
    fn openToolbarMenu(app: *App, at: ui.Point, on_bar: bool) void {
        app.menus.close();
        app.closeCompletion();
        const folder = [_]menu.Item{
            .{ .label = "New Folder…", .id = app_bookmarks + new_folder },
            .{ .separator = true },
        };
        const title = [_]menu.Item{.{ .label = "Bookmarks Toolbar", .group = true }};
        const items = std.mem.concat(app.menus.alloc(), menu.Item, &.{ if (on_bar) &folder else &.{}, &title, &app.barItems(true) }) catch return;
        app.menu_for = .app;
        app.menus.open(app.win, .{ .anchor = .{ at.x, at.y, 1, 1 } }, items, 0, null, app.menuTarget());
    }

    /// Shows the bookmarks toolbar as `b` says from now on, in every
    /// browser running.
    fn setBookmarksBar(app: *App, b: settings.BookmarksBar) void {
        app.settings.bookmarks_bar = b;
        app.settings.save();
        app.redraw();
    }

    /// The bookmarks toolbar in `r`: a button for each bookmark and
    /// folder on it that fits, then » for a menu of the rest. A click
    /// opens a bookmark, or a menu of a folder's bookmarks; a middle
    /// click opens it, or all of them, in new tabs.
    fn bookmarksBar(app: *App, r: Rect) void {
        const u = &app.ui;
        const f = u.theme.fonts.normal;
        const bm = &app.bookmarks;
        const list = bm.items.items;
        const more_w = u.buttonWidth("»", r.h);
        // Lay out the buttons that fit, `at` holding each one's entry;
        // the rest, from `rest` on, go in »'s menu.
        var rects: [128]Rect = undefined;
        var at: [128]usize = undefined;
        var shown: usize = 0;
        var x = r.x;
        var rest: usize = 0;
        while (rest < list.len and shown < rects.len) : (rest = bm.end(rest)) {
            var buf: [256]u8 = undefined;
            const s = ui.fit(f, barLabel(list[rest]), 160, &buf);
            const bw = if (app.barIcon(list[rest]) != null) u.iconButtonWidth(s, app.faviconSize(), r.h) else u.buttonWidth(s, 24);
            // The last needs no room for » after it.
            const room = r.x + r.w - x - (if (bm.end(rest) < list.len) more_w + 4 else 0);
            if (bw > room) break;
            rects[shown] = .{ .x = x, .y = r.y, .w = bw, .h = r.h };
            at[shown] = rest;
            shown += 1;
            x += bw + 4;
        }
        // An entry held and moved is dragged; let go, it moves to where
        // the marker is, or into the folder outlined, instead of opening.
        if (app.bar_drag == null and u.event == .motion) for (at[0..shown]) |e| {
            if (u.active == Id.of("bookmark", e) and @abs(u.pointer.x - u.press.x) > 4) {
                app.startBarDrag(e, app.win);
                u.changed = true;
                break;
            }
        };
        // The button of the folder a bookmark dragged goes into.
        var into: ?usize = null;
        if (app.bar_drag) |from| {
            if (u.active != Id.of("bookmark", from)) {
                app.bar_drag = null;
            } else {
                // Over the middle half of another folder, into it; otherwise the
                // slot before the first button whose middle is right of
                // the pointer.
                var slot: usize = shown;
                for (rects[0..shown], at[0..shown], 0..) |br, e, k| {
                    const q = @divTrunc(br.w, 4);
                    if (list[e].folder and e != from and u.pointer.x >= br.x + q and u.pointer.x < br.x + br.w - q) {
                        into = k;
                        break;
                    }
                    if (u.pointer.x < br.x + @divTrunc(br.w, 2)) {
                        slot = k;
                        break;
                    }
                }
                // Held over the middle of a folder's button, it opens to
                // drop in, and stays open while over any of the button.
                if (u.event == .motion) {
                    var over: ?Spring = null;
                    for (rects[0..shown], at[0..shown], 0..) |br, e, k| {
                        if (br.contains(u.pointer) and (into == k or app.drop_menu == e)) over = .{ .e = e, .under = br };
                    }
                    app.springTo(over);
                }
                if (u.event == .release) {
                    u.event = .none;
                    u.active = null;
                    u.changed = true;
                    app.bar_drag = null;
                    app.moveBookmark(from, if (slot < shown) at[slot] else rest, if (into) |k| at[k] else null);
                    return;
                }
                if (u.event == .motion) u.changed = true;
                if (u.painting() and shown > 0 and into == null) {
                    const mx = if (slot < shown) rects[slot].x - 3 else rects[shown - 1].x + rects[shown - 1].w + 1;
                    u.fill(.{ .x = mx, .y = r.y, .w = 2, .h = r.h }, u.theme.palette.focus);
                }
            }
        }
        for (at[0..shown], rects[0..shown]) |e, br| {
            const b = list[e];
            var buf: [256]u8 = undefined;
            const s = ui.fit(f, barLabel(b), 160, &buf);
            if (u.event == .press and u.event.press.button == c.BTN_MIDDLE and br.contains(u.pointer)) {
                u.event = .none;
                if (b.folder) app.openFolderInTabs(e) else app.openInTab(b.uri);
            }
            if (u.event == .press and u.event.press.button == c.BTN_RIGHT and br.contains(u.pointer)) {
                u.event = .none;
                app.openBookmarkMenu(e, u.pointer);
            }
            // While dragged, the button is not pressed: it is not let go
            // on itself.
            const id = Id.of("bookmark", e);
            if (u.button(id, br, s, .{ .flat = true, .icon = app.barIcon(b), .icon_size = app.faviconSize() }) and app.bar_drag == null) {
                if (b.folder) {
                    u.menu_button = id;
                    app.openFolderMenu(br, e);
                } else app.openBookmark(e);
            }
        }
        if (into) |k| if (u.painting()) u.canvas().outline(rects[k], u.theme.palette.focus);
        if (rest < list.len) {
            const mr: Rect = .{ .x = r.x + r.w - more_w, .y = r.y, .w = more_w, .h = r.h };
            if (u.event == .press and u.event.press.button == c.BTN_LEFT and mr.contains(u.pointer)) {
                u.event = .none;
                u.menu_button = Id.of("bookmarks-more", 0);
                app.openBookmarkList(mr, rest);
            }
            _ = u.button(Id.of("bookmarks-more", 0), mr, "»", .{ .flat = true });
        }
        // A right click on the bar between its buttons adds a folder, or
        // chooses when the bar shows.
        if (u.event == .press and u.event.press.button == c.BTN_RIGHT and r.contains(u.pointer)) {
            u.event = .none;
            app.openToolbarMenu(u.pointer, true);
        }
    }

    /// What the bookmarks bar shows of entry `b`.
    fn barLabel(b: Bookmark) []const u8 {
        return if (b.title.len > 0) b.title else b.uri;
    }

    /// The icon the bookmarks bar and menus show for entry `b`: a folder's,
    /// or its page's, or a plain page's until the browser has seen it.
    fn barIcon(app: *App, b: Bookmark) ?*toolkit.raster.Image {
        return if (b.folder) app.icons.get(.folder, true) else app.favicons.get(b.uri) orelse app.icons.get(.@"text-html", true);
    }

    /// A menu, below `under`, of the bookmarks and folders on the bar
    /// from entry `from` on.
    fn openBookmarkList(app: *App, under: Rect, from: usize) void {
        app.menus.close();
        const items = app.bookmarkEntries(app.menus.alloc(), from, 0) catch return;
        app.menu_for = .bookmarks;
        app.menus.open(app.win, .{ .anchor = .{ under.x, under.y + under.h, under.w, 1 } }, items, 0, null, app.barMenuTarget());
    }

    /// A menu, below `under`, of folder `f`'s bookmarks.
    fn openFolderMenu(app: *App, under: Rect, f: usize) void {
        app.menus.close();
        const items = app.folderItems(app.menus.alloc(), f, 0) catch return;
        app.menu_for = .bookmarks;
        app.menus.open(app.win, .{ .anchor = .{ under.x, under.y + under.h, under.w, 1 } }, items, 0, null, app.barMenuTarget());
    }

    /// The target of the menus the bookmarks toolbar opens: an entry
    /// dragged off them is dragged along the bar, as its buttons are, to
    /// move it out of its folder.
    fn barMenuTarget(app: *App) menu.Target {
        var t = app.menuTarget();
        t.drag = onBarMenuDrag;
        return t;
    }

    fn onBarMenuDrag(ctx: *anyopaque, id: usize, from: *client.Surface) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.releaseMenu(null);
        // Ids are each entry's index plus one (`bookmarkEntries`).
        app.startBarDrag(id - 1, from);
    }

    /// Starts dragging entry `i`, held on `from`, a bar's button or a
    /// menu it opened: the compositor follows it, and the windows' drag
    /// handlers (`onDnd`, and the menus opened to drop in) take it.
    fn startBarDrag(app: *App, i: usize, from: *client.Surface) void {
        const b = app.bookmarks.items.items[i];
        app.bar_drag = i;
        app.ui.active = Id.of("bookmark", i);
        // Its address, for other programs; a folder has none.
        const items = [_]client.PayloadItem{.{ .mime = "text/uri-list", .data = b.uri }};
        const px: u32 = @intCast(app.faviconSize());
        const h: i32 = @intCast(px / 2);
        app.disp.startDrag(from, .{ .items = &items }, app.barIcon(b), .{ px, px }, h, h, .{ .ctx = app, .f = onBarDragDone });
        app.win.redraw();
    }

    /// The drag ended: dropped on the bar or a menu, or anywhere else,
    /// where it does nothing.
    fn onBarDragDone(ctx: *anyopaque) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.springTo(null);
        if (app.bar_drag == null) return;
        app.bar_drag = null;
        app.dragLeft();
    }

    /// The drag ended off the window: nothing there is held or under the
    /// pointer any more.
    fn dragLeft(app: *App) void {
        app.ui.active = null;
        app.ui.pointer = .{ .x = -1, .y = -1 };
        app.ui.flat_hot = null;
        app.win.redraw();
    }

    /// A drag over the window: only the bar's own, which moves along the
    /// bar and drops as its buttons did when dragged by hand.
    fn onDnd(ctx: *anyopaque, ev: client.Dnd) client.DndReply {
        const app: *App = @ptrCast(@alignCast(ctx));
        if (app.bar_drag == null) return .none;
        switch (ev) {
            .enter => |p| input(app, .{ .motion = .{ .x = p.x, .y = p.y } }),
            .motion => |p| input(app, .{ .motion = .{ .x = p.x, .y = p.y } }),
            .drop => |d| input(app, .{ .release = .{ .x = d.x, .y = d.y, .button = c.BTN_LEFT } }),
            // Into a menu it opened, maybe: that stays open.
            .leave => app.stopSpringTimer(),
        }
        return .move;
    }

    /// The drag is held over folder `to` on the bar, or none: its menu
    /// opens to drop in once it has been held there `spring_ms`. Off
    /// every folder, the menu it opened closes.
    fn springTo(app: *App, to: ?Spring) void {
        if (to) |s| {
            if (app.drop_menu == s.e and app.menus.isOpen()) return app.stopSpringTimer();
            if (app.spring) |p| if (p.e == s.e and app.spring_timer != 0) return;
            app.stopSpringTimer();
            app.spring = s;
            app.spring_timer = c.g_timeout_add(spring_ms, &onSpringTimer, app);
            return;
        }
        app.stopSpringTimer();
        if (app.drop_menu != null) {
            app.drop_menu = null;
            app.menus.close();
        }
    }

    fn stopSpringTimer(app: *App) void {
        if (app.spring_timer != 0) _ = c.g_source_remove(app.spring_timer);
        app.spring_timer = 0;
    }

    fn onSpringTimer(data: ?*anyopaque) callconv(.c) c.gboolean {
        const app: *App = @ptrCast(@alignCast(data));
        app.spring_timer = 0;
        const s = app.spring orelse return 0;
        if (app.bar_drag == null) return 0;
        app.menus.close();
        const items = app.folderItems(app.menus.alloc(), s.e, 0) catch return 0;
        app.menu_for = .bookmarks;
        app.drop_menu = s.e;
        app.menus.openForDrop(app.win, .{ .anchor = .{ s.under.x, s.under.y + s.under.h, s.under.w, 1 } }, items, 0, .{
            .ctx = app,
            .choose = onMenuChoose,
            .dismissed = onMenuDismissed,
            .drop = onMenuDrop,
        });
        return 0;
    }

    /// The drag was dropped at entry `id` of a menu it opened: into it,
    /// a folder, or just before or after it in its folder.
    fn onMenuDrop(ctx: *anyopaque, id: usize, where: menu.Where) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.drop_menu = null;
        app.releaseMenu(null);
        const from = app.bar_drag orelse return;
        app.bar_drag = null;
        app.closeEditor();
        const bm = &app.bookmarks;
        const to = id - 1;
        const depth = bm.items.items[to].depth;
        switch (where) {
            .into => bm.setFolder(from, to),
            .before => bm.moveTo(from, to, depth),
            .after => bm.moveTo(from, bm.end(to), depth),
        }
        app.dragLeft();
    }

    /// Opens the bookmarks in folder `f`, not in the folders in it, in
    /// new tabs, behind the one shown.
    fn openFolderInTabs(app: *App, f: usize) void {
        const bm = &app.bookmarks;
        var i = f + 1;
        while (i < bm.end(f)) : (i = bm.end(i)) if (!bm.items.items[i].folder) app.openInTab(bm.items.items[i].uri);
    }

    /// The menu of bookmark or folder `i` on the bookmarks toolbar, at
    /// `at`.
    fn openBookmarkMenu(app: *App, i: usize, at: ui.Point) void {
        app.menus.close();
        const a = app.menus.alloc();
        const bm = &app.bookmarks;
        const folder = bm.items.items[i].folder;
        const open = [_]menu.Item{
            .{ .label = "Open", .id = @intFromEnum(BookmarkAction.open) },
            .{ .label = "Open in New Tab", .id = @intFromEnum(BookmarkAction.open_tab) },
        };
        const open_all = [_]menu.Item{
            .{ .label = "Open All in Tabs", .id = @intFromEnum(BookmarkAction.open_tab), .enabled = hasBookmarks(bm, i) },
        };
        const items = std.mem.concat(a, menu.Item, &.{ if (folder) &open_all else &open, &.{
            .{ .separator = true },
            .{ .label = "Edit…", .id = @intFromEnum(BookmarkAction.edit) },
            .{ .label = "Move Left", .id = @intFromEnum(BookmarkAction.left), .enabled = i > 0 },
            .{ .label = "Move Right", .id = @intFromEnum(BookmarkAction.right), .enabled = bm.end(i) < bm.items.items.len },
            .{ .label = "New Folder…", .id = @intFromEnum(BookmarkAction.new_folder) },
            .{ .separator = true },
            .{ .label = "Delete", .id = @intFromEnum(BookmarkAction.delete) },
        } }) catch return;
        app.menu_for = .{ .bookmark = i };
        app.menus.open(app.win, .{ .anchor = .{ at.x, at.y, 1, 1 } }, items, 0, null, app.menuTarget());
    }

    /// Whether folder `f` holds a bookmark of its own.
    fn hasBookmarks(bm: *const Bookmarks, f: usize) bool {
        var i = f + 1;
        while (i < bm.end(f)) : (i = bm.end(i)) if (!bm.items.items[i].folder) return true;
        return false;
    }

    /// Shows the dialog that edits bookmark or folder `i`, or, when
    /// null, names a new folder, over the page.
    fn editBookmark(app: *App, i: ?usize) void {
        app.closeEditor();
        app.editor = bookmark_editor.Editor.init(gpa, &app.ui, &app.bookmarks, i) catch return;
        app.menus.close();
        app.closeCompletion();
        _ = app.platform.input(.leave);
        app.ui.focus = bookmark_editor.name_id;
        app.platform.focus(false);
        app.win.redraw();
    }

    /// Saves the editor's name, address and folder to its bookmark, or
    /// names its folder, or says why it cannot.
    fn saveEdit(app: *App) void {
        const ed = &(app.editor orelse return);
        const bm = &app.bookmarks;
        const name = std.mem.trim(u8, ed.name.text.items, " ");
        if (ed.folder) {
            // Where it goes, before a new one is added after all.
            const into = ed.chosenFolder(bm);
            const done: error{ OutOfMemory, Duplicate, Empty }!usize = if (ed.index) |i| (if (bm.update(i, "", name)) i else |e| e) else bm.addFolder(name);
            const i = done catch |e| {
                ed.problem = switch (e) {
                    error.Empty => "Enter a name.",
                    error.Duplicate, error.OutOfMemory => return,
                };
                return;
            };
            bm.setFolder(i, into);
            return app.closeEditor();
        }
        const i = ed.index.?;
        const uri = url.fromEntry(gpa, std.mem.trim(u8, ed.address.text.items, " "), app.home, app.settings.searchPrefix()) catch return orelse {
            ed.problem = "Enter an address.";
            return;
        };
        defer gpa.free(uri);
        bm.update(i, uri, name) catch |e| {
            ed.problem = switch (e) {
                error.Duplicate => "Another bookmark has that address.",
                error.Empty => "Enter an address.",
                error.OutOfMemory => return,
            };
            return;
        };
        bm.setFolder(i, ed.chosenFolder(bm));
        app.closeEditor();
    }

    fn closeEditor(app: *App) void {
        var ed = app.editor orelse return;
        ed.deinit(gpa);
        app.editor = null;
        if (app.ui.focus == bookmark_editor.name_id or app.ui.focus == bookmark_editor.address_id) app.ui.focus = null;
        app.platform.focus(app.win.focused and app.pageHasKeyboard());
        app.win.redraw();
    }

    /// Moves entry `from` onto the bar, before entry `to`, or, with
    /// `into`, into that folder.
    fn moveBookmark(app: *App, from: usize, to: usize, into: ?usize) void {
        app.closeEditor();
        if (into) |f| app.bookmarks.setFolder(from, f) else app.bookmarks.moveTo(from, to, 0);
        app.win.redraw();
    }

    /// Loads bookmark `i` in the tab shown.
    fn openBookmark(app: *App, i: usize) void {
        const z = gpa.dupeSentinel(u8, app.bookmarks.items.items[i].uri, 0) catch return;
        defer gpa.free(z);
        app.loadUri(z);
    }

    /// Opens `uri` in a new tab at the end, behind the one shown.
    /// Ctrl+S: the page shown, saved as a download into the download
    /// folder.
    fn savePage(app: *App) void {
        const t = app.tab();
        if (t.uri().len == 0 or t.crashed != null) return;
        const z = gpa.dupeSentinel(u8, t.uri(), 0) catch return;
        defer gpa.free(z);
        // The network session's download-started adds it to the list.
        if (c.webkit_web_view_download_uri(t.web_view, z.ptr)) |dl| c.g_object_unref(dl);
    }

    /// Ctrl+U: the source of the page shown, as text in a tab of its own.
    fn viewSource(app: *App) void {
        const t = app.tab();
        if (t.uri().len == 0 or t.crashed != null) return;
        const res = c.webkit_web_view_get_main_resource(t.web_view) orelse return;
        const uri = gpa.dupe(u8, t.uri()) catch return;
        const req = gpa.create(SourceRequest) catch {
            gpa.free(uri);
            return;
        };
        req.* = .{ .app = app, .uri = uri };
        c.webkit_web_resource_get_data(res, null, &onSourceData, req);
    }

    const SourceRequest = struct { app: *App, uri: []u8 };

    fn onSourceData(src: [*c]c.GObject, result: ?*c.GAsyncResult, data: c.gpointer) callconv(.c) void {
        const req: *SourceRequest = @ptrCast(@alignCast(data));
        defer {
            gpa.free(req.uri);
            gpa.destroy(req);
        }
        var len: usize = 0;
        const bytes = c.webkit_web_resource_get_data_finish(@ptrCast(src), result, &len, null) orelse return;
        defer c.g_free(bytes);
        const html = sourcePage(gpa, req.uri, bytes[0..len]) catch return;
        defer gpa.free(html);
        const app = req.app;
        const t = app.newTab(null, null) catch return;
        // The source has no address of its own, but is no start page.
        t.start = false;
        c.webkit_web_view_load_html(t.web_view, html.ptr, null);
        app.select(app.indexOf(t).?);
    }

    pub fn openInTab(app: *App, uri: []const u8) void {
        const z = gpa.dupeSentinel(u8, uri, 0) catch return;
        defer gpa.free(z);
        _ = app.newTab(z, null) catch {};
    }

    /// Kagi's Summarizer or Translate for the page at `page`, in a tab of
    /// its own, shown.
    fn withKagi(app: *App, action: kagi.Action, page: []const u8) void {
        if (page.len == 0) return;
        const z = kagi.pageUri(gpa, action, page) catch return;
        defer gpa.free(z);
        app.showInTab(z);
    }

    /// Opens `uri` in a new tab, at the end, and shows it.
    fn showInTab(app: *App, uri: [:0]const u8) void {
        const t = app.newTab(uri, null) catch return;
        app.select(app.indexOf(t).?);
    }

    /// Ctrl+D: bookmarks the page shown, or removes its bookmark.
    fn toggleBookmark(app: *App) void {
        const t = app.tab();
        const uri = t.uri();
        if (uri.len == 0) return;
        _ = app.bookmarks.toggle(uri, t.title());
        app.win.redraw();
    }

    /// Ctrl+, and the toolbar's button: the Settings window, at the
    /// section it last showed.
    pub fn openSettings(app: *App) void {
        app.openSettingsAt(app.settings_section);
    }

    /// Opens the Settings window at `section`, or brings it forward.
    fn openSettingsAt(app: *App, section: settings_window.Section) void {
        app.menus.close();
        app.closeCompletion();
        if (app.settings_window) |w| return w.raise(section);
        app.settings_section = section;
        app.settings_window = settings_window.Window.open(app, section) catch |err| {
            std.log.err("the settings could not be opened: {t}", .{err});
            return;
        };
    }

    /// The Settings window's Add-ons section, while the window is open.
    fn addonsPage(app: *App) ?*addons_page.Page {
        const w = app.settings_window orelse return null;
        return &w.addons;
    }

    /// Redraws the browser's window and the Settings window.
    pub fn redraw(app: *App) void {
        app.win.redraw();
        if (app.settings_window) |w| w.redraw();
    }

    /// Keeps and applies what the Settings window changed.
    pub fn settingsOutcome(app: *App, p: *settings.Page, out: settings.Page.Outcome) void {
        switch (out) {
            .none, .close, .manage_data => return,
            .clear_permissions => {
                app.permissions.clear();
                p.note = "Sites will ask again before they use your camera, your location and the like.";
                return;
            },
            .clear_data => {
                // Cookies, caches and the sites' storage; the history
                // and the bookmarks' icons stay.
                const dm = c.webkit_network_session_get_website_data_manager(app.net);
                c.webkit_website_data_manager_clear(dm, c.WEBKIT_WEBSITE_DATA_ALL, 0, null, @ptrCast(&onDataCleared), app);
                p.note = "Cookies, caches and the sites' storage were cleared.";
                return;
            },
            .changed => app.applySettings(app.settings.zoomLevel()),
            .zoom => |old| app.applySettings(old),
        }
        app.settings.save();
    }

    /// The sites' data was cleared: a Session Link signs Kagi in again.
    fn onDataCleared(src: ?*c.GObject, res: ?*c.GAsyncResult, app: *App) callconv(.c) void {
        _ = c.webkit_website_data_manager_clear_finish(@ptrCast(src), res, null);
        app.signInToKagi();
    }

    /// Signs the pages into Kagi with the Session Link in the settings,
    /// if there is one.
    fn signInToKagi(app: *App) void {
        if (app.settings.kagi_token.len > 0) kagi.signIn(app.net, app.settings.kagi_token);
    }

    /// Puts the settings to use. Tabs at `old_zoom`, the level pages
    /// opened at before, go to the new one; those zoomed by hand stay.
    fn applySettings(app: *App, old_zoom: f64) void {
        if (app.blocker) |b| b.setEnabled(app.settings.block_ads);
        if (@abs(app.settings.zoomLevel() - old_zoom) > 0.001) {
            for (app.tabs.items) |t| if (@abs(c.webkit_web_view_get_zoom_level(t.web_view) - old_zoom) < 0.001)
                c.webkit_web_view_set_zoom_level(t.web_view, app.settings.zoomLevel());
        }
        app.downloads.folder = app.settings.download_dir;
        app.downloads.ask = app.settings.ask_download;
        app.applyWebSettings();
        app.signInToKagi();
        app.redraw();
    }

    /// Watches the settings file, so what another browser running saves
    /// reaches this one.
    fn watchSettings(app: *App) void {
        const p = app.settings.path orelse return;
        const file = c.g_file_new_for_path(p.ptr) orelse return;
        defer c.g_object_unref(file);
        const m = c.g_file_monitor_file(file, c.G_FILE_MONITOR_NONE, null, null) orelse return;
        connect(m, "changed", &onSettingsFile, app);
    }

    /// The settings file was written, replaced or removed: it is read
    /// again, and what changed is put to use. This browser's own saves
    /// read back the same and change nothing.
    fn onSettingsFile(_: *c.GFileMonitor, _: *c.GFile, _: ?*c.GFile, _: c.GFileMonitorEvent, app: *App) callconv(.c) void {
        const old_zoom = app.settings.zoomLevel();
        if (!app.settings.reload()) return;
        app.applySettings(old_zoom);
        if (app.settings_window) |w| w.page.reloaded(gpa, w.ui.focus, &app.settings);
    }

    /// The add-ons' toolbar buttons, ending at `right`; returns the
    /// width they take. A click opens the add-on's pop-up under its
    /// button, or tells it it was clicked.
    fn actionButtons(app: *App, right: i32, y: i32) i32 {
        const e = app.addons orelse return 0;
        const u = &app.ui;
        const bh = app.bar_h;
        var n: i32 = 0;
        for (e.addons.items) |a| {
            if (a.running and a.manifest.browser_action != null) n += 1;
        }
        if (n == 0) return 0;
        var x = right - n * (bh + 2);
        const w = n * (bh + 2);
        for (e.addons.items, 0..) |a, i| {
            if (!a.running or a.manifest.browser_action == null) continue;
            const r: Rect = .{ .x = x, .y = y, .w = bh, .h = bh };
            x += bh + 2;
            const label = if (a.action.title.len > 0) a.action.title else a.name;
            // Its initial, when it has no icon.
            const short = label[0..if (label.len > 0) std.unicode.utf8ByteSequenceLength(label[0]) catch 1 else 0];
            if (u.event == .press and r.contains(u.pointer) and e.dismissed == a) {
                // The press that closed its pop-up does not open it again.
                u.event = .none;
                continue;
            }
            // One with a pop-up opens it on the press, as a menu opens,
            // and shows pushed while it is open.
            const id = Id.of("addon-action", i);
            const has_popup = a.action.popup.len > 0;
            const open = e.popup_addon == a or e.popup_pending == a;
            if (open) u.menu_button = id else if (u.menu_button == id) u.menu_button = null;
            if (u.button(id, r, short, .{ .enabled = a.action.enabled, .menu = has_popup, .icon = a.action.icon, .icon_size = @intCast(app.icons.px) })) addons.actionClicked(e, a);
            if (a.action.badge.len > 0 and u.painting()) {
                const f = u.theme.fonts.normal;
                var buf: [256]u8 = undefined;
                const txt = ui.fit(f, a.action.badge, bh, &buf);
                const tw = ui.textWidth(f, txt) + 4;
                const th: i32 = @intCast(f.height);
                const br: Rect = .{ .x = r.x + r.w - tw, .y = r.y + r.h - th, .w = tw, .h = th };
                const col = a.action.badge_color;
                u.fill(br, .{ .r = col[0], .g = col[1], .b = col[2] });
                u.text(f, br.x + 2, br.y, .{ .r = 255, .g = 255, .b = 255 }, txt);
            }
            if (e.popup_addon == a) addons.placePopup(e, r);
        }
        return w;
    }

    /// Ctrl+Shift+A: the Settings window's Add-ons section; nothing in a
    /// private window, which runs no add-ons.
    pub fn openAddons(app: *App) void {
        const e = app.addons orelse return;
        addons.closePopup(e);
        app.openSettingsAt(.addons);
    }

    /// Does what the Add-ons section asked.
    pub fn addonsOutcome(app: *App, ap: *addons_page.Page, out: addons_page.Page.Outcome) void {
        const e = app.addons orelse return;
        switch (out) {
            .none, .close => {},
            .auto_update => app.settings.save(),
            .install => {
                const path = std.mem.trim(u8, ap.path.text.items, " \t");
                if (path.len == 0) {
                    ap.setNote("Enter the path or address of an .xpi file.");
                } else if (std.mem.startsWith(u8, path, "https://") or std.mem.startsWith(u8, path, "http://")) {
                    if (app.updates) |up| if (gpa.dupeSentinel(u8, path, 0)) |z| {
                        defer gpa.free(z);
                        up.fetch(z);
                        ap.setNote("Downloading the add-on…");
                    } else |_| {};
                } else if (e.stage(path)) |st| {
                    onAddonStaged(app, st, .install);
                } else |err| ap.setNoteFmt("{s} could not be installed: {t}", .{ path, err });
            },
            .confirm => if (app.pending_install) |st| {
                app.pending_install = null;
                const updating = st.replaces != null;
                if (e.commit(st)) |a| {
                    if (updating) ap.setNoteFmt("{s} was updated to {s}.", .{ a.name, a.manifest.version }) else ap.installed(a, e);
                } else |err| ap.setNoteFmt("The add-on could not be installed: {t}", .{err});
            },
            .cancel => if (app.pending_install) |st| {
                app.pending_install = null;
                st.discard();
            },
            .check => if (app.updates) |up| {
                ap.checked = true;
                ap.setNote("Checking for updates…");
                up.check();
            },
            .update => |i| if (app.updates) |up| up.update(e.addons.items[i].id),
            .update_all => if (app.updates) |up| for (e.addons.items) |a| up.update(a.id),
            .toggle => |i| e.setEnabled(e.addons.items[i], !e.addons.items[i].enabled),
            .options => |i| {
                // In a tab of the browser's window, brought forward.
                _ = addons.openOptions(e, e.addons.items[i]);
                app.disp.activate(app.win);
            },
            .remove => |i| {
                ap.setNoteFmt("{s} was removed.", .{e.addons.items[i].name});
                e.uninstall(e.addons.items[i]);
            },
        }
        app.redraw();
    }

    /// An add-on was downloaded (or read from a file) and unpacked: an
    /// update that asks for nothing new is installed, and the Add-ons
    /// page asks about anything else, but for a daily update, which
    /// waits on the page's Update button instead.
    fn onAddonStaged(ctx: *anyopaque, st: *addons.Staged, kind: addon_updates.Kind) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        const e = app.addons orelse return st.discard();
        if (kind != .install and st.replaces != null and st.new_permissions.len == 0) {
            var name_buf: [256]u8 = undefined;
            const name = name_buf[0..@min(st.name.len, name_buf.len)];
            @memcpy(name, st.name[0..name.len]);
            if (e.commit(st)) |a| {
                if (app.addonsPage()) |ap| ap.setNoteFmt("{s} was updated to {s}.", .{ a.name, a.manifest.version });
            } else |err| if (app.addonsPage()) |ap| ap.setNoteFmt("{s} could not be updated: {t}", .{ name, err });
            app.redraw();
            return;
        }
        if (kind == .auto_update) {
            std.log.info("{s} {s} asks for more ({s}): it waits for Update on the Add-ons page", .{ st.name, st.manifest.version, st.new_permissions });
            return st.discard();
        }
        app.openAddons();
        if (app.pending_install) |old| old.discard();
        app.pending_install = st;
        if (app.addonsPage()) |ap| ap.note_len = 0;
        app.redraw();
    }

    fn onAddonNote(ctx: *anyopaque, msg: []const u8) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.openAddons();
        if (app.addonsPage()) |ap| ap.setNote(msg);
        app.redraw();
    }

    fn onUpdatesChanged(ctx: *anyopaque) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        if (app.addonsPage()) |ap| if (app.updates) |u| if (ap.checked and !u.checking()) {
            ap.checked = false;
            const n = u.available();
            if (n == 0) ap.setNote("Every add-on is up to date.") else ap.setNoteFmt("{d} add-on{s} can be updated.", .{ n, if (n == 1) "" else "s" });
        };
        app.redraw();
    }

    /// Gives the pages what the settings allow them.
    fn applyWebSettings(app: *App) void {
        c.webkit_settings_set_enable_javascript(app.web_settings, @intFromBool(app.settings.javascript));
        c.webkit_settings_set_zoom_text_only(app.web_settings, @intFromBool(app.settings.zoom_text_only));
        const ctx = c.webkit_web_context_get_default();
        c.webkit_web_context_set_spell_checking_enabled(ctx, @intFromBool(app.settings.spell_check));
        if (app.settings.spell_check) if (app.settings.spelling()) |lang| {
            var langs = [_:null]?[*:0]const u8{lang.ptr};
            c.webkit_web_context_set_spell_checking_languages(ctx, @ptrCast(&langs));
        };
        c.webkit_network_session_set_itp_enabled(app.net, @intFromBool(app.settings.limit_tracking));
        // The web processes running; those to come ask (onInitExtensions).
        c.webkit_web_context_send_message_to_all_extensions(ctx, c.webkit_user_message_new("privacy-signals", c.g_variant_new_boolean(@intFromBool(app.settings.privacy_signals))));
    }

    /// A web process starts: its extension (src/web_extension.c) is told
    /// whether to send DNT and Sec-GPC.
    fn onInitExtensions(ctx: *c.WebKitWebContext, app: *App) callconv(.c) void {
        c.webkit_web_context_set_web_process_extensions_initialization_user_data(ctx, c.g_variant_new_boolean(@intFromBool(app.settings.privacy_signals)));
    }

    /// Alt+Home and the Home button: the home page the settings name.
    fn goHome(app: *App) void {
        if (app.settings.home_page.len == 0) return;
        app.load(app.settings.home_page) catch {};
    }

    /// Ctrl+Shift+Y: the downloads page, over the page shown.
    fn showDownloads(app: *App) void {
        app.dropHistoryPage();
        app.downloads_page = true;
        app.menus.close();
        app.closeCompletion();
        _ = app.platform.input(.leave);
        app.ui.focus = null;
        app.platform.focus(false);
        app.win.redraw();
    }

    fn closeDownloads(app: *App) void {
        if (!app.downloads_page) return;
        app.downloads_page = false;
        app.platform.focus(app.win.focused and app.pageHasKeyboard());
        app.win.redraw();
    }

    /// Ctrl+L and the like: the address field has the keyboard, its text
    /// chosen to type over, shown from its start as other browsers show
    /// it, not scrolled to the cursor at its end.
    fn focusAddress(app: *App) void {
        app.ui.focus = address_id;
        app.address.select(0, app.address.text.items.len);
        app.address.view_position = 0;
        app.platform.focus(false);
        app.win.redraw();
    }

    fn goBack(app: *App) void {
        c.webkit_web_view_go_back(app.tab().web_view);
    }

    fn goForward(app: *App) void {
        c.webkit_web_view_go_forward(app.tab().web_view);
    }

    /// Reloads the page shown, from the network when `fresh`.
    fn reload(app: *App, fresh: bool) void {
        app.reloadTab(app.tab(), fresh);
    }

    fn reloadTab(app: *App, t: *Tab, fresh: bool) void {
        if (t.asleep != null) return app.wake(t);
        if (fresh) c.webkit_web_view_reload_bypass_cache(t.web_view) else c.webkit_web_view_reload(t.web_view);
    }

    /// Ctrl+Shift+H: the history page, over the page shown.
    fn showHistory(app: *App) void {
        if (app.history_page != null) return;
        app.downloads_page = false;
        app.history_page = .init(&app.ui);
        app.menus.close();
        app.closeCompletion();
        _ = app.platform.input(.leave);
        app.ui.focus = history_page.field_id;
        app.platform.focus(false);
        app.win.redraw();
    }

    fn dropHistoryPage(app: *App) void {
        if (app.history_page) |*h| h.deinit() else return;
        app.history_page = null;
        if (app.ui.focus == history_page.field_id) app.ui.focus = null;
    }

    fn closeHistoryPage(app: *App) void {
        if (app.history_page == null) return;
        app.dropHistoryPage();
        app.platform.focus(app.win.focused and app.pageHasKeyboard());
        app.win.redraw();
    }

    /// Opens the page shown in spite of its certificate, and any other of
    /// its host's with the same one, until the browser quits.
    fn trustCertificate(app: *App) void {
        const e = app.tab().failed orelse return;
        const g = c.g_uri_parse(e.uri.ptr, c.G_URI_FLAGS_NON_DNS, null) orelse return;
        defer c.g_uri_unref(g);
        c.webkit_network_session_allow_tls_certificate_for_host(app.net, e.certificate, c.g_uri_get_host(g));
        c.webkit_web_view_load_uri(app.tab().web_view, e.uri.ptr);
    }

    /// Says `text` over the page for a while.
    pub fn say(app: *App, text: []const u8) void {
        const t = gpa.dupe(u8, text) catch return;
        if (app.toast) |old| gpa.free(old);
        app.toast = t;
        if (app.toast_timer != 0) _ = c.g_source_remove(app.toast_timer);
        app.toast_timer = c.g_timeout_add_seconds(6, &onToastTimeout, app);
        app.win.redraw();
    }

    fn onToastTimeout(data: ?*anyopaque) callconv(.c) c.gboolean {
        const app: *App = @ptrCast(@alignCast(data));
        app.toast_timer = 0;
        app.hush();
        return 0;
    }

    fn hush(app: *App) void {
        if (app.toast) |t| gpa.free(t);
        app.toast = null;
        app.win.redraw();
    }

    // ---- covering the screen ----

    /// The window began or stopped covering the screen.
    fn onFullscreened(ctx: *anyopaque, on: bool) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.reveal = false;
        if (!on) app.page_fullscreen = false;
        app.platform.fullscreened();
        app.win.redraw();
    }

    /// Covers the screen with the window, or stops it or the page doing so.
    fn toggleFullscreen(app: *App) void {
        if (app.platform.full != null) app.platform.endFullscreen() else app.win.setFullscreen(!app.win.fullscreen);
    }

    /// The page shown wants to cover the screen, or no longer does.
    fn onPageFullscreen(ctx: *anyopaque) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.win.redraw();
        if (app.platform.full == null) {
            if (app.toast != null) app.hush();
            // Unless it did before the page asked.
            if (app.page_fullscreen) app.win.setFullscreen(false);
            app.page_fullscreen = false;
            return;
        }
        app.menus.close();
        app.closeCompletion();
        app.ui.focus = null;
        if (!app.win.fullscreen) {
            app.page_fullscreen = true;
            app.win.setFullscreen(true);
        }
        app.platform.focus(app.win.focused and app.pageHasKeyboard());
        // Said so that a page cannot pass for the desktop.
        var buf: [300]u8 = undefined;
        const host = script_dialog.hostOf(app.tab().uri());
        app.say(std.fmt.bufPrint(&buf, "{s} covers the screen. Press Esc to go back.", .{if (host.len > 0) host else "This page"}) catch "Press Esc to go back.");
    }

    /// Zooms the page shown a step in or out, or back to the level pages
    /// open at.
    fn zoom(app: *App, how: enum { in, out, reset }) void {
        const wv = app.tab().web_view;
        const level = c.webkit_web_view_get_zoom_level(wv);
        c.webkit_web_view_set_zoom_level(wv, switch (how) {
            .in => zoomStep(level, true),
            .out => zoomStep(level, false),
            .reset => app.settings.zoomLevel(),
        });
        app.win.redraw();
    }

    /// The tabs over `r`, the button that opens one, and the page below
    /// them; returns where the page's contents go.
    fn tabBar(app: *App, r: Rect) Rect {
        const u = &app.ui;
        // Out of memory, this pass goes without the tabs and the page's
        // frame; the next one draws them.
        const titles = u.arena.allocator().alloc([]const u8, app.tabs.items.len) catch return ui.tabs.content(u, r, page_tabs);
        const marks = u.arena.allocator().alloc(ui.tabs.Mark, app.tabs.items.len) catch return ui.tabs.content(u, r, page_tabs);
        const now = c.g_get_monotonic_time();
        for (titles, marks, app.tabs.items, 0..) |*s, *m, t, i| {
            s.* = t.title();
            const uri = t.uri();
            m.* = .{
                .icon = if (uri.len == 0) null else app.favicons.get(uri) orelse app.icons.get(.@"text-html", true),
                // The shown tab's is along the address field.
                .progress = if (i != app.current and t.asleep == null and c.webkit_web_view_is_loading(t.web_view) != 0) @floatCast(c.webkit_web_view_get_estimated_load_progress(t.web_view)) else null,
                .sound = t.sound(),
                .microphone = t.marks(.microphone, now),
                .camera = t.marks(.camera, now),
                .pinned = t.pinned,
            };
        }
        var o = page_tabs;
        o.marks = marks;
        const action = ui.tabs.tabs(u, .of("tabs", 0), r, titles, app.current, &app.tab_state, o);
        if (app.tab_state.asked) |asked| switch (asked) {
            .move => |m| app.moveTab(m.from, m.to),
            .menu => |i| app.openTabMenu(i),
            .sound => |i| app.toggleMute(app.tabs.items[i]),
        };
        switch (action) {
            .none => {},
            .select => |i| app.select(i),
            .close => |i| app.closeTab(i),
            .new => app.openBlank(),
        }
        return ui.tabs.content(u, r, page_tabs);
    }

    /// A blank tab, shown, with the address field ready to type in.
    fn openBlank(app: *App) void {
        // The home page when the settings name one, with the address
        // field ready to type in either way.
        const h = url.fromEntry(gpa, app.settings.home_page, app.home, app.settings.searchPrefix()) catch null;
        defer if (h) |s| gpa.free(s);
        const t = app.newTab(h, null) catch return;
        app.ui.focus = address_id;
        app.select(app.indexOf(t).?);
    }

    // ---- the window's callbacks ----

    fn paint(ctx: *anyopaque, p: *ui.Paint) ?Rect {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.paint_to = p;
        app.dialog_rect = null;
        if (!app.menus.isOpen()) app.favicons.sweep();
        defer app.paint_to = null;
        app.ui.begin(.none, p.surface());
        app.pass() catch |e| std.log.err("drawing the window: {t}", .{e});
        app.ui.end();
        app.ui.changed = false;
        return app.dialog_rect;
    }

    /// The completion list, over the page.
    fn overlay(ctx: *anyopaque, p: *ui.Paint) ?Rect {
        const app: *App = @ptrCast(@alignCast(ctx));
        // The menu of the tabs, which lies over the toolbar and the page.
        if (app.ui.menu != null) {
            defer app.ui.surface = null;
            return app.ui.overlay(p.surface());
        }
        const co = &app.completion;
        if (!co.open) return app.linkBubble(p);
        const u = &app.ui;
        u.surface = p.surface();
        defer u.surface = null;
        co.draw(u, p.canvas(), settings.engines[app.settings.engine].name, .{
            .ctx = app,
            .favicon = struct {
                fn get(p_app: *anyopaque, uri: []const u8) ?*toolkit.raster.Image {
                    const a: *App = @ptrCast(@alignCast(p_app));
                    return a.favicons.get(uri);
                }
            }.get,
            .search = app.icons.get(.@"system-search", true),
            .star = app.icons.get(.starred, true),
            .page = app.icons.get(.@"text-html", true),
        });
        return co.rect;
    }

    /// The address of the link under the pointer, in a bubble at the foot
    /// of the page, as other browsers tell it.
    fn linkBubble(app: *App, p: *ui.Paint) ?Rect {
        if (app.toast) |msg| if (app.tabs.items.len > 0) {
            const u = &app.ui;
            const pal = &u.theme.palette;
            const f = u.theme.fonts.normal;
            const pr = app.platform.rect;
            var buf: [256]u8 = undefined;
            const s = ui.fit(f, msg, @max(40, pr.w - 40), &buf);
            const h: i32 = @as(i32, @intCast(f.height)) + 12;
            const w = ui.textWidth(f, s) + 20;
            const r: Rect = .{ .x = pr.x + pr.w - w - 8, .y = pr.y + 8, .w = w, .h = h };
            u.surface = p.surface();
            defer u.surface = null;
            const cv = p.canvas();
            cv.fill(r, pal.menu);
            cv.outline(r, pal.outline);
            u.text(f, r.x + 10, r.y + 6, pal.black, s);
            return r;
        };
        const link = app.hover_link orelse return null;
        if (app.tabs.items.len == 0 or app.pageBlocked()) return null;
        const u = &app.ui;
        const pal = &u.theme.palette;
        const f = u.theme.fonts.normal;
        const pr = app.platform.rect;
        var buf: [256]u8 = undefined;
        const s = ui.fit(f, link, @max(40, @divTrunc(pr.w * 2, 3) - 12), &buf);
        const h: i32 = @as(i32, @intCast(f.height)) + 6;
        // Over the page's outline at the left and the foot, not beside it.
        const r: Rect = .{ .x = pr.x - 1, .y = pr.y + pr.h - h + 1, .w = ui.textWidth(f, s) + 12, .h = h };
        u.surface = p.surface();
        defer u.surface = null;
        const cv = p.canvas();
        cv.fill(r, pal.menu);
        cv.outline(r, pal.outline);
        u.text(f, r.x + 6, r.y + 3, pal.black, s);
        return r;
    }

    fn setHoverLink(app: *App, link: []const u8) void {
        const old = app.hover_link orelse "";
        if (std.mem.eql(u8, old, link)) return;
        if (app.hover_link) |l| gpa.free(l);
        app.hover_link = if (link.len > 0) gpa.dupe(u8, link) catch null else null;
        app.win.redraw();
    }

    fn input(ctx: *anyopaque, ev: client.Input) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        const u = &app.ui;
        const co = &app.completion;
        // While the window covers the screen, the toolbar shows when the
        // pointer comes to its top edge, until it leaves the toolbar.
        if (ev == .motion and app.win.fullscreen and app.platform.full == null) {
            const show = ev.motion.y <= 0 or (app.reveal and ev.motion.y < app.platform.rect.y);
            if (show != app.reveal and u.active == null) {
                app.reveal = show;
                app.win.redraw();
            }
        }
        // A mouse's own Back and Forward buttons.
        if (ev == .press) switch (ev.press.button) {
            c.BTN_SIDE, c.BTN_BACK => return app.goBack(),
            c.BTN_EXTRA, c.BTN_FORWARD => return app.goForward(),
            else => {},
        };
        if (app.addons) |e| {
            if (ev == .key or ev == .press) addons.noteInput(e);
            if (ev == .press) e.dismissed = null;
            // The pop-up has the keyboard and the pointer over it; a
            // press elsewhere or Escape closes it.
            if (e.popup != null and u.menu == null) switch (ev) {
                .key => |k| {
                    if (k.sym == c.XKB_KEY_Escape) return addons.closePopup(e);
                    _ = app.platform.popupInput(ev);
                    return;
                },
                .press => |pr| {
                    if (app.platform.overPopup(pr.x, pr.y)) {
                        _ = app.platform.popupInput(ev);
                        return;
                    }
                    e.dismissed = e.popup_addon;
                    addons.closePopup(e);
                },
                .motion, .release, .scroll => if (app.platform.popupInput(ev)) {
                    if (app.platform.popupCursor()) |cur| app.win.setCursor(cur);
                    return;
                },
                .leave => _ = app.platform.popupInput(ev),
                else => {},
            };
        }
        // While the tabs' menu is open it has every event, over the page too.
        if (u.menu == null or ev == .focus) switch (ev) {
            .key => |k| {
                if (k.sym == c.XKB_KEY_F3) return app.findStep(k.mods.shift);
                // Escape also stops a page that is loading, and takes one
                // back that covers the screen whatever it does with it.
                if (k.sym == c.XKB_KEY_Escape and u.focus == null and !app.menus.isOpen()) {
                    if (app.platform.full != null) return app.platform.endFullscreen();
                    if (!app.pageBlocked()) c.webkit_web_view_stop_loading(app.tab().web_view);
                }
                if (!k.mods.alt) switch (k.sym) {
                    c.XKB_KEY_F5 => return app.reload(k.mods.ctrl or k.mods.shift),
                    c.XKB_KEY_F6 => return app.focusAddress(),
                    c.XKB_KEY_F12 => return c.webkit_web_view_toggle_inspector(app.tab().web_view),
                    // The app menu, its first entry lit, or closed again.
                    c.XKB_KEY_F10 => if (!k.mods.ctrl and !k.mods.shift) {
                        if (app.menu_for == .app) return app.menus.close();
                        return app.openAppMenu(0);
                    },
                    c.XKB_KEY_F11 => return app.toggleFullscreen(),
                    c.XKB_KEY_XF86Back => return app.goBack(),
                    c.XKB_KEY_XF86Forward => return app.goForward(),
                    c.XKB_KEY_XF86Reload => return app.reload(false),
                    else => {},
                };
                if (k.mods.alt and !k.mods.ctrl) switch (k.sym) {
                    c.XKB_KEY_Left, c.XKB_KEY_KP_Left => return app.goBack(),
                    c.XKB_KEY_Right, c.XKB_KEY_KP_Right => return app.goForward(),
                    c.XKB_KEY_d => return app.focusAddress(),
                    c.XKB_KEY_Home => return app.goHome(),
                    else => {},
                };
                if (k.mods.ctrl and !k.mods.alt) switch (k.sym) {
                    c.XKB_KEY_q => return app.disp.quit(),
                    c.XKB_KEY_l, c.XKB_KEY_k, c.XKB_KEY_e => return app.focusAddress(),
                    c.XKB_KEY_r => return app.reload(false),
                    c.XKB_KEY_R => return app.reload(true),
                    c.XKB_KEY_T => return app.reopenTab(),
                    c.XKB_KEY_n => return app.openWindow(),
                    c.XKB_KEY_N => return app.openPrivate(),
                    c.XKB_KEY_H => return app.showHistory(),
                    c.XKB_KEY_m => return app.toggleMute(app.tab()),
                    c.XKB_KEY_A => return app.openAddons(),
                    c.XKB_KEY_I => return c.webkit_web_view_toggle_inspector(app.tab().web_view),
                    c.XKB_KEY_1...c.XKB_KEY_8 => {
                        const i: usize = k.sym - c.XKB_KEY_1;
                        if (i < app.tabs.items.len) app.select(i);
                        return;
                    },
                    c.XKB_KEY_9 => return app.select(app.tabs.items.len - 1),
                    c.XKB_KEY_t => return app.openBlank(),
                    c.XKB_KEY_f => return app.openFind(),
                    // F11 as well, which WayStep keeps for its list of windows.
                    c.XKB_KEY_F => return app.toggleFullscreen(),
                    c.XKB_KEY_d => return app.toggleBookmark(),
                    c.XKB_KEY_h => return app.openHistory(),
                    c.XKB_KEY_comma => return app.openSettings(),
                    c.XKB_KEY_u => return app.viewSource(),
                    c.XKB_KEY_s => return app.savePage(),
                    c.XKB_KEY_j, c.XKB_KEY_Y => return app.showDownloads(),
                    c.XKB_KEY_g, c.XKB_KEY_G => return app.findStep(k.mods.shift),
                    c.XKB_KEY_equal, c.XKB_KEY_plus, c.XKB_KEY_KP_Add => return app.zoom(.in),
                    c.XKB_KEY_minus, c.XKB_KEY_KP_Subtract => return app.zoom(.out),
                    c.XKB_KEY_0, c.XKB_KEY_KP_0 => return app.zoom(.reset),
                    c.XKB_KEY_w => return app.closeShownTab(),
                    c.XKB_KEY_Tab, c.XKB_KEY_Page_Down => return if (k.mods.shift and k.sym == c.XKB_KEY_Page_Down) app.shiftTab(true) else app.cycle(1),
                    c.XKB_KEY_ISO_Left_Tab, c.XKB_KEY_Page_Up => return if (k.mods.shift and k.sym == c.XKB_KEY_Page_Up) app.shiftTab(false) else app.cycle(-1),
                    else => {},
                };
                // A shortcut of an add-on's, which the browser does not
                // use.
                if (app.addons) |e| if (u.focus == null and (k.mods.ctrl or k.mods.alt) and addons.command(e, k.sym, .{ .ctrl = k.mods.ctrl, .alt = k.mods.alt, .shift = k.mods.shift })) return;
                // The menus over the window have no keyboard of their own.
                if (app.menus.key(k.sym)) return;
                if (u.focus == find_id and k.sym == c.XKB_KEY_Escape) return app.closeFind();
                if (app.pageHasKeyboard()) {
                    _ = app.platform.input(ev);
                    return;
                }
                if (u.focus == address_id) switch (k.sym) {
                    c.XKB_KEY_Down, c.XKB_KEY_Up => {
                        if (co.open) {
                            co.step(k.sym == c.XKB_KEY_Down);
                            app.win.redraw();
                        } else if (k.sym == c.XKB_KEY_Down) {
                            // Down opens the list: the sites visited most
                            // while the field shows the page's address.
                            const t = app.address.text.items;
                            if (t.len == 0 or std.mem.eql(u8, t, app.tab().uri())) app.showTop() else app.updateCompletion(false);
                        }
                        return;
                    },
                    // Alt+Return opens what is typed in a tab of its own.
                    c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => if (k.mods.alt) {
                        const i = if (co.open) co.highlighted else null;
                        const uri = if (i != null and co.rows[i.?].kind != .tab)
                            gpa.dupeSentinel(u8, co.rows[i.?].uri, 0) catch return
                        else
                            (url.fromEntry(gpa, app.address.text.items, app.home, app.settings.searchPrefix()) catch return) orelse return;
                        defer gpa.free(uri);
                        app.address.setText(gpa, app.tab().uri()) catch {};
                        u.focus = null;
                        return app.showInTab(uri);
                    },
                    // Ctrl+Shift+V pastes and goes.
                    c.XKB_KEY_V => if (k.mods.ctrl and k.mods.shift and !k.mods.alt) return app.pasteAndGo(),
                    // Shift+Delete forgets the page visited that is lit;
                    // without one, it cuts, as in other fields.
                    c.XKB_KEY_Delete, c.XKB_KEY_KP_Delete => if (k.mods.shift and !k.mods.ctrl and co.open) if (co.highlighted) |i| if (co.rows[i].kind == .history) {
                        app.history.forget(co.rows[i].uri);
                        if (co.top) return app.showTop();
                        const filled = co.fill != null;
                        app.address.setText(gpa, co.typed.items) catch {};
                        app.updateCompletion(filled);
                        return;
                    },
                    c.XKB_KEY_Escape => {
                        // Closes the list, then puts the address back.
                        if (co.open) return app.closeCompletion();
                        app.address.setText(gpa, app.tab().uri()) catch {};
                        u.focus = null;
                        app.platform.focus(app.win.focused);
                        app.win.redraw();
                        return;
                    },
                    else => {},
                };
            },
            .focus => |on| {
                app.platform.focus(on and app.pageHasKeyboard());
                return;
            },
            .motion => |m| if (co.open and co.rect.contains(.{ .x = m.x, .y = m.y })) {
                u.pointer = .{ .x = m.x, .y = m.y };
                if (co.rowAt(m.x, m.y)) |row| if (row != co.highlighted) {
                    co.highlighted = row;
                    app.win.redraw();
                };
                _ = app.platform.input(.leave);
                app.win.setCursor(.default);
                return;
            },
            .press => |p| {
                if (co.open and co.rect.contains(.{ .x = p.x, .y = p.y })) {
                    if (co.rowAt(p.x, p.y)) |i| app.choose(i);
                    return;
                }
                if (!app.pageBlocked() and app.platform.owns(p.x, p.y)) {
                    // A click on the page gives it the keyboard.
                    if (u.focus != null) {
                        u.focus = null;
                        app.closeCompletion();
                        app.platform.focus(true);
                        app.win.redraw();
                    }
                    _ = app.platform.input(ev);
                    return;
                }
            },
            .scroll => |s| if (co.open and co.rect.contains(.{ .x = s.x, .y = s.y })) return,
            else => {},
        };
        // While its dialog shows, the page sees only the release of a
        // button pressed on it before.
        const page_held = if (app.platform.active) |pg| pg.held != 0 else false;
        // A control the pointer holds, such as a bookmark being dragged,
        // keeps it over the page until it is let go.
        const to_page = u.menu == null and u.active == null and (!app.pageBlocked() or (ev == .release and page_held));
        if (ev != .key and ev != .press and to_page and app.platform.input(ev)) {
            if (app.platform.cursor()) |cur| app.win.setCursor(cur);
            // The pointer went from a flat button straight to the page.
            if (u.flat_hot != null) {
                if (ev == .motion) u.pointer = .{ .x = ev.motion.x, .y = ev.motion.y };
                u.flat_hot = null;
                app.win.redraw();
            }
            return;
        }
        const had_focus = u.focus;
        const e = client.uiEvent(u, ev) orelse unreachable;
        u.begin(e, null);
        app.pass() catch |err| std.log.err("handling input: {t}", .{err});
        u.end();
        if (u.focus != had_focus) app.platform.focus(app.win.focused and app.pageHasKeyboard());
        app.win.redrawAfter(u, e);
    }

    fn precise(ctx: *anyopaque, ev: client.Precise) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        if (app.addons) |e| if (e.popup != null) {
            if (ev == .key_release or (ev == .axis and app.platform.overPopup(ev.axis.x, ev.axis.y))) return app.platform.popupPrecise(ev);
        };
        if (ev == .key_release and !app.pageHasKeyboard()) return;
        if (ev == .axis and app.pageBlocked()) return;
        // Ctrl and the wheel zoom the page.
        if (ev == .axis and app.disp.mods.ctrl and app.platform.owns(ev.axis.x, ev.axis.y)) {
            if (ev.axis.notches_y != 0) app.zoom(if (ev.axis.notches_y < 0) .in else .out);
            return;
        }
        if (ev == .axis and app.completion.open and app.completion.rect.contains(.{ .x = ev.axis.x, .y = ev.axis.y })) return;
        app.platform.precise(ev);
    }

    fn onWindowClose(ctx: *anyopaque) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.disp.quit();
    }

    // ---- the web views' signals ----

    fn onUri(_: *c.WebKitWebView, _: *c.GParamSpec, t: *Tab) callconv(.c) void {
        const app = t.app;
        app.win.redraw();
        if (app.addons) |e| addons.tabUpdated(e, t, .{ .url = if (t.uri().len > 0) t.uri() else "about:blank" });
        // An untitled page is called by its address.
        if (app.tab() == t) app.updateTitle();
        // Leaving the start page, or coming back to it, moves the keyboard.
        if (app.tab() == t) app.platform.focus(app.win.focused and app.pageHasKeyboard());
        if (app.tab() != t or app.ui.focus == address_id) return;
        app.address.setText(gpa, t.uri()) catch {};
    }

    /// The page's icons came, or changed: its tab and bookmark show them.
    fn onPageIcons(wv: *c.WebKitWebView, _: *c.GParamSpec, t: *Tab) callconv(.c) void {
        const u = c.webkit_web_view_get_uri(wv) orelse return;
        t.app.favicons.set(std.mem.span(u), c.webkit_web_view_get_page_icons(wv));
        t.changedHidden();
    }

    fn onProgress(_: *c.WebKitWebView, _: *c.GParamSpec, t: *Tab) callconv(.c) void {
        if (t.app.tab() == t) t.app.win.redraw();
    }

    /// The pointer went over a link, or off one.
    fn onMouseTarget(_: *c.WebKitWebView, hit: *c.WebKitHitTestResult, _: c.guint, t: *Tab) callconv(.c) void {
        if (t.app.tab() != t) return;
        const link = if (c.webkit_hit_test_result_context_is_link(hit) != 0) cText(c.webkit_hit_test_result_get_link_uri(hit)) else "";
        t.app.setHoverLink(link);
    }

    fn onFaviconsChanged(ctx: *anyopaque) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.win.redraw();
    }

    fn onTitle(wv: *c.WebKitWebView, _: *c.GParamSpec, t: *Tab) callconv(.c) void {
        const app = t.app;
        if (t.failed != null) return app.win.redraw();
        const u = c.webkit_web_view_get_uri(wv);
        const title = c.webkit_web_view_get_title(wv);
        // Leaving a page, WebKit empties its title before the address
        // changes: the visit keeps the title it had.
        if (u != null and title != null and title[0] != 0) app.history.setTitle(std.mem.span(u), std.mem.span(title));
        t.changedHidden();
        if (app.tab() == t) app.updateTitle();
        app.win.redraw();
        if (app.addons) |e| if (title != null) addons.tabUpdated(e, t, .{ .title = std.mem.span(title) });
    }

    /// A page that arrived is a visit.
    fn onLoadChanged(wv: *c.WebKitWebView, event: c.WebKitLoadEvent, t: *Tab) callconv(.c) void {
        const app = t.app;
        // Another page: what the last one did out of sight is forgotten.
        if (event == c.WEBKIT_LOAD_STARTED) {
            t.loaded_at = null;
            t.changed_hidden = false;
        }
        if (event == c.WEBKIT_LOAD_FINISHED) t.loaded_at = c.g_get_monotonic_time();
        app.win.redraw();
        // The empty page in place of one that failed is not a visit.
        if (t.alternate) {
            if (event == c.WEBKIT_LOAD_STARTED) t.alternate = false;
            return;
        }
        if (event == c.WEBKIT_LOAD_STARTED and t.failed != null) {
            t.forgetFailure();
            if (app.tab() == t) app.platform.focus(app.win.focused and app.pageHasKeyboard());
        }
        if (t.failed != null) return;
        // What the page before asked for went with it.
        if (event == c.WEBKIT_LOAD_COMMITTED) t.denyAsks();
        if (event == c.WEBKIT_LOAD_COMMITTED or event == c.WEBKIT_LOAD_FINISHED) app.sessionChanged();
        // The rule lists follow the site, before the page asks for more.
        if (event == c.WEBKIT_LOAD_STARTED or event == c.WEBKIT_LOAD_REDIRECTED) if (app.blocker) |b|
            b.navigate(c.webkit_web_view_get_user_content_manager(wv).?, cText(c.webkit_web_view_get_uri(wv)));
        if (app.addons) |e| {
            const u = cText(c.webkit_web_view_get_uri(wv));
            switch (event) {
                c.WEBKIT_LOAD_STARTED => {
                    addons.tabUpdated(e, t, .{ .status = "loading" });
                    addons.navigation(e, t, .before, u, null);
                },
                c.WEBKIT_LOAD_COMMITTED => addons.navigation(e, t, .committed, u, null),
                c.WEBKIT_LOAD_FINISHED => {
                    addons.tabUpdated(e, t, .{ .status = "complete" });
                    addons.navigation(e, t, .completed, u, null);
                },
                else => {},
            }
        }
        // A new process took up the page.
        if (event == c.WEBKIT_LOAD_STARTED and t.crashed != null) {
            t.recovered();
            if (app.tab() == t) app.platform.focus(app.win.focused and app.pageHasKeyboard());
        }
        if (event != c.WEBKIT_LOAD_COMMITTED) return;
        const u = std.mem.span(c.webkit_web_view_get_uri(wv) orelse return);
        for ([_][]const u8{ "http:", "https:", "file:" }) |scheme| {
            if (std.ascii.startsWithIgnoreCase(u, scheme)) return app.history.visit(u, c.time(null));
        }
    }

    /// The page did not load: its tab says why. A load given up for
    /// another, or for a download, is no failure.
    fn onLoadFailed(_: *c.WebKitWebView, _: c.WebKitLoadEvent, uri: [*:0]const u8, err: *c.GError, t: *Tab) callconv(.c) c.gboolean {
        if (t.app.addons) |e| addons.navigation(e, t, .failed, std.mem.span(uri), std.mem.span(err.message));
        if (err.domain == c.webkit_network_error_quark() and err.code == c.WEBKIT_NETWORK_ERROR_CANCELLED) return 0;
        if (err.domain == c.webkit_policy_error_quark() and err.code == c.WEBKIT_POLICY_ERROR_FRAME_LOAD_INTERRUPTED_BY_POLICY_CHANGE) return 0;
        if (err.domain == c.webkit_media_error_quark()) return 0;
        t.app.failed(t, LoadError.create(std.mem.span(uri), err) catch return 0);
        return 1;
    }

    fn onUntrusted(_: *c.WebKitWebView, uri: [*:0]const u8, cert: *c.GTlsCertificate, flags: c.GTlsCertificateFlags, t: *Tab) callconv(.c) c.gboolean {
        t.app.failed(t, LoadError.untrusted(std.mem.span(uri), cert, flags) catch return 0);
        return 1;
    }

    fn failed(app: *App, t: *Tab, e: LoadError) void {
        t.forgetFailure();
        t.failed = e;
        // An empty page takes its place in the tab's history, so Back
        // leaves it and Reload tries it again.
        t.alternate = true;
        c.webkit_web_view_load_alternate_html(t.web_view, "<!doctype html><title></title>", e.uri.ptr, null);
        if (app.tab() == t) {
            app.menus.close();
            app.setHoverLink("");
            if (app.ui.focus != address_id) app.address.setText(gpa, e.uri) catch {};
            app.updateTitle();
            _ = app.platform.input(.leave);
            app.platform.focus(app.win.focused and app.pageHasKeyboard());
        }
        app.win.redraw();
    }

    // ---- what pages ask for ----

    /// A server asks for a name and password: the dialog over its page
    /// takes them.
    fn onAuthenticate(_: *c.WebKitWebView, req: *c.WebKitAuthenticationRequest, t: *Tab) callconv(.c) c.gboolean {
        const app = t.app;
        switch (c.webkit_authentication_request_get_scheme(req)) {
            c.WEBKIT_AUTHENTICATION_SCHEME_CLIENT_CERTIFICATE_REQUESTED, c.WEBKIT_AUTHENTICATION_SCHEME_CLIENT_CERTIFICATE_PIN_REQUESTED, c.WEBKIT_AUTHENTICATION_SCHEME_SERVER_TRUST_EVALUATION_REQUESTED => return 0,
            else => {},
        }
        t.forgetAuth();
        // The login kept for the site signs in, unless the server just
        // turned it down.
        if (c.webkit_authentication_request_is_retry(req) == 0) if (c.webkit_authentication_request_get_proposed_credential(req)) |k| {
            defer c.webkit_credential_free(k);
            if (c.webkit_credential_has_password(k) != 0) {
                c.webkit_authentication_request_authenticate(req, k);
                return 1;
            }
        };
        const so = c.webkit_authentication_request_get_security_origin(req);
        const secure = so != null and std.mem.eql(u8, cText(c.webkit_security_origin_get_protocol(so)), "https");
        if (so != null) c.webkit_security_origin_unref(so);
        const a = AuthDialog.create(req, &app.ui, secure, t.auth_name) catch return 0;
        t.auth = a;
        connect(req, "cancelled", &onAuthCancelled, t);
        if (app.tab() == t) {
            app.menus.close();
            app.closeCompletion();
            _ = app.platform.input(.leave);
            app.ui.focus = a.firstField();
            app.platform.focus(false);
        }
        app.win.redraw();
        return 1;
    }

    /// The page went elsewhere, so nothing is asked any more.
    fn onAuthCancelled(_: *c.WebKitAuthenticationRequest, t: *Tab) callconv(.c) void {
        t.app.endAuth(t);
    }

    fn answerAuth(app: *App, t: *Tab, ok: bool) void {
        const a = t.auth orelse return;
        if (ok) {
            if (gpa.dupe(u8, a.user.text.items)) |n| {
                gpa.free(t.auth_name);
                t.auth_name = n;
            } else |_| {}
            a.accept();
        } else a.cancel();
        app.endAuth(t);
    }

    fn endAuth(app: *App, t: *Tab) void {
        t.forgetAuth();
        if (app.tab() == t) {
            app.dropDialogFocus();
            app.platform.focus(app.win.focused and app.pageHasKeyboard());
        }
        app.win.redraw();
    }

    /// Takes the keyboard from a page's dialog that is gone.
    fn dropDialogFocus(app: *App) void {
        const f = app.ui.focus orelse return;
        if (f == script_dialog.field_id or f == auth_dialog.user_id or f == auth_dialog.password_id) app.ui.focus = null;
    }

    /// Puts `a` in the bar over the page of `t`.
    fn ask(app: *App, t: *Tab, a: Ask) void {
        t.asks.append(gpa, a) catch return a.finish(false);
        app.win.redraw();
    }

    fn onPermissionRequest(_: *c.WebKitWebView, req: *c.WebKitPermissionRequest, t: *Tab) callconv(.c) c.gboolean {
        const app = t.app;
        const deny = struct {
            fn f(x: *c.WebKitPermissionRequest) c.gboolean {
                c.webkit_permission_request_deny(x);
                return 1;
            }
        }.f;
        const o = t.origin() orelse return deny(req);
        var kinds: [2]permissions.Kind = undefined;
        var n: usize = 1;
        if (isA(req, c.webkit_geolocation_permission_request_get_type())) {
            kinds[0] = .location;
        } else if (isA(req, c.webkit_notification_permission_request_get_type())) {
            kinds[0] = .notifications;
        } else if (isA(req, c.webkit_user_media_permission_request_get_type())) {
            const m: *c.WebKitUserMediaPermissionRequest = @ptrCast(req);
            if (c.webkit_user_media_permission_is_for_display_device(m) != 0) {
                kinds[0] = .screen;
            } else {
                n = 0;
                if (c.webkit_user_media_permission_is_for_video_device(m) != 0) {
                    kinds[n] = .camera;
                    n += 1;
                }
                if (c.webkit_user_media_permission_is_for_audio_device(m) != 0) {
                    kinds[n] = .microphone;
                    n += 1;
                }
            }
        } else if (isA(req, c.webkit_device_info_permission_request_get_type())) {
            // The names of the cameras and microphones, for a site that
            // may use some.
            defer gpa.free(o);
            if (app.permissions.get(o, .camera) != .allow and app.permissions.get(o, .microphone) != .allow) return deny(req);
            c.webkit_permission_request_allow(req);
            return 1;
        } else if (std.mem.eql(u8, std.mem.span(c.g_type_name_from_instance(@ptrCast(@alignCast(req)))), "WebKitClipboardPermissionRequest")) {
            // WebKit installs no header for it.
            kinds[0] = .clipboard;
        } else n = 0;
        if (n == 0) {
            gpa.free(o);
            return deny(req);
        }
        // As remembered: no when any is blocked, yes when all are allowed.
        var allowed: usize = 0;
        for (kinds[0..n]) |k| if (app.permissions.get(o, k)) |a| {
            if (a == .block) {
                gpa.free(o);
                return deny(req);
            }
            allowed += 1;
        };
        if (allowed == n) {
            gpa.free(o);
            c.webkit_permission_request_allow(req);
            return 1;
        }
        app.ask(t, .{ .what = .{ .permission = .{ .request = @ptrCast(@alignCast(c.g_object_ref(req))), .kinds = kinds, .n = n } }, .origin = o });
        return 1;
    }

    /// A page asks what it may do without asking for it.
    fn onQueryPermission(_: *c.WebKitWebView, q: *c.WebKitPermissionStateQuery, t: *Tab) callconv(.c) c.gboolean {
        const kind = permissions.Kind.named(cText(c.webkit_permission_state_query_get_name(q))) orelse return 0;
        const text = c.webkit_security_origin_to_string(c.webkit_permission_state_query_get_security_origin(q)) orelse return 0;
        defer c.g_free(text);
        c.webkit_permission_state_query_finish(q, if (t.app.permissions.get(std.mem.span(text), kind)) |a| switch (a) {
            .allow => c.WEBKIT_PERMISSION_STATE_GRANTED,
            .block => c.WEBKIT_PERMISSION_STATE_DENIED,
        } else c.WEBKIT_PERMISSION_STATE_PROMPT);
        return 1;
    }

    /// A web process starts: it is told which sites may send
    /// notifications and which may not.
    fn onInitNotifications(ctx: *c.WebKitWebContext, app: *App) callconv(.c) void {
        var lists: [2]?*c.GList = .{ null, null };
        for (app.permissions.entries.items) |e| if (e.kind == .notifications) {
            const z = gpa.dupeSentinel(u8, e.origin, 0) catch continue;
            defer gpa.free(z);
            const l = &lists[@intFromBool(e.answer == .block)];
            l.* = c.g_list_prepend(l.*, c.webkit_security_origin_new_for_uri(z.ptr));
        };
        c.webkit_web_context_initialize_notification_permissions(ctx, lists[0], lists[1]);
        for (lists) |l| c.g_list_free_full(l, @ptrCast(&c.webkit_security_origin_unref));
    }

    /// A page takes files: the desktop's file chooser gives them.
    fn onRunFileChooser(_: *c.WebKitWebView, req: *c.WebKitFileChooserRequest, t: *Tab) callconv(.c) c.gboolean {
        const app = t.app;
        const Request = struct {
            app: *App,
            req: *c.WebKitFileChooserRequest,

            fn done(ctx: *anyopaque, what: desktop.Chosen) void {
                const r: *@This() = @ptrCast(@alignCast(ctx));
                defer {
                    c.g_object_unref(r.req);
                    gpa.destroy(r);
                }
                if (what == .files) {
                    var list: std.ArrayList([*c]const u8) = .empty;
                    defer list.deinit(gpa);
                    for (what.files) |f| list.append(gpa, f.ptr) catch return;
                    list.append(gpa, null) catch return;
                    return c.webkit_file_chooser_request_select_files(r.req, @ptrCast(list.items.ptr));
                }
                if (what == .unavailable) r.app.say("The desktop has no file chooser: install xdg-desktop-portal and one of its backends.");
                c.webkit_file_chooser_request_cancel(r.req);
            }
        };
        const r = gpa.create(Request) catch return 0;
        r.* = .{ .app = app, .req = @ptrCast(@alignCast(c.g_object_ref(req))) };
        var mimes: std.ArrayList([:0]const u8) = .empty;
        defer mimes.deinit(gpa);
        const types = c.webkit_file_chooser_request_get_mime_types(req);
        if (types != null) {
            var i: usize = 0;
            while (types[i] != null) : (i += 1) mimes.append(gpa, std.mem.span(types[i])) catch break;
        }
        const many = c.webkit_file_chooser_request_get_select_multiple(req) != 0;
        desktop.chooseFiles(.{
            .title = if (many) "Choose Files" else "Choose a File",
            .parent = app.win.handle orelse "",
            .multiple = many,
            .mimes = mimes.items,
        }, r, Request.done);
        return 1;
    }

    // ---- notifications ----

    /// A page's notification: the desktop shows it, or else the window.
    fn onShowNotification(_: *c.WebKitWebView, n: *c.WebKitNotification, t: *Tab) callconv(.c) c.gboolean {
        const app = t.app;
        app.note_serial +%= 1;
        app.notes.append(gpa, .{ .note = @ptrCast(@alignCast(c.g_object_ref(n))), .tab = t.id, .serial = app.note_serial }) catch return 0;
        connect(n, "closed", &onNoteClosed, app);
        const Shown = struct { app: *App, serial: u32 };
        const shown = gpa.create(Shown) catch return 1;
        shown.* = .{ .app = app, .serial = app.note_serial };
        const ready = struct {
            fn f(src: ?*c.GObject, res: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
                const x: *Shown = @ptrCast(@alignCast(data));
                defer gpa.destroy(x);
                const id = desktop.notificationId(src, res);
                for (x.app.notes.items, 0..) |*w, i| if (w.serial == x.serial) {
                    if (id) |v| w.id = v else x.app.sayNote(i);
                    return;
                };
                // The page took it back before it showed.
                if (id) |v| desktop.closeNotification(v);
            }
        }.f;
        // An empty body and title are NULL.
        if (!desktop.notify(cTextZ(c.webkit_notification_get_title(n)), cTextZ(c.webkit_notification_get_body(n)), &ready, shown)) {
            gpa.destroy(shown);
            app.sayNote(app.notes.items.len - 1);
        }
        return 1;
    }

    /// Says note `i` in the window, as the desktop shows none.
    fn sayNote(app: *App, i: usize) void {
        const n = app.notes.items[i].note;
        const body = cText(c.webkit_notification_get_body(n));
        const text = std.fmt.allocPrint(gpa, "{s}{s}{s}", .{ cText(c.webkit_notification_get_title(n)), if (body.len > 0) ": " else "", body }) catch return;
        defer gpa.free(text);
        app.say(text);
        app.dropNote(i);
    }

    fn dropNote(app: *App, i: usize) void {
        const w = app.notes.swapRemove(i);
        _ = c.g_signal_handlers_disconnect_matched(w.note, c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, app);
        c.g_object_unref(w.note);
    }

    /// The page took it back.
    fn onNoteClosed(n: *c.WebKitNotification, app: *App) callconv(.c) void {
        for (app.notes.items, 0..) |w, i| if (w.note == n) {
            desktop.closeNotification(w.id);
            return app.dropNote(i);
        };
    }

    fn onNoteEvent(ctx: *anyopaque, id: u32, ev: desktop.NoteEvent) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        const i = for (app.notes.items, 0..) |w, i| {
            if (w.id == id) break i;
        } else return;
        switch (ev) {
            .token => |tok| {
                if (app.note_token) |old| gpa.free(old);
                app.note_token = gpa.dupeSentinel(u8, tok, 0) catch null;
            },
            .clicked => {
                const w = app.notes.items[i];
                c.webkit_notification_clicked(w.note);
                for (app.tabs.items, 0..) |t, k| if (t.id == w.tab) {
                    if (k != app.current) app.select(k);
                };
                app.comeForward(app.note_token orelse "");
            },
            .closed => {
                const n = app.notes.items[i].note;
                _ = c.g_object_ref(n);
                defer c.g_object_unref(n);
                app.dropNote(i);
                c.webkit_notification_close(n);
            },
        }
    }

    /// Brings the window forward, with `token` from the program that asks
    /// for it.
    fn comeForward(app: *App, token: [:0]const u8) void {
        if (token.len > 0) app.disp.activateWith(app.win, token) else app.disp.activate(app.win);
    }

    /// Another browser was started: what it was to open opens here.
    fn onOpen(ctx: *anyopaque, uris: []const [:0]const u8, token: [:0]const u8) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        if (uris.len == 0) app.openBlank();
        for (uris) |u| app.showInTab(u);
        app.comeForward(token);
    }

    fn onSound(wv: *c.WebKitWebView, _: *c.GParamSpec, t: *Tab) callconv(.c) void {
        if (c.webkit_web_view_is_playing_audio(wv) == 0) {
            if (t.quiet_since == null) t.quiet_since = c.g_get_monotonic_time();
        } else t.quiet_since = null;
        t.app.win.redraw();
    }

    /// The page began or stopped recording from the microphone or the
    /// camera. One stopping keeps its mark for a moment, and the timer
    /// takes it away; one starting again keeps it with no end.
    fn onCapture(_: *c.WebKitWebView, _: *c.GParamSpec, t: *Tab) callconv(.c) void {
        const now = c.g_get_monotonic_time();
        for (&t.capture, [_]Tab.Device{ .microphone, .camera }) |*k, d| {
            const on = t.records(d);
            if (k.on and !on) k.stopped = now;
            k.on = on;
        }
        t.armLinger(now);
        t.app.win.redraw();
    }

    /// A page opens a window, as a link to a new one does: it becomes a
    /// tab after the page's, shown when WebKit says it is ready.
    fn onCreate(wv: *c.WebKitWebView, nav: *c.WebKitNavigationAction, t: *Tab) callconv(.c) ?*c.WebKitWebView {
        const nt = t.app.newTab(null, wv) catch return null;
        t.shares_process = true;
        if (c.webkit_navigation_action_get_request(nav)) |r| addons.tabOpened(nt, cText(c.webkit_uri_request_get_uri(r)));
        return nt.web_view;
    }

    fn onReadyToShow(_: *c.WebKitWebView, t: *Tab) callconv(.c) void {
        const app = t.app;
        if (app.indexOf(t)) |i| app.select(i);
    }

    /// A page closed its window.
    fn onClose(_: *c.WebKitWebView, t: *Tab) callconv(.c) void {
        const app = t.app;
        if (app.indexOf(t)) |i| app.closeTab(i);
    }

    /// The page's context menu, at the pointer. Its items are held, as
    /// WebKit empties the menu once the signal is handled.
    fn onContextMenu(_: *c.WebKitWebView, cm: *c.WebKitContextMenu, hit: *c.WebKitHitTestResult, t: *Tab) callconv(.c) c.gboolean {
        const app = t.app;
        if (app.tab() != t or t.dialog != null) return 1;
        app.menus.close();
        if (c.webkit_hit_test_result_context_is_link(hit) != 0) app.addBookmarkLink(cm, hit);
        if (c.webkit_hit_test_result_get_context(hit) == c.WEBKIT_HIT_TEST_RESULT_CONTEXT_DOCUMENT and t.uri().len > 0) {
            const action = c.g_simple_action_new("view-source", null);
            defer c.g_object_unref(action);
            connect(action, "activate", &onViewSource, app);
            c.webkit_context_menu_append(cm, c.webkit_context_menu_item_new_separator());
            c.webkit_context_menu_append(cm, c.webkit_context_menu_item_new_from_gaction(@ptrCast(action), "View Page Source", null));
        }
        if (app.settings.usesKagi()) app.addKagiItems(cm, hit, t);
        if (app.addons) |e| addons.contextMenu(e, cm, hit, t);
        var held: std.ArrayList(*c.WebKitContextMenuItem) = .empty;
        const items = contextItems(app.menus.alloc(), cm, &held) catch {
            for (held.items) |it| c.g_object_unref(it);
            held.deinit(gpa);
            return 1;
        };
        app.menu_for = .{ .context = held };
        var x: c_int = 0;
        var y: c_int = 0;
        _ = c.webkit_context_menu_get_position(cm, &x, &y);
        const r = app.platform.rect;
        app.menus.open(app.win, .{ .anchor = .{ r.x + x, r.y + y, 1, 1 } }, items, 0, null, app.menuTarget());
        return 1;
    }

    /// Bookmark Link, at the end of a link's menu: bookmarks the link
    /// under its text, or its title, else its address. It is greyed out
    /// when the link is bookmarked already.
    fn addBookmarkLink(app: *App, cm: *c.WebKitContextMenu, hit: *c.WebKitHitTestResult) void {
        const uri = cText(c.webkit_hit_test_result_get_link_uri(hit));
        if (uri.len == 0) return;
        const label = std.mem.trim(u8, cText(c.webkit_hit_test_result_get_link_label(hit)), " \t\r\n");
        const title = if (label.len > 0) label else cText(c.webkit_hit_test_result_get_link_title(hit));
        if (app.context_link) |l| {
            gpa.free(l.uri);
            gpa.free(l.title);
        }
        app.context_link = null;
        const u = gpa.dupe(u8, uri) catch return;
        const ti = gpa.dupe(u8, title) catch {
            gpa.free(u);
            return;
        };
        app.context_link = .{ .uri = u, .title = ti };
        const action = c.g_simple_action_new("bookmark-link", null);
        defer c.g_object_unref(action);
        c.g_simple_action_set_enabled(action, @intFromBool(app.bookmarks.find(uri) == null));
        connect(action, "activate", &onBookmarkLink, app);
        c.webkit_context_menu_append(cm, c.webkit_context_menu_item_new_separator());
        c.webkit_context_menu_append(cm, c.webkit_context_menu_item_new_from_gaction(@ptrCast(action), "Bookmark Link", null));
    }

    /// What Kagi does with what the menu is for: it summarizes a link;
    /// searches for or translates the words selected; and summarizes or
    /// translates the page.
    fn addKagiItems(app: *App, cm: *c.WebKitContextMenu, hit: *c.WebKitHitTestResult, t: *Tab) void {
        const Item = struct { name: [*:0]const u8, label: [*:0]const u8, f: *const fn (*c.GSimpleAction, ?*c.GVariant, *App) callconv(.c) void };
        var items: [4]Item = undefined;
        var n: usize = 0;
        if (c.webkit_hit_test_result_context_is_link(hit) != 0 and app.context_link != null) {
            items[n] = .{ .name = "kagi-summarize-link", .label = "Summarize Link with Kagi", .f = &onKagiSummarizeLink };
            n += 1;
        }
        if (c.webkit_hit_test_result_context_is_selection(hit) != 0) {
            items[n] = .{ .name = "kagi-search-selection", .label = "Search Kagi for Selection", .f = &onKagiSearchSelection };
            items[n + 1] = .{ .name = "kagi-translate-selection", .label = "Translate Selection with Kagi", .f = &onKagiTranslateSelection };
            n += 2;
        } else if (c.webkit_hit_test_result_get_context(hit) == c.WEBKIT_HIT_TEST_RESULT_CONTEXT_DOCUMENT and t.uri().len > 0) {
            items[n] = .{ .name = "kagi-summarize-page", .label = "Summarize Page with Kagi", .f = &onKagiSummarizePage };
            items[n + 1] = .{ .name = "kagi-translate-page", .label = "Translate Page with Kagi", .f = &onKagiTranslatePage };
            n += 2;
        }
        if (n == 0) return;
        c.webkit_context_menu_append(cm, c.webkit_context_menu_item_new_separator());
        for (items[0..n]) |it| {
            const action = c.g_simple_action_new(it.name, null);
            defer c.g_object_unref(action);
            connect(action, "activate", it.f, app);
            c.webkit_context_menu_append(cm, c.webkit_context_menu_item_new_from_gaction(@ptrCast(action), it.label, null));
        }
    }

    fn onKagiSummarizeLink(_: *c.GSimpleAction, _: ?*c.GVariant, app: *App) callconv(.c) void {
        if (app.context_link) |l| app.withKagi(.summarize, l.uri);
    }

    fn onKagiSummarizePage(_: *c.GSimpleAction, _: ?*c.GVariant, app: *App) callconv(.c) void {
        app.withKagi(.summarize, app.tab().uri());
    }

    fn onKagiTranslatePage(_: *c.GSimpleAction, _: ?*c.GVariant, app: *App) callconv(.c) void {
        app.withKagi(.translate, app.tab().uri());
    }

    fn onKagiSearchSelection(_: *c.GSimpleAction, _: ?*c.GVariant, app: *App) callconv(.c) void {
        app.withSelection(&onSelectionSearch);
    }

    fn onKagiTranslateSelection(_: *c.GSimpleAction, _: ?*c.GVariant, app: *App) callconv(.c) void {
        app.withSelection(&onSelectionTranslate);
    }

    /// Asks the page shown for the words selected, which go to `done`.
    fn withSelection(app: *App, done: *const fn (?*c.GObject, ?*c.GAsyncResult, *App) callconv(.c) void) void {
        c.webkit_web_view_evaluate_javascript(app.tab().web_view, "String(getSelection())", -1, null, null, null, @ptrCast(done), app);
    }

    fn onSelectionSearch(src: ?*c.GObject, res: ?*c.GAsyncResult, app: *App) callconv(.c) void {
        app.selectionTo(src, res, app.settings.searchPrefix());
    }

    fn onSelectionTranslate(src: ?*c.GObject, res: ?*c.GAsyncResult, app: *App) callconv(.c) void {
        app.selectionTo(src, res, null);
    }

    /// The words selected, as the page answered, searched for at
    /// `prefix`, or translated with Kagi Translate, in a tab shown.
    fn selectionTo(app: *App, src: ?*c.GObject, res: ?*c.GAsyncResult, prefix: ?[]const u8) void {
        var err: ?*c.GError = null;
        const v = c.webkit_web_view_evaluate_javascript_finish(@ptrCast(src), res, &err) orelse {
            if (err) |e| c.g_error_free(e);
            return;
        };
        defer c.g_object_unref(v);
        const text = c.jsc_value_to_string(v) orelse return;
        defer c.g_free(text);
        const words = std.mem.span(text);
        if (std.mem.trim(u8, words, " \t\r\n").len == 0) return;
        const z = kagi.textUri(gpa, prefix, words) catch return;
        defer gpa.free(z);
        app.showInTab(z);
    }

    fn onViewSource(_: *c.GSimpleAction, _: ?*c.GVariant, app: *App) callconv(.c) void {
        app.viewSource();
    }

    fn onBookmarkLink(_: *c.GSimpleAction, _: ?*c.GVariant, app: *App) callconv(.c) void {
        const l = app.context_link orelse return;
        if (app.bookmarks.find(l.uri) == null) _ = app.bookmarks.toggle(l.uri, if (l.title.len > 0) l.title else l.uri);
        app.win.redraw();
    }

    /// `cm`'s entries as the menus show them, each item held in `held`,
    /// whose index is its id.
    fn contextItems(a: std.mem.Allocator, cm: *c.WebKitContextMenu, held: *std.ArrayList(*c.WebKitContextMenuItem)) ![]menu.Item {
        const items = try a.alloc(menu.Item, c.webkit_context_menu_get_n_items(cm));
        for (items, 0..) |*m, i| {
            const it = c.webkit_context_menu_get_item_at_position(cm, @intCast(i)) orelse return error.NoItem;
            if (c.webkit_context_menu_item_is_separator(it) != 0) {
                m.* = .{ .separator = true };
                continue;
            }
            try held.append(gpa, @ptrCast(c.g_object_ref(it)));
            m.* = .{ .label = try menu.withoutMnemonic(a, cText(c.webkit_context_menu_item_get_title(it))), .id = held.items.len - 1 };
            if (c.webkit_context_menu_item_get_submenu(it)) |sub| {
                m.sub = try contextItems(a, sub, held);
            } else if (c.webkit_context_menu_item_get_gaction(it)) |action| {
                m.enabled = c.g_action_get_enabled(action) != 0;
                if (c.g_action_get_state(action)) |state| {
                    defer c.g_variant_unref(state);
                    if (c.g_variant_classify(state) == c.G_VARIANT_CLASS_BOOLEAN) m.check = c.g_variant_get_boolean(state) != 0;
                }
            }
        }
        return items;
    }

    /// A <select>'s options, under it, as wide as it is, the one chosen
    /// lit.
    fn onShowOptionMenu(_: *c.WebKitWebView, om: *c.WebKitOptionMenu, at: *c.WebKitRectangle, t: *Tab) callconv(.c) c.gboolean {
        const app = t.app;
        if (app.tab() != t or t.dialog != null) return 0;
        app.menus.close();
        const a = app.menus.alloc();
        const items = a.alloc(menu.Item, c.webkit_option_menu_get_n_items(om)) catch return 0;
        var selected: ?usize = null;
        for (items, 0..) |*m, i| {
            const it = c.webkit_option_menu_get_item(om, @intCast(i));
            m.* = .{
                .label = a.dupe(u8, cText(c.webkit_option_menu_item_get_label(it))) catch "",
                .id = i,
                .enabled = c.webkit_option_menu_item_is_enabled(it) != 0,
                .group = c.webkit_option_menu_item_is_group_label(it) != 0,
                .indent = c.webkit_option_menu_item_is_group_child(it) != 0,
            };
            if (selected == null and c.webkit_option_menu_item_is_selected(it) != 0) selected = i;
        }
        app.menu_for = .{ .option = @ptrCast(@alignCast(c.g_object_ref(om))) };
        connect(om, "close", &onOptionMenuClose, app);
        const r = app.platform.rect;
        app.menus.open(app.win, .{ .anchor = .{ r.x + at.x, r.y + at.y + at.height, at.width, 1 } }, items, at.width, selected, app.menuTarget());
        return 1;
    }

    /// WebKit closed the <select>'s options itself, as when the page
    /// went away.
    fn onOptionMenuClose(om: *c.WebKitOptionMenu, app: *App) callconv(.c) void {
        if (app.menu_for != .option or app.menu_for.option != om) return;
        app.menu_for = .none;
        _ = c.g_signal_handlers_disconnect_matched(om, c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, app);
        c.g_object_unref(om);
        app.menus.close();
    }

    fn menuTarget(app: *App) menu.Target {
        return .{ .ctx = app, .choose = onMenuChoose, .dismissed = onMenuDismissed };
    }

    fn onMenuChoose(ctx: *anyopaque, id: usize, _: ?[]const u8) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.releaseMenu(id);
    }

    fn onMenuDismissed(ctx: *anyopaque) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.releaseMenu(null);
    }

    /// Answers what the menus were for with entry `chosen`, or none, and
    /// lets it go.
    fn releaseMenu(app: *App, chosen: ?usize) void {
        const was = app.menu_for;
        app.menu_for = .none;
        switch (was) {
            .none => {},
            .context => |held| {
                var list = held;
                if (chosen) |i| if (c.webkit_context_menu_item_get_gaction(list.items[i])) |action| c.g_action_activate(action, null);
                for (list.items) |it| c.g_object_unref(it);
                list.deinit(gpa);
            },
            .option => |om| {
                _ = c.g_signal_handlers_disconnect_matched(om, c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, app);
                if (chosen) |i| c.webkit_option_menu_activate_item(om, @intCast(i));
                c.webkit_option_menu_close(om);
                c.g_object_unref(om);
            },
            .bookmarks => if (chosen) |i| app.chooseBookmarks(i),
            .app => if (chosen) |i| {
                if (i >= app_history) return app.chooseHistory(i - app_history);
                if (i >= app_bookmarks) return app.chooseBookmarks(i - app_bookmarks);
                switch (@as(AppAction, @enumFromInt(i))) {
                    .new_tab => app.openBlank(),
                    .new_window => app.openWindow(),
                    .private_window => app.openPrivate(),
                    .fullscreen => app.toggleFullscreen(),
                    .downloads => app.showDownloads(),
                    .addons => app.openAddons(),
                    .settings => app.openSettings(),
                    .zoom_in => app.zoom(.in),
                    .zoom_out => app.zoom(.out),
                    .zoom_reset => app.zoom(.reset),
                    .save => app.savePage(),
                    .find => app.openFind(),
                    .source => app.viewSource(),
                    .kagi_summarize => app.withKagi(.summarize, app.tab().uri()),
                    .kagi_translate => app.withKagi(.translate, app.tab().uri()),
                    .quit => app.disp.quit(),
                    .bar_always => app.setBookmarksBar(.always),
                    .bar_start_page => app.setBookmarksBar(.start_page),
                    .bar_never => app.setBookmarksBar(.never),
                }
            },
            .tab => |id| if (chosen) |i| app.chooseTabAction(id, @enumFromInt(i)),
            .steps => if (chosen) |i| {
                const list = c.webkit_web_view_get_back_forward_list(app.tab().web_view);
                const item = c.webkit_back_forward_list_get_nth_item(list, @as(c_int, @intCast(i)) - max_steps) orelse return;
                c.webkit_web_view_go_to_back_forward_list_item(app.tab().web_view, item);
            },
            .site => if (chosen) |i| {
                const o = app.tab().origin() orelse return;
                defer gpa.free(o);
                app.permissions.set(o, @enumFromInt(i / 3), switch (i % 3) {
                    0 => null,
                    1 => .allow,
                    else => .block,
                });
            },
            .address => if (chosen) |i| switch (@as(AddressAction, @enumFromInt(i))) {
                .cut => if (app.ui.copySelection(&app.address, true)) app.updateCompletion(false),
                .copy => _ = app.ui.copySelection(&app.address, false),
                .paste => app.ui.pasteInto(address_id),
                .paste_go => app.pasteAndGo(),
                .delete => {
                    app.address.replaceSelection(gpa, "") catch {};
                    app.updateCompletion(false);
                },
                .select_all => {
                    app.address.select(0, app.address.text.items.len);
                    app.win.redraw();
                },
            },
            .bookmark => |b| if (chosen) |i| switch (@as(BookmarkAction, @enumFromInt(i))) {
                .open => app.openBookmark(b),
                .open_tab => if (app.bookmarks.items.items[b].folder) app.openFolderInTabs(b) else app.openInTab(app.bookmarks.items.items[b].uri),
                .edit => app.editBookmark(b),
                // Before the entry on the bar before it, or after the one
                // after it.
                .left => {
                    var p: usize = 0;
                    while (app.bookmarks.end(p) < b) p = app.bookmarks.end(p);
                    app.moveBookmark(b, p, null);
                },
                .right => app.moveBookmark(b, app.bookmarks.end(app.bookmarks.end(b)), null),
                .new_folder => app.editBookmark(null),
                .delete => {
                    app.closeEditor();
                    app.bookmarks.remove(b);
                    app.win.redraw();
                },
            },
        }
    }

    fn chooseTabAction(app: *App, id: ?i32, what: TabAction) void {
        switch (what) {
            .new_tab => return app.openBlank(),
            .reopen => return app.reopenTab(),
            else => {},
        }
        const i = for (app.tabs.items, 0..) |x, k| {
            if (x.id == id) break k;
        } else return;
        const t = app.tabs.items[i];
        switch (what) {
            .new_tab, .reopen => {},
            .reload => app.reloadTab(t, false),
            .duplicate => app.duplicateTab(t),
            .pin => app.setPinned(t, !t.pinned),
            .mute => app.toggleMute(t),
            .close => app.closeTab(i),
            .close_others, .close_right => {
                // Pinned tabs stay.
                app.select(i);
                var k = app.tabs.items.len;
                while (k > 0) {
                    k -= 1;
                    const o = app.tabs.items[k];
                    if (o == t) if (what == .close_right) break else continue;
                    if (!o.pinned) app.closeTab(k);
                }
            },
        }
    }

    /// The menu of tab `i`, or of the strip after the tabs, at the
    /// pointer.
    fn openTabMenu(app: *App, i: ?usize) void {
        app.menus.close();
        app.closeCompletion();
        const reopen: menu.Item = .{ .label = "Reopen Closed Tab", .id = @intFromEnum(TabAction.reopen), .key = "Ctrl+Shift+T", .enabled = app.closed.items.len > 0 };
        const new: menu.Item = .{ .label = "New Tab", .id = @intFromEnum(TabAction.new_tab), .key = "Ctrl+T" };
        const a = app.menus.alloc();
        const items = if (i) |k| blk: {
            const t = app.tabs.items[k];
            var others = false;
            var right = false;
            for (app.tabs.items, 0..) |o, n| if (n != k and !o.pinned) {
                others = true;
                if (n > k) right = true;
            };
            break :blk a.dupe(menu.Item, &.{
                new,
                .{ .separator = true },
                .{ .label = "Reload Tab", .id = @intFromEnum(TabAction.reload) },
                .{ .label = "Duplicate Tab", .id = @intFromEnum(TabAction.duplicate) },
                .{ .label = if (t.pinned) "Unpin Tab" else "Pin Tab", .id = @intFromEnum(TabAction.pin) },
                .{ .label = if (t.sound() == .muted) "Unmute Tab" else "Mute Tab", .id = @intFromEnum(TabAction.mute) },
                .{ .separator = true },
                .{ .label = "Close Tab", .id = @intFromEnum(TabAction.close), .key = if (k == app.current) "Ctrl+W" else null },
                .{ .label = "Close Tabs to the Right", .id = @intFromEnum(TabAction.close_right), .enabled = right },
                .{ .label = "Close Other Tabs", .id = @intFromEnum(TabAction.close_others), .enabled = others },
                .{ .separator = true },
                reopen,
            });
        } else a.dupe(menu.Item, &.{ new, reopen });
        app.menu_for = .{ .tab = if (i) |k| app.tabs.items[k].id else null };
        app.menus.open(app.win, .{ .anchor = .{ app.ui.pointer.x, app.ui.pointer.y, 1, 1 } }, items catch return, 0, null, app.menuTarget());
    }

    /// The pages behind the one shown, or ahead of it, nearest first,
    /// under the button at `under`.
    fn openStepsMenu(app: *App, under: Rect, ahead: bool) void {
        app.menus.close();
        app.closeCompletion();
        const a = app.menus.alloc();
        const list = c.webkit_web_view_get_back_forward_list(app.tab().web_view);
        const f = app.ui.theme.fonts.normal;
        var items: std.ArrayList(menu.Item) = .empty;
        var k: c_int = 1;
        while (k <= max_steps) : (k += 1) {
            const n = if (ahead) k else -k;
            const it = c.webkit_back_forward_list_get_nth_item(list, n) orelse break;
            const uri = cText(c.webkit_back_forward_list_item_get_uri(it));
            const title = cText(c.webkit_back_forward_list_item_get_title(it));
            const buf = a.create([256]u8) catch return;
            items.append(a, .{
                .label = ui.fit(f, if (title.len > 0) title else uri, 360, buf),
                .id = @intCast(n + max_steps),
                .icon = app.favicons.get(uri) orelse app.icons.get(.@"text-html", true),
            }) catch return;
        }
        if (items.items.len == 0) return;
        app.menu_for = .steps;
        app.menus.open(app.win, .{ .anchor = .{ under.x, under.y + under.h, under.w, 1 } }, items.items, 0, null, app.menuTarget());
    }

    /// The padlock's menu: how the site is connected to, and what it may
    /// do.
    fn openSiteMenu(app: *App, under: Rect) void {
        const t = app.tab();
        const o = t.origin() orelse return;
        defer gpa.free(o);
        app.menus.close();
        app.closeCompletion();
        const a = app.menus.alloc();
        var items: std.ArrayList(menu.Item) = .empty;
        items.appendSlice(a, &.{
            .{ .label = a.dupe(u8, script_dialog.hostOf(o)) catch return, .group = true },
            .{ .enabled = false, .label = if (!std.mem.startsWith(u8, o, "https://"))
                "Anyone on the way can read this page"
            else if (t.trusted()) "The connection is private" else "The certificate is not trusted" },
            .{ .separator = true },
        }) catch return;
        for (std.enums.values(permissions.Kind)) |k| {
            const now = app.permissions.get(o, k);
            const id = @as(usize, @intFromEnum(k)) * 3;
            const sub = a.dupe(menu.Item, &.{
                .{ .label = "Ask", .id = id, .check = now == null },
                .{ .label = "Allow", .id = id + 1, .check = now == .allow },
                .{ .label = "Block", .id = id + 2, .check = now == .block },
            }) catch return;
            items.append(a, .{ .label = k.title(), .sub = sub }) catch return;
        }
        app.menu_for = .site;
        app.menus.open(app.win, .{ .anchor = .{ under.x, under.y + under.h, under.w, 1 } }, items.items, 0, null, app.menuTarget());
    }

    /// Entry `i` of the Bookmarks menu.
    fn chooseBookmarks(app: *App, i: usize) void {
        if (i == 0) return app.toggleBookmark();
        if (i == edit_page) return app.editBookmark(app.bookmarks.find(app.tab().uri()) orelse return);
        if (i == new_folder) return app.editBookmark(null);
        app.openBookmark(i - 1);
    }

    /// Entry `i` of the History menu.
    fn chooseHistory(app: *App, i: usize) void {
        if (i == show_downloads) return app.showDownloads();
        if (i == show_history) return app.showHistory();
        if (i == 0) {
            app.closeCompletion();
            app.history.clear();
            return;
        }
        const z = gpa.dupeSentinel(u8, app.history.entries.items[i - 1].uri, 0) catch return;
        defer gpa.free(z);
        app.loadUri(z);
    }

    /// The page's alert(), confirm() or prompt(), or its question before
    /// leaving: shown over the page whenever its tab is.
    fn onScriptDialog(_: *c.WebKitWebView, d: *c.WebKitScriptDialog, t: *Tab) callconv(.c) c.gboolean {
        const app = t.app;
        if (t.dialog != null) return 0;
        t.dialog = ScriptDialog.create(d, t.uri(), &app.ui) catch return 0;
        if (app.tab() == t) {
            app.menus.close();
            app.closeCompletion();
            _ = app.platform.input(.leave);
            app.ui.focus = if (t.dialog.?.kind == c.WEBKIT_SCRIPT_DIALOG_PROMPT) script_dialog.field_id else null;
            app.platform.focus(false);
        }
        app.win.redraw();
        return 1;
    }

    /// What the page cannot show, such as an archive, is downloaded
    /// rather than dropped; WebKit already downloads attachments.
    fn onDecidePolicy(_: *c.WebKitWebView, d: *c.WebKitPolicyDecision, kind: c.WebKitPolicyDecisionType, t: *Tab) callconv(.c) c.gboolean {
        // A link clicked with Ctrl or the middle button, even one for a
        // new window, opens in a new tab behind the one shown.
        if (kind == c.WEBKIT_POLICY_DECISION_TYPE_NAVIGATION_ACTION or kind == c.WEBKIT_POLICY_DECISION_TYPE_NEW_WINDOW_ACTION) {
            const na = c.webkit_navigation_policy_decision_get_navigation_action(@ptrCast(d)) orelse return 0;
            if (t.app.opensElsewhere(t, na)) {
                c.webkit_policy_decision_ignore(d);
                return 1;
            }
            if (c.webkit_navigation_action_get_navigation_type(na) != c.WEBKIT_NAVIGATION_TYPE_LINK_CLICKED) return 0;
            const ctrl = c.webkit_navigation_action_get_modifiers(na) & c.WPE_MODIFIER_KEYBOARD_CONTROL != 0;
            if (!ctrl and c.webkit_navigation_action_get_mouse_button(na) != c.WPE_BUTTON_MIDDLE) return 0;
            const req = c.webkit_navigation_action_get_request(na) orelse return 0;
            const u = c.webkit_uri_request_get_uri(req) orelse return 0;
            c.webkit_policy_decision_ignore(d);
            t.app.openInTab(std.mem.span(u));
            return 1;
        }
        if (kind != c.WEBKIT_POLICY_DECISION_TYPE_RESPONSE) return 0;
        const rd: *c.WebKitResponsePolicyDecision = @ptrCast(d);
        if (c.webkit_response_policy_decision_is_main_frame_main_resource(rd) == 0) return 0;
        if (c.webkit_response_policy_decision_is_mime_type_supported(rd) != 0) return 0;
        const resp = c.webkit_response_policy_decision_get_response(rd);
        // No Content leaves the page as it is.
        if (c.webkit_uri_response_get_status_code(resp) == 204) return 0;
        // An add-on is offered to install instead of saved.
        if (t.app.updates) |u| if (isAddon(resp)) {
            c.webkit_policy_decision_ignore(d);
            u.fetch(std.mem.span(c.webkit_uri_response_get_uri(resp)));
            t.app.openAddons();
            if (t.app.addonsPage()) |ap| ap.setNote("Downloading the add-on…");
            return 1;
        };
        c.webkit_policy_decision_download(d);
        return 1;
    }

    /// Whether `na` goes to an address another program opens, such as a
    /// mail address: the page's bar then asks whether to.
    fn opensElsewhere(app: *App, t: *Tab, na: *c.WebKitNavigationAction) bool {
        const u = cText(c.webkit_uri_request_get_uri(c.webkit_navigation_action_get_request(na) orelse return false));
        const colon = std.mem.indexOfScalar(u8, u, ':') orelse return false;
        for ([_][]const u8{ "http", "https", "file", "about", "data", "blob", "javascript", "webkit", "webkit-pdfjs-viewer", "view-source", "inspector", "resource", "ftp", "ws", "wss", addons.scheme }) |s|
            if (std.ascii.eqlIgnoreCase(u[0..colon], s)) return false;
        const scheme = gpa.dupeSentinel(u8, u[0..colon], 0) catch return false;
        defer gpa.free(scheme);
        const info = c.g_app_info_get_default_for_uri_scheme(scheme.ptr) orelse return false;
        defer c.g_object_unref(info);
        // One question at a time, however often the page tries.
        for (t.asks.items) |a| if (a.what == .open) return true;
        const uri = gpa.dupeSentinel(u8, u, 0) catch return true;
        const program = gpa.dupe(u8, cText(c.g_app_info_get_display_name(info))) catch {
            gpa.free(uri);
            return true;
        };
        const o = t.origin() orelse gpa.dupeSentinel(u8, "", 0) catch {
            gpa.free(uri);
            gpa.free(program);
            return true;
        };
        app.ask(t, .{ .what = .{ .open = .{ .uri = uri, .program = program } }, .origin = o });
        return true;
    }

    fn onDownloadStarted(_: *c.WebKitNetworkSession, dl: *c.WebKitDownload, app: *App) callconv(.c) void {
        app.downloads.add(dl);
    }

    fn onCountedMatches(_: *c.WebKitFindController, n: c.guint, t: *Tab) callconv(.c) void {
        const app = t.app;
        if (app.tab() != t or !app.find.open) return;
        app.find.result = if (n == 0) .not_found else .{ .found = n };
        app.win.redraw();
    }

    fn onFailedToFind(_: *c.WebKitFindController, t: *Tab) callconv(.c) void {
        const app = t.app;
        if (app.tab() != t or !app.find.open) return;
        app.find.result = .not_found;
        app.win.redraw();
    }

    /// The page's web process ended: it crashed or ran out of memory.
    /// The tab says so until the page is loaded again.
    fn onWebProcessTerminated(_: *c.WebKitWebView, reason: c.WebKitWebProcessTerminationReason, t: *Tab) callconv(.c) void {
        const app = t.app;
        // Unloaded: it sleeps until it is shown.
        if (reason == c.WEBKIT_WEB_PROCESS_TERMINATED_BY_API and t.asleep != null) return;
        std.log.warn("the web process for {s} ended ({s})", .{ t.uri(), if (reason == c.WEBKIT_WEB_PROCESS_EXCEEDED_MEMORY_LIMIT) "out of memory" else "crashed" });
        if (app.addons) |e| addons.tabCrashed(e, t);
        if (t.crashed == null) {
            const u = gpa.dupe(u8, t.uri()) catch return;
            const ti = gpa.dupe(u8, t.title()) catch {
                gpa.free(u);
                return;
            };
            t.crashed = .{ .reason = reason, .uri = u, .title = ti };
        }
        // Nothing is left to answer.
        if (t.dialog) |d| {
            t.dialog = null;
            if (app.tab() == t and app.ui.focus == script_dialog.field_id) app.ui.focus = null;
            d.finish(false);
        }
        if (app.tab() == t) {
            app.menus.close();
            _ = app.platform.input(.leave);
            app.platform.focus(false);
            if (app.ui.focus != address_id) app.address.setText(gpa, t.uri()) catch {};
            app.updateTitle();
        }
        app.win.redraw();
    }

    /// Answers the shown tab's dialog.
    fn answer(app: *App, ok: bool) void {
        const t = app.tab();
        const d = t.dialog orelse return;
        t.dialog = null;
        if (app.ui.focus == script_dialog.field_id) app.ui.focus = null;
        d.finish(ok);
        app.platform.focus(app.win.focused and app.pageHasKeyboard());
        app.win.redraw();
    }
};

/// WebKit's web process aborts when a page plays audio and GStreamer has
/// no autoaudiosink (gst-plugins-good), taking the page with it. Without
/// one, pages go without media rather than crash.
pub var no_audio_sink = false;

/// Turns media off in `s` when there is no audio sink.
pub fn guardMedia(s: *c.WebKitSettings) void {
    if (!no_audio_sink) return;
    c.webkit_settings_set_enable_media(s, 0);
    c.webkit_settings_set_enable_webaudio(s, 0);
}

/// The media setting covers <audio> and createElement, but not `new
/// Audio()`, whose element still plays: it is made the covered way.
const audio_shim =
    \\(() => { const A = function Audio(src) { const a = document.createElement("audio");
    \\ a.preload = "auto"; if (src !== undefined) a.src = src; return a; };
    \\ A.prototype = HTMLAudioElement.prototype;
    \\ Object.defineProperty(window, "Audio", { value: A, writable: true, configurable: true }); })();
;

/// Adds the scripts every page needs to `ucm`; call again after its
/// scripts are removed.
pub fn addPageScripts(ucm: *c.WebKitUserContentManager) void {
    if (page_sheet) |s| c.webkit_user_content_manager_add_style_sheet(ucm, s);
    if (addon_sheet) |s| c.webkit_user_content_manager_add_style_sheet(ucm, s);
    if (!no_audio_sink) return;
    const s = c.webkit_user_script_new(audio_shim, c.WEBKIT_USER_CONTENT_INJECT_ALL_FRAMES, c.WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_START, null, null) orelse return;
    defer c.webkit_user_script_unref(s);
    c.webkit_user_content_manager_add_script(ucm, s);
}

/// Gives pages the toolkit's look: scrollbars drawn as its scrollers
/// are, with an arrow button at each end, a trough, and a knob with
/// grip lines; form controls in the accent; and text selected as the
/// toolkit's fields select it. It is a user style sheet, so a page that
/// styles these itself keeps its own. Add-ons' pages, such as a password
/// manager's menu framed in a page, are made for the thin scrollbars
/// other browsers draw over the content, so they get thin ones without
/// arrows instead (`addon_sheet`).
var page_sheet: ?*c.WebKitUserStyleSheet = null;
var addon_sheet: ?*c.WebKitUserStyleSheet = null;

/// Makes `page_sheet` in `pal`'s colours.
fn makePageSheet(pal: *const ui.Palette) !void {
    // A colour's hex digits, after `#` in CSS or `%23` in a data URL.
    const Hex = struct {
        c: @TypeOf(pal.gray),
        pub fn format(h: @This(), w: *std.Io.Writer) std.Io.Writer.Error!void {
            try w.print("{x:0>2}{x:0>2}{x:0>2}", .{ h.c.r, h.c.g, h.c.b });
        }
    };
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    // Form controls take the accent itself, and selected text the
    // lighter shade the toolkit selects in, its text left as it is.
    // Arrow buttons are 17 pixels along the scrollbar, so the 18th, the
    // line an arrow shares with what follows it towards the trough,
    // comes from that: the other arrow, or the track piece or knob.
    // With nothing to scroll there is neither piece nor knob, so the
    // arrow draws it itself.
    try w.print(
        \\:root {{ accent-color: #{f}; }}
        \\::selection {{ background: #{f}; }}
        \\
    , .{ Hex{ .c = pal.accent_bottom }, Hex{ .c = pal.selection } });
    const common_len = out.written().len;
    try w.print(
        \\::-webkit-scrollbar {{ width: 18px; height: 18px; }}
        \\::-webkit-scrollbar-corner {{ background: #{f}; }}
        \\::-webkit-scrollbar-button {{ display: none; width: 17px; height: 17px; border: 1px solid #{f}; }}
        \\::-webkit-scrollbar-button:active {{ border-color: #{f}; }}
        \\::-webkit-scrollbar-track-piece:vertical:start {{ border-top: 1px solid #{f}; }}
        \\::-webkit-scrollbar-track-piece:vertical:end {{ border-bottom: 1px solid #{f}; }}
        \\::-webkit-scrollbar-track-piece:horizontal:start {{ border-left: 1px solid #{f}; }}
        \\::-webkit-scrollbar-track-piece:horizontal:end {{ border-right: 1px solid #{f}; }}
        \\::-webkit-scrollbar-thumb {{ border: 1px solid #{f}; }}
        \\::-webkit-scrollbar-thumb:vertical {{ min-height: 17px; }}
        \\::-webkit-scrollbar-thumb:horizontal {{ min-width: 17px; }}
        \\
    , .{ Hex{ .c = pal.gray }, Hex{ .c = pal.face.edge }, Hex{ .c = pal.face_pushed.edge }, Hex{ .c = pal.outline }, Hex{ .c = pal.outline }, Hex{ .c = pal.outline }, Hex{ .c = pal.outline }, Hex{ .c = pal.face.edge } });
    // Where the arrows sit, as the toolkit's scrollers put them: one at
    // each end, or together at the bottom or the left with the trough
    // closed by an outline at the other end. Each shown button's border
    // widths (top, right, bottom, left), and those when it is disabled.
    const Button = struct { at: []const u8, edges: []const u8, disabled: []const u8 };
    const Layout = struct { track: []const u8, buttons: [2]Button };
    // Gradients and borders run across the scrollbar: left to right on
    // a vertical one, top to bottom on a horizontal one.
    const axes = [_]struct { name: []const u8, across: []const u8, apart: Layout, together: Layout, grip: []const u8, less: []const u8, more: []const u8, box: []const u8 }{
        .{ .name = "vertical", .across = "right", .apart = .{ .track = "0 1px", .buttons = .{ .{ .at = "start:decrement", .edges = "1px 1px 0", .disabled = "1px" }, .{ .at = "end:increment", .edges = "0 1px 1px", .disabled = "1px" } } }, .together = .{ .track = "1px 1px 0", .buttons = .{ .{ .at = "end:decrement", .edges = "0 1px 1px", .disabled = "1px" }, .{ .at = "end:increment", .edges = "0 1px 1px", .disabled = "0 1px 1px" } } }, .box = "width='8' height='5'", .less = "0,4.5 8,4.5 4,0", .more = "0,0 8,0 4,4.5", .grip = "width='8' height='8'><path d='M0 0h8v1H0zM0 3h8v1H0zM0 6h8v1H0z' fill='%23{f}'/><path d='M0 1h8v1H0zM0 4h8v1H0zM0 7h8v1H0z' fill='%23{f}'/>" },
        .{ .name = "horizontal", .across = "bottom", .apart = .{ .track = "1px 0", .buttons = .{ .{ .at = "start:decrement", .edges = "1px 0 1px 1px", .disabled = "1px" }, .{ .at = "end:increment", .edges = "1px 1px 1px 0", .disabled = "1px" } } }, .together = .{ .track = "1px 1px 1px 0", .buttons = .{ .{ .at = "start:decrement", .edges = "1px 0 1px 1px", .disabled = "1px 0 1px 1px" }, .{ .at = "start:increment", .edges = "1px 0 1px 1px", .disabled = "1px" } } }, .box = "width='5' height='8'", .less = "4.5,0 4.5,8 0,4", .more = "0,0 0,8 4.5,4", .grip = "width='8' height='8'><path d='M0 0v8h1V0zM3 0v8h1V0zM6 0v8h1V0z' fill='%23{f}'/><path d='M1 0v8h1V0zM4 0v8h1V0zM7 0v8h1V0z' fill='%23{f}'/>" },
    };
    inline for (axes) |a| {
        const grad = "linear-gradient(to " ++ a.across ++ ", #{f}, #{f})";
        const layout = if (ui.scroller_arrows.* == .together) a.together else a.apart;
        try w.print("::-webkit-scrollbar-track:" ++ a.name ++ " {{ background: " ++ grad ++ "; border: solid #{f}; border-width: {s}; }}\n", .{ Hex{ .c = pal.trough.top }, Hex{ .c = pal.trough.bottom }, Hex{ .c = pal.outline }, layout.track });
        for (layout.buttons) |b| try w.print(
            \\::-webkit-scrollbar-button:{s}:{s} {{ display: block; border-width: {s}; }}
            \\::-webkit-scrollbar-button:{s}:{s}:disabled {{ border-width: {s}; }}
            \\
        , .{ a.name, b.at, b.edges, a.name, b.at, b.disabled });
        try w.print("::-webkit-scrollbar-thumb:" ++ a.name ++ " {{ background: url(\"data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg' shape-rendering='crispEdges' " ++ a.grip ++ "</svg>\") center no-repeat, " ++ grad ++ "; }}\n", .{ Hex{ .c = pal.outline }, Hex{ .c = pal.white }, Hex{ .c = pal.face.top }, Hex{ .c = pal.face.bottom } });
        // Each button's arrow over its face: pushed while held, and
        // dimmed when there is nothing to scroll.
        inline for (.{ "decrement", "increment" }, .{ a.less, a.more }) |end, points| {
            inline for (.{ "", ":active", ":disabled" }) |state| {
                const face = if (comptime std.mem.eql(u8, state, ":active")) pal.face_pushed else pal.face;
                const mark = if (comptime std.mem.eql(u8, state, ":disabled")) pal.disabled else pal.mark;
                try w.print("::-webkit-scrollbar-button:" ++ a.name ++ ":" ++ end ++ state ++ " {{ background: url(\"data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg' " ++ a.box ++ "><polygon points='" ++ points ++ "' fill='%23{f}'/></svg>\") center no-repeat, " ++ grad ++ "; }}\n", .{ Hex{ .c = mark }, Hex{ .c = face.top }, Hex{ .c = face.bottom } });
            }
        }
    }
    const css = try out.toOwnedSliceSentinel(0);
    defer gpa.free(css);
    const addons_only = [_:null]?[*:0]const u8{addons.scheme ++ "://*/*"};
    page_sheet = c.webkit_user_style_sheet_new(css.ptr, c.WEBKIT_USER_CONTENT_INJECT_ALL_FRAMES, c.WEBKIT_USER_STYLE_LEVEL_USER, null, &addons_only);
    const thin_bars =
        \\::-webkit-scrollbar { width: 10px; height: 10px; background: transparent; }
        \\::-webkit-scrollbar-thumb { background: rgba(128, 128, 128, 0.55); background-clip: padding-box; border: 2px solid transparent; border-radius: 5px; min-height: 20px; min-width: 20px; }
        \\::-webkit-scrollbar-thumb:hover { background-color: rgba(128, 128, 128, 0.8); }
        \\::-webkit-scrollbar-track, ::-webkit-scrollbar-corner { background: transparent; }
        \\::-webkit-scrollbar-button { display: none; }
    ;
    const thin = try std.fmt.allocPrintSentinel(gpa, "{s}{s}", .{ css[0..common_len], thin_bars }, 0);
    defer gpa.free(thin);
    addon_sheet = c.webkit_user_style_sheet_new(thin.ptr, c.WEBKIT_USER_CONTENT_INJECT_ALL_FRAMES, c.WEBKIT_USER_STYLE_LEVEL_USER, &addons_only, null);
}

/// Whether GStreamer has the audio sink WebKit plays media through.
fn hasAudioSink() bool {
    if (c.gst_init_check(null, null, null) == 0) return false;
    const f = c.gst_element_factory_find("autoaudiosink") orelse return false;
    c.gst_object_unref(f);
    return true;
}

/// The origin of the page at `uri`, as WebKit writes it; the caller frees
/// it. Null for an address without a host.
fn originOf(uri: []const u8) ?[:0]u8 {
    if (script_dialog.hostOf(uri).len == 0) return null;
    const z = gpa.dupeSentinel(u8, uri, 0) catch return null;
    defer gpa.free(z);
    const o = c.webkit_security_origin_new_for_uri(z.ptr) orelse return null;
    defer c.webkit_security_origin_unref(o);
    const text = c.webkit_security_origin_to_string(o) orelse return null;
    defer c.g_free(text);
    return gpa.dupeSentinel(u8, std.mem.span(text), 0) catch null;
}

test originOf {
    const o = originOf("https://ann@a.org:443/x?y").?;
    defer gpa.free(o);
    try std.testing.expectEqualStrings("https://a.org", o);
    try std.testing.expect(originOf("file:///tmp/x") == null);
}

fn isA(obj: anytype, t: c.GType) bool {
    return c.g_type_check_instance_is_a(@ptrCast(@alignCast(obj)), t) != 0;
}

/// A C string WebKit gave, empty when null.
fn cText(s: [*c]const u8) []const u8 {
    return cTextZ(s);
}

fn cTextZ(s: [*c]const u8) [:0]const u8 {
    return if (s == null) "" else std.mem.span(s);
}

/// Whether `resp` is an add-on: an .xpi, by its type or name.
fn isAddon(resp: ?*c.WebKitURIResponse) bool {
    const r = resp orelse return false;
    if (c.webkit_uri_response_get_mime_type(r)) |m| if (std.mem.eql(u8, std.mem.span(m), "application/x-xpinstall")) return true;
    const u = std.mem.span(c.webkit_uri_response_get_uri(r) orelse return false);
    const path = u[0 .. std.mem.indexOfAny(u8, u, "?#") orelse u.len];
    return std.ascii.endsWithIgnoreCase(path, ".xpi");
}

pub fn connect(instance: anytype, signal: [:0]const u8, handler: anytype, data: ?*anyopaque) void {
    _ = c.g_signal_connect_data(instance, signal.ptr, @ptrCast(handler), data, null, 0);
}

/// The browser's file `name`, its directory made: in $XDG_DATA_HOME,
/// else ~/.local/share.
pub fn dataPath(env: *const std.process.Environ.Map, name: []const u8) ?[:0]u8 {
    return xdgPath(env, "XDG_DATA_HOME", ".local/share", name);
}

/// The browser's own folder in `$XDG_DATA_HOME` (`cache` false) or
/// `$XDG_CACHE_HOME`, made if it is missing.
fn ownDir(env: *const std.process.Environ.Map, cache: bool) ?[:0]u8 {
    const p = if (cache) xdgPath(env, "XDG_CACHE_HOME", ".cache", "x") else dataPath(env, "x");
    const path = p orelse return null;
    defer gpa.free(path);
    return gpa.dupeSentinel(u8, std.fs.path.dirname(path).?, 0) catch null;
}

/// `name` in the browser's folder under the base directory `xdg` names,
/// else `$HOME/fallback`, with each directory on the way made.
fn xdgPath(env: *const std.process.Environ.Map, xdg: []const u8, fallback: []const u8, name: []const u8) ?[:0]u8 {
    const dir = if (env.get(xdg)) |d| (if (d.len > 0 and d[0] == '/') gpa.dupe(u8, d) catch return null else null) else null;
    const base = dir orelse std.fmt.allocPrint(gpa, "{s}/{s}", .{ env.get("HOME") orelse return null, fallback }) catch return null;
    defer gpa.free(base);
    const path = std.fmt.allocPrintSentinel(gpa, "{s}/waystep-browser/{s}", .{ base, name }, 0) catch return null;
    // Each directory on the way, as mkdir -p.
    var i: usize = 1;
    const last = std.mem.lastIndexOfScalar(u8, path, '/').?;
    while (std.mem.indexOfScalarPos(u8, path, i, '/')) |slash| : (i = slash + 1) {
        if (slash > last) break;
        path[slash] = 0;
        _ = c.mkdir(path.ptr, 0o700);
        path[slash] = '/';
    }
    return path;
}

pub fn main(init: std.process.Init) !void {
    const all_args = try init.minimal.args.toSlice(init.arena.allocator());
    // --private, anywhere, makes a private window, and --new-window one
    // beside the browser already running; the rest are addresses.
    var private = false;
    var beside = false;
    var addr_buf: std.ArrayList([:0]const u8) = .empty;
    // --install-addon FILE installs an add-on (an .xpi) first.
    var install_buf: std.ArrayList([]const u8) = .empty;
    var i_arg: usize = 1;
    while (i_arg < all_args.len) : (i_arg += 1) {
        const a = all_args[i_arg];
        if (std.mem.eql(u8, a, "--private")) {
            private = true;
        } else if (std.mem.eql(u8, a, "--new-window")) {
            beside = true;
        } else if (std.mem.eql(u8, a, "--install-addon") and i_arg + 1 < all_args.len) {
            i_arg += 1;
            try install_buf.append(init.arena.allocator(), all_args[i_arg]);
        } else if (std.mem.startsWith(u8, a, "--install-addon=")) {
            try install_buf.append(init.arena.allocator(), a["--install-addon=".len..]);
        } else try addr_buf.append(init.arena.allocator(), a);
    }
    const addrs = addr_buf.items;
    // The browser already running opens what this one was started with.
    if (!private and !beside and install_buf.items.len == 0) {
        const a = init.arena.allocator();
        const s = settings.Settings.load(gpa, dataPath(init.environ_map, "settings"));
        var uris: std.ArrayList([:0]const u8) = .empty;
        for (addrs) |x| if (try url.fromEntry(a, x, init.environ_map.get("HOME"), s.searchPrefix())) |x2| try uris.append(a, x2);
        const token = try a.dupeSentinel(u8, init.environ_map.get("XDG_ACTIVATION_TOKEN") orelse "", 0);
        if (desktop.handOver(uris.items, token)) return;
    }

    const app = try gpa.create(App);
    const home = init.environ_map.get("HOME");
    const cfg = toolkit.gtk_settings.fontConfig(gpa, init.io, init.environ_map, home orelse "/") orelse ui.FontConfig{};
    const lib = try gpa.create(toolkit.font.Library);
    lib.* = try toolkit.font.Library.init(gpa, .{});
    var u = try ui.Context.init(gpa, lib, cfg);
    // The accent the user chose for every WayStep program.
    u.theme.palette = .withAccent(ui.readAccent(gpa, init.io, init.environ_map));
    const bar_h = @divTrunc(u.theme.metrics.button_height * 4, 3);
    app.* = .{
        .disp = undefined,
        .win = undefined,
        .ui = u,
        .lib = lib,
        // A size up from the system font: 14 pixels at 12.
        .address = blk: {
            var f = ui.TextField.init(u.theme.fonts.ofSize(@divTrunc(u.theme.fonts.config.default_font_size * 7, 6)) catch u.theme.fonts.normal, .{ .h = bar_h });
            // Moving and selecting as other browsers' address fields do,
            // a word at a time through an address's parts.
            f.editing = .standard;
            break :blk f;
        },
        .bar_h = bar_h,
        .history = History.load(gpa, dataPath(init.environ_map, "history")),
        .private = private,
        .permissions = .load(gpa, if (private) null else dataPath(init.environ_map, "permissions")),
        .bookmarks = Bookmarks.load(gpa, dataPath(init.environ_map, "bookmarks")),
        // The toolbar's: 20 pixels at the toolkit's 12-pixel font, larger
        // with it.
        .icons = .init(init.io, init.environ_map, home orelse "/", @intCast(@max(20, bar_h - 12)), u.theme.palette.black),
        .letter_font = u.theme.fonts.boldOfSize(@divTrunc(u.theme.fonts.config.default_font_size * 5, 3)) catch u.theme.fonts.bold,
        // 24 pixels at the 12-pixel font.
        .section_icons = .init(init.io, init.environ_map, home orelse "/", @intCast(@max(24, u.theme.metrics.button_height)), u.theme.palette.black),
        .home = home,
        .settings = settings.Settings.load(gpa, dataPath(init.environ_map, "settings")),
        .find = .{ .field = ui.TextField.init(u.theme.fonts.normal, .{ .h = u.theme.metrics.field_height }) },
        .menus = undefined,
        .font_cfg = cfg,
    };
    // A private window completes from the history but adds nothing to it.
    if (private) app.history.path = null;
    app.disp = try client.Display.connect();
    app.menus = .init(app.disp, &app.ui.theme);
    app.win = try app.disp.window(.{
        .ctx = app,
        .paint = App.paint,
        .overlay = App.overlay,
        .ui = &app.ui,
        .input = App.input,
        .precise = App.precise,
        .close = App.onWindowClose,
        .fullscreened = App.onFullscreened,
        .dnd = App.onDnd,
    }, if (private) "Private Browsing" else "Web Browser", "waystep-browser", 1024, 768);
    app.win.setMinSize(320, 240);
    // For the file chooser to stay over it.
    app.win.exportHandle();
    // A private window's downloads still go to the download directory,
    // but its downloads page lists only this window's.
    app.downloads = .{ .win = app.win, .path = if (private) null else dataPath(init.environ_map, "downloads") };
    app.downloads.load();
    app.downloads.folder = app.settings.download_dir;
    app.downloads.ask = app.settings.ask_download;
    app.web_settings = c.webkit_settings_new() orelse return error.NoSettings;
    // Pages' menus offer Inspect Element, which opens the Web Inspector
    // in a window of its own (src/platform.zig).
    c.webkit_settings_set_enable_developer_extras(app.web_settings, 1);
    // The web process extension, installed in lib/waystep-browser/
    // web-extensions beside the browser's bin directory.
    const ctx = c.webkit_web_context_get_default();
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe_len = c.readlink("/proc/self/exe", &exe_buf, exe_buf.len);
    if (exe_len > 0) if (std.fs.path.dirname(exe_buf[0..@intCast(exe_len)])) |bin| {
        var dir_buf: [std.fs.max_path_bytes + 64]u8 = undefined;
        if (std.fmt.bufPrintSentinel(&dir_buf, "{s}/../lib/waystep-browser/web-extensions", .{bin}, 0)) |dir| {
            c.webkit_web_context_set_web_process_extensions_directory(ctx, dir.ptr);
        } else |_| {}
    };
    connect(ctx, "initialize-web-process-extensions", &App.onInitExtensions, app);
    connect(ctx, "initialize-notification-permissions", &App.onInitNotifications, app);
    app.net = (if (private) c.webkit_network_session_new_ephemeral() else net: {
        // Left to itself, WebKit names the folders for the sites' storage
        // and caches after the program's name as GLib knows it, which
        // has changed under the browser before and left the sites' data
        // behind in another folder: so the browser names its own.
        const data = ownDir(init.environ_map, false);
        defer if (data) |d| gpa.free(d);
        const cache = ownDir(init.environ_map, true);
        defer if (cache) |d| gpa.free(d);
        break :net c.webkit_network_session_new(if (data) |d| d.ptr else null, if (cache) |d| d.ptr else null);
    }) orelse return error.NoNetworkSession;
    app.applyWebSettings();
    app.watchSettings();
    ui.scroller_arrows.* = .read(gpa, init.io, init.environ_map);
    no_audio_sink = !hasAudioSink();
    if (no_audio_sink) std.log.warn("GStreamer has no autoaudiosink (install gst-plugins-good): audio and video are off", .{});
    guardMedia(app.web_settings);
    makePageSheet(&app.ui.theme.palette) catch std.log.warn("pages keep WebKit's look: out of memory", .{});
    connect(app.net, "download-started", &App.onDownloadStarted, app);
    // WebKit keeps cookies in memory unless given a file, which would
    // sign the user out of every site at each start.
    if (!private) if (dataPath(init.environ_map, "cookies.sqlite")) |p| {
        defer gpa.free(p);
        c.webkit_cookie_manager_set_persistent_storage(c.webkit_network_session_get_cookie_manager(app.net), p.ptr, c.WEBKIT_COOKIE_PERSISTENT_STORAGE_SQLITE);
    };
    // Pages' icons are kept, so the tabs and bookmarks can show them; in
    // a private window, only in memory.
    const dm = c.webkit_network_session_get_website_data_manager(app.net);
    c.webkit_website_data_manager_set_favicons_enabled(dm, 1);
    app.favicons = .{
        .db = c.webkit_website_data_manager_get_favicon_database(dm) orelse return error.NoFaviconDatabase,
        // Drawn at half this, which is 16 pixels at the 12-pixel font,
        // and loaded at twice it for scaled outputs.
        .px = 2 * @as(u32, @intCast(@max(16, app.ui.theme.metrics.button_height - 8))),
        .changed = App.onFaviconsChanged,
        .ctx = app,
    };
    // Asked for now, as a folder's menu and the History menu show only
    // those already here.
    for (app.bookmarks.items.items) |b| if (!b.folder) {
        _ = app.favicons.get(b.uri);
    };
    var latest: [max_history_menu]usize = undefined;
    for (app.history.recent(&latest)) |i| _ = app.favicons.get(app.history.entries.items[i].uri);
    app.signInToKagi();
    if (!private) app.suggester = kagi.Suggester.create(app, App.onSuggestions) catch null;
    try app.glib.attach(app.disp);
    try app.platform.init(app.disp, app.win);
    // Pages' system-ui family is the desktop's font, as in GTK programs.
    if (toolkit.gtk_settings.readFontName(gpa, init.io, init.environ_map, home orelse "/")) |name| {
        defer gpa.free(name);
        app.platform.setFont(name);
    }
    app.platform.full_changed = .{ .ctx = app, .f = App.onPageFullscreen };
    _ = c.g_timeout_add_seconds(discard.check_seconds, &App.onUnloadCheck, app);
    desktop.watchNotifications(app, App.onNoteEvent);
    if (dataPath(init.environ_map, "filter-lists/x")) |p| {
        defer gpa.free(p);
        const dir = std.fs.path.dirname(p).?;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (std.fmt.bufPrintSentinel(&buf, "{s}", .{dir}, 0)) |d| {
            app.blocker = blocker_mod.Blocker.create(d, app.settings.block_ads, private) catch |err| blk: {
                std.log.err("the blocker is off: {t}", .{err});
                break :blk null;
            };
        } else |_| {}
    }
    // Private windows run no add-ons.
    if (!private) {
        app.addons = addons.Engine.create(app, init.io, init.environ_map) catch |err| blk: {
            std.log.err("add-ons are off: {t}", .{err});
            break :blk null;
        };
        if (app.addons) |e| {
            app.downloads.hook = .{ .ctx = e, .f = addons.onDownload };
            app.updates = addon_updates.Updates.create(e, app, App.onAddonStaged, App.onAddonNote, App.onUpdatesChanged) catch null;
            if (app.updates) |up| up.startDaily(dataPath(init.environ_map, "addon-updates-checked"), &app.settings.update_addons);
            for (install_buf.items) |path| {
                if (e.install(path)) |a| {
                    std.log.info("installed {s}", .{a.name});
                } else |err| std.log.err("{s} could not be installed: {t}", .{ path, err });
            }
        }
    } else if (install_buf.items.len > 0) std.log.err("a private window installs no add-ons", .{});

    // The first browser opens what later ones are started with, and keeps
    // its tabs for the next start.
    const first = !private and !beside and desktop.serve(app, App.onOpen);
    const session_path = if (first) dataPath(init.environ_map, "session") else null;
    // The tabs from last time, unless the settings say not to, then one
    // for each address given.
    var shown: usize = 0;
    if (app.settings.restore) if (session_path) |p| if (session.load(gpa, p)) |s_| {
        var s = s_;
        defer s.deinit();
        for (s.tabs) |t| _ = try app.sleepingTab(t);
        shown = s.current;
    };
    var opened = false;
    for (addrs) |a| {
        const uri = try url.fromEntry(gpa, a, home, app.settings.searchPrefix()) orelse continue;
        defer gpa.free(uri);
        const t = try app.newTab(uri, null);
        // The first of them is shown.
        if (!opened) shown = app.indexOf(t).?;
        opened = true;
    }
    // Else the home page, or a blank tab to type in.
    if (app.tabs.items.len == 0) if (try url.fromEntry(gpa, app.settings.home_page, home, app.settings.searchPrefix())) |h| {
        defer gpa.free(h);
        _ = try app.newTab(h, null);
    };
    if (app.tabs.items.len == 0) {
        _ = try app.newTab(null, null);
        app.ui.focus = address_id;
    }
    app.session_path = session_path;
    app.select(shown);
    if (app.addons) |e| e.start();
    app.disp.run();
    app.saveSession();
}

test {
    _ = @import("platform.zig");
    _ = @import("url.zig");
    _ = @import("history.zig");
    _ = @import("address_bar.zig");
    _ = @import("script_dialog.zig");
    _ = @import("downloads.zig");
    _ = @import("bookmarks.zig");
    _ = @import("bookmark_editor.zig");
    _ = @import("crash_page.zig");
    _ = @import("start_page.zig");
    _ = @import("favicons.zig");
    _ = @import("session.zig");
    _ = @import("discard.zig");
    _ = @import("desktop.zig");
    _ = @import("permissions.zig");
    _ = @import("load_error.zig");
    _ = @import("auth_dialog.zig");
    _ = @import("history_page.zig");
    _ = @import("settings.zig");
    _ = @import("kagi.zig");
    _ = @import("match_pattern.zig");
    _ = @import("addon_manifest.zig");
    _ = @import("dnr.zig");
    _ = @import("filters.zig");
    _ = @import("blocker.zig");
    _ = @import("addon_storage.zig");
    _ = @import("addons.zig");
    _ = @import("addon_updates.zig");
    _ = @import("native_messaging.zig");
}
