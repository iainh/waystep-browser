//! The browser's settings: the home page, the search engine, the zoom
//! level pages open at and whether it zooms text alone, whether pages
//! run JavaScript, whether the tabs from last time come back, the
//! download folder, whether add-ons update by themselves, and whether
//! requests ask sites not to track (DNT and Sec-GPC) and whether ads
//! and trackers are blocked, Kagi's Session Link and whether the search
//! engine suggests searches, when the bookmarks toolbar shows, how long
//! a hidden tab stays loaded, kept in
//! the data directory as "key=value" lines; and the sections of the
//! Settings window that change them.

const std = @import("std");
const c = @import("c");
const Allocator = std.mem.Allocator;
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Id = ui.Id;
const Rect = ui.Rect;
const history = @import("history.zig");
const url = @import("url.zig");
const kagi = @import("kagi.zig");
const discard = @import("discard.zig");

/// `suggest`, where an engine has one, is where its suggestions for the
/// words typed are asked for.
pub const Engine = struct {
    name: []const u8,
    prefix: []const u8,
    suggest: ?[]const u8 = null,
    /// Its suggestions are asked for only once the user turns them on, as
    /// they send it each word typed.
    opt_in: bool = true,
};

/// The search engines offered, DuckDuckGo first as before.
pub const engines = [_]Engine{
    .{ .name = "DuckDuckGo", .prefix = url.search_prefix, .suggest = "https://duckduckgo.com/ac/?type=list&q=" },
    .{ .name = "Google", .prefix = "https://www.google.com/search?q=", .suggest = "https://suggestqueries.google.com/complete/search?client=firefox&q=" },
    .{ .name = "Bing", .prefix = "https://www.bing.com/search?q=", .suggest = "https://api.bing.com/osjson.aspx?query=" },
    .{ .name = "Startpage", .prefix = "https://www.startpage.com/do/search?q=" },
    .{ .name = "Kagi", .prefix = kagi.search_prefix, .suggest = kagi.suggest_prefix, .opt_in = false },
    .{ .name = "Wikipedia", .prefix = "https://en.wikipedia.org/w/index.php?search=", .suggest = "https://en.wikipedia.org/w/api.php?action=opensearch&search=" },
};

const engine_names = blk: {
    var n: [engines.len][]const u8 = undefined;
    for (engines, &n) |e, *s| s.* = e.name;
    break :blk n;
};

/// The zoom levels Ctrl+= and Ctrl+- step through, as other browsers
/// do, and that pages may open at.
pub const zoom_steps = [_]f64{ 0.3, 0.5, 0.67, 0.8, 0.9, 1, 1.1, 1.2, 1.33, 1.5, 1.7, 2, 2.4, 3 };

/// Each step as a percentage, as the page lists them.
const zoom_names = blk: {
    var n: [zoom_steps.len][]const u8 = undefined;
    for (zoom_steps, &n) |z, *s| s.* = std.fmt.comptimePrint("{d}%", .{@as(u32, @intFromFloat(@round(z * 100)))});
    break :blk n;
};

/// When the bookmarks toolbar shows: always, only over the start page,
/// or never.
pub const BookmarksBar = enum { always, start_page, never };

/// Each choice as the settings file keeps it, and as it is offered.
const bar_keys = [_][]const u8{ "always", "start-page", "never" };
pub const bar_names = [_][]const u8{ "Always", "Only on Start Page", "Never" };

/// The choices of how long a hidden tab stays loaded, for the pop-up.
const unload_names = blk: {
    var n: [discard.names.len][]const u8 = undefined;
    for (discard.names, &n) |name, *x| x.* = name;
    break :blk n;
};

/// 100%.
const actual_size = std.mem.indexOfScalar(f64, &zoom_steps, 1).?;

pub const home_id = Id.of("settings-home", 0);
pub const folder_id = Id.of("settings-folder", 0);
pub const kagi_id = Id.of("settings-kagi", 0);

