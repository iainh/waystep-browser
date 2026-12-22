//! waystep-browser: web pages in tabs in a WayStep toolkit window. A row
//! of tabs and a toolbar with Back, Forward, Reload (Stop while a page
//! loads), an address field, a bookmark star and the app menu, which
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
//! A blank tab shows the sites visited most (src/start_page.zig).
//! The Settings window (src/settings_window.zig) sets session restore,
//! the home page, the search engine, the zoom level pages open at,
//! text-only zoom, JavaScript and the download folder (src/settings.zig),
//! and manages the add-ons (src/addons_page.zig). With Kagi as the
//! search engine, a Session Link signs pages into it, the address field
//! lists its suggestions, and the menus summarize and translate pages,
//! links and the words selected with it (src/kagi.zig). What another browser
//! running saves to the settings reaches this one too.
//!
//!   waystep-browser [URL...]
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
const page_tabs: ui.tabs.Options = .{ .inset = 4, .new_button = true };
/// How many closed tabs Ctrl+Shift+T can open again.
const max_closed = 20;
/// How many pages the History menu lists.
const max_history_menu = 15;
/// The Bookmarks menu's Edit This Bookmark entry, past any 1 + i.
const edit_page = 1 << 28;
/// The History menu's Downloads entry.
const show_downloads = edit_page + 1;
/// The Bookmarks menu's New Folder entry.
const new_folder = edit_page + 2;
/// The app menu's Bookmarks and History submenus: their menus' entries,
/// moved up into ranges of their own, past the app menu's own.
const app_bookmarks = 1 << 29;
const app_history = 2 << 29;
/// The app menu's History entry, whose submenu Ctrl+H opens.
const app_menu_history = 4;
/// The app menu's own entries.
const AppAction = enum(usize) { new_tab, private_window, downloads, addons, settings, zoom_in, zoom_out, zoom_reset, save, find, source, kagi_summarize, kagi_translate, quit, bar_always, bar_start_page, bar_never };
/// The entries of a bookmark's or folder's menu on the bookmarks toolbar.
const BookmarkAction = enum(usize) { open, open_tab, edit, left, right, new_folder, delete };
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
    /// Opened blank by the browser, not by a page, so it shows the start
    /// page while it has no address.
    start: bool = false,

    /// Whether it shows the start page (src/start_page.zig).
    fn showsStart(t: *const Tab) bool {
        return t.start and t.crashed == null and t.uri().len == 0;
    }

    /// Whether the page is kept from input: it waits for its dialog's
    /// answer, or its process is gone.
    fn blocked(t: *const Tab) bool {
        return t.dialog != null or t.crashed != null;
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
        const s = c.webkit_web_view_get_title(t.web_view);
        if (s != null and s[0] != 0) return std.mem.span(s);
        const u = c.webkit_web_view_get_uri(t.web_view);
        if (u != null and u[0] != 0 and !std.mem.eql(u8, std.mem.span(u), "about:blank")) return std.mem.span(u);
        return "New Tab";
    }

    /// Its address as the field shows it: empty for a blank page.
    pub fn uri(t: *const Tab) []const u8 {
        if (t.crashed) |k| return k.uri;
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
    /// The addresses of the tabs closed, the last at the end.
    closed: std.ArrayList([]u8) = .empty,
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
    /// The bookmark being dragged along the bookmarks toolbar.
    bar_drag: ?usize = null,
    /// The flat button under the pointer (see `flatButton`).
    flat_hover: ?Id = null,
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
        t.* = .{ .app = app, .web_view = wv, .page = try Page.create(&app.platform, c.webkit_web_view_get_wpe_view(wv) orelse return error.NoWebView), .start = uri == null and related == null };
        errdefer t.page.destroy();
        const at = if (related != null and app.tabs.items.len > 0) app.current + 1 else app.tabs.items.len;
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
        t.id = app.next_tab_id;
        app.next_tab_id += 1;
        if (app.addons) |e| addons.attachTab(e, t, related) catch |err| std.log.warn("add-ons cannot reach a tab: {t}", .{err});
        const fc = c.webkit_web_view_get_find_controller(wv);
        connect(fc, "counted-matches", &onCountedMatches, t);
        connect(fc, "failed-to-find-text", &onFailedToFind, t);
        // A blank page still draws, so the tab is not left black. A
        // page's window loads what its opener asks for.
        c.webkit_web_view_set_zoom_level(wv, app.settings.zoomLevel());
        if (related == null) c.webkit_web_view_load_uri(wv, if (uri) |u| u.ptr else "about:blank");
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
        app.setHoverLink("");
        app.current = i;
        const t = app.tab();
        app.menus.close();
        // A prompt the tab shows has the keyboard.
        if (app.ui.focus == script_dialog.field_id) app.ui.focus = null;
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
        const t = app.tabs.orderedRemove(i);
        // Kept for Ctrl+Shift+T, the oldest forgotten past the last few.
        if (t.uri().len > 0) if (gpa.dupe(u8, t.uri())) |s| {
            if (app.closed.items.len == max_closed) gpa.free(app.closed.orderedRemove(0));
            app.closed.append(gpa, s) catch gpa.free(s);
        } else |_| {};
        _ = c.g_signal_handlers_disconnect_matched(t.web_view, c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, t);
        _ = c.g_signal_handlers_disconnect_matched(c.webkit_web_view_get_find_controller(t.web_view), c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, t);
        if (t.dialog) |d| d.finish(false);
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

    /// Ctrl+Shift+T: opens the tab closed last again, at the end.
    fn reopenTab(app: *App) void {
        const s = app.closed.pop() orelse return;
        defer gpa.free(s);
        const z = gpa.dupeSentinel(u8, s, 0) catch return;
        defer gpa.free(z);
        const t = app.newTab(z, null) catch return;
        app.select(app.indexOf(t).?);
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
    fn openPrivate(_: *App) void {
        var argv = [_:null]?[*:0]const u8{ "/proc/self/exe", "--private" };
        var err: ?*c.GError = null;
        if (c.g_spawn_async(null, @ptrCast(&argv), null, c.G_SPAWN_DEFAULT, null, null, null, &err) == 0) {
            if (err) |e| {
                std.log.err("opening a private window: {s}", .{std.mem.span(e.message)});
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
        return app.editor != null or app.downloads_page or app.tab().blocked() or app.tab().showsStart();
    }

    // ---- laying out ----

    /// Lays out and handles the tabs and the toolbar, and places the page
    /// under them.
    fn pass(app: *App) !void {
        const u = &app.ui;
        const pal = &u.theme.palette;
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
        if (app.iconButton(Id.of("Back", 0), .{ .x = x, .y = y, .w = bh, .h = bh }, .@"go-previous", "Back", c.webkit_web_view_can_go_back(wv) != 0)) c.webkit_web_view_go_back(wv);
        x += bh + 2;
        if (app.iconButton(Id.of("Forward", 0), .{ .x = x, .y = y, .w = bh, .h = bh }, .@"go-next", "Forward", c.webkit_web_view_can_go_forward(wv) != 0)) c.webkit_web_view_go_forward(wv);
        x += bh + 2;
        // Reload, or Stop while the page loads.
        if (loading) {
            if (app.iconButton(Id.of("Stop", 0), .{ .x = x, .y = y, .w = bh, .h = bh }, .@"process-stop", "Stop", true)) c.webkit_web_view_stop_loading(wv);
        } else if (app.iconButton(Id.of("Reload", 0), .{ .x = x, .y = y, .w = bh, .h = bh }, .@"view-refresh", "Reload", true)) c.webkit_web_view_reload(wv);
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
        // The blocker's switch for the site, before the star, when the
        // page is a site's and blocking is on.
        const shield_w: i32 = if (app.blocker) |b| blk: {
            const site = blocker_mod.hostOf(app.tab().uri());
            if (!b.enabled or site.len == 0) break :blk 0;
            const on = !b.siteAllowed(site);
            const r: Rect = .{ .x = area.x + area.w - 3 * bh - 4, .y = y, .w = bh, .h = bh };
            if (app.iconButton(Id.of("blocker", 0), r, if (on) .@"security-high" else .@"security-low", if (on) "◆" else "◇", true)) {
                _ = b.toggleSite(app.tab().uri());
                c.webkit_web_view_reload(wv);
            }
            break :blk bh + 2;
        } else 0;
        // The add-ons' buttons, between the address field and the star.
        const actions_w = shield_w + app.actionButtons(area.x + area.w - 2 * bh - 4 - shield_w, y);
        // The star after the address field, lit when the page is
        // bookmarked; a click bookmarks it or removes its bookmark.
        {
            const uri = app.tab().uri();
            const marked = uri.len > 0 and app.bookmarks.find(uri) != null;
            const r: Rect = .{ .x = area.x + area.w - 2 * bh - 2, .y = y, .w = bh, .h = bh };
            if (app.iconButton(Id.of("star", 0), r, if (marked) .starred else .@"non-starred", if (marked) "★" else "☆", uri.len > 0)) app.toggleBookmark();
        }
        // The app menu, at the end, opening on the press as menus do.
        {
            const r: Rect = .{ .x = area.x + area.w - bh, .y = y, .w = bh, .h = bh };
            app.app_menu_rect = r;
            if (app.imageButton(Id.of("app-menu", 0), r, app.icons.get(.@"open-menu", true), "≡", .{ .menu = true })) app.openAppMenu(null);
        }
        const field: Rect = .{ .x = x, .y = y, .w = area.x + area.w - 2 * bh - 6 - actions_w - x, .h = bh };
        app.address_rect = field;
        const page_uri = app.tab().uri();
        // A padlock at the start of the field, open for a page not sent
        // over TLS. The text field starts a little under it, painting only
        // past it, so its own left edge and corners never show, not even
        // on a scaled output, where their curves are drawn after the
        // fills; the field's well is then drawn around both.
        const lock: ?icons.Name = if (std.mem.startsWith(u8, page_uri, "https://"))
            .@"channel-secure-symbolic"
        else if (std.mem.startsWith(u8, page_uri, "http://")) .@"channel-insecure-symbolic" else null;
        const lock_w: i32 = if (lock != null) bh - 8 else 0;
        // A press in the field, which has taken the keyboard from it
        // already: whether the field had it is asked of the pass before.
        // As in GTK, a click puts the cursor where it lands, and only
        // the keys that give the field the keyboard select all of it.
        const pressed = u.event == .press and field.contains(u.pointer);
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
            } else if (p.button == c.BTN_LEFT or p.button == c.BTN_RIGHT) {
                // A right click keeps the selection for its menu; a click
                // on the padlock puts the cursor at the start of the text
                // shown, as a click at its left edge would.
                u.event = .none;
                u.focus = address_id;
                app.platform.focus(false);
                if (p.button == c.BTN_RIGHT) {
                    app.openAddressMenu(u.pointer);
                } else {
                    app.address.setCursor(app.address.view_position);
                    if (!app.address_focused) app.showTop();
                }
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
        const corners = if (lock != null and u.painting()) ui.look.Corners.save(u.canvas(), field.x, field.y, field.w, field.h) else null;
        const had_focus = u.focus == address_id;
        const under: i32 = if (lock != null) ui.look.Corners.radius + 1 else 0;
        const held = if (corners != null) u.surface.?.canvas else null;
        if (held) |cv| u.surface.?.canvas = cv.within(.{ .x = field.x + lock_w, .y = field.y, .w = field.w - lock_w, .h = field.h });
        const result = try u.textField(address_id, &app.address, .{ .x = field.x + lock_w - under, .y = field.y, .w = field.w - lock_w + under, .h = field.h }, .{ .placeholder = "Search or enter address" });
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
            u.fill(.{ .x = field.x, .y = field.y, .w = lock_w, .h = field.h }, pal.white);
            const n: i32 = @max(16, @divTrunc(bh, 2));
            if (app.icons.get(lock.?, true)) |img| u.image(img, .{ .x = field.x + @divTrunc(lock_w - n, 2) + 2, .y = field.y + @divTrunc(field.h - n, 2), .w = n, .h = n });
            ui.look.well(cv, pal, field, focused);
            k.round(cv, if (focused) pal.focus else pal.outline);
        }
        // How far the page has loaded, along the foot of the field.
        if (loading and u.painting()) {
            const p = c.webkit_web_view_get_estimated_load_progress(wv);
            const w: i32 = @intFromFloat(@as(f64, @floatFromInt(field.w - 4)) * std.math.clamp(p, 0.05, 1));
            u.fill(.{ .x = field.x + 2, .y = field.y + field.h - 4, .w = w, .h = 2 }, pal.focus);
        }
        app.completion.place(field, app.bar_h);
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
        // show it here.
        var top = y + bh + 4;
        const th = u.theme.metrics.button_height;
        const bar_shown = switch (app.settings.bookmarks_bar) {
            .always => true,
            .start_page => app.tab().showsStart(),
            .never => false,
        };
        if (bar_shown and app.bookmarks.items.items.len > 0) {
            // An etched line under the toolbar, as between a menu's groups.
            u.fill(.{ .x = area.x, .y = top - 2, .w = area.w, .h = 1 }, pal.shade);
            u.fill(.{ .x = area.x, .y = top - 1, .w = area.w, .h = 1 }, pal.white);
            top += 1;
            app.bookmarksBar(.{ .x = area.x, .y = top, .w = area.w, .h = th });
            top += th + 4;
        }
        const find_h = if (app.find.open) th + 8 else 0;
        const well: Rect = .{ .x = area.x, .y = top, .w = area.w, .h = @max(2, area.y + area.h - top - find_h) };
        if (u.painting()) u.canvas().outline(well, pal.outline);
        // The downloads, crash and start pages are the window's own, drawn
        // where the page would be, which is hidden: an add-on's pop-up
        // shows over them.
        const start = app.tab().showsStart() and app.tab().dialog == null and app.editor == null;
        const covered = app.downloads_page or app.tab().crashed != null or start;
        const shown: ?*platform_mod.Page = if (covered) null else app.tab().page;
        if (app.platform.active != shown) {
            app.platform.show(shown);
            app.platform.focus(app.win.focused and app.pageHasKeyboard());
        }
        app.platform.place(.{ .x = well.x + 1, .y = well.y + 1, .w = well.w - 2, .h = well.h - 2 });
        // Add-on pages a page frames, where its policy keeps them out.
        if (app.addons) |e| addons.placeOverlays(e, if (shown != null and app.tab().dialog == null) app.tab() else null, app.platform.rect);
        if (app.find.open) try app.findBar(.{ .x = well.x, .y = well.y + well.h - 1, .w = well.w, .h = find_h + 1 });
        if (dl_h > 0) app.downloads.bar(u, .{ .x = 0, .y = app.win.height - dl_h, .w = app.win.width, .h = dl_h });

        if (app.downloads_page) {
            // Instead of the page and its dialogs.
            if (app.downloads.page(u, app.platform.rect)) app.closeDownloads();
            return;
        }
        if (app.tab().crashed) |k| {
            if (crash_page.pass(u, app.platform.rect, k.reason, k.uri)) c.webkit_web_view_reload(app.tab().web_view);
        }
        if (start) {
            const r = app.platform.rect;
            if (start_page.pass(u, r, &app.history, &app.favicons, @intCast(app.favicons.px))) |site| {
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

    /// A toolbar button showing theme icon `icon`, or `label` when no
    /// theme draws it. A button wider than it is high shows `label` after
    /// the icon (see `labelledWidth`). Returns true when it is clicked.
    fn iconButton(app: *App, id: Id, r: Rect, icon: icons.Name, label: []const u8, enabled: bool) bool {
        return app.imageButton(id, r, app.icons.get(icon, enabled), label, .{ .enabled = enabled });
    }

    /// A button showing `img`, as `iconButton` does, or `label` alone
    /// when there is none.
    fn imageButton(app: *App, id: Id, r: Rect, image: ?*toolkit.raster.Image, label: []const u8, o: ui.Context.ButtonOptions) bool {
        const u = &app.ui;
        const enabled = o.enabled;
        const img = image orelse return u.button(id, r, label, o);
        const clicked = u.button(id, r, "", o);
        const n: i32 = @intCast(app.icons.px);
        // Pushed in a pixel while pressed, or while its menu is open, as
        // the face is.
        const d: i32 = @intFromBool(u.pushed(id, r));
        const iy = r.y + @divTrunc(r.h - n, 2) + d;
        if (r.w <= r.h) {
            u.image(img, .{ .x = r.x + @divTrunc(r.w - n, 2) + d, .y = iy, .w = n, .h = n });
            return clicked;
        }
        const f = u.theme.fonts.normal;
        const ix = r.x + @divTrunc(r.h - n, 2) + d;
        u.image(img, .{ .x = ix, .y = iy, .w = n, .h = n });
        var buf: [256]u8 = undefined;
        const tx = ix + n + 5;
        const s = ui.fit(f, label, r.x + r.w - 6 - tx, &buf);
        u.text(f, tx, r.y + @divTrunc(r.h - @as(i32, @intCast(f.height)), 2) + d, if (enabled) u.theme.palette.black else u.theme.palette.disabled, s);
        return clicked;
    }

    /// A button without a face, as the bookmarks bar's: only `img` (if
    /// any) and `label` on what is under it, outlined while the pointer
    /// is over it and pushed in while pressed. Returns true when it is
    /// clicked.
    fn flatButton(app: *App, id: Id, r: Rect, image: ?*toolkit.raster.Image, label: []const u8) bool {
        const u = &app.ui;
        const pal = &u.theme.palette;
        var clicked = false;
        if (u.event == .press and u.event.press.button == c.BTN_LEFT and u.hovers(id, r)) {
            u.event = .none;
            u.active = id;
            u.press = u.pointer;
            u.changed = true;
        } else if (u.event == .release and u.active == id) {
            u.event = .none;
            u.active = null;
            u.changed = true;
            clicked = r.contains(u.pointer);
        }
        // The pass that moves the pointer on or off it draws it again.
        const hovered = u.hovers(id, r);
        if (hovered != (app.flat_hover == id)) {
            app.flat_hover = if (hovered) id else null;
            u.changed = true;
        }
        if (!u.painting()) return clicked;
        const pressed = u.pushed(id, r);
        if (pressed) {
            ui.look.buttonFace(u.canvas(), pal, r, .pushed);
        } else if (hovered) {
            // An outline with its corners left out, as rounded as a button's.
            u.fill(.{ .x = r.x + 1, .y = r.y, .w = r.w - 2, .h = 1 }, pal.outline);
            u.fill(.{ .x = r.x + 1, .y = r.y + r.h - 1, .w = r.w - 2, .h = 1 }, pal.outline);
            u.fill(.{ .x = r.x, .y = r.y + 1, .w = 1, .h = r.h - 2 }, pal.outline);
            u.fill(.{ .x = r.x + r.w - 1, .y = r.y + 1, .w = 1, .h = r.h - 2 }, pal.outline);
        }
        // Pushed in a pixel while pressed, as a button's face is.
        const d: i32 = @intFromBool(pressed);
        const f = u.theme.fonts.normal;
        const ty = r.y + @divTrunc(r.h - @as(i32, @intCast(f.height)), 2) + d;
        var buf: [256]u8 = undefined;
        const img = image orelse {
            const s = ui.fit(f, label, r.w - 8, &buf);
            u.text(f, r.x + @divTrunc(r.w - ui.textWidth(f, s), 2) + d, ty, pal.black, s);
            return clicked;
        };
        const n: i32 = @intCast(app.favicons.px / 2);
        const ix = r.x + @divTrunc(r.h - n, 2) + d;
        u.image(img, .{ .x = ix, .y = r.y + @divTrunc(r.h - n, 2) + d, .w = n, .h = n });
        const tx = ix + n + 5;
        u.text(f, tx, ty, pal.black, ui.fit(f, label, r.x + r.w - 6 - tx, &buf));
        return clicked;
    }

    /// The width of an icon button that shows `label` after its icon.
    fn labelledWidth(app: *const App, label: []const u8) i32 {
        const u = &app.ui;
        const n: i32 = @intCast(app.favicons.px / 2);
        // The icon's margin, the icon, the gap, the text and its margin.
        return @divTrunc(u.theme.metrics.button_height - n, 2) + n + 5 + ui.textWidth(u.theme.fonts.normal, label) + 8;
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
        const items = try a.alloc(menu.Item, @max(list.len, 1) + 4);
        if (list.len == 0) items[0] = .{ .label = "No pages visited", .enabled = false };
        const f = app.ui.theme.fonts.normal;
        for (list, 0..) |i, k| {
            const e = app.history.entries.items[i];
            const buf = try a.create([256]u8);
            items[k] = .{ .label = ui.fit(f, if (e.title.len > 0) e.title else e.uri, 360, buf), .id = base + 1 + i };
        }
        items[items.len - 4] = .{ .separator = true };
        items[items.len - 3] = .{ .label = "Clear History", .id = base, .enabled = list.len > 0 };
        items[items.len - 2] = .{ .separator = true };
        items[items.len - 1] = .{ .label = "Downloads", .id = base + show_downloads };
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
        if (stop == f + 1) return a.dupe(menu.Item, &.{.{ .label = "Empty", .enabled = false }});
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

    /// Entry `i`'s menu entry, its name fit to a menu of a sensible width.
    fn bookmarkItem(app: *App, a: std.mem.Allocator, i: usize, base: usize) !menu.Item {
        const b = app.bookmarks.items.items[i];
        const buf = try a.create([256]u8);
        return .{ .label = ui.fit(app.ui.theme.fonts.normal, if (b.title.len > 0) b.title else b.uri, 360, buf), .id = base + 1 + i };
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
            const bw = if (app.barIcon(list[rest]) != null) app.labelledWidth(s) else u.buttonWidth(s, 24);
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
                app.bar_drag = e;
                u.changed = true;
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
            if (app.flatButton(id, br, app.barIcon(b), s) and app.bar_drag == null) {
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
            _ = app.flatButton(Id.of("bookmarks-more", 0), mr, null, "»");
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

    /// The icon the bookmarks bar shows for entry `b`: a folder's, or its
    /// page's once the browser has seen it.
    fn barIcon(app: *App, b: Bookmark) ?*toolkit.raster.Image {
        return if (b.folder) app.icons.get(.folder, true) else app.favicons.get(b.uri);
    }

    /// A menu, below `under`, of the bookmarks and folders on the bar
    /// from entry `from` on.
    fn openBookmarkList(app: *App, under: Rect, from: usize) void {
        app.menus.close();
        const items = app.bookmarkEntries(app.menus.alloc(), from, 0) catch return;
        app.menu_for = .bookmarks;
        app.menus.open(app.win, .{ .anchor = .{ under.x, under.y + under.h, under.w, 1 } }, items, 0, null, app.menuTarget());
    }

    /// A menu, below `under`, of folder `f`'s bookmarks.
    fn openFolderMenu(app: *App, under: Rect, f: usize) void {
        app.menus.close();
        const items = app.folderItems(app.menus.alloc(), f, 0) catch return;
        app.menu_for = .bookmarks;
        app.menus.open(app.win, .{ .anchor = .{ under.x, under.y + under.h, under.w, 1 } }, items, 0, null, app.menuTarget());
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

    /// Moves entry `from` on the bar to before entry `to`, or, with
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
            .none, .close => return,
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
            if (app.imageButton(id, r, a.action.icon, short, .{ .enabled = a.action.enabled, .menu = has_popup })) addons.actionClicked(e, a);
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
        // The web processes running; those to come ask (onInitExtensions).
        c.webkit_web_context_send_message_to_all_extensions(c.webkit_web_context_get_default(), c.webkit_user_message_new("privacy-signals", c.g_variant_new_boolean(@intFromBool(app.settings.privacy_signals))));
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
        const wv = app.tab().web_view;
        if (fresh) c.webkit_web_view_reload_bypass_cache(wv) else c.webkit_web_view_reload(wv);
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
        for (titles, app.tabs.items) |*s, t| s.* = t.title();
        switch (ui.tabs.tabs(u, .of("tabs", 0), r, titles, app.current, &app.tab_state, page_tabs)) {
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
        if (app.addons) |e| if (e.toast) |msg| if (app.tabs.items.len > 0) {
            // A notification, when no notification service shows it.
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
        const r: Rect = .{ .x = pr.x, .y = pr.y + pr.h - h, .w = ui.textWidth(f, s) + 12, .h = h };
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
                if (!k.mods.alt) switch (k.sym) {
                    c.XKB_KEY_F5 => return app.reload(k.mods.ctrl or k.mods.shift),
                    c.XKB_KEY_F6 => return app.focusAddress(),
                    c.XKB_KEY_F12 => return c.webkit_web_view_toggle_inspector(app.tab().web_view),
                    // The app menu, its first entry lit, or closed again.
                    c.XKB_KEY_F10 => if (!k.mods.ctrl and !k.mods.shift) {
                        if (app.menu_for == .app) return app.menus.close();
                        return app.openAppMenu(0);
                    },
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
                    c.XKB_KEY_N => return app.openPrivate(),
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
                    c.XKB_KEY_w => return app.closeTab(app.current),
                    c.XKB_KEY_Tab, c.XKB_KEY_Page_Down => return app.cycle(1),
                    c.XKB_KEY_ISO_Left_Tab, c.XKB_KEY_Page_Up => return app.cycle(-1),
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
            if (app.flat_hover != null) {
                if (ev == .motion) u.pointer = .{ .x = ev.motion.x, .y = ev.motion.y };
                app.flat_hover = null;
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
        const u = c.webkit_web_view_get_uri(wv);
        const title = c.webkit_web_view_get_title(wv);
        // Leaving a page, WebKit empties its title before the address
        // changes: the visit keeps the title it had.
        if (u != null and title != null and title[0] != 0) app.history.setTitle(std.mem.span(u), std.mem.span(title));
        if (app.tab() == t) app.updateTitle();
        app.win.redraw();
        if (app.addons) |e| if (title != null) addons.tabUpdated(e, t, .{ .title = std.mem.span(title) });
    }

    /// A page that arrived is a visit.
    fn onLoadChanged(wv: *c.WebKitWebView, event: c.WebKitLoadEvent, t: *Tab) callconv(.c) void {
        const app = t.app;
        app.win.redraw();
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

    fn onLoadFailed(_: *c.WebKitWebView, _: c.WebKitLoadEvent, uri: [*:0]const u8, err: *c.GError, t: *Tab) callconv(.c) c.gboolean {
        if (t.app.addons) |e| addons.navigation(e, t, .failed, std.mem.span(uri), std.mem.span(err.message));
        return 0;
    }

    /// A page opens a window, as a link to a new one does: it becomes a
    /// tab after the page's, shown when WebKit says it is ready.
    fn onCreate(wv: *c.WebKitWebView, nav: *c.WebKitNavigationAction, t: *Tab) callconv(.c) ?*c.WebKitWebView {
        const nt = t.app.newTab(null, wv) catch return null;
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
                    .private_window => app.openPrivate(),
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

/// A C string WebKit gave, empty when null.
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
        .{
            .name = "vertical",
            .across = "right",
            .apart = .{ .track = "0 1px", .buttons = .{ .{ .at = "start:decrement", .edges = "1px 1px 0", .disabled = "1px" }, .{ .at = "end:increment", .edges = "0 1px 1px", .disabled = "1px" } } },
            .together = .{ .track = "1px 1px 0", .buttons = .{ .{ .at = "end:decrement", .edges = "0 1px 1px", .disabled = "1px" }, .{ .at = "end:increment", .edges = "0 1px 1px", .disabled = "0 1px 1px" } } },
            .box = "width='8' height='5'", .less = "0,4.5 8,4.5 4,0", .more = "0,0 8,0 4,4.5", .grip = "width='8' height='8'><path d='M0 0h8v1H0zM0 3h8v1H0zM0 6h8v1H0z' fill='%23{f}'/><path d='M0 1h8v1H0zM0 4h8v1H0zM0 7h8v1H0z' fill='%23{f}'/>" },
        .{
            .name = "horizontal",
            .across = "bottom",
            .apart = .{ .track = "1px 0", .buttons = .{ .{ .at = "start:decrement", .edges = "1px 0 1px 1px", .disabled = "1px" }, .{ .at = "end:increment", .edges = "1px 1px 1px 0", .disabled = "1px" } } },
            .together = .{ .track = "1px 1px 1px 0", .buttons = .{ .{ .at = "start:decrement", .edges = "1px 0 1px 1px", .disabled = "1px 0 1px 1px" }, .{ .at = "start:increment", .edges = "1px 0 1px 1px", .disabled = "1px" } } },
            .box = "width='5' height='8'", .less = "4.5,0 4.5,8 0,4", .more = "0,0 0,8 4.5,4", .grip = "width='8' height='8'><path d='M0 0v8h1V0zM3 0v8h1V0zM6 0v8h1V0z' fill='%23{f}'/><path d='M1 0v8h1V0zM4 0v8h1V0zM7 0v8h1V0z' fill='%23{f}'/>" },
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

fn cText(s: [*c]const u8) []const u8 {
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
    const dir = if (env.get("XDG_DATA_HOME")) |d| (if (d.len > 0 and d[0] == '/') gpa.dupe(u8, d) catch return null else null) else null;
    const base = dir orelse std.fmt.allocPrint(gpa, "{s}/.local/share", .{env.get("HOME") orelse return null}) catch return null;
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
    // --private, anywhere, makes a private window; the rest are addresses.
    var private = false;
    var addr_buf: std.ArrayList([:0]const u8) = .empty;
    // --install-addon FILE installs an add-on (an .xpi) first.
    var install_buf: std.ArrayList([]const u8) = .empty;
    var i_arg: usize = 1;
    while (i_arg < all_args.len) : (i_arg += 1) {
        const a = all_args[i_arg];
        if (std.mem.eql(u8, a, "--private")) {
            private = true;
        } else if (std.mem.eql(u8, a, "--install-addon") and i_arg + 1 < all_args.len) {
            i_arg += 1;
            try install_buf.append(init.arena.allocator(), all_args[i_arg]);
        } else if (std.mem.startsWith(u8, a, "--install-addon=")) {
            try install_buf.append(init.arena.allocator(), a["--install-addon=".len..]);
        } else try addr_buf.append(init.arena.allocator(), a);
    }
    const addrs = addr_buf.items;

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
        .bookmarks = Bookmarks.load(gpa, dataPath(init.environ_map, "bookmarks")),
        // The toolbar's: 20 pixels at the toolkit's 12-pixel font, larger
        // with it.
        .icons = .init(init.io, init.environ_map, home orelse "/", @intCast(@max(20, bar_h - 12)), u.theme.palette.black),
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
    }, if (private) "Private Browsing" else "Web Browser", "waystep-browser", 1024, 768);
    app.win.setMinSize(320, 240);
    // A private window's downloads still go to the download directory,
    // but its downloads page lists only this window's.
    app.downloads = .{ .win = app.win, .path = if (private) null else dataPath(init.environ_map, "downloads") };
    app.downloads.load();
    app.downloads.folder = app.settings.download_dir;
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
    app.applyWebSettings();
    app.watchSettings();
    ui.scroller_arrows.* = .read(gpa, init.io, init.environ_map);
    no_audio_sink = !hasAudioSink();
    if (no_audio_sink) std.log.warn("GStreamer has no autoaudiosink (install gst-plugins-good): audio and video are off", .{});
    guardMedia(app.web_settings);
    makePageSheet(&app.ui.theme.palette) catch std.log.warn("pages keep WebKit's look: out of memory", .{});
    app.net = (if (private) c.webkit_network_session_new_ephemeral() else c.webkit_network_session_get_default()) orelse return error.NoNetworkSession;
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
    app.signInToKagi();
    if (!private) app.suggester = kagi.Suggester.create(app, App.onSuggestions) catch null;
    try app.glib.attach(app.disp);
    try app.platform.init(app.disp, app.win);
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

    // A tab for each address given, else a blank one to type in.
    for (addrs) |a| {
        const uri = try url.fromEntry(gpa, a, home, app.settings.searchPrefix()) orelse continue;
        defer gpa.free(uri);
        _ = try app.newTab(uri, null);
    }
    // Without addresses, the tabs open when it last quit, unless the
    // settings say not to.
    const session_path = if (private) null else dataPath(init.environ_map, "session");
    var shown: usize = 0;
    if (addrs.len == 0 and app.settings.restore) if (session_path) |p| if (session.load(gpa, p)) |s| {
        defer s.deinit(gpa);
        for (s.uris) |su| _ = try app.newTab(su, null);
        shown = s.current;
    };
    // Else the home page, or a blank tab to type in.
    if (app.tabs.items.len == 0) if (try url.fromEntry(gpa, app.settings.home_page, home, app.settings.searchPrefix())) |h| {
        defer gpa.free(h);
        _ = try app.newTab(h, null);
    };
    if (app.tabs.items.len == 0) {
        _ = try app.newTab(null, null);
        app.ui.focus = address_id;
    }
    app.select(shown);
    if (app.addons) |e| e.start();
    app.disp.run();

    // Its tabs, kept for the next start; none when the last was closed,
    // or when the settings say not to open them, so turning that back on
    // brings back nothing old.
    if (session_path) |p| {
        const uris = try gpa.alloc([]const u8, app.tabs.items.len);
        defer gpa.free(uris);
        var n: usize = 0;
        var current: usize = 0;
        for (app.tabs.items, 0..) |t, i| {
            if (t.uri().len == 0 or !app.settings.restore) continue;
            if (i == app.current) current = n;
            uris[n] = t.uri();
            n += 1;
        }
        session.save(gpa, p, uris[0..n], current);
    }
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