pub const Settings = struct {
    gpa: Allocator,
    /// What a new window and Alt+Home open, as typed; empty for the
    /// start page.
    home_page: []u8 = &.{},
    engine: usize = 0,
    /// The zoom level pages open at, an index into `zoom_steps`.
    zoom: usize = actual_size,
    /// Whether a start with no addresses opens the tabs from last time.
    restore: bool = true,
    /// Whether zooming makes only the text bigger, not the pictures.
    zoom_text_only: bool = false,
    /// Whether pages run their scripts.
    javascript: bool = true,
    /// Where downloads go; empty for the XDG download directory.
    download_dir: []u8 = &.{},
    /// Whether add-ons are checked for updates daily and updated.
    update_addons: bool = true,
    /// Whether every request asks sites not to track the user or sell
    /// their data (DNT and Sec-GPC), and pages are told so too.
    privacy_signals: bool = false,
    /// Whether ads and trackers are blocked (src/blocker.zig).
    block_ads: bool = true,
    /// The token of a Kagi Session Link, which signs every window into
    /// Kagi (src/kagi.zig); empty for none.
    kagi_token: []u8 = &.{},
    /// Whether the address field lists what the search engine suggests,
    /// where it suggests.
    suggest: bool = true,
    /// The same for the engines that are asked only once the user says so
    /// (`Engine.opt_in`).
    suggest_others: bool = false,
    /// Whether the user says where each download goes.
    ask_download: bool = false,
    /// Whether what is typed in pages is checked for spelling, and in
    /// what language, such as "en_CA"; empty for the desktop's.
    spell_check: bool = true,
    spell_language: []u8 = &.{},
    /// Whether sites are kept from following the user from one to another
    /// with cookies (WebKit's Intelligent Tracking Prevention).
    limit_tracking: bool = true,
    /// When the bookmarks toolbar shows, while there are bookmarks.
    bookmarks_bar: BookmarksBar = .always,
    /// How long a tab is hidden before it is unloaded, an index into
    /// `discard.minutes`.
    unload: usize = discard.default_choice,
    path: ?[:0]const u8 = null,

    pub fn load(gpa: Allocator, path: ?[:0]const u8) Settings {
        var s: Settings = .{ .gpa = gpa, .path = path };
        const p = path orelse return s;
        const data = history.readFile(gpa, p) orelse return s;
        defer gpa.free(data);
        s.parse(data);
        return s;
    }

    /// Reads the file again, as when another browser saved it, and takes
    /// what it holds. Returns whether anything changed: the browser's own
    /// saves, read back, change nothing.
    pub fn reload(s: *Settings) bool {
        const p = s.path orelse return false;
        const data = history.readFile(s.gpa, p) orelse return false;
        defer s.gpa.free(data);
        return s.replace(data);
    }

    /// Takes the settings in `data` in place of these, keys it leaves out
    /// at their defaults, as `load` would; returns whether any differ.
    fn replace(s: *Settings, data: []const u8) bool {
        var n: Settings = .{ .gpa = s.gpa, .path = s.path };
        n.parse(data);
        if (std.mem.eql(u8, n.home_page, s.home_page) and n.engine == s.engine and n.zoom == s.zoom and
            n.restore == s.restore and n.zoom_text_only == s.zoom_text_only and n.javascript == s.javascript and
            std.mem.eql(u8, n.download_dir, s.download_dir) and n.update_addons == s.update_addons and
            n.privacy_signals == s.privacy_signals and n.block_ads == s.block_ads and
            std.mem.eql(u8, n.kagi_token, s.kagi_token) and n.suggest == s.suggest and
            n.bookmarks_bar == s.bookmarks_bar and n.suggest_others == s.suggest_others and
            n.ask_download == s.ask_download and n.spell_check == s.spell_check and
            std.mem.eql(u8, n.spell_language, s.spell_language) and n.limit_tracking == s.limit_tracking and
            n.unload == s.unload)
        {
            n.deinit();
            return false;
        }
        s.deinit();
        s.* = n;
        return true;
    }

    fn parse(s: *Settings, data: []const u8) void {
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            const k = line[0..eq];
            const v = line[eq + 1 ..];
            if (std.mem.eql(u8, k, "home")) {
                s.setText(&s.home_page, v);
            } else if (std.mem.eql(u8, k, "download-dir")) {
                s.setText(&s.download_dir, v);
            } else if (std.mem.eql(u8, k, "zoom")) {
                for (zoom_names, 0..) |z, i| if (std.mem.eql(u8, z, v)) {
                    s.zoom = i;
                };
            } else if (std.mem.eql(u8, k, "restore-session")) {
                flag(v, &s.restore);
            } else if (std.mem.eql(u8, k, "zoom-text-only")) {
                flag(v, &s.zoom_text_only);
            } else if (std.mem.eql(u8, k, "javascript")) {
                flag(v, &s.javascript);
            } else if (std.mem.eql(u8, k, "update-addons")) {
                flag(v, &s.update_addons);
            } else if (std.mem.eql(u8, k, "privacy-signals")) {
                flag(v, &s.privacy_signals);
            } else if (std.mem.eql(u8, k, "block-ads")) {
                flag(v, &s.block_ads);
            } else if (std.mem.eql(u8, k, "kagi-token")) {
                s.setText(&s.kagi_token, v);
            } else if (std.mem.eql(u8, k, "search-suggestions")) {
                flag(v, &s.suggest);
            } else if (std.mem.eql(u8, k, "suggest-as-typed")) {
                flag(v, &s.suggest_others);
            } else if (std.mem.eql(u8, k, "ask-download")) {
                flag(v, &s.ask_download);
            } else if (std.mem.eql(u8, k, "spell-check")) {
                flag(v, &s.spell_check);
            } else if (std.mem.eql(u8, k, "spell-language")) {
                s.setText(&s.spell_language, v);
            } else if (std.mem.eql(u8, k, "limit-tracking")) {
                flag(v, &s.limit_tracking);
            } else if (std.mem.eql(u8, k, "bookmarks-bar")) {
                for (bar_keys, 0..) |b, i| if (std.mem.eql(u8, b, v)) {
                    s.bookmarks_bar = @enumFromInt(i);
                };
            } else if (std.mem.eql(u8, k, "unload-tabs")) {
                for (discard.keys, 0..) |key, i| if (std.mem.eql(u8, v, key)) {
                    s.unload = i;
                };
            } else if (std.mem.eql(u8, k, "search")) {
                for (engines, 0..) |e, i| if (std.mem.eql(u8, e.name, v)) {
                    s.engine = i;
                };
            }
        }
    }

    fn flag(v: []const u8, on: *bool) void {
        if (std.mem.eql(u8, v, "yes")) on.* = true;
        if (std.mem.eql(u8, v, "no")) on.* = false;
    }

    pub fn deinit(s: *Settings) void {
        s.gpa.free(s.home_page);
        s.gpa.free(s.download_dir);
        s.gpa.free(s.kagi_token);
        s.gpa.free(s.spell_language);
    }

    fn setText(s: *Settings, field: *[]u8, v: []const u8) void {
        const t = std.mem.trim(u8, v, " \t\r\n");
        const copy = s.gpa.dupe(u8, t) catch return;
        s.gpa.free(field.*);
        field.* = copy;
    }

    pub fn searchPrefix(s: *const Settings) []const u8 {
        return engines[s.engine].prefix;
    }

    /// Whether Kagi is the search engine.
    pub fn usesKagi(s: *const Settings) bool {
        return std.mem.eql(u8, engines[s.engine].prefix, kagi.search_prefix);
    }

    /// Where the search engine's suggestions are asked for, while the
    /// settings let it suggest.
    pub fn suggestPrefix(s: *const Settings) ?[]const u8 {
        const e = engines[s.engine];
        return if (if (e.opt_in) s.suggest_others else s.suggest) e.suggest else null;
    }

    /// The language spelling is checked in: the one chosen, else the
    /// desktop's; null when neither names one.
    pub fn spelling(s: *const Settings) ?[:0]const u8 {
        const S = struct {
            var buf: [32]u8 = undefined;
        };
        var name: []const u8 = s.spell_language;
        for ([_][*:0]const u8{ "LC_ALL", "LC_CTYPE", "LANG" }) |v| {
            if (name.len > 0) break;
            const e = c.getenv(v);
            if (e != null) name = std.mem.span(e);
        }
        // "en_CA.UTF-8@euro" is "en_CA".
        name = name[0 .. std.mem.indexOfAny(u8, name, ".@") orelse name.len];
        if (name.len < 2 or std.mem.eql(u8, name, "POSIX")) return null;
        return std.fmt.bufPrintSentinel(&S.buf, "{s}", .{name}, 0) catch null;
    }

    /// How long a tab must be hidden before it is unloaded, in
    /// microseconds; null for never.
    pub fn unloadAfter(s: *const Settings) ?i64 {
        const m = discard.minutes[s.unload];
        return if (m == 0) null else @as(i64, m) * std.time.us_per_min;
    }

    pub fn zoomLevel(s: *const Settings) f64 {
        return zoom_steps[s.zoom];
    }

    pub fn save(s: *const Settings) void {
        const p = s.path orelse return;
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(s.gpa);
        buf.print(s.gpa, "home={s}\nsearch={s}\nzoom={s}\nzoom-text-only={s}\njavascript={s}\nrestore-session={s}\ndownload-dir={s}\nupdate-addons={s}\nprivacy-signals={s}\nblock-ads={s}\nkagi-token={s}\nsearch-suggestions={s}\nbookmarks-bar={s}\nsuggest-as-typed={s}\nask-download={s}\nspell-check={s}\nspell-language={s}\nlimit-tracking={s}\nunload-tabs={s}\n", .{
            s.home_page,
            engines[s.engine].name,
            zoom_names[s.zoom],
            yesNo(s.zoom_text_only),
            yesNo(s.javascript),
            yesNo(s.restore),
            s.download_dir,
            yesNo(s.update_addons),
            yesNo(s.privacy_signals),
            yesNo(s.block_ads),
            s.kagi_token,
            yesNo(s.suggest),
            bar_keys[@intFromEnum(s.bookmarks_bar)],
            yesNo(s.suggest_others),
            yesNo(s.ask_download),
            yesNo(s.spell_check),
            s.spell_language,
            yesNo(s.limit_tracking),
            discard.keys[s.unload],
        }) catch return;
        history.writeFile(s.gpa, p, buf.items);
    }
};

fn yesNo(on: bool) []const u8 {
    return if (on) "yes" else "no";
}

/// The sections of the settings the Settings window shows; its Add-ons
/// section is the Add-ons page.
pub const Section = enum { general, search, privacy };

/// The settings' sections while the Settings window shows them. Each
/// change is kept at once: a switch or a choice as it is made, the home
/// page as it is typed, and the download folder on Return or when the
/// field loses the keyboard.
pub const Page = struct {
    home: ui.TextField,
    folder: ui.TextField,
    /// Kagi's Session Link, shown masked.
    kagi: ui.TextField,
    /// Why the download folder or the Session Link was not kept, or what
    /// Clear did.
    note: ?[]const u8 = null,
    /// The download folder, or the Session Link, had the keyboard in the
    /// last pass.
    folder_focused: bool = false,
    kagi_focused: bool = false,

    pub fn init(gpa: Allocator, u: *const ui.Context, s: *const Settings) !Page {
        const fh = u.theme.metrics.field_height;
        var p: Page = .{
            .home = ui.TextField.init(u.theme.fonts.normal, .{ .h = fh }),
            .folder = ui.TextField.init(u.theme.fonts.normal, .{ .h = fh }),
            .kagi = ui.TextField.init(u.theme.fonts.normal, .{ .h = fh }),
        };
        p.kagi.secure = true;
        errdefer p.deinit(gpa);
        try p.home.setText(gpa, s.home_page);
        try p.folder.setText(gpa, s.download_dir);
        try p.kagi.setText(gpa, s.kagi_token);
        return p;
    }

    pub fn deinit(p: *Page, gpa: Allocator) void {
        p.home.deinit(gpa);
        p.folder.deinit(gpa);
        p.kagi.deinit(gpa);
    }

    /// The settings were read again: the fields show them, but for the
    /// one with the keyboard (`focus`), which keeps what is being typed.
    pub fn reloaded(p: *Page, gpa: Allocator, focus: ?Id, s: *const Settings) void {
        if (focus != home_id) p.home.setText(gpa, s.home_page) catch {};
        if (focus != folder_id) p.folder.setText(gpa, s.download_dir) catch {};
        if (focus != kagi_id) p.kagi.setText(gpa, s.kagi_token) catch {};
    }

    /// `changed`: `s` was changed, to be saved and applied; `zoom` gives
    /// the level pages opened at before.
    pub const Outcome = union(enum) { none, close, changed, zoom: f64, clear_data, clear_permissions, manage_data };

    /// Draws `section` in `r` and handles the pass's event, changing `s`.
    /// While `locked`, as in a private window, nothing can be changed.
    /// `default_dir` is shown in the folder field when it is empty.
    pub fn pass(p: *Page, u: *ui.Context, r: Rect, section: Section, s: *Settings, default_dir: []const u8, locked: bool) !Outcome {
        const pal = &u.theme.palette;
        const f = u.theme.fonts.normal;
        const m = u.theme.metrics;
        const bh = m.button_height;
        var out: Outcome = .none;
        if (u.event == .key and u.event.key.key == .escape) {
            u.event = .none;
            return .close;
        }
        if (locked and u.event != .motion) u.event = .none;
        u.cursor = .default;
        u.fill(r, pal.gray);
        // Tab goes between the fields, before they see it.
        if (section == .general and u.event == .key and u.event.key.key == .tab) {
            u.focus = if (u.focus == home_id) folder_id else home_id;
            u.event = .none;
            u.changed = true;
        }
        const title = switch (section) {
            .general => "General",
            .search => "Search",
            .privacy => "Privacy",
        };
        u.text(u.theme.fonts.bold, r.x + 12, r.y + 12 + @divTrunc(bh - m.line_height, 2), pal.black, title);
        var y = r.y + 12 + bh + 12;
        u.fill(.{ .x = r.x, .y = y - 1, .w = r.w, .h = 1 }, pal.outline);
        y += 16;
        var lw: i32 = 0;
        for ([_][]const u8{ "At start-up", "Home page", "Download folder", "Page zoom", "Bookmarks bar", "Hidden tabs", "Search engine", "Session Link", "Suggestions", "Content", "Tracking", "Website data", "Permissions", "Spelling" }) |l| lw = @max(lw, ui.textWidth(f, l));
        lw += 16;
        const x = r.x + 24;
        const fw = @max(120, @min(r.w - 48 - lw, 520));
        const ty = @divTrunc(bh - @as(i32, @intCast(f.height)), 2);
        if (locked) {
            u.text(f, x, y + ty, pal.secondary, "Settings can't be changed in a private window.");
            y += bh + 14;
        }
        switch (section) {
            .general => {
                u.text(f, x, y + ty, pal.black, "At start-up");
                const rl = "Open the tabs from last time";
                if (u.checkBox(Id.of("settings-restore", 0), .{ .x = x + lw, .y = y, .w = u.checkWidth(rl), .h = bh }, rl, &s.restore)) out = .changed;
                y += bh + 14;
                u.text(f, x, y + ty, pal.black, "Home page");
                if (try u.textField(home_id, &p.home, .{ .x = x + lw, .y = y + @divTrunc(bh - m.field_height, 2), .w = fw, .h = m.field_height }, .{ .placeholder = "Start page" }) == .edited) {
                    s.setText(&s.home_page, p.home.text.items);
                    out = .changed;
                }
                y += bh + 14;
                u.text(f, x, y + ty, pal.black, "Download folder");
                const submitted = try u.textField(folder_id, &p.folder, .{ .x = x + lw, .y = y + @divTrunc(bh - m.field_height, 2), .w = fw, .h = m.field_height }, .{ .placeholder = default_dir }) == .submitted;
                // Kept on Return, or when the field loses the keyboard.
                const focused = u.focus == folder_id;
                if (submitted or (p.folder_focused and !focused)) {
                    const dir = std.mem.trim(u8, p.folder.text.items, " \t");
                    if (dir.len > 0 and dir[0] != '/') {
                        p.note = "The download folder must be a full path, such as /home/me/Downloads.";
                    } else if (!std.mem.eql(u8, dir, s.download_dir)) {
                        s.setText(&s.download_dir, dir);
                        p.note = null;
                        out = .changed;
                    } else p.note = null;
                }
                p.folder_focused = focused;
                y += bh + 8;
                const al = "Ask where to save each file";
                if (u.checkBox(Id.of("settings-ask-download", 0), .{ .x = x + lw, .y = y, .w = u.checkWidth(al), .h = bh }, al, &s.ask_download)) out = .changed;
                y += bh + 14;
                u.text(f, x, y + ty, pal.black, "Page zoom");
                const zw = u.popUpWidth(&zoom_names, 80);
                const old = s.zoomLevel();
                if (try u.popUp(Id.of("settings-zoom", 0), .{ .x = x + lw, .y = y, .w = zw, .h = bh }, &s.zoom, .{ .items = &zoom_names })) out = .{ .zoom = old };
                const tz = "Zoom text only";
                if (u.checkBox(Id.of("settings-text-zoom", 0), .{ .x = x + lw + zw + 16, .y = y, .w = u.checkWidth(tz), .h = bh }, tz, &s.zoom_text_only)) out = .changed;
                y += bh + 14;
                u.text(f, x, y + ty, pal.black, "Bookmarks bar");
                var bar: usize = @intFromEnum(s.bookmarks_bar);
                if (try u.popUp(Id.of("settings-bookmarks-bar", 0), .{ .x = x + lw, .y = y, .w = u.popUpWidth(&bar_names, 120), .h = bh }, &bar, .{ .items = &bar_names })) {
                    s.bookmarks_bar = @enumFromInt(bar);
                    out = .changed;
                }
                y += bh + 14;
                u.text(f, x, y + ty, pal.black, "Hidden tabs");
                if (try u.popUp(Id.of("settings-unload", 0), .{ .x = x + lw, .y = y, .w = u.popUpWidth(&unload_names, 120), .h = bh }, &s.unload, .{ .items = &unload_names })) out = .changed;
                y += bh + 4;
                u.text(f, x + lw, y, pal.secondary, "Unloads tabs you haven't looked at, which load again when shown.");
                y += m.line_height;
                u.text(f, x + lw, y, pal.secondary, "Pinned tabs, and tabs with sound, recording or typing, stay loaded.");
                y += m.line_height + 14;
                u.text(f, x, y + ty, pal.black, "Spelling");
                const sl = "Check spelling as I type";
                if (u.checkBox(Id.of("settings-spell", 0), .{ .x = x + lw, .y = y, .w = u.checkWidth(sl), .h = bh }, sl, &s.spell_check)) out = .changed;
                y += bh + 14;
            },
            .search => {
                u.text(f, x, y + ty, pal.black, "Search engine");
                const pw = u.popUpWidth(&engine_names, 120);
                if (try u.popUp(Id.of("settings-engine", 0), .{ .x = x + lw, .y = y, .w = pw, .h = bh }, &s.engine, .{ .items = &engine_names })) out = .changed;
                y += bh + 14;
                if (engines[s.engine].suggest != null) {
                    u.text(f, x, y + ty, pal.black, "Suggestions");
                    const sl = "Show what the search engine suggests";
                    if (u.checkBox(Id.of("settings-suggest", 0), .{ .x = x + lw, .y = y, .w = u.checkWidth(sl), .h = bh }, sl, if (engines[s.engine].opt_in) &s.suggest_others else &s.suggest)) out = .changed;
                    y += bh + 14;
                }
                if (s.usesKagi()) {
                    // Kept on Return, or when the field loses the
                    // keyboard, as the folder is.
                    u.text(f, x, y + ty, pal.black, "Session Link");
                    const submitted = try u.textField(kagi_id, &p.kagi, .{ .x = x + lw, .y = y + @divTrunc(bh - m.field_height, 2), .w = fw, .h = m.field_height }, .{ .placeholder = "From kagi.com/settings/user_details" }) == .submitted;
                    const focused = u.focus == kagi_id;
                    if (submitted or (p.kagi_focused and !focused)) {
                        const typed = std.mem.trim(u8, p.kagi.text.items, " \t\r\n");
                        const tok = if (typed.len == 0) "" else kagi.token(typed);
                        if (tok) |t| {
                            p.note = null;
                            if (!std.mem.eql(u8, t, s.kagi_token)) {
                                s.setText(&s.kagi_token, t);
                                out = .changed;
                            }
                            // The token alone, as kept.
                            p.kagi.setText(u.gpa, s.kagi_token) catch {};
                        } else p.note = "That is not a Kagi Session Link.";
                    }
                    p.kagi_focused = focused;
                    y += bh + 4;
                    u.text(f, x + lw, y, pal.secondary, "Signs every window into Kagi, private windows too.");
                    y += m.line_height + 14;
                }
            },
            .privacy => {
                u.text(f, x, y + ty, pal.black, "Content");
                const jl = "Enable JavaScript";
                if (u.checkBox(Id.of("settings-javascript", 0), .{ .x = x + lw, .y = y, .w = u.checkWidth(jl), .h = bh }, jl, &s.javascript)) out = .changed;
                y += bh + 14;
                u.text(f, x, y + ty, pal.black, "Tracking");
                const tl = "Tell websites not to track me or sell my data";
                if (u.checkBox(Id.of("settings-privacy-signals", 0), .{ .x = x + lw, .y = y, .w = u.checkWidth(tl), .h = bh }, tl, &s.privacy_signals)) out = .changed;
                y += bh + 8;
                const cl = "Keep sites from following me with cookies";
                if (u.checkBox(Id.of("settings-limit-tracking", 0), .{ .x = x + lw, .y = y, .w = u.checkWidth(cl), .h = bh }, cl, &s.limit_tracking)) out = .changed;
                y += bh + 8;
                const bl = "Block ads and trackers";
                if (u.checkBox(Id.of("settings-block-ads", 0), .{ .x = x + lw, .y = y, .w = u.checkWidth(bl), .h = bh }, bl, &s.block_ads)) out = .changed;
                y += bh + 14;
                // At once, as its words say.
                u.text(f, x, y + ty, pal.black, "Website data");
                const clear = "Clear Cookies and Website Data Now";
                if (u.button(Id.of("settings-clear-data", 0), .{ .x = x + lw, .y = y, .w = u.buttonWidth(clear, 120), .h = bh }, clear, .{ .enabled = !locked })) out = .clear_data;
                y += bh + 8;
                const manage = "Manage Website Data…";
                if (u.button(Id.of("settings-manage-data", 0), .{ .x = x + lw, .y = y, .w = u.buttonWidth(manage, 120), .h = bh }, manage, .{})) out = .manage_data;
                y += bh + 14;
                u.text(f, x, y + ty, pal.black, "Permissions");
                const ask = "Have Sites Ask Again";
                if (u.button(Id.of("settings-clear-permissions", 0), .{ .x = x + lw, .y = y, .w = u.buttonWidth(ask, 120), .h = bh }, ask, .{ .enabled = !locked })) out = .clear_permissions;
                y += bh + 14;
            },
        }
        if (p.note) |msg| u.text(f, x + lw, y, pal.black, msg);
        // Nothing under the page sees its input.
        if (u.event != .motion) u.event = .none;
        return out;
    }
};

test "settings are read back, unknown keys and engines ignored" {
    var s: Settings = .{ .gpa = std.testing.allocator };
    defer s.deinit();
    try std.testing.expectEqual(@as(f64, 1), s.zoomLevel());
    try std.testing.expect(s.restore);
    try std.testing.expect(s.javascript and !s.zoom_text_only and s.update_addons and !s.privacy_signals);
    s.parse("javascript=no\nzoom-text-only=yes\njavascript=maybe\n");
    try std.testing.expect(!s.javascript and s.zoom_text_only);
    s.parse("home= https://a.org/ \nsearch=Bing\ncolour=red\ndownload-dir=/tmp/dl\nsearch=Nope\nzoom=133%\nzoom=125%\nrestore-session=no\nupdate-addons=no\nprivacy-signals=yes\nblock-ads=no\nbookmarks-bar=start-page\nbookmarks-bar=sometimes\n");
    try std.testing.expectEqualStrings("https://a.org/", s.home_page);
    try std.testing.expectEqual(BookmarksBar.start_page, s.bookmarks_bar);
    try std.testing.expectEqual(@as(f64, 1.33), s.zoomLevel());
    try std.testing.expect(!s.restore and !s.update_addons and s.privacy_signals and !s.block_ads);
    try std.testing.expectEqualStrings("/tmp/dl", s.download_dir);
    try std.testing.expectEqualStrings("https://www.bing.com/search?q=", s.searchPrefix());
    // Kagi's suggestions being on does not send another engine what is
    // typed.
    try std.testing.expect(s.suggest and s.suggestPrefix() == null and !s.usesKagi());
    s.parse("suggest-as-typed=yes\n");
    try std.testing.expectEqualStrings("https://api.bing.com/osjson.aspx?query=", s.suggestPrefix().?);
    s.parse("search=Kagi\nkagi-token=abc\n");
    try std.testing.expect(s.usesKagi());
    try std.testing.expectEqualStrings("abc", s.kagi_token);
    try std.testing.expectEqualStrings("https://kagisuggest.com/api/autosuggest?q=", s.suggestPrefix().?);
    s.parse("search-suggestions=no\n");
    try std.testing.expect(s.suggestPrefix() == null);
}

test "settings read again change only when a setting differs" {
    var s: Settings = .{ .gpa = std.testing.allocator };
    defer s.deinit();
    const saved = "home=https://a.org/\nsearch=Bing\nzoom=150%\nzoom-text-only=yes\njavascript=no\nrestore-session=no\ndownload-dir=/tmp/dl\nupdate-addons=no\nprivacy-signals=yes\nblock-ads=no\nkagi-token=abc\nsearch-suggestions=no\nbookmarks-bar=never\nsuggest-as-typed=yes\nask-download=yes\nspell-check=no\nspell-language=en_CA\nlimit-tracking=no\nunload-tabs=30\n";
    try std.testing.expect(s.replace(saved));
    // The same, read back after a save, changes nothing.
    try std.testing.expect(!s.replace(saved));
    // Any one setting another browser changed is taken.
    inline for (.{ "home=https://b.org/", "search=Google", "zoom=100%", "zoom-text-only=no", "javascript=yes", "restore-session=yes", "download-dir=/tmp/other", "update-addons=yes", "privacy-signals=no", "block-ads=yes", "kagi-token=def", "search-suggestions=yes", "bookmarks-bar=start-page", "suggest-as-typed=no", "ask-download=no", "spell-check=yes", "spell-language=fr", "limit-tracking=yes", "unload-tabs=never" }) |line| {
        try std.testing.expect(s.replace(saved ++ line ++ "\n"));
        try std.testing.expect(s.replace(saved));
    }
    // Keys left out go back to their defaults, as on a fresh start.
    try std.testing.expect(s.replace("home=https://a.org/\n"));
    try std.testing.expectEqualStrings("https://a.org/", s.home_page);
    try std.testing.expect(s.javascript and s.restore and s.update_addons and !s.privacy_signals and s.block_ads);
    try std.testing.expectEqual(@as(f64, 1), s.zoomLevel());
    try std.testing.expectEqualStrings("", s.download_dir);
    try std.testing.expect(s.suggest and s.kagi_token.len == 0);
    try std.testing.expectEqual(BookmarksBar.always, s.bookmarks_bar);
    try std.testing.expectEqual(@as(?i64, 2 * std.time.us_per_hour), s.unloadAfter());
}

test "how long hidden tabs stay loaded is read back" {
    var s: Settings = .{ .gpa = std.testing.allocator };
    defer s.deinit();
    s.parse("unload-tabs=30\n");
    try std.testing.expectEqual(@as(?i64, 30 * std.time.us_per_min), s.unloadAfter());
    s.parse("unload-tabs=never\nunload-tabs=45\n");
    try std.testing.expectEqual(@as(?i64, null), s.unloadAfter());
    s.parse("unload-tabs=480\n");
    try std.testing.expectEqual(@as(?i64, 8 * std.time.us_per_hour), s.unloadAfter());
}
