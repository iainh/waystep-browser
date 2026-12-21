//! Firefox-style add-ons (WebExtensions). Each installed add-on is
//! unpacked in the data directory's `extensions/<id>/` and served from
//! `waystep-extension://<key>/`, where the key is made from its id. Its
//! background page runs in a hidden web view; its content scripts run in
//! a script world of its own in every tab; its pop-up shows over the
//! page under its toolbar button.
//!
//! Every web view the browser makes has a user content manager of its
//! own, which carries, for each enabled add-on, src/addon_api.js twice:
//! in the add-on's world for its content scripts, and in the page's own
//! world for frames on the add-on's origin. That script builds `browser`
//! and talks to the browser through a script message handler with a
//! reply (see `onScriptMessage`): one per world, so a call names the
//! add-on by the handler it reached, and pages' calls carry a secret the
//! page script was given, which web pages in the same world cannot see.
//! Events go the other way as the answer to a call each frame keeps
//! waiting, "poll".

const std = @import("std");
const c = @import("c");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const toolkit = @import("toolkit");
const raster = toolkit.raster;
const main = @import("main.zig");
const App = main.App;
const Tab = main.Tab;
const manifest_mod = @import("addon_manifest.zig");
const Manifest = manifest_mod.Manifest;
const ContentScript = manifest_mod.ContentScript;
const Messages = manifest_mod.Messages;
const Area = @import("addon_storage.zig").Area;
const match_pattern = @import("match_pattern.zig");
const dnr_mod = @import("dnr.zig");
const native = @import("native_messaging.zig");
const history = @import("history.zig");
const Page = @import("platform.zig").Page;

const gpa = std.heap.c_allocator;

pub const scheme = "waystep-extension";
const api_js = @embedFile("addon_api.js");
/// The page made for a background given as scripts.
const generated_background = "_generated_background_page.html";
const window_id = 1;
const default_csp = "script-src 'self'; object-src 'self';";

/// Milliseconds since the epoch.
fn milliNow() i64 {
    return @divTrunc(c.g_get_real_time(), 1000);
}

fn log(comptime fmt: []const u8, args: anytype) void {
    std.log.info(fmt, args);
}

// ---- add-ons ----

pub const BrowserAction = struct {
    title: []u8 = &.{},
    popup: []u8 = &.{},
    badge: []u8 = &.{},
    badge_color: [4]u8 = .{ 0xd9, 0x00, 0x00, 0xff },
    enabled: bool = true,
    /// The icon the add-on set, else its manifest's, loaded.
    icon: ?*raster.Image = null,
};

pub const MenuItem = struct {
    id: []u8,
    parent: ?[]u8 = null,
    title: []u8 = &.{},
    contexts: u32 = ctx_page,
    kind: enum { normal, checkbox, radio, separator } = .normal,
    checked: bool = false,
    enabled: bool = true,
    visible: bool = true,
};

pub const ctx_page: u32 = 1;
pub const ctx_link: u32 = 2;
pub const ctx_selection: u32 = 4;
pub const ctx_image: u32 = 8;
pub const ctx_editable: u32 = 16;
pub const ctx_frame: u32 = 32;
pub const ctx_all: u32 = 0xff;

const Alarm = struct {
    addon: *AddOn,
    name: []u8,
    /// Milliseconds since the epoch it fires at next.
    when: f64,
    period_min: ?f64,
    source: c_uint = 0,
};

const Notification = struct {
    id: []u8,
    dbus_id: u32 = 0,
};

pub const AddOn = struct {
    e: *Engine,
    arena: std.heap.ArenaAllocator,
    /// Its id, from the manifest or made from the file's name.
    id: []const u8,
    /// The host of its origin: hex of a hash of the id.
    key: []const u8,
    /// `waystep-extension://<key>/`.
    base: []const u8,
    dir: []const u8,
    manifest: Manifest,
    /// manifest.json as the add-on wrote it.
    manifest_json: []const u8,
    messages: Messages = .{},
    /// The name, description and button title, localised.
    name: []const u8,
    description: []const u8,
    enabled: bool = true,
    /// Whether it runs now: its background and scripts are in place.
    running: bool = false,
    /// Why runtime.onInstalled fires at the next start of its
    /// background, if it does.
    install_reason: ?[]const u8 = null,
    previous_version: ?[]const u8 = null,
    /// runtime.onStartup is to fire once its background has loaded.
    pending_startup: bool = false,
    token: [32]u8,
    /// Script worlds and handler names.
    world: [:0]const u8,
    content_handler: [:0]const u8,
    page_handler: [:0]const u8,
    settings: *c.WebKitSettings,
    icon: ?*raster.Image = null,
    local: Area,
    sync: Area,
    session: Area,
    /// The content scripts it registered (scripting.registerContentScripts)
    /// by id, as RegisteredContentScript JSON with the defaults filled in:
    /// those kept across sessions, saved, and those for this one only.
    scripts: Area,
    session_scripts: Area,
    /// Its declarativeNetRequest state, kept: "enabled", the static
    /// rulesets it turned on when not the manifest's; "disabled", rule
    /// ids it turned off by ruleset; "dynamic", its dynamic rules. And its
    /// session rules, under "rules", for this session only.
    dnr: Area,
    dnr_session: Area,
    /// Its rules as compiled content rule lists, in every tab.
    filters: std.ArrayList(*c.WebKitUserContentFilter) = .empty,
    /// Counts its rules' changes, so a compile overtaken by another is
    /// dropped.
    filter_gen: u32 = 0,
    background: ?*View = null,
    /// Its pages that its background page was asked to open.
    opening: std.ArrayList(Opening) = .empty,
    action: BrowserAction = .{},
    menus: std.ArrayList(MenuItem) = .empty,
    alarms: std.ArrayList(*Alarm) = .empty,
    notifications: std.ArrayList(Notification) = .empty,
    /// The tab the user gave it for now by clicking its button, shortcut
    /// or menu item: activeTab.
    active_tab: ?i32 = null,
    uninstall_url: []u8 = &.{},
    /// Optional permissions permissions.request granted.
    granted: std.ArrayList([]const u8) = .empty,
    /// Its files read so far, by path, kept for its content scripts.
    files: std.StringHashMapUnmanaged([:0]const u8) = .empty,
    /// The same, made ready for its content-script world (contentScript).
    content_files: std.StringHashMapUnmanaged([:0]const u8) = .empty,
    /// Calls already logged as unsupported, so each shows once.
    logged: std.StringHashMapUnmanaged(void) = .empty,

    fn allocator(a: *AddOn) Allocator {
        return a.arena.allocator();
    }

    pub fn has(a: *const AddOn, perm: []const u8) bool {
        if (a.manifest.hasPermission(perm)) return true;
        for (a.granted.items) |g| if (std.mem.eql(u8, g, perm)) return true;
        return false;
    }

    /// The text of its file `path`, read once and kept.
    pub fn file(a: *AddOn, path: []const u8) ?[:0]const u8 {
        const p = std.mem.trimStart(u8, path, "/");
        if (a.files.get(p)) |s| return s;
        const full = filePath(gpa, a, p) orelse return null;
        defer gpa.free(full);
        const data = history.readFile(gpa, full) orelse return null;
        defer gpa.free(data);
        const z = a.allocator().dupeSentinel(u8, data, 0) catch return null;
        const k = a.allocator().dupe(u8, p) catch return null;
        a.files.put(a.allocator(), k, z) catch return null;
        return z;
    }

    /// Its file `path` as a script for its content-script world, its
    /// dynamic imports routed as `routeImports` says; read once and kept.
    pub fn contentScript(a: *AddOn, path: []const u8) ?[:0]const u8 {
        const p = std.mem.trimStart(u8, path, "/");
        if (a.content_files.get(p)) |s| return s;
        const src = a.file(p) orelse return null;
        const z = (routeImports(a.allocator(), src, p) catch return null) orelse src;
        const k = a.allocator().dupe(u8, p) catch return null;
        a.content_files.put(a.allocator(), k, z) catch return null;
        return z;
    }

    /// Whether it may see and script `url`: by its host permissions, or
    /// by activeTab for the tab the user gave it.
    pub fn mayAccess(a: *const AddOn, url: []const u8, tab_id: ?i32) bool {
        if (a.manifest.hostAllowed(url)) return true;
        if (tab_id) |id| if (a.active_tab == id and a.has("activeTab")) return true;
        return false;
    }

    fn logOnce(a: *AddOn, comptime what: []const u8, name: []const u8) void {
        const gop = a.logged.getOrPut(gpa, name) catch return;
        if (gop.found_existing) return;
        gop.key_ptr.* = gpa.dupe(u8, name) catch {
            a.logged.removeByPtr(gop.key_ptr);
            return;
        };
        log("[{s}] " ++ what, .{ a.name, name });
    }
};

/// The key, the host of an add-on's origin, for `id`.
fn keyOf(buf: *[32]u8, id: []const u8) []const u8 {
    var h: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(id, &h, .{});
    _ = std.fmt.bufPrint(buf, "{x}", .{h[0..16]}) catch unreachable;
    return buf;
}

/// Whether `id` is a sensible add-on id: it names a directory.
fn containsStr(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 200 or id[0] == '.') return false;
    for (id) |ch| if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "@._-{}+", ch) == null) return false;
    return true;
}

/// An id for an add-on whose manifest gives none, from its file's name.
fn idFromFile(a: Allocator, path: []const u8) ![]u8 {
    var name = std.fs.path.basename(path);
    if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| if (dot > 0) {
        name = name[0..dot];
    };
    var out: std.ArrayList(u8) = .empty;
    for (name) |ch| try out.append(a, if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.') ch else '_');
    if (out.items.len == 0) try out.appendSlice(a, "addon");
    try out.appendSlice(a, "@waystep-browser");
    return out.toOwnedSlice(a);
}

test idFromFile {
    const s = try idFromFile(std.testing.allocator, "/tmp/My Add-on 1.2.xpi");
    defer std.testing.allocator.free(s);
    try std.testing.expectEqualStrings("My_Add-on_1.2@waystep-browser", s);
    try std.testing.expect(validId(s));
    try std.testing.expect(validId("{ec8030f7-c20a-464f-9b0e-13a3a9e97384}"));
    try std.testing.expect(!validId("../x") and !validId("a/b") and !validId(""));
}

// ---- the engine ----

/// An add-on unpacked and read, waiting to be installed (`commit`) or
/// dropped (`discard`).
pub const Staged = struct {
    e: *Engine,
    arena: std.heap.ArenaAllocator,
    /// Its directory's name among the add-ons'.
    tmp: []const u8,
    id: []const u8,
    /// Localised.
    name: []const u8,
    manifest: Manifest,
    /// The version of the add-on it would replace, if one is installed.
    replaces: ?[]const u8 = null,
    /// What it asks for, and what of that the one it replaces did not.
    permissions: []const u8 = "",
    new_permissions: []const u8 = "",

    /// Deletes its files, unless `commit` took them, and frees it.
    pub fn discard(st: *Staged) void {
        if (std.Io.Dir.cwd().openDir(st.e.io, st.e.dir, .{})) |d| {
            var dir = d;
            defer dir.close(st.e.io);
            dir.deleteTree(st.e.io, st.tmp) catch {};
        } else |_| {}
        st.arena.deinit();
        gpa.destroy(st);
    }
};

pub const Engine = struct {
    app: *App,
    io: std.Io,
    home: ?[]const u8,
    /// `extensions/`, where add-ons are unpacked, with its list.
    dir: [:0]const u8,
    /// `extension-data/`, where they keep their storage.
    data_dir: [:0]const u8,
    /// Where the add-ons' declarativeNetRequest rules are kept compiled.
    filter_store: *c.WebKitUserContentFilterStore,
    lang: []const u8,
    addons: std.ArrayList(*AddOn) = .empty,
    views: std.ArrayList(*View) = .empty,
    frames: std.ArrayList(*Frame) = .empty,
    pendings: std.ArrayList(*Pending) = .empty,
    ports: std.ArrayList(*Port) = .empty,
    jsc: *c.JSCContext,
    serial: u32 = 0,
    /// The pop-up shown under a toolbar button.
    popup: ?*View = null,
    popup_addon: ?*AddOn = null,
    /// The add-on whose background page is opening its pop-up.
    popup_pending: ?*AddOn = null,
    /// Add-on pages shown over tabs where the tabs' pages frame them.
    overlays: std.ArrayList(*Overlay) = .empty,
    /// Lets go of overlays whose frame went, once the frames are done
    /// with (see `removeFrame`).
    overlay_reap: c_uint = 0,
    /// Content scripts' hellos waiting to learn their tab.
    resolves: std.ArrayList(*Resolve) = .empty,
    /// Calls waiting for a loading tab's frames.
    waiting: std.ArrayList(*Waiting) = .empty,
    /// When the user last used the window, for idle.
    last_input: i64 = 0,
    idle_interval: i64 = 60,
    idle_state: []const u8 = "active",
    idle_timer: c_uint = 0,
    /// privacy settings the add-ons set: kept, not acted on.
    privacy: std.StringHashMapUnmanaged([]u8) = .empty,
    popup_size: [2]i32 = .{ 0, 0 },
    popup_timer: c_uint = 0,
    /// The add-on whose pop-up the last press closed, so its button's
    /// click does not open it again.
    dismissed: ?*AddOn = null,
    /// A notification shown in the window, when no notification
    /// service answers, and when it goes.
    toast: ?[]u8 = null,
    toast_timer: c_uint = 0,
    /// The session bus, for notifications.
    bus: ?*c.GDBusConnection = null,
    bus_tried: bool = false,

    pub fn create(app: *App, io: std.Io, env: *const std.process.Environ.Map) !*Engine {
        const list = main.dataPath(env, "extensions/list") orelse return error.NoDataDirectory;
        defer gpa.free(list);
        const data = main.dataPath(env, "extension-data/x") orelse return error.NoDataDirectory;
        defer gpa.free(data);
        const filters = main.dataPath(env, "content-filters/x") orelse return error.NoDataDirectory;
        defer gpa.free(filters);
        const filters_dir = try gpa.dupeSentinel(u8, std.fs.path.dirname(filters).?, 0);
        defer gpa.free(filters_dir);
        const e = try gpa.create(Engine);
        e.* = .{
            .app = app,
            .io = io,
            .home = env.get("HOME"),
            .dir = try gpa.dupeSentinel(u8, std.fs.path.dirname(list).?, 0),
            .data_dir = try gpa.dupeSentinel(u8, std.fs.path.dirname(data).?, 0),
            .lang = manifest_mod.uiLanguage(env.get("LC_ALL") orelse env.get("LC_MESSAGES") orelse env.get("LANG")),
            .jsc = c.jsc_context_new() orelse return error.NoJavaScriptContext,
            .filter_store = c.webkit_user_content_filter_store_new(filters_dir.ptr) orelse return error.NoFilterStore,
        };
        const ctx = c.webkit_web_context_get_default();
        c.webkit_web_context_register_uri_scheme(ctx, scheme, &onSchemeRequest, e, null);
        const sm = c.webkit_web_context_get_security_manager(ctx);
        c.webkit_security_manager_register_uri_scheme_as_secure(sm, scheme);
        c.webkit_security_manager_register_uri_scheme_as_cors_enabled(sm, scheme);
        e.last_input = milliNow();
        e.loadList();
        return e;
    }

    /// Loads the add-ons the list names, enabled or not.
    fn loadList(e: *Engine) void {
        const path = e.listPath() orelse return;
        defer gpa.free(path);
        const data = history.readFile(gpa, path) orelse return;
        defer gpa.free(data);
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            var f = std.mem.splitScalar(u8, line, '\t');
            const state = f.next() orelse continue;
            const id = f.next() orelse continue;
            const version = f.next() orelse "";
            const pending = f.next() orelse "";
            if (!validId(id)) continue;
            const a = e.load(id) catch |err| {
                log("add-on {s} could not be loaded: {t}", .{ id, err });
                continue;
            };
            a.enabled = std.mem.eql(u8, state, "enabled");
            // Installed or updated since its background last started.
            if (pending.len > 0) {
                a.install_reason = if (std.mem.eql(u8, pending, "update")) "update" else "install";
                a.previous_version = if (version.len > 0) a.allocator().dupe(u8, version) catch null else null;
            }
            e.addons.append(gpa, a) catch {
                e.free(a);
                continue;
            };
        }
    }

    fn listPath(e: *const Engine) ?[:0]u8 {
        return std.fmt.allocPrintSentinel(gpa, "{s}/list", .{e.dir}, 0) catch null;
    }

    /// Writes the list of add-ons: "enabled" or "disabled", the id, the
    /// version, and why runtime.onInstalled is still to fire.
    fn saveList(e: *const Engine) void {
        const path = e.listPath() orelse return;
        defer gpa.free(path);
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        for (e.addons.items) |a| {
            out.writer.print("{s}\t{s}\t{s}\t{s}\n", .{
                if (a.enabled) "enabled" else "disabled",
                a.id,
                if (a.install_reason != null) (a.previous_version orelse "") else a.manifest.version,
                a.install_reason orelse "",
            }) catch return;
        }
        history.writeFile(gpa, path, out.written());
    }

    /// Reads the add-on unpacked under id `id`.
    fn load(e: *Engine, id: []const u8) !*AddOn {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const ar = arena.allocator();
        const dir = try std.fmt.allocPrint(ar, "{s}/{s}", .{ e.dir, id });
        const mpath = try std.fmt.allocPrintSentinel(ar, "{s}/manifest.json", .{dir}, 0);
        const text = history.readFile(ar, mpath) orelse return error.NoManifest;
        const m = try Manifest.parse(ar, text);
        var key_buf: [32]u8 = undefined;
        const key = try ar.dupe(u8, keyOf(&key_buf, id));
        const a = try gpa.create(AddOn);
        errdefer gpa.destroy(a);
        a.* = .{
            .e = e,
            .arena = arena,
            .id = try ar.dupe(u8, id),
            .key = key,
            .base = try std.fmt.allocPrint(ar, "{s}://{s}/", .{ scheme, key }),
            .dir = dir,
            .manifest = m,
            .manifest_json = text,
            .name = m.name,
            .description = m.description,
            .token = undefined,
            .world = try std.fmt.allocPrintSentinel(ar, "waystep-addon-{s}", .{key}, 0),
            .content_handler = try std.fmt.allocPrintSentinel(ar, "waystepContent_{s}", .{key}, 0),
            .page_handler = try std.fmt.allocPrintSentinel(ar, "waystepPage_{s}", .{key}, 0),
            .settings = blk: {
                const s = c.webkit_settings_new().?;
                main.guardMedia(s);
                break :blk s;
            },
            .local = Area.load(gpa, e.storagePath(key, "local")),
            .sync = Area.load(gpa, e.storagePath(key, "sync")),
            .session = .{ .gpa = gpa },
            .scripts = Area.load(gpa, e.storagePath(key, "scripts")),
            .session_scripts = .{ .gpa = gpa },
            .dnr = Area.load(gpa, e.storagePath(key, "dnr")),
            .dnr_session = .{ .gpa = gpa },
        };
        // Moved into the add-on: the arena is its own from here.
        arena = std.heap.ArenaAllocator.init(gpa);
        var rnd: [16]u8 = undefined;
        _ = c.getrandom(&rnd, rnd.len, 0);
        _ = std.fmt.bufPrint(&a.token, "{x}", .{&rnd}) catch unreachable;
        // Its messages: the default locale's, then the UI language's over
        // them.
        var chain_buf: [3][]const u8 = undefined;
        for (manifest_mod.localeChain(&chain_buf, m.default_locale, e.lang)) |l| {
            const p = try std.fmt.allocPrintSentinel(a.allocator(), "{s}/_locales/{s}/messages.json", .{ dir, l }, 0);
            const mt = history.readFile(a.allocator(), p) orelse continue;
            a.messages.add(a.allocator(), mt) catch log("add-on {s}: {s} is not valid", .{ id, p });
        }
        a.name = try a.messages.resolve(a.allocator(), m.name);
        if (a.name.len == 0) a.name = id;
        a.description = try a.messages.resolve(a.allocator(), m.description);
        if (m.browser_action) |ba| {
            a.action.title = try gpa.dupe(u8, try a.messages.resolve(a.allocator(), ba.title));
            a.action.popup = try gpa.dupe(u8, ba.popup);
        }
        // Its pages run scripts whatever the browser's settings say, and
        // may write to the clipboard when it asked to.
        c.webkit_settings_set_enable_javascript(a.settings, 1);
        c.webkit_settings_set_enable_developer_extras(a.settings, 1);
        if (a.has("clipboardWrite")) c.webkit_settings_set_javascript_can_access_clipboard(a.settings, 1);
        // Its background page opens its pop-up and tabs (see `Opening`).
        c.webkit_settings_set_javascript_can_open_windows_automatically(a.settings, 1);
        return a;
    }

    fn storagePath(e: *const Engine, key: []const u8, area: []const u8) ?[:0]const u8 {
        const dir = std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ e.data_dir, key }, 0) catch return null;
        defer gpa.free(dir);
        _ = c.mkdir(dir.ptr, 0o700);
        return std.fmt.allocPrintSentinel(gpa, "{s}/{s}.json", .{ dir, area }, 0) catch null;
    }

    fn free(_: *Engine, a: *AddOn) void {
        a.local.deinit();
        a.sync.deinit();
        a.session.deinit();
        a.scripts.deinit();
        a.session_scripts.deinit();
        a.dnr.deinit();
        a.dnr_session.deinit();
        dropFilters(a);
        gpa.free(a.action.title);
        gpa.free(a.action.popup);
        gpa.free(a.action.badge);
        if (a.action.icon) |i| i.release();
        if (a.icon) |i| i.release();
        for (a.menus.items) |*m| freeMenu(m);
        a.menus.deinit(gpa);
        for (a.notifications.items) |n| gpa.free(n.id);
        a.notifications.deinit(gpa);
        gpa.free(a.uninstall_url);
        var it = a.logged.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        a.logged.deinit(gpa);
        c.g_object_unref(a.settings);
        a.arena.deinit();
        gpa.destroy(a);
    }

    /// Starts the enabled add-ons: their background pages, and their
    /// scripts in the views there are. At start-up, after the first tab.
    pub fn start(e: *Engine) void {
        for (e.addons.items) |a| if (a.enabled and !a.running) e.enable(a, true);
        refill(e);
        e.idle_timer = c.g_timeout_add_seconds(5, &onIdleTimer, e);
    }

    pub fn find(e: *const Engine, id: []const u8) ?*AddOn {
        for (e.addons.items) |a| if (std.mem.eql(u8, a.id, id)) return a;
        return null;
    }

    fn byKey(e: *const Engine, key: []const u8) ?*AddOn {
        for (e.addons.items) |a| if (std.mem.eql(u8, a.key, key)) return a;
        return null;
    }

    /// Runs `a`: loads its icons and its background page. `startup`
    /// says the browser is starting, for runtime.onStartup.
    fn enable(e: *Engine, a: *AddOn, startup: bool) void {
        a.enabled = true;
        if (a.running) return;
        a.running = true;
        e.loadIcons(a);
        if (a.manifest.background_page != null or a.manifest.background_scripts.len > 0) {
            a.background = View.createExtension(e, a, .background) catch |err| blk: {
                log("[{s}] its background page could not be made: {t}", .{ a.name, err });
                break :blk null;
            };
            if (a.background) |bg| {
                const page = a.manifest.background_page orelse generated_background;
                const u = std.fmt.allocPrintSentinel(gpa, "{s}{s}", .{ a.base, std.mem.trimStart(u8, page, "/") }, 0) catch return;
                defer gpa.free(u);
                c.webkit_web_view_load_uri(bg.wv, u.ptr);
            }
        }
        // Told once its background has loaded (see `View.onLoad`).
        a.pending_startup = startup and a.install_reason == null;
        updateFilters(e, a);
    }

    /// Stops `a`: its pages, ports, frames, alarms and menus.
    fn disable(e: *Engine, a: *AddOn) void {
        a.enabled = false;
        a.running = false;
        if (e.popup_addon == a or e.popup_pending == a) closePopup(e);
        for (e.resolves.items) |r| if (r.addon == a) {
            r.dead = true;
        };
        dropWaitingOf(e, a);
        for (a.opening.items) |o| {
            if (o.reply) |r| finishError(e, r, "The add-on stopped");
            gpa.free(o.url);
        }
        a.opening.clearAndFree(gpa);
        // Its pages in tabs close, as they run on its background page's
        // scripts and handlers.
        var t: usize = e.app.tabs.items.len;
        while (t > 0) {
            t -= 1;
            if (t >= e.app.tabs.items.len or !std.mem.startsWith(u8, e.app.tabs.items[t].uri(), a.base)) continue;
            // The last tab closing would quit.
            if (e.app.tabs.items.len == 1) _ = e.app.newTab(null, null) catch continue;
            e.app.closeTab(t);
        }
        if (a.background) |bg| {
            a.background = null;
            bg.destroy();
        }
        var i: usize = e.frames.items.len;
        while (i > 0) {
            i -= 1;
            if (i < e.frames.items.len and e.frames.items[i].addon == a) removeFrame(e, e.frames.items[i]);
        }
        i = e.ports.items.len;
        while (i > 0) {
            i -= 1;
            if (i < e.ports.items.len and e.ports.items[i].addon == a) closePort(e, e.ports.items[i], null, null);
        }
        for (a.alarms.items) |al| {
            if (al.source != 0) _ = c.g_source_remove(al.source);
            gpa.free(al.name);
            gpa.destroy(al);
        }
        a.alarms.clearRetainingCapacity();
        for (a.menus.items) |*m| freeMenu(m);
        a.menus.clearRetainingCapacity();
        // Scripts and rules registered for this session go with the
        // add-on's run, and its rules stop.
        a.session_scripts.deinit();
        a.session_scripts = .{ .gpa = gpa };
        a.dnr_session.deinit();
        a.dnr_session = .{ .gpa = gpa };
        a.filter_gen +%= 1;
        dropFilters(a);
        e.app.redraw();
    }

    /// Turns `a` on or off, from the Add-ons page.
    pub fn setEnabled(e: *Engine, a: *AddOn, on: bool) void {
        if (a.enabled == on) return;
        if (on) e.enable(a, false) else e.disable(a);
        e.saveList();
        refill(e);
    }

    /// Installs the .xpi at `path`, replacing an add-on with the same
    /// id, and runs it. Returns it.
    pub fn install(e: *Engine, path: []const u8) !*AddOn {
        // commit discards what stage unpacked, whether it succeeds or not.
        return e.commit(try e.stage(path));
    }

    /// Unpacks the .xpi at `path` beside the add-ons and reads what it
    /// is, for the Add-ons page to ask before `commit` installs it.
    pub fn stage(e: *Engine, path: []const u8) !*Staged {
        const io = e.io;
        e.serial +%= 1;
        var tmp_buf: [64]u8 = undefined;
        const tmp_name = try std.fmt.bufPrint(&tmp_buf, ".install-{d}-{d}", .{ c.getpid(), e.serial });
        var root = try std.Io.Dir.cwd().openDir(io, e.dir, .{});
        defer root.close(io);
        root.deleteTree(io, tmp_name) catch {};
        try root.createDirPath(io, tmp_name);
        errdefer root.deleteTree(io, tmp_name) catch {};
        {
            var file = try std.Io.Dir.cwd().openFile(io, path, .{});
            defer file.close(io);
            var rbuf: [8192]u8 = undefined;
            var reader = file.reader(io, &rbuf);
            var dest = try root.openDir(io, tmp_name, .{});
            defer dest.close(io);
            // Names with ".." or a leading "/" are refused, and every
            // entry is written as a plain file or directory: nothing
            // lands outside.
            std.zip.extract(dest, &reader, .{ .allow_backslashes = true }) catch |err| {
                log("{s} is not an add-on archive: {t}", .{ path, err });
                return error.BadArchive;
            };
        }
        const st = try gpa.create(Staged);
        errdefer gpa.destroy(st);
        st.* = .{ .e = e, .arena = .init(gpa), .tmp = undefined, .id = undefined, .name = undefined, .manifest = undefined };
        errdefer st.arena.deinit();
        const ar = st.arena.allocator();
        st.tmp = try ar.dupe(u8, tmp_name);
        const dir = try std.fmt.allocPrint(ar, "{s}/{s}", .{ e.dir, tmp_name });
        const mpath = try std.fmt.allocPrintSentinel(ar, "{s}/manifest.json", .{dir}, 0);
        const text = history.readFile(ar, mpath) orelse return error.NoManifest;
        st.manifest = try Manifest.parse(ar, text);
        st.id = st.manifest.gecko_id orelse try idFromFile(ar, path);
        if (!validId(st.id)) return error.BadId;
        // Its name as the add-on shows it, in the UI's language.
        var messages: Messages = .{};
        var chain_buf: [3][]const u8 = undefined;
        for (manifest_mod.localeChain(&chain_buf, st.manifest.default_locale, e.lang)) |l| {
            const p = try std.fmt.allocPrintSentinel(ar, "{s}/_locales/{s}/messages.json", .{ dir, l }, 0);
            const mt = history.readFile(ar, p) orelse continue;
            messages.add(ar, mt) catch {};
        }
        st.name = messages.resolve(ar, st.manifest.name) catch st.manifest.name;
        if (st.name.len == 0) st.name = st.id;
        // What it asks for that the add-on it would replace did not.
        var all: std.ArrayList(u8) = .empty;
        var added: std.ArrayList(u8) = .empty;
        const old = e.find(st.id);
        st.replaces = if (old) |o| try ar.dupe(u8, o.manifest.version) else null;
        for ([_][]const []const u8{ st.manifest.permissions, st.manifest.host_strings }, 0..) |list, k| for (list) |p| {
            if (all.items.len > 0) try all.appendSlice(ar, ", ");
            try all.appendSlice(ar, p);
            if (old) |o| {
                const had = if (k == 0) o.manifest.permissions else o.manifest.host_strings;
                if (containsStr(had, p)) continue;
                if (added.items.len > 0) try added.appendSlice(ar, ", ");
                try added.appendSlice(ar, p);
            }
        };
        st.permissions = all.items;
        st.new_permissions = added.items;
        return st;
    }

    /// Installs what `stage` unpacked, replacing an add-on with the same
    /// id and keeping its storage, and runs it. Returns it.
    pub fn commit(e: *Engine, st: *Staged) !*AddOn {
        defer st.discard();
        const io = e.io;
        var root = try std.Io.Dir.cwd().openDir(io, e.dir, .{});
        defer root.close(io);
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const ar = arena.allocator();
        const id = st.id;
        var reason: []const u8 = "install";
        var previous: ?[]u8 = null;
        defer if (previous) |p| gpa.free(p);
        // An update of an add-on turned off stays off.
        var on = true;
        if (e.find(id)) |old| {
            reason = "update";
            on = old.enabled;
            previous = try gpa.dupe(u8, old.manifest.version);
            e.disable(old);
            for (e.addons.items, 0..) |x, i| if (x == old) {
                _ = e.addons.orderedRemove(i);
                break;
            };
            e.free(old);
        }
        // An update clears the content scripts the old version registered.
        if (previous != null) {
            var kb: [32]u8 = undefined;
            if (e.storagePath(keyOf(&kb, id), "scripts")) |p| {
                defer gpa.free(p);
                _ = c.unlink(p.ptr);
            }
        }
        root.deleteTree(io, id) catch {};
        try root.rename(st.tmp, root, id, io);
        const a = try e.load(id);
        a.install_reason = reason;
        // An update turns its rulesets back to what the manifest says.
        if (previous != null) {
            var ch: std.Io.Writer.Discarding = .init(&.{});
            a.dnr.remove(.{ .string = "enabled" }, &ch.writer) catch {};
            a.dnr.remove(.{ .string = "disabled" }, &ch.writer) catch {};
        }
        if (previous) |p| a.previous_version = try a.allocator().dupe(u8, p);
        try e.addons.append(gpa, a);
        a.enabled = on;
        if (on) e.enable(a, false) else e.loadIcons(a);
        e.saveList();
        refill(e);
        log("{s} {s} {s} ({s}), asking for: {s}", .{ if (previous == null) "installed" else "updated", a.name, a.manifest.version, a.id, e.permissionSummary(ar, a) catch "" });
        return a;
    }

    /// What `a` asks for, as the Add-ons page tells it.
    pub fn permissionSummary(_: *const Engine, ar: Allocator, a: *const AddOn) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (a.manifest.permissions) |p| {
            if (out.items.len > 0) try out.appendSlice(ar, ", ");
            try out.appendSlice(ar, p);
        }
        for (a.manifest.host_strings) |p| {
            if (out.items.len > 0) try out.appendSlice(ar, ", ");
            try out.appendSlice(ar, p);
        }
        return out.items;
    }

    /// Removes `a`, its files and its storage.
    pub fn uninstall(e: *Engine, a: *AddOn) void {
        e.disable(a);
        for (e.addons.items, 0..) |x, i| if (x == a) {
            _ = e.addons.orderedRemove(i);
            break;
        };
        e.saveList();
        refill(e);
        if (std.Io.Dir.cwd().openDir(e.io, e.dir, .{})) |d| {
            var dir = d;
            defer dir.close(e.io);
            dir.deleteTree(e.io, a.id) catch {};
        } else |_| {}
        if (std.Io.Dir.cwd().openDir(e.io, e.data_dir, .{})) |d| {
            var dir = d;
            defer dir.close(e.io);
            dir.deleteTree(e.io, a.key) catch {};
        } else |_| {}
        forgetFilters(e, a.key, "");
        if (a.uninstall_url.len > 0) e.app.openInTab(a.uninstall_url);
        e.free(a);
    }

    fn loadIcons(_: *Engine, a: *AddOn) void {
        const px: u32 = 32;
        if (a.icon == null) if (Manifest.iconFor(a.manifest.icons, px)) |p| {
            a.icon = loadImage(a, p);
        };
        if (a.action.icon == null) if (a.manifest.browser_action) |ba| {
            if (Manifest.iconFor(ba.icons, px)) |p| a.action.icon = loadImage(a, p);
        };
        if (a.action.icon == null and a.icon != null) a.action.icon = a.icon.?.retain();
    }
};

/// The image at `path` in add-on `a`'s files, or null.
fn loadImage(a: *AddOn, path: []const u8) ?*raster.Image {
    const full = filePath(gpa, a, path) orelse return null;
    defer gpa.free(full);
    return raster.loadImage(gpa, full, .{ .svg_size = 64 }) catch null;
}

/// The file `path` (a path in the add-on's URL space) in `a`'s
/// directory, or null when it would leave it.
fn filePath(al: Allocator, a: *const AddOn, path: []const u8) ?[:0]u8 {
    const p = std.mem.trimStart(u8, path, "/");
    var it = std.mem.splitScalar(u8, p, '/');
    while (it.next()) |seg| if (std.mem.eql(u8, seg, "..") or std.mem.indexOfScalar(u8, seg, 0) != null) return null;
    return std.fmt.allocPrintSentinel(al, "{s}/{s}", .{ a.dir, p }, 0) catch null;
}

fn freeMenu(m: *MenuItem) void {
    gpa.free(m.id);
    if (m.parent) |p| gpa.free(p);
    gpa.free(m.title);
}

// ---- the add-ons' origin ----

const Mime = struct { ext: []const u8, type: [:0]const u8 };
const mime_types = [_]Mime{
    .{ .ext = "html", .type = "text/html" },
    .{ .ext = "htm", .type = "text/html" },
    .{ .ext = "xhtml", .type = "application/xhtml+xml" },
    .{ .ext = "js", .type = "text/javascript" },
    .{ .ext = "mjs", .type = "text/javascript" },
    .{ .ext = "css", .type = "text/css" },
    .{ .ext = "json", .type = "application/json" },
    .{ .ext = "map", .type = "application/json" },
    .{ .ext = "txt", .type = "text/plain" },
    .{ .ext = "svg", .type = "image/svg+xml" },
    .{ .ext = "png", .type = "image/png" },
    .{ .ext = "jpg", .type = "image/jpeg" },
    .{ .ext = "jpeg", .type = "image/jpeg" },
    .{ .ext = "gif", .type = "image/gif" },
    .{ .ext = "webp", .type = "image/webp" },
    .{ .ext = "ico", .type = "image/x-icon" },
    .{ .ext = "woff", .type = "font/woff" },
    .{ .ext = "woff2", .type = "font/woff2" },
    .{ .ext = "ttf", .type = "font/ttf" },
    .{ .ext = "otf", .type = "font/otf" },
    .{ .ext = "wasm", .type = "application/wasm" },
    .{ .ext = "mp3", .type = "audio/mpeg" },
    .{ .ext = "ogg", .type = "audio/ogg" },
    .{ .ext = "wav", .type = "audio/wav" },
    .{ .ext = "mp4", .type = "video/mp4" },
    .{ .ext = "webm", .type = "video/webm" },
};

pub fn mimeType(path: []const u8) [:0]const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, path, '.') orelse return "application/octet-stream";
    const ext = path[dot + 1 ..];
    for (mime_types) |m| if (std.ascii.eqlIgnoreCase(m.ext, ext)) return m.type;
    return "application/octet-stream";
}

test mimeType {
    try std.testing.expectEqualStrings("text/javascript", mimeType("a/b.MJS"));
    try std.testing.expectEqualStrings("application/wasm", mimeType("x.wasm"));
    try std.testing.expectEqualStrings("application/octet-stream", mimeType("README"));
}

/// The key and the path of a URL on the add-ons' origin, the path
/// decoded, without its query or fragment.
fn splitUrl(a: Allocator, u: []const u8) ?struct { key: []const u8, path: []u8 } {
    const prefix = scheme ++ "://";
    if (!std.ascii.startsWithIgnoreCase(u, prefix)) return null;
    const rest = u[prefix.len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
    var path = rest[slash..];
    if (std.mem.indexOfAny(u8, path, "?#")) |q| path = path[0..q];
    const dz = a.dupeSentinel(u8, path, 0) catch return null;
    defer a.free(dz);
    const unesc = c.g_uri_unescape_string(dz.ptr, null) orelse return null;
    defer c.g_free(unesc);
    return .{ .key = rest[0..slash], .path = a.dupe(u8, std.mem.span(unesc)) catch return null };
}

fn onSchemeRequest(req: ?*c.WebKitURISchemeRequest, data: ?*anyopaque) callconv(.c) void {
    const e: *Engine = @ptrCast(@alignCast(data));
    const r = req.?;
    const u = std.mem.span(c.webkit_uri_scheme_request_get_uri(r));
    serve(e, r, u) catch |err| {
        const msg = std.fmt.allocPrintSentinel(gpa, "{s}: {t}", .{ u, err }, 0) catch return;
        defer gpa.free(msg);
        const ge = c.g_error_new_literal(c.g_io_error_quark(), c.G_IO_ERROR_NOT_FOUND, msg.ptr);
        defer c.g_error_free(ge);
        c.webkit_uri_scheme_request_finish_error(r, ge);
    };
}

fn serve(e: *Engine, req: *c.WebKitURISchemeRequest, u: []const u8) !void {
    const parts = splitUrl(gpa, u) orelse return error.BadAddress;
    defer gpa.free(parts.path);
    const a = e.byKey(parts.key) orelse return error.NoSuchAddOn;
    if (!a.enabled) return error.NoSuchAddOn;
    const own = ownRequest(e, a, req);
    if (!own and !match_pattern.accessible(a.manifest.web_accessible, parts.path)) {
        log("[{s}] {s} is not a web-accessible resource; refused", .{ a.name, parts.path });
        return error.NotAccessible;
    }
    const mime = mimeType(parts.path);
    const html = std.mem.eql(u8, mime, "text/html") or std.mem.eql(u8, mime, "application/xhtml+xml");
    const body: []u8 = if (std.mem.eql(u8, parts.path, "/" ++ generated_background) and a.manifest.background_page == null)
        try backgroundPage(a)
    else blk: {
        const full = filePath(gpa, a, parts.path) orelse return error.BadAddress;
        defer gpa.free(full);
        const file = history.readFile(gpa, full) orelse return error.NotFound;
        if (own or !html) break :blk file;
        // A page of its own framed in someone else's page: its scripts and
        // style sheets load in CORS mode, so they carry its Origin.
        defer gpa.free(file);
        break :blk try corsTags(gpa, file);
    };
    // GLib frees it with free(), as gpa allocates with malloc.
    const bytes = c.g_bytes_new_take(body.ptr, body.len);
    defer c.g_bytes_unref(bytes);
    const stream = c.g_memory_input_stream_new_from_bytes(bytes);
    defer c.g_object_unref(stream);
    const resp = c.webkit_uri_scheme_response_new(stream, @intCast(body.len));
    defer c.g_object_unref(resp);
    c.webkit_uri_scheme_response_set_status(resp, 200, null);
    c.webkit_uri_scheme_response_set_content_type(resp, mime.ptr);
    const headers = c.soup_message_headers_new(c.SOUP_MESSAGE_HEADERS_RESPONSE);
    // Access is decided above; pages that may load a file may fetch it.
    c.soup_message_headers_append(headers, "Access-Control-Allow-Origin", "*");
    if (html) {
        const csp = ownCsp(gpa, a.manifest.csp orelse default_csp) catch return error.OutOfMemory;
        defer gpa.free(csp);
        c.soup_message_headers_append(headers, "Content-Security-Policy", csp.ptr);
    }
    c.webkit_uri_scheme_response_set_http_headers(resp, headers);
    c.webkit_uri_scheme_request_finish_with_response(req, resp);
}

/// The add-on's content security policy for its pages, its connect-src
/// also letting it fetch its own files, as Firefox lets it whatever that
/// directive says.
fn ownCsp(a: Allocator, csp: []const u8) ![:0]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var it = std.mem.splitScalar(u8, csp, ';');
    var first = true;
    while (it.next()) |raw| {
        const d = std.mem.trim(u8, raw, " \t");
        if (d.len == 0) continue;
        if (!first) try out.appendSlice(a, "; ");
        first = false;
        try out.appendSlice(a, d);
        var words = std.mem.tokenizeAny(u8, d, " \t");
        if (!std.ascii.eqlIgnoreCase(words.next() orelse "", "connect-src")) continue;
        var has_self = false;
        var none = false;
        while (words.next()) |w| {
            has_self = has_self or std.ascii.eqlIgnoreCase(w, "'self'");
            none = none or std.ascii.eqlIgnoreCase(w, "'none'");
        }
        // 'none' stands alone, so it is the add-on's wish too.
        if (!has_self and !none) try out.appendSlice(a, " 'self'");
    }
    return out.toOwnedSliceSentinel(a, 0);
}

test ownCsp {
    const ta = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "default-src 'none'; connect-src https://a.org wss://b.org; script-src 'self'", "default-src 'none'; connect-src https://a.org wss://b.org 'self'; script-src 'self'" },
        .{ "connect-src 'self' https://a.org", "connect-src 'self' https://a.org" },
        .{ "script-src 'self'; object-src 'self';", "script-src 'self'; object-src 'self'" },
        .{ "CONNECT-SRC https://a.org", "CONNECT-SRC https://a.org 'self'" },
        .{ "connect-src 'none'", "connect-src 'none'" },
    };
    for (cases) |cs| {
        const got = try ownCsp(ta, cs[0]);
        defer ta.free(got);
        try std.testing.expectEqualStrings(cs[1], got);
    }
}

/// Whether the request comes from add-on `a`'s own pages, which may load
/// all its files; anyone else may load only its web-accessible resources.
fn ownRequest(e: *Engine, a: *AddOn, req: *c.WebKitURISchemeRequest) bool {
    if (c.webkit_uri_scheme_request_get_web_view(req)) |wv| {
        const vu = c.webkit_web_view_get_uri(wv);
        // Its own view, or one its background page opened, loading the
        // page it was opened for.
        if (viewOf(e, wv)) |v| if (v.owner() == a or (v.opener == a and cText(vu).len == 0)) return true;
        // A tab showing one of its pages, or going to one.
        if (vu != null and std.mem.startsWith(u8, std.mem.span(vu), a.base)) return true;
    }
    // A frame of its own in a web page, loading what it uses. WebKit sends
    // no Referer from this scheme, but a CORS load carries the Origin of
    // the page that made it, which other pages cannot fake.
    if (c.webkit_uri_scheme_request_get_http_headers(req)) |h| {
        if (c.soup_message_headers_get_one(h, "Origin")) |o| if (std.mem.eql(u8, std.mem.span(o), std.mem.trimEnd(u8, a.base, "/"))) return true;
    }
    return false;
}

/// `html` with `crossorigin` added to each <script> and <link> tag that
/// lacks it, so what they load is asked for in CORS mode.
fn corsTags(a: Allocator, html: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, html, i, '<')) |lt| {
        const name_end = for (html[lt + 1 ..], lt + 1..) |ch, j| {
            if (!std.ascii.isAlphanumeric(ch)) break j;
        } else html.len;
        const name = html[lt + 1 .. name_end];
        // The tag's end, past '>' in quoted values.
        var end = name_end;
        var quote: u8 = 0;
        while (end < html.len) : (end += 1) {
            const ch = html[end];
            if (quote != 0) {
                if (ch == quote) quote = 0;
            } else if (ch == '"' or ch == '\'') quote = ch else if (ch == '>') break;
        }
        try out.appendSlice(a, html[i..name_end]);
        if ((std.ascii.eqlIgnoreCase(name, "script") or std.ascii.eqlIgnoreCase(name, "link")) and
            std.ascii.findIgnoreCase(html[name_end..end], "crossorigin") == null)
            try out.appendSlice(a, " crossorigin");
        i = name_end;
    }
    try out.appendSlice(a, html[i..]);
    return out.toOwnedSlice(a);
}

test corsTags {
    const ta = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "<LINK rel=stylesheet href=a.css><Script src=a.js></Script>", "<LINK crossorigin rel=stylesheet href=a.css><Script crossorigin src=a.js></Script>" },
        .{ "<link href=f.woff2 crossorigin><script type=module src=m.js></script>", "<link href=f.woff2 crossorigin><script crossorigin type=module src=m.js></script>" },
        .{ "<script data-x=\"a>b\" src=a.js crossorigin>", "<script data-x=\"a>b\" src=a.js crossorigin>" },
        .{ "<scripts><linked><p>x < y</p><link>", "<scripts><linked><p>x < y</p><link crossorigin>" },
    };
    for (cases) |cs| {
        const got = try corsTags(ta, cs[0]);
        defer ta.free(got);
        try std.testing.expectEqualStrings(cs[1], got);
    }
}

/// Content script `src` (the add-on's file `path`) with each dynamic
/// `import(x)` made `__waystepImport("path", x)`, which the content-script
/// world defines (addon_api.js): WebKit holds those imports to the page's
/// content security policy, which Firefox does not, so the add-on's own
/// modules need another way in. Null when there is none. Strings,
/// comments, template text and regular expressions are skipped; whether
/// a '/' starts a regular expression is judged by what precedes it, as
/// a minifier's output needs.
fn routeImports(a: Allocator, src: []const u8, path: []const u8) !?[:0]u8 {
    if (std.mem.indexOf(u8, src, "import") == null) return null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    // Where src has been copied to out up to.
    var copied: usize = 0;
    // The last character of code before the current one, past spaces and
    // comments, and the word it ended, if any.
    var prev: u8 = 0;
    var prev_word: []const u8 = "";
    // The brace depths at which open template literals' ${ } end.
    var templates: [32]u32 = undefined;
    var n_templates: usize = 0;
    var depth: u32 = 0;
    var i: usize = 0;
    while (i < src.len) {
        const ch = src[i];
        if (ch == '/' and i + 1 < src.len and src[i + 1] == '/') {
            i = std.mem.indexOfScalarPos(u8, src, i, '\n') orelse src.len;
            continue;
        }
        if (ch == '/' and i + 1 < src.len and src[i + 1] == '*') {
            i = if (std.mem.indexOfPos(u8, src, i + 2, "*/")) |e| e + 2 else src.len;
            continue;
        }
        if (std.ascii.isWhitespace(ch)) {
            i += 1;
            continue;
        }
        if (ch == '\'' or ch == '"') {
            i = skipQuoted(src, i + 1, ch);
        } else if (ch == '`' or (ch == '}' and n_templates > 0 and templates[n_templates - 1] == depth)) {
            // Template text, from its start or the end of a ${ }, to
            // its end or the next ${.
            if (ch == '}') n_templates -= 1;
            i += 1;
            prev = '`';
            while (i < src.len and src[i] != '`') : (i += 1) {
                if (src[i] == '\\') {
                    i += 1;
                } else if (src[i] == '$' and i + 1 < src.len and src[i + 1] == '{') {
                    if (n_templates == templates.len) return null;
                    templates[n_templates] = depth;
                    n_templates += 1;
                    i += 1;
                    prev = '{';
                    break;
                }
            }
            i += 1;
            prev_word = "";
            continue;
        } else if (ch == '/' and regexMayStart(prev, prev_word)) {
            i += 1;
            var class = false;
            while (i < src.len and src[i] != '\n' and (class or src[i] != '/')) : (i += 1) {
                if (src[i] == '\\') i += 1 else if (src[i] == '[') class = true else if (src[i] == ']') class = false;
            }
            i += 1;
            while (i < src.len and identChar(src[i])) i += 1;
            // A value, as a closing bracket ends one: a '/' next divides.
            prev = ')';
            prev_word = "";
            continue;
        } else if (identChar(ch)) {
            const start = i;
            while (i < src.len and identChar(src[i])) i += 1;
            const word = src[start..i];
            var j = i;
            while (j < src.len and std.ascii.isWhitespace(src[j])) j += 1;
            if (std.mem.eql(u8, word, "import") and prev != '.' and j < src.len and src[j] == '(') {
                try out.appendSlice(a, src[copied..start]);
                try out.appendSlice(a, "__waystepImport(");
                const quoted = try std.json.Stringify.valueAlloc(a, path, .{});
                defer a.free(quoted);
                try out.appendSlice(a, quoted);
                try out.append(a, ',');
                copied = j + 1;
                i = j + 1;
                prev = '(';
                prev_word = "";
                continue;
            }
            prev = src[i - 1];
            prev_word = word;
            continue;
        } else {
            if (ch == '{') depth += 1;
            if (ch == '}') depth -|= 1;
            i += 1;
        }
        prev = ch;
        prev_word = "";
    }
    if (copied == 0) {
        out.deinit(a);
        return null;
    }
    try out.appendSlice(a, src[copied..]);
    return try out.toOwnedSliceSentinel(a, 0);
}

/// Where a string quoted by `q` that starts at `i` ends.
fn skipQuoted(src: []const u8, start: usize, q: u8) usize {
    var i = start;
    while (i < src.len and src[i] != q and src[i] != '\n') : (i += 1) {
        if (src[i] == '\\') i += 1;
    }
    return i + 1;
}

fn identChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '$' or ch >= 0x80;
}

/// Whether a '/' after `prev` (ending `word`, if a word) starts a
/// regular expression rather than dividing.
fn regexMayStart(prev: u8, word: []const u8) bool {
    if (word.len > 0) {
        const keywords = [_][]const u8{ "return", "typeof", "instanceof", "in", "of", "new", "delete", "void", "throw", "case", "do", "else", "yield", "await" };
        for (keywords) |k| if (std.mem.eql(u8, word, k)) return true;
        return false;
    }
    return switch (prev) {
        ')', ']', '"', '\'', '`' => false,
        else => true,
    };
}

test routeImports {
    const ta = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "let q=async r=>import(r);", "let q=async r=>__waystepImport(\"a/b.js\",r);" },
        .{ "await import ( './m.js' )", "await __waystepImport(\"a/b.js\", './m.js' )" },
        // Not dynamic imports: a property, import.meta, a word that
        // contains it, and text.
        .{ "x.import(1);import.meta;reimport(2);\"import(3)\";'import(4)';// import(5)\n/* import(6) */`import(7)`", "" },
        // Regular expressions and division.
        .{ "a=/import(/g;b=c/d/import(e)", "a=/import(/g;b=c/d/__waystepImport(\"a/b.js\",e)" },
        .{ "a=/[/]import(/;f()/2/import(x)", "a=/[/]import(/;f()/2/__waystepImport(\"a/b.js\",x)" },
        .{ "return/'/.test(s)&&import(u)", "return/'/.test(s)&&__waystepImport(\"a/b.js\",u)" },
        // Template literals, with code in ${ } and braces in it.
        .{ "`a${ {b:1}.b + import(c) }import(d)`;import(e)", "`a${ {b:1}.b + __waystepImport(\"a/b.js\",c) }import(d)`;__waystepImport(\"a/b.js\",e)" },
        .{ "`${`${x}`}import(y)`", "" },
        .{ "s='it\\'s';import(z)", "s='it\\'s';__waystepImport(\"a/b.js\",z)" },
    };
    for (cases) |cs| {
        const got = try routeImports(ta, cs[0], "a/b.js");
        defer if (got) |g| ta.free(g);
        if (cs[1].len == 0) {
            try std.testing.expect(got == null);
        } else try std.testing.expectEqualStrings(cs[1], got.?);
    }
}

/// The page for a background given as scripts: each in order.
fn backgroundPage(a: *AddOn) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "<!DOCTYPE html>\n<meta charset=\"utf-8\">\n<body>\n");
    for (a.manifest.background_scripts) |s| {
        try out.appendSlice(gpa, if (a.manifest.background_module) "<script type=\"module\" src=\"/" else "<script src=\"/");
        for (std.mem.trimStart(u8, s, "/")) |ch| switch (ch) {
            '"' => try out.appendSlice(gpa, "&quot;"),
            '&' => try out.appendSlice(gpa, "&amp;"),
            '<' => try out.appendSlice(gpa, "&lt;"),
            else => try out.append(gpa, ch),
        };
        try out.appendSlice(gpa, "\"></script>\n");
    }
    return out.toOwnedSlice(gpa);
}

// ---- views ----

/// A web view the browser made, with the content manager that carries
/// the add-ons' scripts: a tab, or an add-on's background page or
/// pop-up.
pub const View = struct {
    e: *Engine,
    wv: *c.WebKitWebView,
    ucm: *c.WebKitUserContentManager,
    kind: Kind,
    links: std.ArrayList(*Link) = .empty,
    /// Counts the page's loads, so frames of the page before can be
    /// told apart.
    seq: u64 = 0,
    next_frame: i32 = 1,
    /// The add-on whose background page opened it (see `Opening`).
    opener: ?*AddOn = null,
    /// The view whose content manager its page runs on, when a page
    /// there opened it: WebKit gives an opened page its opener's. Its
    /// scripts' calls come through that view's handlers.
    host: ?*View = null,
    /// Whether it holds a reference on `ucm`, taken over from its host.
    ucm_held: bool = false,
    /// After a failed load, WebKit finishes it and shows its error page:
    /// webNavigation says neither, as Firefox does not.
    nav_after_error: enum { none, finish, error_page, in_error_page } = .none,
    /// The address a page opened it for, which WebKit has not yet given
    /// it when its first load starts.
    opened_url: ?[]u8 = null,
    /// Its number, which names its window for the add-ons' pages.
    id: u32 = 0,
    /// For an add-on's view, its place in the platform.
    page: ?*Page = null,
    /// Style sheets tabs.insertCSS put in, until the page changes.
    sheets: std.ArrayList(Sheet) = .empty,
    /// For an overlay, the tab whose page frames it (see `Overlay`).
    over: ?*Tab = null,

    /// An overlay is an add-on's page shown over a tab where that tab's
    /// page frames it, as the page's content security policy keeps the
    /// frame itself empty.
    pub const Kind = union(enum) { tab: *Tab, background: *AddOn, popup: *AddOn, overlay: *AddOn };

    const Sheet = struct { addon: *AddOn, css: []u8, sheet: *c.WebKitUserStyleSheet };

    /// The add-on a background or pop-up view belongs to.
    pub fn owner(v: *const View) ?*AddOn {
        return switch (v.kind) {
            .tab => null,
            .background, .popup, .overlay => |a| a,
        };
    }

    fn kindName(v: *const View) []const u8 {
        return switch (v.kind) {
            .tab => "tab",
            .background => "background",
            .popup => "popup",
            .overlay => "frame",
        };
    }

    /// A view for an add-on's own page.
    fn createExtension(e: *Engine, a: *AddOn, kind: std.meta.Tag(Kind)) !*View {
        const app = e.app;
        const ucm = c.webkit_user_content_manager_new() orelse return error.NoContentManager;
        main.addPageScripts(ucm);
        const mode: c_uint = if (a.manifest.manifest_version == 3) c.WEBKIT_WEB_EXTENSION_MODE_MANIFESTV3 else c.WEBKIT_WEB_EXTENSION_MODE_MANIFESTV2;
        // Its pages share the background page's web process, so they
        // reach each other's windows (extension.getViews).
        const wv: *c.WebKitWebView = @ptrCast(@alignCast(if (a.background) |bg| c.g_object_new(
            c.webkit_web_view_get_type(),
            "related-view",
            bg.wv,
            "settings",
            a.settings,
            "user-content-manager",
            ucm,
            "web-extension-mode",
            mode,
            @as(?*const u8, null),
        ) else c.g_object_new(
            c.webkit_web_view_get_type(),
            "display",
            app.platform.display,
            "network-session",
            app.net,
            "settings",
            a.settings,
            "user-content-manager",
            ucm,
            "web-extension-mode",
            mode,
            @as(?*const u8, null),
        ) orelse return error.NoWebView));
        c.g_object_unref(ucm);
        const v = try gpa.create(View);
        e.serial +%= 1;
        v.* = .{
            .e = e,
            .wv = wv,
            .ucm = ucm,
            .id = e.serial,
            .kind = switch (kind) {
                .background => .{ .background = a },
                .popup => .{ .popup = a },
                .overlay => .{ .overlay = a },
                .tab => unreachable,
            },
        };
        v.page = try Page.create(&app.platform, c.webkit_web_view_get_wpe_view(wv) orelse return error.NoWebView);
        v.page.?.floating = kind == .popup or kind == .overlay;
        if (kind == .background) app.platform.runHidden(v.page.?);
        try e.views.append(gpa, v);
        // Its fetch and XHR reach the hosts it may.
        var lists: std.ArrayList([:0]const u8) = .empty;
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        for (a.manifest.hosts) |h| h.webkitForms(arena.allocator(), &lists) catch {};
        if (lists.items.len > 0) {
            const arr = arena.allocator().alloc(?[*:0]const u8, lists.items.len + 1) catch return v;
            for (lists.items, 0..) |s, i| arr[i] = s.ptr;
            arr[lists.items.len] = null;
            c.webkit_web_view_set_cors_allowlist(wv, @ptrCast(arr.ptr));
        }
        main.connect(wv, "load-changed", &onExtensionLoad, v);
        main.connect(wv, "decide-policy", &onExtensionPolicy, v);
        main.connect(wv, "create", &onExtensionCreate, v);
        main.connect(wv, "close", &onExtensionClose, v);
        main.connect(wv, "web-process-terminated", &onExtensionCrash, v);
        sync(e, v);
        return v;
    }

    /// Lets the view go, with its frames.
    fn destroy(v: *View) void {
        const e = v.e;
        dropFrames(e, v, null);
        for (e.views.items, 0..) |x, i| if (x == v) {
            _ = e.views.orderedRemove(i);
            break;
        };
        v.handOver();
        // Calls from its pages that still wait have nowhere to go.
        var i: usize = e.waiting.items.len;
        while (i > 0) {
            i -= 1;
            const w = e.waiting.items[i];
            if (w.via != v) continue;
            dropWaiting(w);
            reject(e, w.reply, "The calling page went away");
            freeWaiting(w);
        }
        _ = c.g_signal_handlers_disconnect_matched(v.wv, c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, v);
        v.unlink(null);
        for (v.sheets.items) |s| {
            gpa.free(s.css);
            c.webkit_user_style_sheet_unref(s.sheet);
        }
        v.sheets.deinit(gpa);
        if (v.opened_url) |u| gpa.free(u);
        if (v.page) |p| p.destroy();
        if (v.ucm_held) c.g_object_unref(v.ucm);
        if (v.kind != .tab) {
            c.webkit_web_view_try_close(v.wv);
            c.g_object_unref(v.wv);
        }
        gpa.destroy(v);
    }

    /// Views whose pages run on `v`'s content manager go on using it:
    /// the first of them takes over its handlers.
    fn handOver(v: *View) void {
        const e = v.e;
        var heir: ?*View = null;
        for (e.views.items) |x| if (x.host == v) {
            if (heir) |h| x.host = h else {
                heir = x;
                x.host = null;
            }
        };
        for (e.resolves.items) |r| {
            if (r.via == v) {
                if (heir) |h| r.via = h else r.dead = true;
            }
            if (r.found == v) r.found = null;
        }
        const h = heir orelse return;
        h.unlink(null);
        if (h.ucm_held) c.g_object_unref(h.ucm);
        h.ucm = v.ucm;
        _ = c.g_object_ref(v.ucm);
        h.ucm_held = true;
        h.links.appendSlice(gpa, v.links.items) catch {
            // Without room for them its pages lose the add-ons.
            v.unlink(null);
            return;
        };
        for (v.links.items) |l| l.view = h;
        v.links.clearRetainingCapacity();
        for (e.frames.items) |f| if (f.via == v) {
            f.via = h;
        };
        for (e.waiting.items) |w| if (w.via == v) {
            w.via = h;
        };
    }

    /// Drops the script message handlers of `only`, or of every add-on.
    fn unlink(v: *View, only: ?*AddOn) void {
        var i: usize = v.links.items.len;
        while (i > 0) {
            i -= 1;
            const l = v.links.items[i];
            if (only != null and l.addon != only.?) continue;
            _ = c.g_signal_handler_disconnect(v.ucm, l.signal);
            c.webkit_user_content_manager_unregister_script_message_handler(v.ucm, if (l.page) l.addon.page_handler.ptr else l.addon.content_handler.ptr, if (l.page) null else l.addon.world.ptr);
            _ = v.links.orderedRemove(i);
            gpa.destroy(l);
        }
    }
};

/// A script message handler of one add-on in one view, for its pages
/// or for its content scripts.
const Link = struct {
    view: *View,
    addon: *AddOn,
    page: bool,
    signal: c_ulong = 0,
};

pub fn viewOf(e: *const Engine, wv: *c.WebKitWebView) ?*View {
    for (e.views.items) |v| if (v.wv == wv) return v;
    return null;
}

/// A content manager for a new tab's web view.
pub fn newContentManager(_: *Engine) ?*c.WebKitUserContentManager {
    return c.webkit_user_content_manager_new();
}

/// Ties tab `t`, whose web view has `ucm`, to the add-ons; `related`
/// is the view whose page opened it, if one did.
pub fn attachTab(e: *Engine, t: *Tab, related: ?*c.WebKitWebView) !void {
    const ucm = c.webkit_web_view_get_user_content_manager(t.web_view) orelse return error.NoContentManager;
    const v = try gpa.create(View);
    e.serial +%= 1;
    v.* = .{ .e = e, .wv = t.web_view, .ucm = ucm, .kind = .{ .tab = t }, .id = e.serial };
    if (related) |r| if (viewOf(e, r)) |rv| {
        v.host = rv.host orelse rv;
    };
    try e.views.append(gpa, v);
    t.view = v;
    sync(e, v);
    emitTab(e, "tabs.onCreated", t, null);
}

/// Tab `t` is closing.
pub fn detachTab(e: *Engine, t: *Tab) void {
    const v = t.view orelse return;
    t.view = null;
    for (e.addons.items) |a| if (a.active_tab == t.id) {
        a.active_tab = null;
    };
    v.destroy();
    var buf: [128]u8 = undefined;
    const info = std.fmt.bufPrint(&buf, "{{\"windowId\":{d},\"isWindowClosing\":false}}", .{window_id}) catch return;
    var ibuf: [16]u8 = undefined;
    emitAll(e, "tabs.onRemoved", &.{ std.fmt.bufPrint(&ibuf, "{d}", .{t.id}) catch return, info });
}

/// Brings every view's scripts and handlers up to date with the add-ons
/// enabled: pages already loaded keep the scripts they had.
fn refill(e: *Engine) void {
    for (e.views.items) |v| sync(e, v);
}

fn sync(e: *Engine, v: *View) void {
    // Handlers of add-ons no longer running go; those running stay, so
    // their pages go on working.
    var i: usize = v.links.items.len;
    while (i > 0) {
        i -= 1;
        const l = v.links.items[i];
        var live = false;
        for (e.addons.items) |a| live = live or (a == l.addon and a.enabled);
        if (!live) v.unlink(l.addon);
        if (i > v.links.items.len) i = v.links.items.len;
    }
    c.webkit_user_content_manager_remove_all_scripts(v.ucm);
    c.webkit_user_content_manager_remove_all_style_sheets(v.ucm);
    c.webkit_user_content_manager_remove_all_filters(v.ucm);
    main.addPageScripts(v.ucm);
    if (e.app.blocker) |b| b.fill(v.ucm);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    for (e.addons.items) |a| {
        if (!a.enabled) continue;
        fillFor(e, v, a, arena.allocator()) catch |err| log("[{s}] its scripts could not be added: {t}", .{ a.name, err });
    }
    for (v.sheets.items) |s| c.webkit_user_content_manager_add_style_sheet(v.ucm, s.sheet);
}

fn linked(v: *const View, a: *const AddOn, page: bool) bool {
    for (v.links.items) |l| if (l.addon == a and l.page == page) return true;
    return false;
}

fn link(v: *View, a: *AddOn, page: bool) !void {
    if (linked(v, a, page)) return;
    const name = if (page) a.page_handler else a.content_handler;
    if (c.webkit_user_content_manager_register_script_message_handler_with_reply(v.ucm, name.ptr, if (page) null else a.world.ptr) == 0) return error.NoHandler;
    const l = try gpa.create(Link);
    l.* = .{ .view = v, .addon = a, .page = page };
    var sig_buf: [128]u8 = undefined;
    const sig = try std.fmt.bufPrintSentinel(&sig_buf, "script-message-with-reply-received::{s}", .{name}, 0);
    l.signal = c.g_signal_connect_data(v.ucm, sig.ptr, @ptrCast(&onScriptMessage), l, null, 0);
    try v.links.append(gpa, l);
}

fn fillFor(e: *Engine, v: *View, a: *AddOn, ar: Allocator) !void {
    // Its own pages, wherever they show: the script checks the origin
    // too.
    try link(v, a, true);
    const own: [:0]const u8 = try std.fmt.allocPrintSentinel(ar, "{s}*", .{a.base}, 0);
    const page_js = try shim(e, ar, a, v, true);
    addScript(v.ucm, page_js, true, true, null, &.{own.ptr}, &.{});
    if (v.kind != .tab) return;
    // Its content scripts, and the API they use, in its world.
    try link(v, a, false);
    addScript(v.ucm, try shim(e, ar, a, v, false), true, true, a.world.ptr, &.{}, &.{});
    for (a.filters.items) |f| c.webkit_user_content_manager_add_filter(v.ucm, f);
    for (a.manifest.content_scripts) |cs| try addContentScript(v, a, ar, cs);
    for ([_]*const Area{ &a.scripts, &a.session_scripts }) |area| for (area.map.values()) |json| {
        const cs = registeredScript(ar, a, json) catch continue;
        try addContentScript(v, a, ar, cs);
    };
}

fn addContentScript(v: *View, a: *AddOn, ar: Allocator, cs: ContentScript) !void {
    var allow: std.ArrayList([:0]const u8) = .empty;
    var block: std.ArrayList([:0]const u8) = .empty;
    for (cs.matches) |m| if (match_pattern.Pattern.parse(m)) |p| try p.webkitForms(ar, &allow) else |_| {};
    for (cs.exclude_matches) |m| if (match_pattern.Pattern.parse(m)) |p| try p.webkitForms(ar, &block) else |_| {};
    if (allow.items.len == 0) return;
    const allow_c = try cList(ar, allow.items);
    const block_c = try cList(ar, block.items);
    for (cs.css) |f| {
        const src = a.file(f) orelse continue;
        const sheet = c.webkit_user_style_sheet_new(src.ptr, if (cs.all_frames) c.WEBKIT_USER_CONTENT_INJECT_ALL_FRAMES else c.WEBKIT_USER_CONTENT_INJECT_TOP_FRAME, c.WEBKIT_USER_STYLE_LEVEL_USER, allow_c.ptr, block_c.ptr);
        c.webkit_user_content_manager_add_style_sheet(v.ucm, sheet);
        c.webkit_user_style_sheet_unref(sheet);
    }
    for (cs.js) |f| {
        const src = (if (cs.main_world) a.file(f) else a.contentScript(f)) orelse {
            log("[{s}] content script {s} is missing", .{ a.name, f });
            continue;
        };
        addScriptC(v.ucm, src, cs.all_frames, cs.run_at == .document_start, if (cs.main_world) null else a.world.ptr, allow_c, block_c);
    }
}

/// A script add-on `a` registered, from its JSON, running only where
/// `a` has host permission: each pattern it gave that a host permission
/// covers, and each host permission inside one it gave.
fn registeredScript(ar: Allocator, a: *const AddOn, json: []const u8) !ContentScript {
    const o = (try std.json.parseFromSliceLeaky(Value, ar, json, .{})).object;
    var matches: std.ArrayList([]const u8) = .empty;
    for (try stringsOf(ar, field(o, "matches"))) |m| {
        const p = match_pattern.Pattern.parse(m) catch continue;
        var covered = false;
        for (a.manifest.hosts) |h| covered = covered or p.within(h);
        if (covered) {
            try matches.append(ar, m);
        } else for (a.manifest.hosts, a.manifest.host_strings) |h, hs| if (h.within(p)) try matches.append(ar, hs);
    }
    return .{
        .matches = matches.items,
        .exclude_matches = try stringsOf(ar, field(o, "excludeMatches")),
        .js = try stringsOf(ar, field(o, "js")),
        .css = try stringsOf(ar, field(o, "css")),
        .run_at = std.meta.stringToEnum(manifest_mod.RunAt, fieldStr(o, "runAt") orelse "") orelse .document_idle,
        .all_frames = fieldBool(o, "allFrames") orelse false,
        .main_world = std.mem.eql(u8, fieldStr(o, "world") orelse "", "MAIN"),
    };
}

/// The strings of the JSON list `v`; none when it is not one.
fn stringsOf(ar: Allocator, v: Value) ![]const []const u8 {
    if (v != .array) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (v.array.items) |s| if (s == .string) try out.append(ar, s.string);
    return out.items;
}

fn cList(ar: Allocator, items: []const [:0]const u8) ![:null]?[*:0]const u8 {
    const arr = try ar.allocSentinel(?[*:0]const u8, items.len, null);
    for (items, 0..) |s, i| arr[i] = s.ptr;
    return arr;
}

fn addScript(ucm: *c.WebKitUserContentManager, src: [:0]const u8, all_frames: bool, at_start: bool, world: ?[*:0]const u8, allow: []const [*:0]const u8, block: []const [*:0]const u8) void {
    var a_buf: [8:null]?[*:0]const u8 = @splat(null);
    var b_buf: [8:null]?[*:0]const u8 = @splat(null);
    for (allow, 0..) |s, i| a_buf[i] = s;
    for (block, 0..) |s, i| b_buf[i] = s;
    addScriptC(ucm, src, all_frames, at_start, world, if (allow.len > 0) a_buf[0..allow.len :null] else null, if (block.len > 0) b_buf[0..block.len :null] else null);
}

fn addScriptC(ucm: *c.WebKitUserContentManager, src: [:0]const u8, all_frames: bool, at_start: bool, world: ?[*:0]const u8, allow: ?[:null]?[*:0]const u8, block: ?[:null]?[*:0]const u8) void {
    const frames: c_uint = if (all_frames) c.WEBKIT_USER_CONTENT_INJECT_ALL_FRAMES else c.WEBKIT_USER_CONTENT_INJECT_TOP_FRAME;
    const time: c_uint = if (at_start) c.WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_START else c.WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_END;
    const al: ?[*]const ?[*:0]const u8 = if (allow) |x| (if (x.len > 0) x.ptr else null) else null;
    const bl: ?[*]const ?[*:0]const u8 = if (block) |x| (if (x.len > 0) x.ptr else null) else null;
    const s = if (world) |w|
        c.webkit_user_script_new_for_world(src.ptr, frames, time, w, @ptrCast(al), @ptrCast(bl))
    else
        c.webkit_user_script_new(src.ptr, frames, time, @ptrCast(al), @ptrCast(bl));
    c.webkit_user_content_manager_add_script(ucm, s);
    c.webkit_user_script_unref(s);
}

/// The source of addon_api.js set up for add-on `a` in view `v`: for
/// its pages (`page`) or its content scripts.
fn shim(e: *Engine, ar: Allocator, a: *AddOn, v: *const View, page: bool) ![:0]const u8 {
    var out: std.Io.Writer.Allocating = .init(ar);
    const w = &out.writer;
    try w.writeAll(api_js);
    try w.writeAll("({\"id\":");
    try jstr(w, a.id);
    try w.writeAll(",\"base\":");
    try jstr(w, a.base);
    try w.print(",\"kind\":\"{s}\",\"handler\":", .{if (page) "page" else "content"});
    try jstr(w, if (page) a.page_handler else a.content_handler);
    try w.writeAll(",\"token\":");
    try jstr(w, if (page) &a.token else "");
    try w.writeAll(",\"manifest\":");
    try w.writeAll(a.manifest_json);
    try w.writeAll(",\"lang\":");
    try jstr(w, e.lang);
    var nb: [96]u8 = undefined;
    try w.writeAll(",\"name\":");
    try jstr(w, viewName(&nb, a, v));
    try w.print(",\"bgName\":\"{s}\"", .{if (a.manifest.background_page != null or a.manifest.background_scripts.len > 0) bgName(&nb, a) else ""});
    try w.print(",\"view\":\"{s}\",\"background\":{},\"mv3\":{},\"perms\":[", .{ v.kindName(), v.kind == .background, a.manifest.manifest_version == 3 });
    for (a.manifest.permissions, 0..) |p, i| {
        if (i > 0) try w.writeByte(',');
        try jstr(w, p);
    }
    try w.writeAll("],\"messages\":{");
    var it = a.messages.map.iterator();
    var first = true;
    while (it.next()) |m| {
        if (!first) try w.writeByte(',');
        first = false;
        try jstr(w, m.key_ptr.*);
        try w.writeAll(":{\"message\":");
        try jstr(w, m.value_ptr.message);
        try w.writeAll(",\"placeholders\":{");
        for (m.value_ptr.placeholders, 0..) |p, i| {
            if (i > 0) try w.writeByte(',');
            try jstr(w, p.name);
            try w.writeByte(':');
            try jstr(w, p.content);
        }
        try w.writeAll("}}");
    }
    try w.writeAll("}});\n");
    try w.writeByte(0);
    const s = out.written();
    return s[0 .. s.len - 1 :0];
}

fn jstr(w: *std.Io.Writer, s: []const u8) !void {
    try std.json.Stringify.encodeJsonString(s, .{}, w);
}

/// The name of view `v`'s window, when it shows a page of add-on `a`.
fn viewName(buf: *[96]u8, a: *const AddOn, v: *const View) []const u8 {
    if (v.kind == .background) return bgName(buf, a);
    return std.fmt.bufPrint(buf, "waystep-view-{s}-{d}", .{ a.key, v.id }) catch "";
}

fn bgName(buf: *[96]u8, a: *const AddOn) []const u8 {
    return std.fmt.bufPrint(buf, "waystep-view-{s}-background", .{a.key}) catch "";
}

/// The view the background page of add-on `a` opened as window `name`.
fn openedView(e: *const Engine, a: *const AddOn, name: []const u8) ?*View {
    for (e.views.items) |v| if (v.opener == a) {
        var nb: [96]u8 = undefined;
        if (std.mem.eql(u8, viewName(&nb, a, v), name)) return v;
    };
    return null;
}

/// The add-on's own pages open now, as extension.getViews lists them:
/// [{n: window name, t: type, tab: tabId}].
fn writeViews(w: *std.Io.Writer, e: *const Engine, a: *const AddOn) !void {
    try w.writeByte('[');
    var first = true;
    for (e.frames.items) |f| {
        if (f.addon != a or !f.page or !f.top) continue;
        if (!first) try w.writeByte(',');
        first = false;
        var nb: [96]u8 = undefined;
        try w.writeAll("{\"n\":");
        try jstr(w, viewName(&nb, a, f.view));
        try w.print(",\"t\":\"{s}\",\"tab\":{d}}}", .{ f.view.kindName(), if (f.tab()) |t| t.id else -1 });
    }
    try w.writeByte(']');
}

/// Tells the add-on's pages which of its pages are open.
fn tellViews(e: *Engine, a: *const AddOn) void {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    out.writer.writeAll("{\"t\":\"views\",\"list\":") catch return;
    writeViews(&out.writer, e, a) catch return;
    out.writer.writeByte('}') catch return;
    for (e.frames.items) |f| if (f.addon == a and f.page and f.top) push(f, out.written());
}

// ---- the bridge ----

/// A frame where an add-on's script runs, in one world: its pages' or
/// its content scripts'. Known from the script's first call, "hello",
/// until its page goes.
const Frame = struct {
    view: *View,
    /// The view whose handler its calls come through: a page the
    /// background page opened has the background's (see `Opening`).
    via: *View,
    addon: *AddOn,
    page: bool,
    /// The script's name for itself.
    key: []u8,
    top: bool,
    /// frameId: 0 for the top frame.
    id: i32,
    /// parentFrameId: -1 for the top frame.
    parent: i32 = -1,
    url: []u8,
    /// Its origin, which an about:blank or sandboxed frame's URL does not
    /// tell: "null" when opaque.
    origin: []u8,
    /// The view's load it came in.
    seq: u64,
    /// Its "poll" call, held until there are events to answer it with.
    poll: ?*c.WebKitScriptMessageReply = null,
    /// Events not yet sent, as JSON joined by commas.
    queue: std.ArrayList(u8) = .empty,

    /// Its tab: a content script's, or the one an overlay shows over.
    fn tab(f: *const Frame) ?*Tab {
        return switch (f.view.kind) {
            .tab => |t| t,
            .overlay => f.view.over,
            else => null,
        };
    }
};

/// A call waiting for answers from other frames: a message's reply or a
/// script's result.
const Pending = struct {
    id: u32,
    addon: *AddOn,
    reply: *c.WebKitScriptMessageReply,
    waiting: std.ArrayList(*Frame) = .empty,
    /// exec_scripting results are { frameId, result }; css frames
    /// answer once their style sheet is in or out.
    kind: enum { message, exec, exec_scripting, css },
    /// Results gathered, as a JSON array's elements.
    results: std.ArrayList(u8) = .empty,
    n_results: usize = 0,
};

const Port = struct {
    id: []u8,
    addon: *AddOn,
    name: []u8,
    opener: *Frame,
    /// The frames that took it, and those not yet answered.
    others: std.ArrayList(*Frame) = .empty,
    asked: std.ArrayList(*Frame) = .empty,
    /// The opener's messages from before anyone took it.
    held: std.ArrayList([]u8) = .empty,
    /// The native messaging host it talks to, for runtime.connectNative.
    host: ?*native.Host = null,
};

const Call = struct {
    e: *Engine,
    frame: *Frame,
    addon: *AddOn,
    a: Allocator,
    args: []const Value,
    out: *std.Io.Writer,
    reply: *c.WebKitScriptMessageReply,
    name: []const u8 = "",
    err: []const u8 = "",
    /// The loading tab a call that failed with NotYet waits for.
    tab_wait: ?i32 = null,

    fn fail(cl: *Call, comptime fmt: []const u8, args: anytype) error{Fail} {
        cl.err = std.fmt.allocPrint(cl.a, fmt, args) catch "failed";
        return error.Fail;
    }

    fn arg(cl: *const Call, i: usize) Value {
        return if (i < cl.args.len) cl.args[i] else .null;
    }

    fn str(cl: *Call, i: usize) ![]const u8 {
        const v = cl.arg(i);
        if (v != .string) return cl.fail("argument {d} must be a string", .{i + 1});
        return v.string;
    }

    fn int(cl: *Call, i: usize) !i64 {
        return intOf(cl.arg(i)) orelse cl.fail("argument {d} must be a number", .{i + 1});
    }

    fn obj(cl: *Call, i: usize) !std.json.ObjectMap {
        const v = cl.arg(i);
        if (v == .null) return .{};
        if (v != .object) return cl.fail("argument {d} must be an object", .{i + 1});
        return v.object;
    }

    /// Takes the reply, to answer once the result is known.
    fn later(cl: *Call) *c.WebKitScriptMessageReply {
        return c.webkit_script_message_reply_ref(cl.reply).?;
    }

    /// Tab `t`'s page has no frames the add-on reaches yet: while it
    /// loads, the call waits for them.
    fn noFrames(cl: *Call, t: *Tab) error{ Fail, NotYet } {
        if (c.webkit_web_view_is_loading(t.web_view) != 0 and cl.addon.mayAccess(tabUrl(t), t.id)) {
            cl.tab_wait = t.id;
            return error.NotYet;
        }
        return cl.fail("Missing host permission for the tab, or its page has not loaded", .{});
    }

    fn need(cl: *Call, perm: []const u8) !void {
        if (!cl.addon.has(perm)) return cl.fail("{s} needs the \"{s}\" permission", .{ "this", perm });
    }
};

const Answer = enum { now, later };
const Handler = *const fn (*Call) anyerror!Answer;

fn intOf(v: Value) ?i64 {
    return switch (v) {
        .integer => |n| n,
        .float => |f| if (std.math.isFinite(f) and @abs(f) < 1e15) @intFromFloat(f) else null,
        else => null,
    };
}

fn floatOf(v: Value) ?f64 {
    return switch (v) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        else => null,
    };
}

fn field(o: std.json.ObjectMap, k: []const u8) Value {
    return o.get(k) orelse .null;
}

fn fieldStr(o: std.json.ObjectMap, k: []const u8) ?[]const u8 {
    const v = o.get(k) orelse return null;
    return if (v == .string) v.string else null;
}

fn fieldBool(o: std.json.ObjectMap, k: []const u8) ?bool {
    const v = o.get(k) orelse return null;
    return if (v == .bool) v.bool else null;
}

/// Sends `{"r": json}`, or `{}` for undefined, as the call's answer.
fn answer(e: *Engine, reply: *c.WebKitScriptMessageReply, json: ?[]const u8) void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    if (json) |j| {
        buf.appendSlice(gpa, "{\"r\":") catch {};
        buf.appendSlice(gpa, j) catch {};
        buf.appendSlice(gpa, "}") catch {};
    } else buf.appendSlice(gpa, "{}") catch {};
    buf.append(gpa, 0) catch {};
    const v = c.jsc_value_new_string(e.jsc, @ptrCast(buf.items.ptr));
    defer c.g_object_unref(v);
    c.webkit_script_message_reply_return_value(reply, v);
}

/// Sends an error as the call's answer.
fn reject(e: *Engine, reply: *c.WebKitScriptMessageReply, msg: []const u8) void {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    out.writer.writeAll("{\"e\":") catch {};
    jstr(&out.writer, msg) catch {};
    out.writer.writeAll("}") catch {};
    out.writer.writeByte(0) catch {};
    const v = c.jsc_value_new_string(e.jsc, @ptrCast(out.written().ptr));
    defer c.g_object_unref(v);
    c.webkit_script_message_reply_return_value(reply, v);
}

/// Answers a reply taken with `Call.later`, and lets it go.
fn finish(e: *Engine, reply: *c.WebKitScriptMessageReply, json: ?[]const u8) void {
    answer(e, reply, json);
    c.webkit_script_message_reply_unref(reply);
}

fn finishError(e: *Engine, reply: *c.WebKitScriptMessageReply, msg: []const u8) void {
    reject(e, reply, msg);
    c.webkit_script_message_reply_unref(reply);
}

/// What content scripts may call; everything else is for the add-on's
/// own pages.
const content_calls = [_][]const u8{
    "hello",                   "poll",                   "bye",                   "log",                           "missing",
    "unsupported",             "unsupported-listener",   "runtime.sendMessage",   "runtime.connect",               "runtime.reply",
    "port.post",               "port.disconnect",        "port.accept",           "exec.result",                   "storage.local.get",
    "storage.local.set",       "storage.local.remove",   "storage.local.clear",   "storage.local.getBytesInUse",   "storage.sync.get",
    "storage.sync.set",        "storage.sync.remove",    "storage.sync.clear",    "storage.sync.getBytesInUse",    "storage.session.get",
    "storage.session.set",     "storage.session.remove", "storage.session.clear", "storage.session.getBytesInUse", "storage.managed.get",
    "i18n.getAcceptLanguages", "i18n.detectLanguage",    "nav",                   "overlay",                       "overlay.focus",
};

fn contentMay(name: []const u8) bool {
    for (content_calls) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

fn onScriptMessage(_: *c.WebKitUserContentManager, value: *c.JSCValue, reply: *c.WebKitScriptMessageReply, l: *Link) callconv(.c) c.gboolean {
    const e = l.view.e;
    const raw = c.jsc_value_to_string(value) orelse {
        reject(e, reply, "malformed call");
        return 1;
    };
    defer c.g_free(raw);
    handle(e, l, std.mem.span(raw), reply);
    return 1;
}

/// A call waiting for a loading tab's frames, run again once the tab's
/// top frame is known, or failed after a while.
const Waiting = struct {
    e: *Engine,
    addon: *AddOn,
    /// The calling frame, by its key and the view its calls come through.
    key: []u8,
    via: *View,
    page: bool,
    tab: i32,
    raw: []u8,
    reply: *c.WebKitScriptMessageReply,
    timer: c_uint = 0,
};

fn waitForTab(e: *Engine, f: *Frame, tab: i32, raw: []const u8, reply: *c.WebKitScriptMessageReply) void {
    const w = gpa.create(Waiting) catch return reject(e, reply, "OutOfMemory");
    w.* = .{ .e = e, .addon = f.addon, .key = gpa.dupe(u8, f.key) catch {
        gpa.destroy(w);
        return reject(e, reply, "OutOfMemory");
    }, .via = f.via, .page = f.page, .tab = tab, .raw = gpa.dupe(u8, raw) catch {
        gpa.free(w.key);
        gpa.destroy(w);
        return reject(e, reply, "OutOfMemory");
    }, .reply = c.webkit_script_message_reply_ref(reply).? };
    e.waiting.append(gpa, w) catch {
        freeWaiting(w);
        return reject(e, reply, "OutOfMemory");
    };
    w.timer = c.g_timeout_add_seconds(10, &onWaitTimeout, w);
}

fn freeWaiting(w: *Waiting) void {
    c.webkit_script_message_reply_unref(w.reply);
    gpa.free(w.key);
    gpa.free(w.raw);
    gpa.destroy(w);
}

fn dropWaiting(w: *Waiting) void {
    const e = w.e;
    for (e.waiting.items, 0..) |x, i| if (x == w) {
        _ = e.waiting.orderedRemove(i);
        break;
    };
    if (w.timer != 0) _ = c.g_source_remove(w.timer);
    w.timer = 0;
}

fn onWaitTimeout(data: ?*anyopaque) callconv(.c) c.gboolean {
    const w: *Waiting = @ptrCast(@alignCast(data));
    w.timer = 0;
    dropWaiting(w);
    reject(w.e, w.reply, "Missing host permission for the tab, or its page has not loaded");
    freeWaiting(w);
    return 0;
}

/// Tab `id`'s top frame is known: the calls waiting for it run again,
/// once the frame's hello is answered.
fn wakeWaiting(e: *Engine, id: i32) void {
    for (e.waiting.items) |w| if (w.tab == id) {
        if (w.timer != 0) _ = c.g_source_remove(w.timer);
        w.timer = c.g_idle_add(&onWake, w);
    };
}

fn onWake(data: ?*anyopaque) callconv(.c) c.gboolean {
    const w: *Waiting = @ptrCast(@alignCast(data));
    const e = w.e;
    w.timer = 0;
    dropWaiting(w);
    defer freeWaiting(w);
    // The calling frame, and the handler it calls through, if still there.
    for (e.frames.items) |f| if (f.addon == w.addon and f.via == w.via and f.page == w.page and std.mem.eql(u8, f.key, w.key)) {
        for (w.via.links.items) |l| if (l.addon == w.addon and l.page == w.page) {
            handle(e, l, w.raw, w.reply);
            return 0;
        };
    };
    reject(e, w.reply, "The calling page went away");
    return 0;
}

/// The engine let `a` go: its waiting calls fail.
fn dropWaitingOf(e: *Engine, a: *AddOn) void {
    var i: usize = e.waiting.items.len;
    while (i > 0) {
        i -= 1;
        const w = e.waiting.items[i];
        if (w.addon != a) continue;
        dropWaiting(w);
        reject(e, w.reply, "The add-on stopped");
        freeWaiting(w);
    }
}

/// Runs call `raw` that came through `l`, answering `reply`.
fn handle(e: *Engine, l: *Link, raw: []const u8, reply: *c.WebKitScriptMessageReply) void {
    handleCall(e, l, raw, reply) catch {};
}

fn handleCall(e: *Engine, l: *Link, raw: []const u8, reply: *c.WebKitScriptMessageReply) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const ar = arena.allocator();
    const msg = std.json.parseFromSliceLeaky(Value, ar, raw, .{}) catch {
        reject(e, reply, "malformed call");
        return;
    };
    if (msg != .object) {
        reject(e, reply, "malformed call");
        return;
    }
    const k = fieldStr(msg.object, "k") orelse "";
    const fkey = fieldStr(msg.object, "f") orelse "";
    const name = fieldStr(msg.object, "n") orelse "";
    const args_v = field(msg.object, "a");
    const args: []const Value = if (args_v == .array) args_v.array.items else &.{};
    const a = l.addon;
    // A page's call carries the secret only the add-on's page script
    // has, so a web page in the same world cannot make one.
    if (l.page and !std.mem.eql(u8, k, &a.token)) {
        reject(e, reply, "denied");
        return;
    }
    if (!a.enabled) {
        reject(e, reply, "the add-on is disabled");
        return;
    }
    if (!l.page and !contentMay(name)) {
        reject(e, reply, "not available to content scripts");
        return;
    }
    if (fkey.len == 0 or fkey.len > 64) {
        reject(e, reply, "malformed call");
        return;
    }
    var want: ?*View = null;
    if (std.mem.eql(u8, name, "hello") and !l.page and findFrame(e, l, fkey) == null and hosts(e, l.view)) {
        const top = args.len > 1 and args[1] == .bool and args[1].bool;
        if (top) {
            startResolve(e, l, fkey, args, reply) catch |err| reject(e, reply, @errorName(err));
            return;
        }
        // Its top's frame, else the one tab from its top's origin.
        if (args.len > 4 and args[4] == .string and args[4].string.len > 0) {
            for (e.frames.items) |f| if (f.via == l.view and f.addon == l.addon and !f.page and f.top and std.mem.eql(u8, f.key, args[4].string)) {
                want = f.view;
            };
        }
        if (want == null and args.len > 3 and args[3] == .string) want = byOrigin(e, l.view, args[3].string);
    }
    const frame = if (std.mem.eql(u8, name, "hello"))
        hello(e, l, fkey, args, want) catch |err| {
            reject(e, reply, @errorName(err));
            return;
        }
    else
        findFrame(e, l, fkey) orelse {
            reject(e, reply, "unknown frame");
            return;
        };
    const h = handlers.get(name) orelse {
        a.logOnce("calls browser.{s}, which is not supported", name);
        reject(e, reply, "not supported");
        return;
    };
    var out: std.Io.Writer.Allocating = .init(ar);
    var cl: Call = .{ .e = e, .frame = frame, .addon = a, .a = ar, .args = args, .out = &out.writer, .reply = reply, .name = name };
    const ans = h(&cl) catch |err| {
        // A loading tab's frames are not known yet: the call waits.
        if (err == error.NotYet) return waitForTab(e, cl.frame, cl.tab_wait.?, raw, reply);
        reject(e, reply, if (err == error.Fail) cl.err else @errorName(err));
        return;
    };
    if (ans == .now) answer(e, reply, if (out.written().len > 0) out.written() else null);
    return;
}

/// Whether pages opened from `v`'s run on its content manager.
fn hosts(e: *const Engine, v: *const View) bool {
    for (e.views.items) |x| if (x.host == v) return true;
    return false;
}

/// Of `host` and the tabs on its content manager, the one whose page
/// is from `origin`, when only one is.
fn byOrigin(e: *const Engine, host: *View, origin: []const u8) ?*View {
    var found: ?*View = null;
    for (e.views.items) |x| {
        if (x != host and x.host != host) continue;
        const u = cText(c.webkit_web_view_get_uri(x.wv));
        if (!std.mem.startsWith(u8, u, origin) or (u.len > origin.len and u[origin.len] != '/')) continue;
        if (found != null) return null;
        found = x;
    }
    return found;
}

/// A content script's top frame said hello through a content manager
/// several tabs run on: each tab's top frame is asked, in the add-on's
/// world, for the frame's key, and the one that has it is the frame's.
/// Its calls wait for the answer to hello.
const Resolve = struct {
    e: *Engine,
    via: *View,
    addon: *AddOn,
    key: []u8,
    url: []u8,
    reply: *c.WebKitScriptMessageReply,
    waiting: usize = 0,
    found: ?*View = null,
    /// Its view or add-on went.
    dead: bool = false,
};

fn startResolve(e: *Engine, l: *Link, key: []const u8, args: []const Value, reply: *c.WebKitScriptMessageReply) !void {
    const url = if (args.len > 0 and args[0] == .string) args[0].string else return error.BadArgument;
    const r = try gpa.create(Resolve);
    errdefer gpa.destroy(r);
    r.* = .{ .e = e, .via = l.view, .addon = l.addon, .key = try gpa.dupe(u8, key), .url = undefined, .reply = undefined };
    errdefer gpa.free(r.key);
    r.url = try gpa.dupe(u8, url);
    errdefer gpa.free(r.url);
    try e.resolves.append(gpa, r);
    r.reply = c.webkit_script_message_reply_ref(reply).?;
    const js = "window.__waystepFrame";
    for (e.views.items) |x| {
        if (x != l.view and x.host != l.view) continue;
        r.waiting += 1;
        c.webkit_web_view_evaluate_javascript(x.wv, js, js.len, l.addon.world.ptr, null, null, &onResolveAnswer, r);
    }
}

fn onResolveAnswer(src: ?*c.GObject, res: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
    const r: *Resolve = @ptrCast(@alignCast(data));
    const wv: *c.WebKitWebView = @ptrCast(src);
    if (c.webkit_web_view_evaluate_javascript_finish(wv, res, null)) |val| {
        defer c.g_object_unref(val);
        if (c.jsc_value_is_string(val) != 0) {
            const s = c.jsc_value_to_string(val);
            defer c.g_free(s);
            if (std.mem.eql(u8, std.mem.span(s), r.key)) r.found = viewOf(r.e, wv);
        }
    }
    r.waiting -= 1;
    if (r.waiting == 0) finishResolve(r);
}

fn finishResolve(r: *Resolve) void {
    const e = r.e;
    defer {
        gpa.free(r.key);
        gpa.free(r.url);
        gpa.destroy(r);
    }
    for (e.resolves.items, 0..) |x, i| if (x == r) {
        _ = e.resolves.orderedRemove(i);
        break;
    };
    const l = if (r.dead) null else for (r.via.links.items) |x| {
        if (x.addon == r.addon and !x.page) break x;
    } else null;
    const ln = l orelse return finishError(e, r.reply, "the page went");
    const args = [_]Value{ .{ .string = r.url }, .{ .bool = true } };
    _ = hello(e, ln, r.key, &args, r.found orelse r.via) catch |err| return finishError(e, r.reply, @errorName(err));
    finish(e, r.reply, null);
}

fn findFrame(e: *const Engine, l: *const Link, key: []const u8) ?*Frame {
    for (e.frames.items) |f| if (f.via == l.view and f.addon == l.addon and f.page == l.page and std.mem.eql(u8, f.key, key)) return f;
    return null;
}

fn hello(e: *Engine, l: *Link, key: []const u8, args: []const Value, want: ?*View) !*Frame {
    const url = if (args.len > 0 and args[0] == .string) args[0].string else return error.BadArgument;
    const top = args.len > 1 and args[1] == .bool and args[1].bool;
    if (l.page and !std.mem.startsWith(u8, url, l.addon.base)) return error.denied;
    // An add-on page's is the add-on's, as its URL was checked to be.
    const origin = if (l.page)
        l.addon.base[0 .. l.addon.base.len - 1]
    else if (args.len > 6 and args[6] == .string) args[6].string else "null";
    // A page the background page opened names its window's view.
    const v = want orelse if (l.page and l.view.kind == .background and args.len > 2 and args[2] == .string)
        openedView(e, l.addon, args[2].string) orelse l.view
    else
        l.view;
    if (findFrame(e, l, key)) |f| {
        const u = try gpa.dupe(u8, url);
        errdefer gpa.free(u);
        const o = try gpa.dupe(u8, origin);
        gpa.free(f.url);
        gpa.free(f.origin);
        f.url = u;
        f.origin = o;
        f.seq = v.seq;
        return f;
    }
    const f = try gpa.create(Frame);
    errdefer gpa.destroy(f);
    f.* = .{
        .view = v,
        .via = l.view,
        .addon = l.addon,
        .page = l.page,
        .key = try gpa.dupe(u8, key),
        .top = top,
        // An overlay's page is a frame within its tab's, numbered as
        // that tab's frames are.
        .id = if (v.kind == .overlay and v.over != null and v.over.?.view != null) blk: {
            const tv = v.over.?.view.?;
            tv.next_frame += 1;
            break :blk tv.next_frame - 1;
        } else if (top) 0 else blk: {
            v.next_frame += 1;
            break :blk v.next_frame - 1;
        },
        .url = try gpa.dupe(u8, url),
        .origin = try gpa.dupe(u8, origin),
        .seq = v.seq,
    };
    // A content script's frame within a page names its parent's key.
    if (!l.page and !top) {
        f.parent = 0;
        if (args.len > 5 and args[5] == .string and args[5].string.len > 0) {
            for (e.frames.items) |x| if (x.view == v and x.addon == l.addon and !x.page and std.mem.eql(u8, x.key, args[5].string)) {
                f.parent = x.id;
            };
        }
    }
    if (v.kind == .overlay) f.parent = 0;
    try e.frames.append(gpa, f);
    if (!l.page and top) if (f.tab()) |t| wakeWaiting(e, t.id);
    if (!l.page and !top) subframeNav(e, f, &.{ "webNavigation.onBeforeNavigate", "webNavigation.onCommitted" });
    // The background page's first events.
    const a = l.addon;
    if (l.page and top) tellViews(e, a);
    if (l.page and top and v.kind == .background) {
        if (a.install_reason) |reason| {
            var buf: [256]u8 = undefined;
            const info = if (a.previous_version) |pv|
                std.fmt.bufPrint(&buf, "{{\"reason\":\"{s}\",\"previousVersion\":\"{s}\",\"temporary\":false}}", .{ reason, pv }) catch "{}"
            else
                std.fmt.bufPrint(&buf, "{{\"reason\":\"{s}\",\"temporary\":false}}", .{reason}) catch "{}";
            pushEvent(f, "runtime.onInstalled", &.{info});
            a.install_reason = null;
            e.saveList();
        }
        if (a.pending_startup) {
            a.pending_startup = false;
            pushEvent(f, "runtime.onStartup", &.{});
        }
    }
    return f;
}

/// Queues `json`, one event, for frame `f`, sending it at once when the
/// frame waits.
fn push(f: *Frame, json: []const u8) void {
    if (f.queue.items.len > 0) f.queue.append(gpa, ',') catch return;
    f.queue.appendSlice(gpa, json) catch return;
    if (f.poll != null) flushFrame(f);
}

fn flushFrame(f: *Frame) void {
    const r = f.poll orelse return;
    f.poll = null;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    buf.append(gpa, '[') catch {};
    buf.appendSlice(gpa, f.queue.items) catch {};
    buf.append(gpa, ']') catch {};
    f.queue.clearRetainingCapacity();
    finish(f.view.e, r, buf.items);
}

/// Event `name` with `args` (each JSON) for frame `f`.
fn pushEvent(f: *Frame, name: []const u8, args: []const []const u8) void {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    w.writeAll("{\"t\":\"event\",\"n\":") catch return;
    jstr(w, name) catch return;
    w.writeAll(",\"a\":[") catch return;
    for (args, 0..) |x, i| {
        if (i > 0) w.writeByte(',') catch return;
        w.writeAll(x) catch return;
    }
    w.writeAll("]}") catch return;
    push(f, out.written());
}

pub const Audience = enum { pages, all };

/// Event `name` for add-on `a`'s pages, or for its content scripts too.
pub fn emit(e: *Engine, a: *const AddOn, name: []const u8, args: []const []const u8, who: Audience) void {
    for (e.frames.items) |f| {
        if (f.addon != a or (who == .pages and !f.page)) continue;
        pushEvent(f, name, args);
    }
}

/// Event `name` for every running add-on's pages.
fn emitAll(e: *Engine, name: []const u8, args: []const []const u8) void {
    for (e.addons.items) |a| if (a.enabled) emit(e, a, name, args, .pages);
}

/// Forgets frame `f`: the calls waiting on it go on without it and its
/// ports close.
fn removeFrame(e: *Engine, f: *Frame) void {
    for (e.frames.items, 0..) |x, i| if (x == f) {
        _ = e.frames.orderedRemove(i);
        break;
    };
    if (f.poll) |r| {
        f.poll = null;
        finishError(e, r, "gone");
    }
    var i: usize = e.pendings.items.len;
    while (i > 0) {
        i -= 1;
        if (i >= e.pendings.items.len) continue;
        const p = e.pendings.items[i];
        for (p.waiting.items, 0..) |w, j| if (w == f) {
            _ = p.waiting.orderedRemove(j);
            if (p.waiting.items.len == 0) settle(e, p);
            break;
        };
    }
    i = e.ports.items.len;
    while (i > 0) {
        i -= 1;
        if (i >= e.ports.items.len) continue;
        const p = e.ports.items[i];
        if (p.opener == f) {
            closePort(e, p, f, null);
            continue;
        }
        portLeave(e, p, f);
    }
    if (f.page and f.top and f.addon.running) tellViews(e, f.addon);
    for (e.overlays.items) |o| if (o.frame == f) {
        o.frame = null;
        // Its tab may be going too.
        o.view.over = null;
        if (o.view.page) |pg| e.app.platform.hideOverlay(pg);
        if (e.overlay_reap == 0) e.overlay_reap = c.g_idle_add(&reapOverlays, e);
    };
    f.queue.deinit(gpa);
    gpa.free(f.key);
    gpa.free(f.url);
    gpa.free(f.origin);
    gpa.destroy(f);
}

/// Forgets view `v`'s frames, or those from before load `before`.
fn dropFrames(e: *Engine, v: *const View, before: ?u64) void {
    var i: usize = e.frames.items.len;
    while (i > 0) {
        i -= 1;
        if (i >= e.frames.items.len) continue;
        const f = e.frames.items[i];
        if (f.view != v) continue;
        if (before) |b| if (f.seq >= b) continue;
        removeFrame(e, f);
    }
}

/// Every frame has answered `p`, or gone.
fn settle(e: *Engine, p: *Pending) void {
    for (e.pendings.items, 0..) |x, i| if (x == p) {
        _ = e.pendings.orderedRemove(i);
        break;
    };
    switch (p.kind) {
        .message => finish(e, p.reply, null),
        .exec, .exec_scripting => {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(gpa);
            out.append(gpa, '[') catch {};
            out.appendSlice(gpa, p.results.items) catch {};
            out.append(gpa, ']') catch {};
            finish(e, p.reply, out.items);
        },
        .css => finish(e, p.reply, null),
    }
    p.waiting.deinit(gpa);
    p.results.deinit(gpa);
    gpa.destroy(p);
}

fn newPending(e: *Engine, cl: *Call, kind: @FieldType(Pending, "kind"), targets: []const *Frame) !*Pending {
    const p = try gpa.create(Pending);
    errdefer gpa.destroy(p);
    e.serial +%= 1;
    p.* = .{ .id = e.serial, .addon = cl.addon, .reply = undefined, .kind = kind };
    try p.waiting.appendSlice(gpa, targets);
    try e.pendings.append(gpa, p);
    p.reply = cl.later();
    return p;
}

fn findPending(e: *const Engine, id: i64, a: *const AddOn) ?*Pending {
    for (e.pendings.items) |p| if (p.id == id and p.addon == a) return p;
    return null;
}

/// The `sender` a listener is given for a call from frame `f`.
fn writeSender(e: *Engine, w: *std.Io.Writer, f: *const Frame) !void {
    try w.writeAll("{\"id\":");
    try jstr(w, f.addon.id);
    try w.writeAll(",\"url\":");
    try jstr(w, f.url);
    try w.writeAll(",\"origin\":");
    try jstr(w, f.origin);
    try w.print(",\"envType\":\"{s}\"", .{if (f.page) "addon_child" else "content_child"});
    if (f.tab()) |t| {
        try w.print(",\"frameId\":{d},\"tab\":", .{f.id});
        try writeTab(e, w, t, f.addon);
    }
    try w.writeByte('}');
}

// ---- messages ----

fn rtSendMessage(cl: *Call) !Answer {
    const e = cl.e;
    if (cl.arg(0) == .string) {
        cl.addon.logOnce("sends a message to another add-on ({s}), which is not supported", cl.arg(0).string);
        return cl.fail("Could not establish connection. Receiving end does not exist.", .{});
    }
    var targets: std.ArrayList(*Frame) = .empty;
    for (e.frames.items) |f| if (f.addon == cl.addon and f.page and f != cl.frame) try targets.append(cl.a, f);
    if (targets.items.len == 0) return cl.fail("Could not establish connection. Receiving end does not exist.", .{});
    return sendTo(cl, targets.items, cl.arg(1));
}

/// Sends message `m` to `targets`, answering with the first reply.
fn sendTo(cl: *Call, targets: []const *Frame, m: Value) !Answer {
    const e = cl.e;
    var out: std.Io.Writer.Allocating = .init(cl.a);
    const w = &out.writer;
    const p = try newPending(e, cl, .message, targets);
    try w.print("{{\"t\":\"message\",\"id\":{d},\"m\":", .{p.id});
    try std.json.Stringify.value(m, .{}, w);
    try w.writeAll(",\"s\":");
    try writeSender(e, w, cl.frame);
    try w.writeByte('}');
    for (targets) |f| push(f, out.written());
    return .later;
}

/// A listener's answer to a message: [id, true, response], [id, false]
/// for none, or [id, "error", message].
fn rtReply(cl: *Call) !Answer {
    const e = cl.e;
    const p = findPending(e, try cl.int(0), cl.addon) orelse return .now;
    if (p.kind != .message) return .now;
    const idx = std.mem.indexOfScalar(*Frame, p.waiting.items, cl.frame) orelse return .now;
    const kind = cl.arg(1);
    if (kind == .bool and !kind.bool) {
        _ = p.waiting.orderedRemove(idx);
        if (p.waiting.items.len == 0) settle(e, p);
        return .now;
    }
    for (e.pendings.items, 0..) |x, i| if (x == p) {
        _ = e.pendings.orderedRemove(i);
        break;
    };
    if (kind == .string) {
        finishError(e, p.reply, if (cl.arg(2) == .string) cl.arg(2).string else "error");
    } else {
        const json = try std.json.Stringify.valueAlloc(cl.a, cl.arg(2), .{});
        finish(e, p.reply, json);
    }
    p.waiting.deinit(gpa);
    p.results.deinit(gpa);
    gpa.destroy(p);
    return .now;
}

fn tabsSendMessage(cl: *Call) !Answer {
    const e = cl.e;
    const t = tabById(e, try cl.int(0)) orelse return cl.fail("Invalid tab ID", .{});
    const opts = try cl.obj(2);
    const frame_id = intOf(field(opts, "frameId"));
    var targets: std.ArrayList(*Frame) = .empty;
    for (e.frames.items) |f| {
        if (f.addon != cl.addon or f.page or f.tab() != t) continue;
        if (frame_id) |id| if (f.id != id) continue;
        try targets.append(cl.a, f);
    }
    if (targets.items.len == 0) return cl.fail("Could not establish connection. Receiving end does not exist.", .{});
    return sendTo(cl, targets.items, cl.arg(1));
}

// ---- ports ----

fn findPort(e: *const Engine, a: *const AddOn, id: []const u8) ?*Port {
    for (e.ports.items) |p| if (p.addon == a and std.mem.eql(u8, p.id, id)) return p;
    return null;
}

fn newPort(e: *Engine, cl: *Call, name: []const u8) !*Port {
    const id = try cl.str(0);
    if (id.len > 100 or findPort(e, cl.addon, id) != null) return cl.fail("bad port", .{});
    const p = try gpa.create(Port);
    errdefer gpa.destroy(p);
    p.* = .{ .id = try gpa.dupe(u8, id), .addon = cl.addon, .name = try gpa.dupe(u8, name), .opener = cl.frame };
    try e.ports.append(gpa, p);
    return p;
}

fn openPort(cl: *Call, targets: []const *Frame) !Answer {
    const e = cl.e;
    const info = try cl.obj(2);
    const name = fieldStr(info, "name") orelse "";
    if (targets.len == 0) return cl.fail("Could not establish connection. Receiving end does not exist.", .{});
    const p = try newPort(e, cl, name);
    try p.asked.appendSlice(gpa, targets);
    var out: std.Io.Writer.Allocating = .init(cl.a);
    const w = &out.writer;
    try w.writeAll("{\"t\":\"connect\",\"port\":");
    try jstr(w, p.id);
    try w.writeAll(",\"name\":");
    try jstr(w, name);
    try w.writeAll(",\"s\":");
    try writeSender(e, w, cl.frame);
    try w.writeByte('}');
    for (targets) |f| push(f, out.written());
    return .now;
}

fn rtConnect(cl: *Call) !Answer {
    if (cl.arg(1) == .string) {
        cl.addon.logOnce("connects to another add-on ({s}), which is not supported", cl.arg(1).string);
        return cl.fail("Could not establish connection. Receiving end does not exist.", .{});
    }
    var targets: std.ArrayList(*Frame) = .empty;
    for (cl.e.frames.items) |f| if (f.addon == cl.addon and f.page and f != cl.frame) try targets.append(cl.a, f);
    return openPort(cl, targets.items);
}

fn tabsConnect(cl: *Call) !Answer {
    const e = cl.e;
    const t = tabById(e, try cl.int(1)) orelse return cl.fail("Invalid tab ID", .{});
    const frame_id = intOf(field(try cl.obj(2), "frameId"));
    var targets: std.ArrayList(*Frame) = .empty;
    for (e.frames.items) |f| {
        if (f.addon != cl.addon or f.page or f.tab() != t) continue;
        if (frame_id) |id| if (f.id != id) continue;
        try targets.append(cl.a, f);
    }
    return openPort(cl, targets.items);
}

fn portAccept(cl: *Call) !Answer {
    const e = cl.e;
    const p = findPort(e, cl.addon, try cl.str(0)) orelse return .now;
    const i = std.mem.indexOfScalar(*Frame, p.asked.items, cl.frame) orelse return .now;
    _ = p.asked.orderedRemove(i);
    if (cl.arg(1) == .bool and cl.arg(1).bool) try p.others.append(gpa, cl.frame);
    if (p.asked.items.len > 0) return .now;
    if (p.others.items.len == 0) {
        closePort(e, p, null, "Could not establish connection. Receiving end does not exist.");
        return .now;
    }
    for (p.held.items) |m| {
        for (p.others.items) |f| push(f, m);
        gpa.free(m);
    }
    p.held.clearRetainingCapacity();
    return .now;
}

fn portPost(cl: *Call) !Answer {
    const e = cl.e;
    const p = findPort(e, cl.addon, try cl.str(0)) orelse return cl.fail("Attempt to postMessage on disconnected port", .{});
    if (p.host) |h| {
        if (cl.frame != p.opener) return .now;
        const json = try std.json.Stringify.valueAlloc(cl.a, cl.arg(1), .{});
        h.send(json) catch return cl.fail("Attempt to postMessage on disconnected port", .{});
        return .now;
    }
    var out: std.Io.Writer.Allocating = .init(cl.a);
    const w = &out.writer;
    try w.writeAll("{\"t\":\"portMessage\",\"port\":");
    try jstr(w, p.id);
    try w.writeAll(",\"m\":");
    try std.json.Stringify.value(cl.arg(1), .{}, w);
    try w.writeByte('}');
    if (cl.frame == p.opener) {
        if (p.asked.items.len > 0) {
            try p.held.append(gpa, try gpa.dupe(u8, out.written()));
        } else for (p.others.items) |f| push(f, out.written());
    } else if (std.mem.indexOfScalar(*Frame, p.others.items, cl.frame) != null) {
        push(p.opener, out.written());
    }
    return .now;
}

fn portDisconnect(cl: *Call) !Answer {
    const e = cl.e;
    const p = findPort(e, cl.addon, try cl.str(0)) orelse return .now;
    if (cl.frame == p.opener) closePort(e, p, cl.frame, null) else portLeave(e, p, cl.frame);
    return .now;
}

/// Frame `f`, which took or was asked to take port `p`, leaves it; the
/// port closes when no one is left at that end.
fn portLeave(e: *Engine, p: *Port, f: *Frame) void {
    var was = false;
    if (std.mem.indexOfScalar(*Frame, p.others.items, f)) |i| {
        _ = p.others.orderedRemove(i);
        was = true;
    }
    if (std.mem.indexOfScalar(*Frame, p.asked.items, f)) |i| {
        _ = p.asked.orderedRemove(i);
        was = true;
    }
    if (was and p.others.items.len == 0 and p.asked.items.len == 0) closePort(e, p, f, null);
}

/// Closes port `p`, telling each end but `from`; the opener hears
/// `err`.
fn closePort(e: *Engine, p: *Port, from: ?*Frame, err: ?[]const u8) void {
    for (e.ports.items, 0..) |x, i| if (x == p) {
        _ = e.ports.orderedRemove(i);
        break;
    };
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    if (p.opener != from) {
        w.writeAll("{\"t\":\"portDisconnect\",\"port\":") catch {};
        jstr(w, p.id) catch {};
        if (err) |m| {
            w.writeAll(",\"error\":") catch {};
            jstr(w, m) catch {};
        }
        w.writeByte('}') catch {};
        push(p.opener, out.written());
    }
    out.clearRetainingCapacity();
    w.writeAll("{\"t\":\"portDisconnect\",\"port\":") catch {};
    jstr(w, p.id) catch {};
    w.writeByte('}') catch {};
    for (p.others.items) |f| if (f != from) push(f, out.written());
    for (p.asked.items) |f| if (f != from) push(f, out.written());
    if (p.host) |h| h.stop();
    for (p.held.items) |m| gpa.free(m);
    p.held.deinit(gpa);
    p.others.deinit(gpa);
    p.asked.deinit(gpa);
    gpa.free(p.id);
    gpa.free(p.name);
    gpa.destroy(p);
}

// ---- native messaging ----

fn startHost(cl: *Call, name: []const u8, ctx: *anyopaque, on_message: *const fn (*anyopaque, []const u8) void, on_exit: *const fn (*anyopaque, ?[]const u8) void) !*native.Host {
    try cl.need("nativeMessaging");
    const found = native.find(gpa, cl.e.home, name, cl.addon.id) catch |err| {
        log("[{s}] native messaging host {s}: {t}", .{ cl.addon.name, name, err });
        return cl.fail("No such native application {s}", .{name});
    };
    defer found.deinit(gpa);
    log("[{s}] starting native messaging host {s}: {s}", .{ cl.addon.name, name, found.program });
    return native.Host.start(found, cl.addon.id, ctx, on_message, on_exit) catch cl.fail("No such native application {s}", .{name});
}

fn rtConnectNative(cl: *Call) !Answer {
    const name = try cl.str(1);
    const p = try newPort(cl.e, cl, name);
    p.host = startHost(cl, name, p, &onHostMessage, &onHostExit) catch |err| {
        closePort(cl.e, p, cl.frame, null);
        return err;
    };
    return .now;
}

fn onHostMessage(ctx: *anyopaque, json: []const u8) void {
    const p: *Port = @ptrCast(@alignCast(ctx));
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    w.writeAll("{\"t\":\"portMessage\",\"port\":") catch return;
    jstr(w, p.id) catch return;
    w.writeAll(",\"m\":") catch return;
    if (!(std.json.validate(gpa, json) catch false)) return;
    w.writeAll(json) catch return;
    w.writeByte('}') catch return;
    push(p.opener, out.written());
}

fn onHostExit(ctx: *anyopaque, why: ?[]const u8) void {
    const p: *Port = @ptrCast(@alignCast(ctx));
    const e = p.addon.e;
    log("[{s}] native messaging host {s} ended{s}{s}", .{ p.addon.name, p.name, if (why != null) ": " else "", why orelse "" });
    closePort(e, p, null, why orelse "Native application tried to send a message of an invalid length.");
}

const OneShot = struct { e: *Engine, reply: *c.WebKitScriptMessageReply, host: ?*native.Host = null, answered: bool = false };

fn rtSendNativeMessage(cl: *Call) !Answer {
    const name = try cl.str(0);
    const json = try std.json.Stringify.valueAlloc(cl.a, cl.arg(1), .{});
    const o = try gpa.create(OneShot);
    o.* = .{ .e = cl.e, .reply = undefined };
    o.host = startHost(cl, name, o, &onOneShotMessage, &onOneShotExit) catch |err| {
        gpa.destroy(o);
        return err;
    };
    o.reply = cl.later();
    o.host.?.send(json) catch {};
    return .later;
}

fn onOneShotMessage(ctx: *anyopaque, json: []const u8) void {
    const o: *OneShot = @ptrCast(@alignCast(ctx));
    if (o.answered) return;
    o.answered = true;
    if (std.json.validate(gpa, json) catch false) finish(o.e, o.reply, json) else finishError(o.e, o.reply, "the native host sent bad JSON");
    // Its first reply is all: it stops, as Firefox stops it.
    o.host.?.stop();
    gpa.destroy(o);
}

fn onOneShotExit(ctx: *anyopaque, _: ?[]const u8) void {
    const o: *OneShot = @ptrCast(@alignCast(ctx));
    if (!o.answered) finishError(o.e, o.reply, "No response from the native messaging host.");
    o.host.?.stop();
    gpa.destroy(o);
}

// ---- the calls every script makes ----

/// A frame's first call: a page of the add-on is told its pages.
fn callHello(cl: *Call) !Answer {
    if (cl.frame.page) try writeViews(cl.out, cl.e, cl.addon);
    return .now;
}

fn callPoll(cl: *Call) !Answer {
    const f = cl.frame;
    if (f.poll) |old| {
        f.poll = null;
        finish(cl.e, old, "[]");
    }
    f.poll = cl.later();
    if (f.queue.items.len > 0) flushFrame(f);
    return .later;
}

fn callBye(cl: *Call) !Answer {
    // Answered first: the frame is freed.
    answer(cl.e, cl.reply, null);
    removeFrame(cl.e, cl.frame);
    return .later;
}

fn callLog(cl: *Call) !Answer {
    const level = if (cl.arg(0) == .string) cl.arg(0).string else "log";
    const text = if (cl.arg(1) == .string) cl.arg(1).string else "";
    log("[{s}] {s} {s}: {s}", .{ cl.addon.name, if (cl.frame.page) cl.frame.view.kindName() else "content", level, text[0..@min(text.len, 4000)] });
    return .now;
}

/// The pop-up's page has a new size (see measure_js).
fn callPopupSize(cl: *Call) !Answer {
    const e = cl.e;
    if (e.popup != cl.frame.view or !cl.frame.top) return .now;
    // It tells each change itself now.
    if (e.popup_timer != 0) _ = c.g_source_remove(e.popup_timer);
    e.popup_timer = 0;
    setPopupSize(e, @intCast(std.math.clamp(try cl.int(0), 0, popup_max[0])), @intCast(std.math.clamp(try cl.int(1), 0, popup_max[1])));
    return .now;
}

fn callMissing(cl: *Call) !Answer {
    cl.addon.logOnce("looks for browser.{s}, which is not there", try cl.str(0));
    return .now;
}

fn callUnsupported(cl: *Call) !Answer {
    const name = try cl.str(0);
    cl.addon.logOnce("calls browser.{s}, which is not supported", name);
    return cl.fail("browser.{s} is not supported", .{name});
}

fn callUnsupportedListener(cl: *Call) !Answer {
    cl.addon.logOnce("listens to browser.{s}, which is not supported: the listener is kept but never called", try cl.str(0));
    return .now;
}

// ---- tabs ----

pub fn tabById(e: *const Engine, id: i64) ?*Tab {
    for (e.app.tabs.items) |t| if (t.id == id) return t;
    return null;
}

fn tabUrl(t: *const Tab) []const u8 {
    const u = t.uri();
    return if (u.len == 0) "about:blank" else u;
}

/// Whether add-on `a` may see tab `t`'s address and title.
fn maySee(a: *const AddOn, t: *const Tab) bool {
    return a.has("tabs") or a.mayAccess(tabUrl(t), t.id);
}

/// Tab `t` as tabs.Tab, as add-on `a` may see it.
fn writeTab(e: *Engine, w: *std.Io.Writer, t: *Tab, a: ?*const AddOn) !void {
    const app = e.app;
    const active = app.tabs.items.len > 0 and app.tab() == t;
    const r = app.platform.rect;
    try w.print("{{\"id\":{d},\"index\":{d},\"windowId\":{d},\"active\":{},\"highlighted\":{},\"selected\":{},\"pinned\":false,\"incognito\":{},\"discarded\":false,\"hidden\":false,\"audible\":false,\"mutedInfo\":{{\"muted\":false}},\"status\":\"{s}\",\"width\":{d},\"height\":{d},\"lastAccessed\":{d}", .{
        t.id,
        app.indexOf(t) orelse 0,
        window_id,
        active,
        active,
        active,
        app.private,
        if (c.webkit_web_view_is_loading(t.web_view) != 0) "loading" else "complete",
        r.w,
        r.h,
        milliNow(),
    });
    if (a == null or maySee(a.?, t)) {
        try w.writeAll(",\"url\":");
        try jstr(w, tabUrl(t));
        try w.writeAll(",\"title\":");
        try jstr(w, t.title());
    }
    try w.writeByte('}');
}

/// Event `name`, [tab], for every add-on.
fn emitTab(e: *Engine, name: []const u8, t: *Tab, _: ?void) void {
    for (e.addons.items) |a| {
        if (!a.enabled) continue;
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        writeTab(e, &out.writer, t, a) catch continue;
        emit(e, a, name, &.{out.written()}, .pages);
    }
}

pub const TabChange = struct { status: ?[]const u8 = null, url: ?[]const u8 = null, title: ?[]const u8 = null };

/// tabs.onUpdated for tab `t`.
pub fn tabUpdated(e: *Engine, t: *Tab, ch: TabChange) void {
    for (e.addons.items) |a| {
        if (!a.enabled) continue;
        var info: std.Io.Writer.Allocating = .init(gpa);
        defer info.deinit();
        const iw = &info.writer;
        const see = maySee(a, t);
        iw.writeByte('{') catch continue;
        var first = true;
        if (ch.status) |s| {
            iw.print("\"status\":\"{s}\"", .{s}) catch continue;
            first = false;
        }
        if (see) {
            if (ch.url) |u| {
                iw.writeAll(if (first) "\"url\":" else ",\"url\":") catch continue;
                jstr(iw, u) catch continue;
                first = false;
            }
            if (ch.title) |ti| {
                iw.writeAll(if (first) "\"title\":" else ",\"title\":") catch continue;
                jstr(iw, ti) catch continue;
                first = false;
            }
        }
        if (first) continue;
        iw.writeByte('}') catch continue;
        var tab: std.Io.Writer.Allocating = .init(gpa);
        defer tab.deinit();
        writeTab(e, &tab.writer, t, a) catch continue;
        var id_buf: [16]u8 = undefined;
        emit(e, a, "tabs.onUpdated", &.{ std.fmt.bufPrint(&id_buf, "{d}", .{t.id}) catch continue, info.written(), tab.written() }, .pages);
    }
}

/// The tab shown changed from `previous`.
pub fn tabActivated(e: *Engine, t: *Tab, previous: ?i32) void {
    var buf: [128]u8 = undefined;
    const info = if (previous) |p|
        std.fmt.bufPrint(&buf, "{{\"tabId\":{d},\"previousTabId\":{d},\"windowId\":{d}}}", .{ t.id, p, window_id }) catch return
    else
        std.fmt.bufPrint(&buf, "{{\"tabId\":{d},\"windowId\":{d}}}", .{ t.id, window_id }) catch return;
    emitAll(e, "tabs.onActivated", &.{info});
    if (e.popup != null) closePopup(e);
}

/// The tab a call means: `id`, or with null the frame's own tab, else
/// the one shown.
fn targetTab(cl: *Call, v: Value) !*Tab {
    if (v == .null) {
        if (cl.frame.tab()) |t| return t;
        return cl.e.app.tab();
    }
    const id = intOf(v) orelse return cl.fail("Invalid tab ID", .{});
    return tabById(cl.e, id) orelse cl.fail("Invalid tab ID: {d}", .{id});
}

/// `u` from an add-on, resolved against its origin when relative.
/// Refuses addresses add-ons may not open.
fn resolveUrl(cl: *Call, u: []const u8) ![:0]u8 {
    if (std.mem.indexOf(u8, u, ":") == null or std.mem.startsWith(u8, u, "/")) {
        return std.fmt.allocPrintSentinel(cl.a, "{s}{s}", .{ cl.addon.base, std.mem.trimStart(u8, u, "/") }, 0);
    }
    for ([_][]const u8{ "javascript:", "data:", "file:", "chrome:", "about:" }) |bad| {
        if (std.ascii.startsWithIgnoreCase(u, bad) and !std.mem.eql(u8, u, "about:blank")) return cl.fail("Illegal URL: {s}", .{u});
    }
    if (std.ascii.startsWithIgnoreCase(u, scheme ++ "://") and !std.mem.startsWith(u8, u, cl.addon.base)) return cl.fail("Illegal URL: {s}", .{u});
    return cl.a.dupeSentinel(u8, u, 0);
}

fn tabsQuery(cl: *Call) !Answer {
    const e = cl.e;
    const q = try cl.obj(0);
    var patterns: std.ArrayList(match_pattern.Pattern) = .empty;
    // The add-on's own pages, as globs, as Firefox takes them.
    var own: std.ArrayList([]const u8) = .empty;
    var strs: std.ArrayList([]const u8) = .empty;
    switch (field(q, "url")) {
        .string => |x| try strs.append(cl.a, x),
        .array => |list| for (list.items) |x| if (x == .string) try strs.append(cl.a, x.string),
        else => {},
    }
    for (strs.items) |x| {
        if (std.mem.startsWith(u8, x, cl.addon.base)) {
            try own.append(cl.a, x);
            continue;
        }
        try patterns.append(cl.a, match_pattern.Pattern.parse(x) catch return cl.fail("Invalid url pattern: {s}", .{x}));
    }
    if (patterns.items.len > 0 and !cl.addon.has("tabs")) {
        // Matching addresses needs the tabs permission or the hosts.
    }
    const w = cl.out;
    try w.writeByte('[');
    var first = true;
    for (e.app.tabs.items, 0..) |t, i| {
        const active = i == e.app.current;
        if (fieldBool(q, "active")) |want| if (want != active) continue;
        if (fieldBool(q, "highlighted")) |want| if (want != active) continue;
        if (fieldBool(q, "pinned")) |want| if (want) continue;
        if (fieldBool(q, "audible")) |want| if (want) continue;
        if (fieldBool(q, "discarded")) |want| if (want) continue;
        if (fieldBool(q, "currentWindow") orelse fieldBool(q, "lastFocusedWindow")) |want| if (!want) continue;
        if (intOf(field(q, "windowId"))) |wid| if (wid != window_id and wid != -2) continue;
        if (intOf(field(q, "index"))) |idx| if (idx != i) continue;
        if (fieldStr(q, "status")) |s| {
            const loading = c.webkit_web_view_is_loading(t.web_view) != 0;
            if (std.mem.eql(u8, s, "loading") != loading) continue;
        }
        if (strs.items.len > 0) {
            var any = false;
            for (own.items) |g| any = any or match_pattern.glob(g, tabUrl(t));
            if (!any and maySee(cl.addon, t)) for (patterns.items) |p| {
                any = any or p.matches(tabUrl(t));
            };
            if (!any) continue;
        }
        if (fieldStr(q, "title")) |g| if (!maySee(cl.addon, t) or !match_pattern.glob(g, t.title())) continue;
        if (!first) try w.writeByte(',');
        first = false;
        try writeTab(e, w, t, cl.addon);
    }
    try w.writeByte(']');
    return .now;
}

fn tabsGet(cl: *Call) !Answer {
    const t = tabById(cl.e, try cl.int(0)) orelse return cl.fail("Invalid tab ID: {d}", .{try cl.int(0)});
    try writeTab(cl.e, cl.out, t, cl.addon);
    return .now;
}

fn tabsGetCurrent(cl: *Call) !Answer {
    if (cl.frame.tab()) |t| try writeTab(cl.e, cl.out, t, cl.addon);
    return .now;
}

fn tabsCreate(cl: *Call) !Answer {
    const e = cl.e;
    const props = try cl.obj(0);
    const u = if (fieldStr(props, "url")) |s| try resolveUrl(cl, s) else null;
    const active = fieldBool(props, "active") orelse true;
    if (u) |s| if (std.mem.startsWith(u8, s, cl.addon.base)) if (backgroundFrame(e, cl.addon)) |f| {
        const r = cl.later();
        openByBackground(f, s, false, active, r) catch |err| {
            c.webkit_script_message_reply_unref(r);
            return err;
        };
        return .later;
    };
    const t = try e.app.newTab(u, null);
    if (active) e.app.select(e.app.indexOf(t).?);
    try writeTab(e, cl.out, t, cl.addon);
    return .now;
}

fn tabsUpdate(cl: *Call) !Answer {
    const e = cl.e;
    const t = try targetTab(cl, cl.arg(0));
    const props = try cl.obj(1);
    if (fieldStr(props, "url")) |s| c.webkit_web_view_load_uri(t.web_view, (try resolveUrl(cl, s)).ptr);
    if (fieldBool(props, "active") orelse fieldBool(props, "highlighted")) |on| if (on) e.app.select(e.app.indexOf(t).?);
    try writeTab(e, cl.out, t, cl.addon);
    return .now;
}

fn tabsRemove(cl: *Call) !Answer {
    const e = cl.e;
    var ids: std.ArrayList(i64) = .empty;
    switch (cl.arg(0)) {
        .array => |list| for (list.items) |x| try ids.append(cl.a, intOf(x) orelse return cl.fail("Invalid tab ID", .{})),
        else => try ids.append(cl.a, try cl.int(0)),
    }
    for (ids.items) |id| _ = tabById(e, id) orelse return cl.fail("Invalid tab ID: {d}", .{id});
    for (ids.items) |id| if (tabById(e, id)) |t| e.app.closeTab(e.app.indexOf(t).?);
    return .now;
}

fn tabsReload(cl: *Call) !Answer {
    const t = try targetTab(cl, cl.arg(0));
    const props = try cl.obj(1);
    if (fieldBool(props, "bypassCache") orelse false) c.webkit_web_view_reload_bypass_cache(t.web_view) else c.webkit_web_view_reload(t.web_view);
    return .now;
}

fn tabsDuplicate(cl: *Call) !Answer {
    const e = cl.e;
    const t = try targetTab(cl, cl.arg(0));
    const u = try cl.a.dupeSentinel(u8, tabUrl(t), 0);
    const nt = try e.app.newTab(u, null);
    e.app.select(e.app.indexOf(nt).?);
    try writeTab(e, cl.out, nt, cl.addon);
    return .now;
}

fn tabsGetZoom(cl: *Call) !Answer {
    const t = try targetTab(cl, cl.arg(0));
    try cl.out.print("{d}", .{c.webkit_web_view_get_zoom_level(t.web_view)});
    return .now;
}

fn tabsSetZoom(cl: *Call) !Answer {
    const t = try targetTab(cl, cl.arg(0));
    const z = floatOf(cl.arg(1)) orelse return cl.fail("zoomFactor must be a number", .{});
    const level = if (z == 0) cl.e.app.settings.zoomLevel() else std.math.clamp(z, 0.3, 5);
    c.webkit_web_view_set_zoom_level(t.web_view, level);
    cl.e.app.redraw();
    return .now;
}

fn tabsGetZoomSettings(cl: *Call) !Answer {
    try cl.out.print("{{\"mode\":\"automatic\",\"scope\":\"per-tab\",\"defaultZoomFactor\":{d}}}", .{cl.e.app.settings.zoomLevel()});
    return .now;
}

fn tabsHighlight(cl: *Call) !Answer {
    const e = cl.e;
    const info = try cl.obj(0);
    const idx = switch (field(info, "tabs")) {
        .array => |l| if (l.items.len > 0) intOf(l.items[0]) else null,
        else => intOf(field(info, "tabs")),
    } orelse return cl.fail("tabs must be given", .{});
    if (idx < 0 or idx >= e.app.tabs.items.len) return cl.fail("No tab at index: {d}", .{idx});
    e.app.select(@intCast(idx));
    try writeWindow(e, cl.out, false, cl.addon);
    return .now;
}

fn detectLanguage(cl: *Call) !Answer {
    try cl.out.writeAll("{\"isReliable\":false,\"languages\":[]}");
    return .now;
}

/// tabs.detectLanguage answers with a string.
fn tabsDetectLanguage(cl: *Call) !Answer {
    try cl.out.writeAll("\"und\"");
    return .now;
}

// ---- scripts and styles in tabs ----

/// The content-script frames of `a` in tab `t` a script goes to: all,
/// one by id, or the top one, those it may script.
fn scriptFrames(cl: *Call, t: *Tab, all: bool, ids: ?[]const i64, list: *std.ArrayList(*Frame)) !void {
    for (cl.e.frames.items) |f| {
        if (f.addon != cl.addon or f.page or f.tab() != t) continue;
        if (ids) |want| {
            if (std.mem.indexOfScalar(i64, want, f.id) == null) continue;
        } else if (!all and !f.top) continue;
        // A frame is scripted when the add-on may reach its address, or
        // the tab's, for activeTab.
        if (!cl.addon.mayAccess(f.url, t.id) and !(f.url.len > 0 and std.mem.startsWith(u8, f.url, "about:") and cl.addon.mayAccess(tabUrl(t), t.id))) continue;
        try list.append(cl.a, f);
    }
}

/// Runs `code` in `targets`, answering with the results.
fn runScript(cl: *Call, kind: @FieldType(Pending, "kind"), targets: []const *Frame, code: []const u8) !Answer {
    const e = cl.e;
    const p = try newPending(e, cl, kind, targets);
    var out: std.Io.Writer.Allocating = .init(cl.a);
    const w = &out.writer;
    try w.print("{{\"t\":\"exec\",\"id\":{d},\"code\":", .{p.id});
    try jstr(w, code);
    try w.writeByte('}');
    for (targets) |f| push(f, out.written());
    return .later;
}

fn execResult(cl: *Call) !Answer {
    const e = cl.e;
    const p = findPending(e, try cl.int(0), cl.addon) orelse return .now;
    if (p.kind == .message) return .now;
    const idx = std.mem.indexOfScalar(*Frame, p.waiting.items, cl.frame) orelse return .now;
    _ = p.waiting.orderedRemove(idx);
    const ok = cl.arg(1) == .bool and cl.arg(1).bool;
    if (!ok) {
        for (e.pendings.items, 0..) |x, i| if (x == p) {
            _ = e.pendings.orderedRemove(i);
            break;
        };
        finishError(e, p.reply, if (cl.arg(2) == .string) cl.arg(2).string else "the script failed");
        p.waiting.deinit(gpa);
        p.results.deinit(gpa);
        gpa.destroy(p);
        return .now;
    }
    if (p.kind == .css) {
        if (p.waiting.items.len == 0) settle(e, p);
        return .now;
    }
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    if (p.kind == .exec_scripting) try w.print("{{\"frameId\":{d},\"result\":", .{cl.frame.id});
    try std.json.Stringify.value(cl.arg(2), .{}, w);
    if (p.kind == .exec_scripting) try w.writeByte('}');
    if (p.n_results > 0) try p.results.append(gpa, ',');
    try p.results.appendSlice(gpa, out.written());
    p.n_results += 1;
    if (p.waiting.items.len == 0) settle(e, p);
    return .now;
}

/// The code of `details`, MV2's { code } or { file }.
fn codeOf(cl: *Call, details: std.json.ObjectMap, key_code: []const u8, key_file: []const u8) ![]const u8 {
    if (fieldStr(details, key_code)) |s| return s;
    if (fieldStr(details, key_file)) |f| return cl.addon.contentScript(f) orelse cl.fail("Unable to load script: {s}", .{f});
    return cl.fail("{s} or {s} must be given", .{ key_code, key_file });
}

fn tabsExecuteScript(cl: *Call) !Answer {
    const t = try targetTab(cl, cl.arg(0));
    const d = try cl.obj(1);
    if (!cl.addon.mayAccess(tabUrl(t), t.id)) return cl.fail("Missing host permission for the tab", .{});
    const code = try codeOf(cl, d, "code", "file");
    var targets: std.ArrayList(*Frame) = .empty;
    const fid = intOf(field(d, "frameId"));
    const ids: ?[]const i64 = if (fid) |x| try cl.a.dupe(i64, &.{x}) else null;
    try scriptFrames(cl, t, fieldBool(d, "allFrames") orelse false, ids, &targets);
    if (targets.items.len == 0) return cl.noFrames(t);
    return runScript(cl, .exec, targets.items, code);
}

/// Puts style sheet `css` in tab `t` for its page, or takes it out.
fn tabCss(cl: *Call, t: *Tab, css: []const u8, all_frames: bool, user: bool, remove: bool) !Answer {
    const v = t.view orelse return cl.fail("Invalid tab ID", .{});
    if (!cl.addon.mayAccess(tabUrl(t), t.id)) return cl.fail("Missing host permission for the tab", .{});
    if (remove) {
        for (v.sheets.items, 0..) |s, i| if (s.addon == cl.addon and std.mem.eql(u8, s.css, css)) {
            c.webkit_user_content_manager_remove_style_sheet(v.ucm, s.sheet);
            c.webkit_user_style_sheet_unref(s.sheet);
            gpa.free(s.css);
            _ = v.sheets.orderedRemove(i);
            break;
        };
        return .now;
    }
    const z = try cl.a.dupeSentinel(u8, css, 0);
    const sheet = c.webkit_user_style_sheet_new(z.ptr, if (all_frames) c.WEBKIT_USER_CONTENT_INJECT_ALL_FRAMES else c.WEBKIT_USER_CONTENT_INJECT_TOP_FRAME, if (user) c.WEBKIT_USER_STYLE_LEVEL_USER else c.WEBKIT_USER_STYLE_LEVEL_AUTHOR, null, null) orelse return error.OutOfMemory;
    const copy = gpa.dupe(u8, css) catch {
        c.webkit_user_style_sheet_unref(sheet);
        return error.OutOfMemory;
    };
    try v.sheets.append(gpa, .{ .addon = cl.addon, .css = copy, .sheet = sheet });
    c.webkit_user_content_manager_add_style_sheet(v.ucm, sheet);
    return .now;
}

/// The tab and content-script frames `details.target` of a scripting
/// call names: frameIds, allFrames, or the top frame.
fn scriptingTargets(cl: *Call, d: std.json.ObjectMap, list: *std.ArrayList(*Frame)) !*Tab {
    const target = switch (field(d, "target")) {
        .object => |o| o,
        else => return cl.fail("target must be given", .{}),
    };
    const t = tabById(cl.e, intOf(field(target, "tabId")) orelse -1) orelse return cl.fail("Invalid tab ID", .{});
    if (!cl.addon.mayAccess(tabUrl(t), t.id)) return cl.fail("Missing host permission for the tab", .{});
    var ids: ?[]const i64 = null;
    if (field(target, "frameIds") == .array) {
        var l: std.ArrayList(i64) = .empty;
        for (field(target, "frameIds").array.items) |x| try l.append(cl.a, intOf(x) orelse return cl.fail("Invalid frame ID", .{}));
        ids = l.items;
    }
    try scriptFrames(cl, t, fieldBool(target, "allFrames") orelse false, ids, list);
    if (ids) |want| for (want) |id| {
        for (list.items) |f| {
            if (f.id == id) break;
        } else return cl.fail("No frame with id {d} in tab {d}", .{ id, t.id });
    };
    if (list.items.len == 0) return cl.noFrames(t);
    return t;
}

fn scriptingExecuteScript(cl: *Call) !Answer {
    const d = try cl.obj(0);
    var code: std.ArrayList(u8) = .empty;
    const main_world = if (fieldStr(d, "world")) |w| std.mem.eql(u8, w, "MAIN") else false;
    if (fieldStr(d, "func")) |func| {
        // The function's source, called with its arguments as JSON.
        const args = field(d, "args");
        const json = if (args == .array) try std.json.Stringify.valueAlloc(cl.a, args, .{}) else "[]";
        try code.print(cl.a, "({s})(...{s})", .{ func, json });
    } else if (field(d, "files") == .array) {
        for (field(d, "files").array.items) |f| {
            if (f != .string) return cl.fail("files must be strings", .{});
            const src = (if (main_world) cl.addon.file(f.string) else cl.addon.contentScript(f.string)) orelse return cl.fail("Unable to load script: {s}", .{f.string});
            try code.appendSlice(cl.a, src);
            try code.appendSlice(cl.a, "\n;");
        }
    } else return cl.fail("func or files must be given", .{});
    var targets: std.ArrayList(*Frame) = .empty;
    const t = try scriptingTargets(cl, d, &targets);
    if (main_world) return runMainWorld(cl, t, code.items);
    return runScript(cl, .exec_scripting, targets.items, code.items);
}

const MainRun = struct { e: *Engine, reply: *c.WebKitScriptMessageReply };

/// scripting.executeScript in the page's own world: its top frame
/// only, through WebKit.
fn runMainWorld(cl: *Call, t: *Tab, code: []const u8) !Answer {
    const r = try gpa.create(MainRun);
    r.* = .{ .e = cl.e, .reply = cl.later() };
    c.webkit_web_view_evaluate_javascript(t.web_view, code.ptr, @intCast(code.len), null, null, null, &onMainRun, r);
    return .later;
}

fn onMainRun(src: ?*c.GObject, res: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
    const r: *MainRun = @ptrCast(@alignCast(data));
    defer gpa.destroy(r);
    var err: ?*c.GError = null;
    const v = c.webkit_web_view_evaluate_javascript_finish(@ptrCast(src), res, &err) orelse {
        const m = if (err) |x| std.mem.span(x.message) else "the script failed";
        finishError(r.e, r.reply, m);
        if (err) |x| c.g_error_free(x);
        return;
    };
    defer c.g_object_unref(v);
    const json = c.jsc_value_to_json(v, 0);
    defer if (json != null) c.g_free(json);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    out.print(gpa, "[{{\"frameId\":0,\"result\":{s}}}]", .{if (json != null) std.mem.span(json) else "null"}) catch {};
    finish(r.e, r.reply, out.items);
}

/// scripting.insertCSS and removeCSS: each frame's content script puts
/// the style sheet in its document or takes it out, so it reaches the
/// tab the frame is in, whichever content manager its page runs on.
fn scriptingCss(cl: *Call, remove: bool) !Answer {
    const d = try cl.obj(0);
    var css: std.ArrayList(u8) = .empty;
    if (fieldStr(d, "css")) |x| try css.appendSlice(cl.a, x);
    if (field(d, "files") == .array) for (field(d, "files").array.items) |f| {
        if (f != .string) return cl.fail("files must be strings", .{});
        try css.appendSlice(cl.a, cl.addon.file(f.string) orelse return cl.fail("Unable to load style sheet: {s}", .{f.string}));
        try css.append(cl.a, '\n');
    };
    if (fieldStr(d, "css") == null and field(d, "files") != .array) return cl.fail("css or files must be given", .{});
    var targets: std.ArrayList(*Frame) = .empty;
    _ = try scriptingTargets(cl, d, &targets);
    const p = try newPending(cl.e, cl, .css, targets.items);
    var out: std.Io.Writer.Allocating = .init(cl.a);
    const w = &out.writer;
    try w.print("{{\"t\":\"css\",\"id\":{d},\"remove\":{},\"css\":", .{ p.id, remove });
    try jstr(w, css.items);
    try w.writeByte('}');
    for (targets.items) |f| push(f, out.written());
    return .later;
}

fn scriptingInsertCss(cl: *Call) !Answer {
    return scriptingCss(cl, false);
}

fn scriptingRemoveCss(cl: *Call) !Answer {
    return scriptingCss(cl, true);
}

/// The area holding script `id` of the calling add-on, if it registered it.
fn scriptArea(a: *AddOn, id: []const u8) ?*Area {
    if (a.scripts.map.contains(id)) return &a.scripts;
    if (a.session_scripts.map.contains(id)) return &a.session_scripts;
    return null;
}

/// RegisteredContentScript `d`, over `base` when updating one, checked
/// as Firefox checks it and with its defaults filled in.
fn scriptOf(cl: *Call, d: std.json.ObjectMap, base: ?std.json.ObjectMap) !std.json.ObjectMap {
    var o: std.json.ObjectMap = .{};
    if (base) |b| for (b.keys(), b.values()) |k, v| try o.put(cl.a, k, v);
    for (d.keys(), d.values()) |k, v| try o.put(cl.a, k, v);
    const id = fieldStr(o, "id") orelse return cl.fail("A content script needs an id", .{});
    if (id.len == 0 or id[0] == '_') return cl.fail("Invalid content script id: \"{s}\"", .{id});
    for ([_][]const u8{ "matches", "excludeMatches", "js", "css" }) |k| switch (field(o, k)) {
        .null => _ = o.orderedRemove(k),
        .array => |list| for (list.items) |s| if (s != .string) return cl.fail("{s} of content script \"{s}\" must be strings", .{ k, id }),
        else => return cl.fail("{s} of content script \"{s}\" must be a list", .{ k, id }),
    };
    const matches = field(o, "matches");
    if (matches != .array or matches.array.items.len == 0) return cl.fail("Content script \"{s}\" must specify matches", .{id});
    for ([_][]const u8{ "matches", "excludeMatches" }) |k| for (try stringsOf(cl.a, field(o, k))) |m| {
        _ = match_pattern.Pattern.parse(m) catch return cl.fail("Invalid url pattern: {s}", .{m});
    };
    const js = try stringsOf(cl.a, field(o, "js"));
    const css = try stringsOf(cl.a, field(o, "css"));
    if (js.len + css.len == 0) return cl.fail("Content script \"{s}\" must specify js or css", .{id});
    for (js) |f| _ = cl.addon.file(f) orelse return cl.fail("Unable to load script: {s}", .{f});
    for (css) |f| _ = cl.addon.file(f) orelse return cl.fail("Unable to load style sheet: {s}", .{f});
    const run_at = fieldStr(o, "runAt") orelse "document_idle";
    if (std.meta.stringToEnum(manifest_mod.RunAt, run_at) == null) return cl.fail("Invalid runAt: {s}", .{run_at});
    try o.put(cl.a, "runAt", .{ .string = run_at });
    const world = fieldStr(o, "world") orelse "ISOLATED";
    if (!std.mem.eql(u8, world, "ISOLATED") and !std.mem.eql(u8, world, "MAIN")) return cl.fail("Invalid world: {s}", .{world});
    try o.put(cl.a, "world", .{ .string = world });
    for ([_]struct { []const u8, bool }{ .{ "allFrames", false }, .{ "persistAcrossSessions", true }, .{ "matchOriginAsFallback", false } }) |b| {
        const v = field(o, b[0]);
        if (v != .null and v != .bool) return cl.fail("{s} must be true or false", .{b[0]});
        if (v == .null) try o.put(cl.a, b[0], .{ .bool = b[1] });
    }
    return o;
}

/// Puts the checked scripts in `keep` (kept across sessions) and
/// `session` in place, moving any that changed area, and refills the
/// views: pages loaded from now on get them.
fn storeScripts(cl: *Call, keep: std.json.ObjectMap, session: std.json.ObjectMap) !void {
    const a = cl.addon;
    var changes: std.Io.Writer.Allocating = .init(cl.a);
    for (keep.keys()) |id| try a.session_scripts.remove(.{ .string = id }, &changes.writer);
    for (session.keys()) |id| try a.scripts.remove(.{ .string = id }, &changes.writer);
    if (keep.count() > 0) try a.scripts.set(.{ .object = keep }, &changes.writer);
    if (session.count() > 0) try a.session_scripts.set(.{ .object = session }, &changes.writer);
    refill(cl.e);
}

/// Each checked script of `list` into `keep` or `session`, by whether
/// it persists; `update` takes registered ids, else new ones.
fn checkScripts(cl: *Call, list: Value, update: bool, keep: *std.json.ObjectMap, session: *std.json.ObjectMap) !void {
    if (list != .array) return cl.fail("argument 1 must be a list of content scripts", .{});
    for (list.array.items) |s| {
        if (s != .object) return cl.fail("each content script must be an object", .{});
        const id = fieldStr(s.object, "id") orelse return cl.fail("A content script needs an id", .{});
        if (keep.contains(id) or session.contains(id)) return cl.fail("Content script id \"{s}\" is given twice", .{id});
        const area = scriptArea(cl.addon, id);
        if (update and area == null) return cl.fail("Content script with id \"{s}\" does not exist", .{id});
        if (!update and area != null) return cl.fail("Content script with id \"{s}\" is already registered", .{id});
        const base = if (area) |ar| (try std.json.parseFromSliceLeaky(Value, cl.a, ar.map.get(id).?, .{})).object else null;
        const o = try scriptOf(cl, s.object, base);
        try (if (fieldBool(o, "persistAcrossSessions").?) keep else session).put(cl.a, id, .{ .object = o });
    }
}

fn scriptingRegister(cl: *Call) !Answer {
    var keep: std.json.ObjectMap = .{};
    var session: std.json.ObjectMap = .{};
    try checkScripts(cl, cl.arg(0), false, &keep, &session);
    try storeScripts(cl, keep, session);
    return .now;
}

fn scriptingUpdate(cl: *Call) !Answer {
    var keep: std.json.ObjectMap = .{};
    var session: std.json.ObjectMap = .{};
    try checkScripts(cl, cl.arg(0), true, &keep, &session);
    try storeScripts(cl, keep, session);
    return .now;
}

/// The ids a ContentScriptFilter `{ ids }` names, or null for all.
fn filterIds(cl: *Call) !?[]const []const u8 {
    const ids = field(try cl.obj(0), "ids");
    if (ids == .null) return null;
    if (ids != .array) return cl.fail("ids must be a list of strings", .{});
    return try stringsOf(cl.a, ids);
}

fn scriptingUnregister(cl: *Call) !Answer {
    const a = cl.addon;
    var changes: std.Io.Writer.Allocating = .init(cl.a);
    const ids = try filterIds(cl) orelse {
        try a.scripts.remove(.null, &changes.writer);
        try a.session_scripts.remove(.null, &changes.writer);
        refill(cl.e);
        return .now;
    };
    for (ids) |id| if (scriptArea(a, id) == null) return cl.fail("Content script with id \"{s}\" does not exist", .{id});
    for (ids) |id| if (scriptArea(a, id)) |area| try area.remove(.{ .string = id }, &changes.writer);
    refill(cl.e);
    return .now;
}

fn scriptingRegistered(cl: *Call) !Answer {
    const ids = try filterIds(cl);
    try cl.out.writeByte('[');
    var first = true;
    for ([_]*const Area{ &cl.addon.scripts, &cl.addon.session_scripts }) |area| for (area.map.keys(), area.map.values()) |id, json| {
        if (ids) |list| if (!containsStr(list, id)) continue;
        if (!first) try cl.out.writeByte(',');
        first = false;
        try cl.out.writeAll(json);
    };
    try cl.out.writeByte(']');
    return .now;
}

fn tabsCss(cl: *Call, remove: bool) !Answer {
    const t = try targetTab(cl, cl.arg(0));
    const d = try cl.obj(1);
    const css = try codeOf(cl, d, "code", "file");
    const user = if (fieldStr(d, "cssOrigin")) |o| std.mem.eql(u8, o, "user") else false;
    return tabCss(cl, t, css, fieldBool(d, "allFrames") orelse false, user, remove);
}

fn tabsInsertCss(cl: *Call) !Answer {
    return tabsCss(cl, false);
}

fn tabsRemoveCss(cl: *Call) !Answer {
    return tabsCss(cl, true);
}

// ---- windows ----

fn writeWindow(e: *Engine, w: *std.Io.Writer, with_tabs: bool, a: *const AddOn) !void {
    const app = e.app;
    try w.print("{{\"id\":{d},\"focused\":{},\"top\":0,\"left\":0,\"width\":{d},\"height\":{d},\"incognito\":{},\"type\":\"normal\",\"state\":\"normal\",\"alwaysOnTop\":false,\"title\":", .{ window_id, app.win.focused, app.win.width, app.win.height, app.private });
    try jstr(w, if (app.tabs.items.len > 0 and maySee(a, app.tab())) app.tab().title() else "");
    if (with_tabs) {
        try w.writeAll(",\"tabs\":[");
        for (app.tabs.items, 0..) |t, i| {
            if (i > 0) try w.writeByte(',');
            try writeTab(e, w, t, a);
        }
        try w.writeByte(']');
    }
    try w.writeByte('}');
}

fn populate(cl: *Call, i: usize) bool {
    const v = cl.arg(i);
    return v == .object and (fieldBool(v.object, "populate") orelse false);
}

fn windowsGet(cl: *Call) !Answer {
    const id = try cl.int(0);
    if (id != window_id and id != -2) return cl.fail("Invalid window ID: {d}", .{id});
    try writeWindow(cl.e, cl.out, populate(cl, 1), cl.addon);
    return .now;
}

fn windowsCurrent(cl: *Call) !Answer {
    try writeWindow(cl.e, cl.out, populate(cl, 0), cl.addon);
    return .now;
}

fn windowsGetAll(cl: *Call) !Answer {
    try cl.out.writeByte('[');
    try writeWindow(cl.e, cl.out, populate(cl, 0), cl.addon);
    try cl.out.writeByte(']');
    return .now;
}

/// windows.create: there is one window, so its addresses open as tabs.
fn windowsCreate(cl: *Call) !Answer {
    const e = cl.e;
    const d = try cl.obj(0);
    var last: ?*Tab = null;
    switch (field(d, "url")) {
        .string => |s| last = try e.app.newTab(try resolveUrl(cl, s), null),
        .array => |l| for (l.items) |x| if (x == .string) {
            last = try e.app.newTab(try resolveUrl(cl, x.string), null);
        },
        else => {},
    }
    if (intOf(field(d, "tabId"))) |id| last = tabById(e, id);
    if (last) |t| e.app.select(e.app.indexOf(t).?);
    try writeWindow(e, cl.out, true, cl.addon);
    return .now;
}

fn windowsUpdate(cl: *Call) !Answer {
    try writeWindow(cl.e, cl.out, false, cl.addon);
    return .now;
}

// ---- storage ----

const StorageOp = enum { get, set, remove, clear, bytes };

fn storageArea(a: *AddOn, name: []const u8) *Area {
    if (std.mem.eql(u8, name, "sync")) return &a.sync;
    if (std.mem.eql(u8, name, "session")) return &a.session;
    return &a.local;
}

fn storageHandler(comptime area_name: []const u8, comptime op: StorageOp) Handler {
    return struct {
        fn f(cl: *Call) anyerror!Answer {
            try cl.need("storage");
            const area = storageArea(cl.addon, area_name);
            switch (op) {
                .get => area.get(cl.arg(0), cl.out) catch |err| return if (err == error.BadArgument) cl.fail("keys must be a string, an array of strings, an object or null", .{}) else err,
                .bytes => try cl.out.print("{d}", .{area.bytesInUse(cl.arg(0))}),
                .set, .remove, .clear => {
                    var changes: std.Io.Writer.Allocating = .init(cl.a);
                    (switch (op) {
                        .set => area.set(cl.arg(0), &changes.writer),
                        .remove => area.remove(cl.arg(0), &changes.writer),
                        else => area.remove(.null, &changes.writer),
                    }) catch |err| return if (err == error.BadArgument) cl.fail("bad argument", .{}) else err;
                    if (changes.written().len > 2) {
                        emit(cl.e, cl.addon, "storage.onChanged", &.{ changes.written(), "\"" ++ area_name ++ "\"" }, .all);
                        emit(cl.e, cl.addon, "storage." ++ area_name ++ ".onChanged", &.{changes.written()}, .all);
                    }
                },
            }
            return .now;
        }
    }.f;
}

fn storageManagedGet(cl: *Call) !Answer {
    try cl.out.writeAll("{}");
    return .now;
}

fn nothing(_: *Call) !Answer {
    return .now;
}

fn yes(cl: *Call) !Answer {
    try cl.out.writeAll("true");
    return .now;
}

fn no(cl: *Call) !Answer {
    try cl.out.writeAll("false");
    return .now;
}

// ---- runtime, extension, i18n ----

fn rtBrowserInfo(cl: *Call) !Answer {
    try cl.out.writeAll("{\"name\":\"WayStep Browser\",\"vendor\":\"WayStep\",\"version\":\"0.1\",\"buildID\":\"0\"}");
    return .now;
}

fn rtPlatformInfo(cl: *Call) !Answer {
    const arch = switch (@import("builtin").cpu.arch) {
        .x86_64 => "x86-64",
        .x86 => "x86-32",
        .aarch64 => "aarch64",
        .arm => "arm",
        else => @tagName(@import("builtin").cpu.arch),
    };
    try cl.out.print("{{\"os\":\"linux\",\"arch\":\"{s}\",\"nacl_arch\":\"{s}\"}}", .{ arch, arch });
    return .now;
}

/// Opens add-on `a`'s options page in a tab, or shows the tab that
/// has it.
pub fn openOptions(e: *Engine, a: *AddOn) bool {
    const page = a.manifest.options_page orelse return false;
    const u = std.fmt.allocPrintSentinel(gpa, "{s}{s}", .{ a.base, std.mem.trimStart(u8, page, "/") }, 0) catch return false;
    defer gpa.free(u);
    for (e.app.tabs.items, 0..) |t, i| if (std.mem.eql(u8, t.uri(), u)) {
        e.app.select(i);
        return true;
    };
    if (backgroundFrame(e, a)) |f| {
        openByBackground(f, u, false, true, null) catch return false;
        return true;
    }
    const t = e.app.newTab(u, null) catch return false;
    e.app.select(e.app.indexOf(t).?);
    return true;
}

/// A page of an add-on's that its background page was asked to open
/// with window.open. The background is then the page's opener, and
/// WebKit finds windows by name only between pages so related, so
/// this lets the add-on's pages reach each other (extension.getViews).
const Opening = struct {
    url: [:0]u8,
    /// The id of the view it becomes, which names its window.
    id: u32,
    /// In the pop-up, else in a tab.
    popup: bool = false,
    active: bool = true,
    /// The tabs.create call to answer with the tab.
    reply: ?*c.WebKitScriptMessageReply = null,
};

/// The top frame of add-on `a`'s background page, when it runs.
fn backgroundFrame(e: *const Engine, a: *const AddOn) ?*Frame {
    const bg = a.background orelse return null;
    for (e.frames.items) |f| if (f.view == bg and f.page and f.top) return f;
    return null;
}

/// Asks the background page in frame `f` to open `url`, an add-on
/// page, as an `Opening` with the rest; `onExtensionCreate` takes the
/// new view.
fn openByBackground(f: *Frame, url: []const u8, popup: bool, active: bool, reply: ?*c.WebKitScriptMessageReply) !void {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const e = f.view.e;
    e.serial +%= 1;
    try out.writer.writeAll("{\"t\":\"open\",\"url\":");
    try jstr(&out.writer, url);
    try out.writer.print(",\"name\":\"waystep-view-{s}-{d}\"}}", .{ f.addon.key, e.serial });
    const it: Opening = .{ .url = try gpa.dupeSentinel(u8, url, 0), .id = e.serial, .popup = popup, .active = active, .reply = reply };
    f.addon.opening.append(gpa, it) catch |err| {
        gpa.free(it.url);
        return err;
    };
    push(f, out.written());
}

fn rtOpenOptionsPage(cl: *Call) !Answer {
    if (!openOptions(cl.e, cl.addon)) return cl.fail("No options page", .{});
    return .now;
}

fn rtSetUninstallUrl(cl: *Call) !Answer {
    const u = if (cl.arg(0) == .string) cl.arg(0).string else "";
    if (u.len > 0 and !std.mem.startsWith(u8, u, "http://") and !std.mem.startsWith(u8, u, "https://")) return cl.fail("Invalid URL", .{});
    const copy = try gpa.dupe(u8, u);
    gpa.free(cl.addon.uninstall_url);
    cl.addon.uninstall_url = copy;
    return .now;
}

fn rtReload(cl: *Call) !Answer {
    const e = cl.e;
    const a = cl.addon;
    answer(e, cl.reply, null);
    e.disable(a);
    e.enable(a, false);
    refill(e);
    return .later;
}

fn rtUpdateCheck(cl: *Call) !Answer {
    try cl.out.writeAll("{\"status\":\"no_update\"}");
    return .now;
}

fn acceptLanguages(cl: *Call) !Answer {
    const lang = cl.e.lang;
    const base = lang[0 .. std.mem.indexOfScalar(u8, lang, '_') orelse lang.len];
    try cl.out.writeByte('[');
    var buf: [32]u8 = undefined;
    const dashed = std.fmt.bufPrint(&buf, "{s}", .{lang[0..@min(lang.len, 32)]}) catch "en";
    std.mem.replaceScalar(u8, @constCast(dashed), '_', '-');
    try jstr(cl.out, dashed);
    if (!std.mem.eql(u8, base, lang)) {
        try cl.out.writeByte(',');
        try jstr(cl.out, base);
    }
    try cl.out.writeByte(']');
    return .now;
}

// ---- alarms ----

fn writeAlarm(w: *std.Io.Writer, al: *const Alarm) !void {
    try w.writeAll("{\"name\":");
    try jstr(w, al.name);
    try w.print(",\"scheduledTime\":{d}", .{al.when});
    if (al.period_min) |p| try w.print(",\"periodInMinutes\":{d}", .{p});
    try w.writeByte('}');
}

fn nowMs() f64 {
    return @floatFromInt(milliNow());
}

fn schedule(al: *Alarm) void {
    const delay = @max(0, al.when - nowMs());
    al.source = c.g_timeout_add(@intFromFloat(@min(delay, 2e9)), &onAlarm, al);
}

fn onAlarm(data: ?*anyopaque) callconv(.c) c.gboolean {
    const al: *Alarm = @ptrCast(@alignCast(data));
    const a = al.addon;
    al.source = 0;
    // A long delay is waited in parts.
    if (al.when - nowMs() > 50) {
        schedule(al);
        return 0;
    }
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    writeAlarm(&out.writer, al) catch {};
    emit(a.e, a, "alarms.onAlarm", &.{out.written()}, .pages);
    if (al.period_min) |p| {
        al.when = @max(al.when + p * 60000, nowMs() + 1000);
        schedule(al);
    } else {
        for (a.alarms.items, 0..) |x, i| if (x == al) {
            _ = a.alarms.orderedRemove(i);
            break;
        };
        gpa.free(al.name);
        gpa.destroy(al);
    }
    return 0;
}

fn dropAlarm(a: *AddOn, name: []const u8) bool {
    for (a.alarms.items, 0..) |al, i| if (std.mem.eql(u8, al.name, name)) {
        if (al.source != 0) _ = c.g_source_remove(al.source);
        _ = a.alarms.orderedRemove(i);
        gpa.free(al.name);
        gpa.destroy(al);
        return true;
    };
    return false;
}

fn alarmsCreate(cl: *Call) !Answer {
    try cl.need("alarms");
    const name = if (cl.arg(0) == .string) cl.arg(0).string else "";
    const info = try cl.obj(1);
    const period = floatOf(field(info, "periodInMinutes"));
    const when = floatOf(field(info, "when")) orelse
        if (floatOf(field(info, "delayInMinutes"))) |d| nowMs() + d * 60000 else if (period) |p| nowMs() + p * 60000 else return cl.fail("when, delayInMinutes or periodInMinutes must be given", .{});
    _ = dropAlarm(cl.addon, name);
    const al = try gpa.create(Alarm);
    al.* = .{ .addon = cl.addon, .name = try gpa.dupe(u8, name), .when = when, .period_min = period };
    try cl.addon.alarms.append(gpa, al);
    schedule(al);
    return .now;
}

fn alarmsGet(cl: *Call) !Answer {
    const name = if (cl.arg(0) == .string) cl.arg(0).string else "";
    for (cl.addon.alarms.items) |al| if (std.mem.eql(u8, al.name, name)) {
        try writeAlarm(cl.out, al);
        return .now;
    };
    return .now;
}

fn alarmsGetAll(cl: *Call) !Answer {
    try cl.out.writeByte('[');
    for (cl.addon.alarms.items, 0..) |al, i| {
        if (i > 0) try cl.out.writeByte(',');
        try writeAlarm(cl.out, al);
    }
    try cl.out.writeByte(']');
    return .now;
}

fn alarmsClear(cl: *Call) !Answer {
    const name = if (cl.arg(0) == .string) cl.arg(0).string else "";
    try cl.out.print("{}", .{dropAlarm(cl.addon, name)});
    return .now;
}

fn alarmsClearAll(cl: *Call) !Answer {
    const any = cl.addon.alarms.items.len > 0;
    while (cl.addon.alarms.items.len > 0) _ = dropAlarm(cl.addon, cl.addon.alarms.items[0].name);
    try cl.out.print("{}", .{any});
    return .now;
}

// ---- the toolbar button ----

fn actionOf(cl: *Call) !*BrowserAction {
    if (cl.addon.manifest.browser_action == null) return cl.fail("the add-on has no browser action", .{});
    return &cl.addon.action;
}

fn setText(field_: *[]u8, v: []const u8) !void {
    const copy = try gpa.dupe(u8, v);
    gpa.free(field_.*);
    field_.* = copy;
}

fn baSetTitle(cl: *Call) !Answer {
    const ba = try actionOf(cl);
    const d = try cl.obj(0);
    const title = fieldStr(d, "title") orelse try cl.addon.messages.resolve(cl.a, cl.addon.manifest.browser_action.?.title);
    try setText(&ba.title, title);
    cl.e.app.redraw();
    return .now;
}

fn baGetTitle(cl: *Call) !Answer {
    try jstr(cl.out, (try actionOf(cl)).title);
    return .now;
}

fn baSetPopup(cl: *Call) !Answer {
    const ba = try actionOf(cl);
    const d = try cl.obj(0);
    const p = fieldStr(d, "popup") orelse cl.addon.manifest.browser_action.?.popup;
    // A full URL of its own is taken as its path.
    const path = if (std.mem.startsWith(u8, p, cl.addon.base)) p[cl.addon.base.len..] else p;
    try setText(&ba.popup, path);
    return .now;
}

fn baGetPopup(cl: *Call) !Answer {
    const ba = try actionOf(cl);
    if (ba.popup.len == 0) {
        try cl.out.writeAll("\"\"");
    } else try jstr(cl.out, try std.fmt.allocPrint(cl.a, "{s}{s}", .{ cl.addon.base, std.mem.trimStart(u8, ba.popup, "/") }));
    return .now;
}

fn baSetBadgeText(cl: *Call) !Answer {
    const ba = try actionOf(cl);
    const d = try cl.obj(0);
    try setText(&ba.badge, fieldStr(d, "text") orelse "");
    cl.e.app.redraw();
    return .now;
}

fn baGetBadgeText(cl: *Call) !Answer {
    try jstr(cl.out, (try actionOf(cl)).badge);
    return .now;
}

/// A CSS colour as add-ons give badge colours: #rgb, #rrggbb, a few
/// names, or [r, g, b, a].
fn parseColor(v: Value) ?[4]u8 {
    switch (v) {
        .array => |l| {
            if (l.items.len < 3) return null;
            var out: [4]u8 = .{ 0, 0, 0, 255 };
            for (l.items[0..@min(4, l.items.len)], 0..) |x, i| out[i] = @intCast(std.math.clamp(intOf(x) orelse return null, 0, 255));
            return out;
        },
        .string => |s| {
            const names = [_]struct { []const u8, [4]u8 }{
                .{ "red", .{ 255, 0, 0, 255 } },      .{ "green", .{ 0, 128, 0, 255 } },     .{ "blue", .{ 0, 0, 255, 255 } },
                .{ "black", .{ 0, 0, 0, 255 } },      .{ "white", .{ 255, 255, 255, 255 } }, .{ "gray", .{ 128, 128, 128, 255 } },
                .{ "orange", .{ 255, 165, 0, 255 } }, .{ "transparent", .{ 0, 0, 0, 0 } },
            };
            for (names) |n| if (std.ascii.eqlIgnoreCase(n[0], s)) return n[1];
            if (s.len == 0 or s[0] != '#') return null;
            const hex = s[1..];
            if (hex.len == 3) {
                var out: [4]u8 = .{ 0, 0, 0, 255 };
                for (0..3) |i| out[i] = (std.fmt.parseInt(u8, hex[i .. i + 1], 16) catch return null) * 17;
                return out;
            }
            if (hex.len == 6 or hex.len == 8) {
                var out: [4]u8 = .{ 0, 0, 0, 255 };
                for (0..hex.len / 2) |i| out[i] = std.fmt.parseInt(u8, hex[i * 2 .. i * 2 + 2], 16) catch return null;
                return out;
            }
            return null;
        },
        else => return null,
    }
}

test parseColor {
    try std.testing.expectEqual([4]u8{ 0x12, 0x34, 0x56, 255 }, parseColor(.{ .string = "#123456" }).?);
    try std.testing.expectEqual([4]u8{ 0xff, 0x00, 0xcc, 255 }, parseColor(.{ .string = "#f0c" }).?);
    try std.testing.expect(parseColor(.{ .string = "rgb(1,2,3)" }) == null);
}

fn baSetBadgeColor(cl: *Call) !Answer {
    const ba = try actionOf(cl);
    const d = try cl.obj(0);
    const v = field(d, "color");
    ba.badge_color = if (v == .null) .{ 0xd9, 0, 0, 0xff } else parseColor(v) orelse return cl.fail("Invalid badge colour", .{});
    cl.e.app.redraw();
    return .now;
}

fn baGetBadgeColor(cl: *Call) !Answer {
    const col = (try actionOf(cl)).badge_color;
    try cl.out.print("[{d},{d},{d},{d}]", .{ col[0], col[1], col[2], col[3] });
    return .now;
}

fn baBadgeTextColor(cl: *Call) !Answer {
    if (std.mem.startsWith(u8, cl.name, "browserAction.get")) try cl.out.writeAll("[255,255,255,255]");
    return .now;
}

fn baSetIcon(cl: *Call) !Answer {
    const ba = try actionOf(cl);
    const d = try cl.obj(0);
    var path: ?[]const u8 = null;
    switch (field(d, "path")) {
        .string => |s| path = s,
        .object => |o| {
            var icons: std.ArrayList(manifest_mod.Icon) = .empty;
            var it = o.iterator();
            while (it.next()) |x| if (x.value_ptr.* == .string) {
                try icons.append(cl.a, .{ .size = std.fmt.parseInt(u32, x.key_ptr.*, 10) catch 0, .path = x.value_ptr.string });
            };
            path = Manifest.iconFor(icons.items, 32);
        },
        else => {},
    }
    if (path == null) {
        if (field(d, "imageData") != .null) cl.addon.logOnce("calls browser.{s} with imageData, which is not supported", "browserAction.setIcon");
        return .now;
    }
    const p = path.?;
    const rel = if (std.mem.startsWith(u8, p, cl.addon.base)) p[cl.addon.base.len..] else p;
    const img = loadImage(cl.addon, rel) orelse return cl.fail("Could not load icon {s}", .{p});
    if (ba.icon) |old| old.release();
    ba.icon = img;
    cl.e.app.redraw();
    return .now;
}

fn baEnable(cl: *Call) !Answer {
    (try actionOf(cl)).enabled = std.mem.eql(u8, cl.name, "browserAction.enable");
    cl.e.app.redraw();
    return .now;
}

fn baIsEnabled(cl: *Call) !Answer {
    try cl.out.print("{}", .{(try actionOf(cl)).enabled});
    return .now;
}

fn baOpenPopup(cl: *Call) !Answer {
    _ = try actionOf(cl);
    if (cl.addon.action.popup.len == 0) return cl.fail("the add-on has no pop-up", .{});
    openPopup(cl.e, cl.addon);
    return .now;
}

fn baUserSettings(cl: *Call) !Answer {
    try cl.out.writeAll("{\"isOnToolbar\":true}");
    return .now;
}

/// The user clicked add-on `a`'s toolbar button: its pop-up opens, or
/// browserAction.onClicked fires. Either gives it the tab shown.
pub fn actionClicked(e: *Engine, a: *AddOn) void {
    if (e.app.tabs.items.len == 0) return;
    const t = e.app.tab();
    a.active_tab = t.id;
    if (a.action.popup.len > 0) {
        if (e.popup_addon == a) return closePopup(e);
        return openPopup(e, a);
    }
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    writeTab(e, &out.writer, t, a) catch return;
    emit(e, a, "browserAction.onClicked", &.{ out.written(), "{\"modifiers\":[],\"button\":0}" }, .pages);
}

// ---- commands ----

fn commandsGetAll(cl: *Call) !Answer {
    try cl.out.writeByte('[');
    for (cl.addon.manifest.commands, 0..) |cmd, i| {
        if (i > 0) try cl.out.writeByte(',');
        try cl.out.writeAll("{\"name\":");
        try jstr(cl.out, cmd.name);
        try cl.out.writeAll(",\"description\":");
        try jstr(cl.out, cmd.description);
        try cl.out.writeAll(",\"shortcut\":");
        try jstr(cl.out, cmd.key);
        try cl.out.writeByte('}');
    }
    try cl.out.writeByte(']');
    return .now;
}

pub const Mods = struct { ctrl: bool = false, alt: bool = false, shift: bool = false };

/// Whether `shortcut`, as a manifest writes it ("Ctrl+Shift+L"), is the
/// key `sym` with `mods`.
pub fn shortcutIs(shortcut: []const u8, sym: u32, mods: Mods) bool {
    if (shortcut.len == 0) return false;
    var want: Mods = .{};
    var key: []const u8 = "";
    var it = std.mem.splitScalar(u8, shortcut, '+');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, "Ctrl") or std.mem.eql(u8, part, "Command") or std.mem.eql(u8, part, "MacCtrl")) {
            want.ctrl = true;
        } else if (std.mem.eql(u8, part, "Alt")) {
            want.alt = true;
        } else if (std.mem.eql(u8, part, "Shift")) {
            want.shift = true;
        } else key = part;
    }
    if (want.ctrl != mods.ctrl or want.alt != mods.alt or want.shift != mods.shift) return false;
    const lower = c.xkb_keysym_to_lower(sym);
    if (key.len == 1) {
        const ch = std.ascii.toLower(key[0]);
        return lower == ch;
    }
    const named = [_]struct { []const u8, u32 }{
        .{ "Comma", c.XKB_KEY_comma },        .{ "Period", c.XKB_KEY_period }, .{ "Space", c.XKB_KEY_space },
        .{ "Home", c.XKB_KEY_Home },          .{ "End", c.XKB_KEY_End },       .{ "PageUp", c.XKB_KEY_Page_Up },
        .{ "PageDown", c.XKB_KEY_Page_Down }, .{ "Insert", c.XKB_KEY_Insert }, .{ "Delete", c.XKB_KEY_Delete },
        .{ "Up", c.XKB_KEY_Up },              .{ "Down", c.XKB_KEY_Down },     .{ "Left", c.XKB_KEY_Left },
        .{ "Right", c.XKB_KEY_Right },
    };
    for (named) |n| if (std.mem.eql(u8, n[0], key)) return lower == n[1] or (n[1] == c.XKB_KEY_comma and sym == c.XKB_KEY_less) or (n[1] == c.XKB_KEY_period and sym == c.XKB_KEY_greater);
    if (key.len >= 2 and key[0] == 'F') {
        const n = std.fmt.parseInt(u32, key[1..], 10) catch return false;
        return n >= 1 and n <= 12 and sym == @as(u32, c.XKB_KEY_F1) + n - 1;
    }
    return false;
}

test shortcutIs {
    try std.testing.expect(shortcutIs("Ctrl+Period", c.XKB_KEY_period, .{ .ctrl = true }));
    try std.testing.expect(!shortcutIs("Ctrl+Period", c.XKB_KEY_period, .{ .ctrl = true, .shift = true }));
    try std.testing.expect(shortcutIs("Ctrl+Shift+L", c.XKB_KEY_L, .{ .ctrl = true, .shift = true }));
    try std.testing.expect(!shortcutIs("Ctrl+Shift+L", c.XKB_KEY_K, .{ .ctrl = true, .shift = true }));
    try std.testing.expect(shortcutIs("Alt+5", c.XKB_KEY_5, .{ .alt = true }));
    try std.testing.expect(shortcutIs("Ctrl+F2", c.XKB_KEY_F2, .{ .ctrl = true }));
}

/// A key the browser does not use: an add-on's shortcut fires, and
/// returns true, or none does.
pub fn command(e: *Engine, sym: u32, mods: Mods) bool {
    for (e.addons.items) |a| {
        if (!a.enabled) continue;
        for (a.manifest.commands) |cmd| {
            if (!shortcutIs(cmd.key, sym, mods)) continue;
            if (e.app.tabs.items.len > 0) a.active_tab = e.app.tab().id;
            if (std.mem.eql(u8, cmd.name, "_execute_browser_action") or std.mem.eql(u8, cmd.name, "_execute_action")) {
                actionClicked(e, a);
                return true;
            }
            var out: std.Io.Writer.Allocating = .init(gpa);
            defer out.deinit();
            jstr(&out.writer, cmd.name) catch return true;
            const tab_json = blk: {
                var tw: std.Io.Writer.Allocating = .init(gpa);
                if (e.app.tabs.items.len > 0) writeTab(e, &tw.writer, e.app.tab(), a) catch {};
                break :blk tw;
            };
            var tw = tab_json;
            defer tw.deinit();
            emit(e, a, "commands.onCommand", &.{ out.written(), if (tw.written().len > 0) tw.written() else "null" }, .pages);
            return true;
        }
    }
    return false;
}

// ---- menus ----

fn menuPerm(cl: *Call) !void {
    if (!cl.addon.has("menus") and !cl.addon.has("contextMenus")) return cl.fail("menus needs the \"menus\" or \"contextMenus\" permission", .{});
}

fn findMenu(a: *AddOn, id_json: []const u8) ?usize {
    for (a.menus.items, 0..) |m, i| if (std.mem.eql(u8, m.id, id_json)) return i;
    return null;
}

fn applyMenuProps(cl: *Call, m: *MenuItem, props: std.json.ObjectMap) !void {
    if (fieldStr(props, "title")) |s| try setText(&m.title, s);
    if (fieldStr(props, "type")) |s| m.kind = std.meta.stringToEnum(@TypeOf(m.kind), s) orelse .normal;
    if (fieldBool(props, "checked")) |b| m.checked = b;
    if (fieldBool(props, "enabled")) |b| m.enabled = b;
    if (fieldBool(props, "visible")) |b| m.visible = b;
    if (props.get("parentId")) |p| {
        if (m.parent) |old| gpa.free(old);
        m.parent = if (p == .null) null else try std.json.Stringify.valueAlloc(gpa, p, .{});
    }
    if (field(props, "contexts") == .array) {
        var mask: u32 = 0;
        for (field(props, "contexts").array.items) |x| {
            if (x != .string) continue;
            const s = x.string;
            mask |= if (std.mem.eql(u8, s, "all")) ctx_all else if (std.mem.eql(u8, s, "page")) ctx_page else if (std.mem.eql(u8, s, "link")) ctx_link else if (std.mem.eql(u8, s, "selection")) ctx_selection else if (std.mem.eql(u8, s, "image")) ctx_image else if (std.mem.eql(u8, s, "editable")) ctx_editable else if (std.mem.eql(u8, s, "frame")) ctx_frame else 0;
        }
        m.contexts = mask;
    }
    _ = cl;
}

fn menusCreate(cl: *Call) !Answer {
    try menuPerm(cl);
    const props = try cl.obj(0);
    const id = try std.json.Stringify.valueAlloc(gpa, field(props, "id"), .{});
    if (findMenu(cl.addon, id) != null) {
        gpa.free(id);
        return cl.fail("ID already exists", .{});
    }
    var m: MenuItem = .{ .id = id };
    errdefer freeMenu(&m);
    try applyMenuProps(cl, &m, props);
    try cl.addon.menus.append(gpa, m);
    return .now;
}

fn menusUpdate(cl: *Call) !Answer {
    try menuPerm(cl);
    const id = try std.json.Stringify.valueAlloc(cl.a, cl.arg(0), .{});
    const i = findMenu(cl.addon, id) orelse return cl.fail("Could not find any MenuItem with id: {s}", .{id});
    try applyMenuProps(cl, &cl.addon.menus.items[i], try cl.obj(1));
    return .now;
}

fn removeMenu(a: *AddOn, id: []const u8) void {
    const i = findMenu(a, id) orelse return;
    var m = a.menus.orderedRemove(i);
    // Its children with it.
    var j: usize = a.menus.items.len;
    while (j > 0) {
        j -= 1;
        if (j >= a.menus.items.len) continue;
        const p = a.menus.items[j].parent orelse continue;
        if (std.mem.eql(u8, p, m.id)) {
            const child = gpa.dupe(u8, a.menus.items[j].id) catch continue;
            defer gpa.free(child);
            removeMenu(a, child);
            j = a.menus.items.len;
        }
    }
    freeMenu(&m);
}

fn menusRemove(cl: *Call) !Answer {
    try menuPerm(cl);
    const id = try std.json.Stringify.valueAlloc(cl.a, cl.arg(0), .{});
    if (findMenu(cl.addon, id) == null) return cl.fail("Could not find any MenuItem with id: {s}", .{id});
    removeMenu(cl.addon, id);
    return .now;
}

fn menusRemoveAll(cl: *Call) !Answer {
    try menuPerm(cl);
    for (cl.addon.menus.items) |*m| freeMenu(m);
    cl.addon.menus.clearRetainingCapacity();
    return .now;
}

/// What a menu item was chosen on, kept by its action.
const MenuClick = struct {
    e: *Engine,
    addon_id: []u8,
    item_id: []u8,
    tab_id: i32,
    page_url: []u8,
    link_url: []u8,
    link_text: []u8,
    src_url: []u8,
    editable: bool,
    selection: bool,

    fn free(data: ?*anyopaque, _: ?*c.GClosure) callconv(.c) void {
        const m: *MenuClick = @ptrCast(@alignCast(data));
        for ([_][]u8{ m.addon_id, m.item_id, m.page_url, m.link_url, m.link_text, m.src_url }) |s| gpa.free(s);
        gpa.destroy(m);
    }
};

/// The add-ons' menu items for a context menu on `hit` in tab `t`,
/// appended to `cm`.
pub fn contextMenu(e: *Engine, cm: *c.WebKitContextMenu, hit: *c.WebKitHitTestResult, t: *Tab) void {
    var mask: u32 = 0;
    if (c.webkit_hit_test_result_context_is_link(hit) != 0) mask |= ctx_link;
    if (c.webkit_hit_test_result_context_is_image(hit) != 0) mask |= ctx_image;
    if (c.webkit_hit_test_result_context_is_editable(hit) != 0) mask |= ctx_editable;
    if (c.webkit_hit_test_result_context_is_selection(hit) != 0) mask |= ctx_selection;
    if (mask == 0) mask = ctx_page;
    for (e.addons.items) |a| {
        if (!a.enabled or a.menus.items.len == 0) continue;
        var top: std.ArrayList(usize) = .empty;
        defer top.deinit(gpa);
        for (a.menus.items, 0..) |m, i| if (m.parent == null and m.visible and (m.contexts & mask != 0)) top.append(gpa, i) catch return;
        if (top.items.len == 0) continue;
        c.webkit_context_menu_append(cm, c.webkit_context_menu_item_new_separator());
        if (top.items.len == 1) {
            if (menuEntry(e, a, top.items[0], mask, hit, t)) |it| c.webkit_context_menu_append(cm, it);
            continue;
        }
        const sub = c.webkit_context_menu_new();
        for (top.items) |i| if (menuEntry(e, a, i, mask, hit, t)) |it| c.webkit_context_menu_append(sub, it);
        const name = gpa.dupeSentinel(u8, a.name, 0) catch continue;
        defer gpa.free(name);
        c.webkit_context_menu_append(cm, c.webkit_context_menu_item_new_with_submenu(name.ptr, sub));
    }
}

fn menuEntry(e: *Engine, a: *AddOn, i: usize, mask: u32, hit: *c.WebKitHitTestResult, t: *Tab) ?*c.WebKitContextMenuItem {
    const m = a.menus.items[i];
    if (m.kind == .separator) return c.webkit_context_menu_item_new_separator();
    // `%s` in a title stands for the selection; it is not known here.
    var title: std.ArrayList(u8) = .empty;
    defer title.deinit(gpa);
    if (m.kind == .checkbox or m.kind == .radio) title.appendSlice(gpa, if (m.checked) "✓ " else "    ") catch return null;
    title.appendSlice(gpa, m.title) catch return null;
    title.append(gpa, 0) catch return null;
    const label: [*:0]const u8 = @ptrCast(title.items.ptr);
    // Children make a submenu.
    var has_children = false;
    for (a.menus.items) |x| if (x.parent) |p| if (std.mem.eql(u8, p, m.id)) {
        has_children = true;
    };
    if (has_children) {
        const sub = c.webkit_context_menu_new();
        for (a.menus.items, 0..) |x, j| {
            const p = x.parent orelse continue;
            if (!std.mem.eql(u8, p, m.id) or !x.visible or (x.contexts & mask == 0)) continue;
            if (menuEntry(e, a, j, mask, hit, t)) |it| c.webkit_context_menu_append(sub, it);
        }
        return c.webkit_context_menu_item_new_with_submenu(label, sub);
    }
    const mc = gpa.create(MenuClick) catch return null;
    mc.* = .{
        .e = e,
        .addon_id = gpa.dupe(u8, a.id) catch return null,
        .item_id = gpa.dupe(u8, m.id) catch return null,
        .tab_id = t.id,
        .page_url = gpa.dupe(u8, tabUrl(t)) catch return null,
        .link_url = gpa.dupe(u8, cText(c.webkit_hit_test_result_get_link_uri(hit))) catch return null,
        .link_text = gpa.dupe(u8, cText(c.webkit_hit_test_result_get_link_label(hit))) catch return null,
        .src_url = gpa.dupe(u8, cText(c.webkit_hit_test_result_get_image_uri(hit))) catch return null,
        .editable = c.webkit_hit_test_result_context_is_editable(hit) != 0,
        .selection = c.webkit_hit_test_result_context_is_selection(hit) != 0,
    };
    const action = c.g_simple_action_new("addon-menu", null);
    defer c.g_object_unref(action);
    c.g_simple_action_set_enabled(action, @intFromBool(m.enabled));
    _ = c.g_signal_connect_data(action, "activate", @ptrCast(&onMenuActivate), mc, &MenuClick.free, 0);
    return c.webkit_context_menu_item_new_from_gaction(@ptrCast(action), label, null);
}

fn cText(s: [*c]const u8) []const u8 {
    return if (s == null) "" else std.mem.span(s);
}

const MenuSelection = struct { e: *Engine, addon_id: []u8, info_head: []u8, tab_id: i32 };

fn onMenuActivate(_: *c.GSimpleAction, _: ?*c.GVariant, mc: *MenuClick) callconv(.c) void {
    const e = mc.e;
    const a = e.find(mc.addon_id) orelse return;
    const i = findMenu(a, mc.item_id) orelse return;
    const m = &a.menus.items[i];
    const was_checked = m.checked;
    switch (m.kind) {
        .checkbox => m.checked = !m.checked,
        .radio => {
            for (a.menus.items) |*x| if (x.kind == .radio and std.meta.eql(x.parent != null, m.parent != null) and (x.parent == null or std.mem.eql(u8, x.parent.?, m.parent.?))) {
                x.checked = false;
            };
            m.checked = true;
        },
        else => {},
    }
    a.active_tab = mc.tab_id;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    w.print("{{\"menuItemId\":{s}", .{m.id}) catch return;
    if (m.parent) |p| w.print(",\"parentMenuItemId\":{s}", .{p}) catch return;
    w.print(",\"editable\":{},\"modifiers\":[],\"button\":0,\"frameId\":0", .{mc.editable}) catch return;
    if (m.kind == .checkbox or m.kind == .radio) w.print(",\"checked\":{},\"wasChecked\":{}", .{ m.checked, was_checked }) catch return;
    for ([_]struct { []const u8, []const u8 }{ .{ "pageUrl", mc.page_url }, .{ "linkUrl", mc.link_url }, .{ "linkText", mc.link_text }, .{ "srcUrl", mc.src_url } }) |kv| {
        if (kv[1].len == 0) continue;
        w.print(",\"{s}\":", .{kv[0]}) catch return;
        jstr(w, kv[1]) catch return;
    }
    if (kv_media(mc)) w.writeAll(",\"mediaType\":\"image\"") catch return;
    const t = tabById(e, mc.tab_id) orelse return;
    if (!mc.selection) return menuClicked(e, a, out.written(), t);
    // The selection's text, from the page, then the event.
    const s = gpa.create(MenuSelection) catch return;
    s.* = .{ .e = e, .addon_id = gpa.dupe(u8, a.id) catch return, .info_head = gpa.dupe(u8, out.written()) catch return, .tab_id = t.id };
    const js = "window.getSelection().toString()";
    c.webkit_web_view_evaluate_javascript(t.web_view, js, js.len, null, null, null, &onSelectionText, s);
}

fn kv_media(mc: *const MenuClick) bool {
    return mc.src_url.len > 0;
}

fn onSelectionText(src: ?*c.GObject, res: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
    const s: *MenuSelection = @ptrCast(@alignCast(data));
    defer {
        gpa.free(s.addon_id);
        gpa.free(s.info_head);
        gpa.destroy(s);
    }
    const v = c.webkit_web_view_evaluate_javascript_finish(@ptrCast(src), res, null);
    defer if (v != null) c.g_object_unref(v);
    const text = if (v != null) c.jsc_value_to_string(v) else null;
    defer if (text != null) c.g_free(text);
    const a = s.e.find(s.addon_id) orelse return;
    const t = tabById(s.e, s.tab_id) orelse return;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    out.writer.writeAll(s.info_head) catch return;
    out.writer.writeAll(",\"selectionText\":") catch return;
    jstr(&out.writer, if (text != null) std.mem.span(text) else "") catch return;
    menuClicked(s.e, a, out.written(), t);
}

/// menus.onClicked, with `head` the info object not yet closed.
fn menuClicked(e: *Engine, a: *AddOn, head: []const u8, t: *Tab) void {
    var info: std.Io.Writer.Allocating = .init(gpa);
    defer info.deinit();
    info.writer.writeAll(head) catch return;
    info.writer.writeByte('}') catch return;
    var tab: std.Io.Writer.Allocating = .init(gpa);
    defer tab.deinit();
    writeTab(e, &tab.writer, t, a) catch return;
    emit(e, a, "menus.onClicked", &.{ info.written(), tab.written() }, .pages);
}

// ---- notifications ----

fn notifyBus(e: *Engine) ?*c.GDBusConnection {
    if (e.bus_tried) return e.bus;
    e.bus_tried = true;
    e.bus = c.g_bus_get_sync(c.G_BUS_TYPE_SESSION, null, null);
    if (e.bus) |b| {
        _ = c.g_dbus_connection_signal_subscribe(b, null, "org.freedesktop.Notifications", null, "/org/freedesktop/Notifications", null, c.G_DBUS_SIGNAL_FLAGS_NONE, &onNotifySignal, e, null);
    }
    return e.bus;
}

const NotifyCall = struct { e: *Engine, addon_id: []u8, id: []u8, title: []u8, message: []u8 };

fn notificationsCreate(cl: *Call) !Answer {
    try cl.need("notifications");
    const e = cl.e;
    const a = cl.addon;
    const opts = try cl.obj(1);
    var id_buf: [32]u8 = undefined;
    const id = if (cl.arg(0) == .string and cl.arg(0).string.len > 0) cl.arg(0).string else blk: {
        e.serial +%= 1;
        break :blk std.fmt.bufPrint(&id_buf, "waystep-{d}", .{e.serial}) catch unreachable;
    };
    const title = fieldStr(opts, "title") orelse "";
    const message = fieldStr(opts, "message") orelse "";
    for (a.notifications.items) |n| if (std.mem.eql(u8, n.id, id)) closeNotification(e, n.dbus_id);
    removeNotification(a, id);
    try a.notifications.append(gpa, .{ .id = try gpa.dupe(u8, id) });
    jstr(cl.out, id) catch {};
    const nc = try gpa.create(NotifyCall);
    nc.* = .{ .e = e, .addon_id = try gpa.dupe(u8, a.id), .id = try gpa.dupe(u8, id), .title = try std.fmt.allocPrint(gpa, "{s}", .{title}), .message = try gpa.dupe(u8, message) };
    const bus = notifyBus(e) orelse {
        onNotified(null, null, nc);
        return .now;
    };
    const tz = try cl.a.dupeSentinel(u8, title, 0);
    const mz = try cl.a.dupeSentinel(u8, message, 0);
    const actions = [_:null]?[*:0]const u8{ "default", "Open" };
    const sv = c.g_variant_type_new("{sv}");
    defer c.g_variant_type_free(sv);
    var children = [_]?*c.GVariant{
        c.g_variant_new_string("WayStep Browser"),
        c.g_variant_new_uint32(0),
        c.g_variant_new_string(""),
        c.g_variant_new_string(tz.ptr),
        c.g_variant_new_string(mz.ptr),
        c.g_variant_new_strv(@ptrCast(&actions), 2),
        c.g_variant_new_array(sv, null, 0),
        c.g_variant_new_int32(-1),
    };
    const params = c.g_variant_new_tuple(@ptrCast(&children), children.len);
    c.g_dbus_connection_call(bus, "org.freedesktop.Notifications", "/org/freedesktop/Notifications", "org.freedesktop.Notifications", "Notify", params, null, c.G_DBUS_CALL_FLAGS_NONE, 5000, null, &onNotified, nc);
    return .now;
}

fn onNotified(src: ?*c.GObject, res: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
    const nc: *NotifyCall = @ptrCast(@alignCast(data));
    defer {
        for ([_][]u8{ nc.addon_id, nc.id, nc.title, nc.message }) |s| gpa.free(s);
        gpa.destroy(nc);
    }
    const e = nc.e;
    const reply = if (src != null) c.g_dbus_connection_call_finish(@ptrCast(src), res, null) else null;
    const a = e.find(nc.addon_id);
    if (reply) |r| {
        defer c.g_variant_unref(r);
        const child = c.g_variant_get_child_value(r, 0);
        defer c.g_variant_unref(child);
        const dbus_id = c.g_variant_get_uint32(child);
        if (a) |ad| for (ad.notifications.items) |*n| if (std.mem.eql(u8, n.id, nc.id)) {
            n.dbus_id = dbus_id;
        };
        log("notification {d} shown by the notification service: {s}", .{ dbus_id, nc.title });
        if (a) |ad| emit(e, ad, "notifications.onShown", &.{jsonStr(nc.id) orelse return}, .pages);
        return;
    }
    // No notification service: shown in the window for a while.
    const text = std.fmt.allocPrint(gpa, "{s}: {s}{s}{s}", .{ if (a) |ad| ad.name else "", nc.title, if (nc.message.len > 0) " — " else "", nc.message }) catch return;
    if (e.toast) |old| gpa.free(old);
    e.toast = text;
    if (e.toast_timer != 0) _ = c.g_source_remove(e.toast_timer);
    e.toast_timer = c.g_timeout_add_seconds(6, &onToastTimeout, e);
    e.app.redraw();
    log("notification: {s}", .{text});
}

fn jsonStr(s: []const u8) ?[]const u8 {
    const S = struct {
        var buf: [512]u8 = undefined;
    };
    var w: std.Io.Writer = .fixed(&S.buf);
    jstr(&w, s) catch return null;
    return w.buffered();
}

fn onToastTimeout(data: ?*anyopaque) callconv(.c) c.gboolean {
    const e: *Engine = @ptrCast(@alignCast(data));
    e.toast_timer = 0;
    if (e.toast) |t| gpa.free(t);
    e.toast = null;
    e.app.redraw();
    return 0;
}

fn onNotifySignal(_: ?*c.GDBusConnection, _: [*c]const u8, _: [*c]const u8, _: [*c]const u8, signal: [*c]const u8, params: ?*c.GVariant, data: ?*anyopaque) callconv(.c) void {
    const e: *Engine = @ptrCast(@alignCast(data));
    const p = params orelse return;
    const first = c.g_variant_get_child_value(p, 0);
    defer c.g_variant_unref(first);
    if (c.g_variant_is_of_type(first, @ptrCast("u")) == 0) return;
    const id = c.g_variant_get_uint32(first);
    const sig = std.mem.span(signal);
    for (e.addons.items) |a| for (a.notifications.items) |n| {
        if (n.dbus_id != id or id == 0) continue;
        const nid = jsonStr(n.id) orelse return;
        if (std.mem.eql(u8, sig, "ActionInvoked")) {
            emit(e, a, "notifications.onClicked", &.{nid}, .pages);
        } else if (std.mem.eql(u8, sig, "NotificationClosed")) {
            const reason_v = c.g_variant_get_child_value(p, 1);
            defer c.g_variant_unref(reason_v);
            const by_user = c.g_variant_get_uint32(reason_v) == 2;
            emit(e, a, "notifications.onClosed", &.{ nid, if (by_user) "true" else "false" }, .pages);
            removeNotification(a, n.id);
        }
        return;
    };
}

fn closeNotification(e: *Engine, dbus_id: u32) void {
    if (dbus_id == 0) return;
    const bus = notifyBus(e) orelse return;
    c.g_dbus_connection_call(bus, "org.freedesktop.Notifications", "/org/freedesktop/Notifications", "org.freedesktop.Notifications", "CloseNotification", c.g_variant_new_tuple(@ptrCast(&[_]?*c.GVariant{c.g_variant_new_uint32(dbus_id)}), 1), null, c.G_DBUS_CALL_FLAGS_NONE, -1, null, null, null);
}

fn removeNotification(a: *AddOn, id: []const u8) void {
    for (a.notifications.items, 0..) |n, i| if (std.mem.eql(u8, n.id, id)) {
        gpa.free(n.id);
        _ = a.notifications.orderedRemove(i);
        return;
    };
}

fn notificationsClear(cl: *Call) !Answer {
    const id = try cl.str(0);
    for (cl.addon.notifications.items) |n| if (std.mem.eql(u8, n.id, id)) {
        closeNotification(cl.e, n.dbus_id);
        removeNotification(cl.addon, id);
        try cl.out.writeAll("true");
        return .now;
    };
    try cl.out.writeAll("false");
    return .now;
}

fn notificationsGetAll(cl: *Call) !Answer {
    try cl.out.writeByte('{');
    for (cl.addon.notifications.items, 0..) |n, i| {
        if (i > 0) try cl.out.writeByte(',');
        try jstr(cl.out, n.id);
        try cl.out.writeAll(":{}");
    }
    try cl.out.writeByte('}');
    return .now;
}

fn notificationsLevel(cl: *Call) !Answer {
    try cl.out.writeAll("\"granted\"");
    return .now;
}

// ---- cookies ----

const CookieOp = struct {
    e: *Engine,
    addon_id: []u8,
    reply: *c.WebKitScriptMessageReply,
    kind: enum { get, get_all, remove, set },
    /// The details object, as JSON.
    details: []u8,
};

fn cookieManager(e: *Engine) *c.WebKitCookieManager {
    return c.webkit_network_session_get_cookie_manager(e.app.net).?;
}

fn writeCookie(w: *std.Io.Writer, ck: *c.SoupCookie) !void {
    const domain = cText(c.soup_cookie_get_domain(ck));
    try w.writeAll("{\"name\":");
    try jstr(w, cText(c.soup_cookie_get_name(ck)));
    try w.writeAll(",\"value\":");
    try jstr(w, cText(c.soup_cookie_get_value(ck)));
    try w.writeAll(",\"domain\":");
    try jstr(w, domain);
    try w.writeAll(",\"path\":");
    try jstr(w, cText(c.soup_cookie_get_path(ck)));
    const same: []const u8 = switch (c.soup_cookie_get_same_site_policy(ck)) {
        c.SOUP_SAME_SITE_POLICY_LAX => "lax",
        c.SOUP_SAME_SITE_POLICY_STRICT => "strict",
        else => "no_restriction",
    };
    try w.print(",\"hostOnly\":{},\"secure\":{},\"httpOnly\":{},\"sameSite\":\"{s}\",\"storeId\":\"firefox-default\",\"firstPartyDomain\":\"\"", .{ domain.len == 0 or domain[0] != '.', c.soup_cookie_get_secure(ck) != 0, c.soup_cookie_get_http_only(ck) != 0, same });
    if (c.soup_cookie_get_expires(ck)) |exp| {
        try w.print(",\"session\":false,\"expirationDate\":{d}", .{c.g_date_time_to_unix(exp)});
    } else try w.writeAll(",\"session\":true");
    try w.writeByte('}');
}

/// Whether add-on `a` may see cookies of `domain`.
fn cookieAllowed(a: *const AddOn, domain: []const u8) bool {
    const host = std.mem.trimStart(u8, domain, ".");
    var buf: [300]u8 = undefined;
    for ([_][]const u8{ "https", "http" }) |s| {
        const u = std.fmt.bufPrint(&buf, "{s}://{s}/", .{ s, host[0..@min(host.len, 250)] }) catch return false;
        if (a.manifest.hostAllowed(u)) return true;
    }
    return false;
}

fn cookieStart(cl: *Call, kind: @FieldType(CookieOp, "kind")) !Answer {
    try cl.need("cookies");
    const d = try cl.obj(0);
    const url = fieldStr(d, "url");
    if (url) |u| if (!cl.addon.manifest.hostAllowed(u)) return cl.fail("Permission denied for {s}", .{u});
    if (kind != .get_all and url == null) return cl.fail("url must be given", .{});
    const op = try gpa.create(CookieOp);
    op.* = .{ .e = cl.e, .addon_id = try gpa.dupe(u8, cl.addon.id), .reply = undefined, .kind = kind, .details = try std.json.Stringify.valueAlloc(gpa, cl.arg(0), .{}) };
    op.reply = cl.later();
    const cm = cookieManager(cl.e);
    if (kind == .set) {
        const host = (match_pattern.Url.split(url.?) orelse return cl.fail("Invalid url", .{})).host;
        const name = try cl.a.dupeSentinel(u8, fieldStr(d, "name") orelse "", 0);
        const value = try cl.a.dupeSentinel(u8, fieldStr(d, "value") orelse "", 0);
        const domain = try cl.a.dupeSentinel(u8, fieldStr(d, "domain") orelse host, 0);
        const path = try cl.a.dupeSentinel(u8, fieldStr(d, "path") orelse "/", 0);
        const ck = c.soup_cookie_new(name.ptr, value.ptr, domain.ptr, path.ptr, -1).?;
        defer c.soup_cookie_free(ck);
        c.soup_cookie_set_secure(ck, @intFromBool(fieldBool(d, "secure") orelse false));
        c.soup_cookie_set_http_only(ck, @intFromBool(fieldBool(d, "httpOnly") orelse false));
        if (fieldStr(d, "sameSite")) |s| c.soup_cookie_set_same_site_policy(ck, if (std.mem.eql(u8, s, "strict")) c.SOUP_SAME_SITE_POLICY_STRICT else if (std.mem.eql(u8, s, "lax")) c.SOUP_SAME_SITE_POLICY_LAX else c.SOUP_SAME_SITE_POLICY_NONE);
        if (floatOf(field(d, "expirationDate"))) |exp| {
            const dt = c.g_date_time_new_from_unix_utc(@intFromFloat(exp));
            defer c.g_date_time_unref(dt);
            c.soup_cookie_set_expires(ck, dt);
        }
        c.webkit_cookie_manager_add_cookie(cm, ck, null, &onCookieDone, op);
    } else if (url) |u| {
        const z = try cl.a.dupeSentinel(u8, u, 0);
        c.webkit_cookie_manager_get_cookies(cm, z.ptr, null, &onCookies, op);
    } else c.webkit_cookie_manager_get_all_cookies(cm, null, &onCookies, op);
    return .later;
}

fn freeCookieOp(op: *CookieOp) void {
    gpa.free(op.addon_id);
    gpa.free(op.details);
    gpa.destroy(op);
}

fn onCookieDone(src: ?*c.GObject, res: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
    const op: *CookieOp = @ptrCast(@alignCast(data));
    defer freeCookieOp(op);
    var err: ?*c.GError = null;
    const ok = if (op.kind == .set) c.webkit_cookie_manager_add_cookie_finish(@ptrCast(src), res, &err) else c.webkit_cookie_manager_delete_cookie_finish(@ptrCast(src), res, &err);
    if (ok == 0) {
        finishError(op.e, op.reply, if (err) |x| std.mem.span(x.message) else "failed");
        if (err) |x| c.g_error_free(x);
        return;
    }
    // set answers with the cookie, remove with what was removed.
    finish(op.e, op.reply, op.details);
}

fn onCookies(src: ?*c.GObject, res: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
    const op: *CookieOp = @ptrCast(@alignCast(data));
    const e = op.e;
    const cm: *c.WebKitCookieManager = @ptrCast(src);
    const list = if (op.kind == .get_all and std.mem.indexOf(u8, op.details, "\"url\"") == null)
        c.webkit_cookie_manager_get_all_cookies_finish(cm, res, null)
    else
        c.webkit_cookie_manager_get_cookies_finish(cm, res, null);
    defer c.g_list_free_full(list, @ptrCast(&c.soup_cookie_free));
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const d = std.json.parseFromSliceLeaky(Value, arena.allocator(), op.details, .{}) catch Value{ .null = {} };
    const o: std.json.ObjectMap = if (d == .object) d.object else .{};
    const a = e.find(op.addon_id) orelse {
        finishError(e, op.reply, "the add-on is gone");
        freeCookieOp(op);
        return;
    };
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    var n: usize = 0;
    if (op.kind == .get_all) w.writeByte('[') catch {};
    var l: ?*c.GList = list;
    while (l) |node| : (l = node.next) {
        const ck: *c.SoupCookie = @ptrCast(@alignCast(node.data));
        const name = cText(c.soup_cookie_get_name(ck));
        const domain = cText(c.soup_cookie_get_domain(ck));
        if (fieldStr(o, "name")) |want| if (!std.mem.eql(u8, want, name)) continue;
        if (fieldStr(o, "domain")) |want| {
            const dm = std.mem.trimStart(u8, domain, ".");
            const wd = std.mem.trimStart(u8, want, ".");
            if (!std.ascii.eqlIgnoreCase(dm, wd) and !(dm.len > wd.len and dm[dm.len - wd.len - 1] == '.' and std.ascii.eqlIgnoreCase(dm[dm.len - wd.len ..], wd))) continue;
        }
        if (fieldStr(o, "path")) |want| if (!std.mem.eql(u8, want, cText(c.soup_cookie_get_path(ck)))) continue;
        if (fieldBool(o, "secure")) |want| if (want != (c.soup_cookie_get_secure(ck) != 0)) continue;
        if (fieldBool(o, "session")) |want| if (want != (c.soup_cookie_get_expires(ck) == null)) continue;
        if (!cookieAllowed(a, domain)) continue;
        switch (op.kind) {
            .get_all => {
                if (n > 0) w.writeByte(',') catch {};
                writeCookie(w, ck) catch {};
            },
            .get => {
                writeCookie(w, ck) catch {};
                n += 1;
                break;
            },
            .remove => {
                op.kind = .remove;
                c.webkit_cookie_manager_delete_cookie(cm, ck, null, &onCookieDone, op);
                return;
            },
            .set => {},
        }
        n += 1;
    }
    if (op.kind == .get_all) w.writeByte(']') catch {};
    finish(e, op.reply, if (op.kind == .get and n == 0) "null" else if (op.kind == .remove) "null" else out.written());
    freeCookieOp(op);
}

fn cookiesGet(cl: *Call) !Answer {
    return cookieStart(cl, .get);
}

fn cookiesGetAll(cl: *Call) !Answer {
    return cookieStart(cl, .get_all);
}

fn cookiesSet(cl: *Call) !Answer {
    return cookieStart(cl, .set);
}

fn cookiesRemove(cl: *Call) !Answer {
    return cookieStart(cl, .remove);
}

fn cookieStores(cl: *Call) !Answer {
    try cl.out.writeAll("[{\"id\":\"firefox-default\",\"incognito\":false,\"tabIds\":[");
    for (cl.e.app.tabs.items, 0..) |t, i| {
        if (i > 0) try cl.out.writeByte(',');
        try cl.out.print("{d}", .{t.id});
    }
    try cl.out.writeAll("]}]");
    return .now;
}

// ---- downloads ----

const downloads_mod = @import("downloads.zig");

fn isoTime(w: *std.Io.Writer, secs: i64) !void {
    const dt = c.g_date_time_new_from_unix_utc(secs) orelse return w.writeAll("\"\"");
    defer c.g_date_time_unref(dt);
    const s = c.g_date_time_format_iso8601(dt) orelse return w.writeAll("\"\"");
    defer c.g_free(s);
    try jstr(w, std.mem.span(s));
}

const DlView = struct { id: u32, url: []const u8, path: []const u8, state: downloads_mod.State, received: u64, total: u64, time: i64, dl: ?*c.WebKitDownload };

fn dlViewOf(r: *const downloads_mod.Record) DlView {
    const live = if (r.download) |d| d.dl else null;
    return .{
        .id = r.id,
        .url = r.source,
        .path = r.path,
        .state = if (r.download) |d| d.state else r.state,
        .received = if (live) |l| c.webkit_download_get_received_data_length(l) else r.size,
        .total = if (live) |l| blk: {
            const resp = c.webkit_download_get_response(l);
            break :blk if (resp != null) c.webkit_uri_response_get_content_length(resp) else 0;
        } else r.size,
        .time = r.time,
        .dl = live,
    };
}

fn writeDownload(w: *std.Io.Writer, d: DlView) !void {
    const state = switch (d.state) {
        .running => "in_progress",
        .done => "complete",
        .failed, .cancelled => "interrupted",
    };
    try w.print("{{\"id\":{d},\"url\":", .{d.id});
    try jstr(w, d.url);
    try w.writeAll(",\"filename\":");
    try jstr(w, d.path);
    try w.print(",\"state\":\"{s}\",\"bytesReceived\":{d},\"totalBytes\":{d},\"fileSize\":{d},\"exists\":{},\"paused\":false,\"canResume\":false,\"incognito\":false,\"danger\":\"safe\",\"mime\":\"\",\"startTime\":", .{ state, d.received, d.total, d.total, d.state == .done });
    try isoTime(w, d.time);
    if (d.state == .cancelled) try w.writeAll(",\"error\":\"USER_CANCELED\"") else if (d.state == .failed) try w.writeAll(",\"error\":\"NETWORK_FAILED\"");
    try w.writeByte('}');
}

fn downloadsDownload(cl: *Call) !Answer {
    try cl.need("downloads");
    const d = try cl.obj(0);
    const u = fieldStr(d, "url") orelse return cl.fail("url must be given", .{});
    if (fieldStr(d, "filename") != null) cl.addon.logOnce("calls browser.{s} with a filename, which is not supported: the server's name is used", "downloads.download");
    const z = try cl.a.dupeSentinel(u8, u, 0);
    const app = cl.e.app;
    const dl = c.webkit_network_session_download_uri(app.net, z.ptr) orelse return cl.fail("the download could not start", .{});
    defer c.g_object_unref(dl);
    app.downloads.add(dl);
    for (app.downloads.items.items) |x| if (x.dl == dl) {
        try cl.out.print("{d}", .{x.id});
        return .now;
    };
    return cl.fail("the download could not start", .{});
}

fn downloadMatches(q: std.json.ObjectMap, d: DlView) bool {
    if (intOf(field(q, "id"))) |id| if (id != d.id) return false;
    if (fieldStr(q, "url")) |u| if (!std.mem.eql(u8, u, d.url)) return false;
    if (fieldStr(q, "filename")) |f| if (!std.mem.eql(u8, f, d.path)) return false;
    if (fieldStr(q, "state")) |s| {
        const mine = switch (d.state) {
            .running => "in_progress",
            .done => "complete",
            else => "interrupted",
        };
        if (!std.mem.eql(u8, s, mine)) return false;
    }
    if (fieldStr(q, "query")) |s| if (std.mem.indexOf(u8, d.url, s) == null and std.mem.indexOf(u8, d.path, s) == null) return false;
    return true;
}

fn downloadsSearch(cl: *Call) !Answer {
    try cl.need("downloads");
    const q = try cl.obj(0);
    const limit = intOf(field(q, "limit")) orelse std.math.maxInt(i64);
    const recs = cl.e.app.downloads.records.items;
    try cl.out.writeByte('[');
    var n: i64 = 0;
    var i = recs.len;
    while (i > 0 and n < limit) {
        i -= 1;
        const v = dlViewOf(recs[i]);
        if (!downloadMatches(q, v)) continue;
        if (n > 0) try cl.out.writeByte(',');
        try writeDownload(cl.out, v);
        n += 1;
    }
    try cl.out.writeByte(']');
    return .now;
}

fn recordById(e: *Engine, id: i64) ?*downloads_mod.Record {
    for (e.app.downloads.records.items) |r| if (r.id == id) return r;
    return null;
}

fn downloadsCancel(cl: *Call) !Answer {
    try cl.need("downloads");
    const id = try cl.int(0);
    for (cl.e.app.downloads.items.items) |d| if (d.id == id) {
        if (d.state == .running) c.webkit_download_cancel(d.dl);
        return .now;
    };
    return cl.fail("Invalid download id {d}", .{id});
}

fn downloadsErase(cl: *Call) !Answer {
    try cl.need("downloads");
    const q = try cl.obj(0);
    const list = &cl.e.app.downloads;
    try cl.out.writeByte('[');
    var n: usize = 0;
    var i = list.records.items.len;
    while (i > 0) {
        i -= 1;
        if (i >= list.records.items.len) continue;
        const r = list.records.items[i];
        const v = dlViewOf(r);
        if (!downloadMatches(q, v) or v.state == .running) continue;
        if (n > 0) try cl.out.writeByte(',');
        try cl.out.print("{d}", .{r.id});
        n += 1;
        list.forget(r);
        var idb: [16]u8 = undefined;
        emitAll(cl.e, "downloads.onErased", &.{std.fmt.bufPrint(&idb, "{d}", .{v.id}) catch continue});
    }
    try cl.out.writeByte(']');
    return .now;
}

fn launch(cl: *Call, path: []const u8) !void {
    const z = try cl.a.dupeSentinel(u8, path, 0);
    const uri = c.g_filename_to_uri(z.ptr, null, null) orelse return cl.fail("Invalid path", .{});
    defer c.g_free(uri);
    if (c.g_app_info_launch_default_for_uri(uri, null, null) == 0) return cl.fail("Could not open {s}", .{path});
}

fn downloadsOpen(cl: *Call) !Answer {
    try cl.need("downloads");
    const r = recordById(cl.e, try cl.int(0)) orelse return cl.fail("Invalid download id", .{});
    try launch(cl, r.path);
    return .now;
}

fn downloadsShow(cl: *Call) !Answer {
    try cl.need("downloads");
    const r = recordById(cl.e, try cl.int(0)) orelse return cl.fail("Invalid download id", .{});
    try launch(cl, std.fs.path.dirname(r.path) orelse "/");
    try cl.out.writeAll("true");
    return .now;
}

fn downloadsShowFolder(cl: *Call) !Answer {
    try cl.need("downloads");
    const dir = downloads_mod.defaultDir() orelse return .now;
    defer gpa.free(dir);
    try launch(cl, if (cl.e.app.downloads.folder.len > 0) cl.e.app.downloads.folder else dir);
    return .now;
}

/// The downloads list's hook: downloads.onCreated and onChanged.
pub fn onDownload(ctx: *anyopaque, d: *downloads_mod.Download, created: bool) void {
    const e: *Engine = @ptrCast(@alignCast(ctx));
    const r = d.record orelse return;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    if (created) {
        writeDownload(&out.writer, dlViewOf(r)) catch return;
    } else {
        const state = switch (d.state) {
            .running => "in_progress",
            .done => "complete",
            else => "interrupted",
        };
        out.writer.print("{{\"id\":{d},\"state\":{{\"current\":\"{s}\"}}}}", .{ d.id, state }) catch return;
    }
    for (e.addons.items) |a| if (a.enabled and a.has("downloads")) emit(e, a, if (created) "downloads.onCreated" else "downloads.onChanged", &.{out.written()}, .pages);
}

// ---- permissions ----

/// Whether host pattern `h` covers pattern `p`.
fn covers(h: match_pattern.Pattern, p: match_pattern.Pattern) bool {
    if (h.all_urls) return true;
    if (p.all_urls) return false;
    if (h.scheme != p.scheme) {
        if (h.scheme != .http_or_https or (p.scheme != .http and p.scheme != .https)) return false;
    }
    if (!h.any_host) {
        if (p.any_host) return false;
        if (p.subdomains and !h.subdomains) return false;
        if (!h.hostMatches(p.host)) return false;
    }
    return match_pattern.glob(h.path, p.path);
}

test covers {
    const P = match_pattern.Pattern;
    try std.testing.expect(covers(try P.parse("*://*.a.org/*"), try P.parse("https://b.a.org/x")));
    try std.testing.expect(!covers(try P.parse("https://a.org/*"), try P.parse("*://a.org/*")));
    try std.testing.expect(!covers(try P.parse("https://a.org/*"), try P.parse("https://*.a.org/*")));
    try std.testing.expect(covers(try P.parse("<all_urls>"), try P.parse("<all_urls>")));
}

fn permissionsContains(cl: *Call) !Answer {
    const d = try cl.obj(0);
    var ok = true;
    if (field(d, "permissions") == .array) for (field(d, "permissions").array.items) |x| {
        if (x != .string or !cl.addon.has(x.string)) ok = false;
    };
    if (field(d, "origins") == .array) for (field(d, "origins").array.items) |x| {
        if (x != .string) {
            ok = false;
            continue;
        }
        const p = match_pattern.Pattern.parse(x.string) catch return cl.fail("Invalid origin: {s}", .{x.string});
        var any = false;
        for (cl.addon.manifest.hosts) |h| any = any or covers(h, p);
        ok = ok and any;
    };
    try cl.out.print("{}", .{ok});
    return .now;
}

fn permissionsGetAll(cl: *Call) !Answer {
    const a = cl.addon;
    try cl.out.writeAll("{\"permissions\":[");
    var first = true;
    for ([_][]const []const u8{ a.manifest.permissions, a.granted.items }) |list| for (list) |p| {
        if (!first) try cl.out.writeByte(',');
        first = false;
        try jstr(cl.out, p);
    };
    try cl.out.writeAll("],\"origins\":[");
    for (a.manifest.host_strings, 0..) |h, i| {
        if (i > 0) try cl.out.writeByte(',');
        try jstr(cl.out, h);
    }
    try cl.out.writeAll("]}");
    return .now;
}

/// Grants what the manifest lists, as permissions it asks for or may
/// ask for; nothing else.
fn permissionsRequest(cl: *Call) !Answer {
    const a = cl.addon;
    const d = try cl.obj(0);
    if (field(d, "permissions") == .array) for (field(d, "permissions").array.items) |x| {
        if (x != .string) return cl.fail("Invalid permission", .{});
        if (a.has(x.string)) continue;
        var optional = false;
        for (a.manifest.optional_permissions) |o| optional = optional or std.mem.eql(u8, o, x.string);
        if (!optional) {
            try cl.out.writeAll("false");
            return .now;
        }
    };
    if (field(d, "origins") == .array) for (field(d, "origins").array.items) |x| {
        if (x != .string) return cl.fail("Invalid origin", .{});
        const p = match_pattern.Pattern.parse(x.string) catch return cl.fail("Invalid origin: {s}", .{x.string});
        var any = false;
        for (a.manifest.hosts) |h| any = any or covers(h, p);
        if (!any) {
            try cl.out.writeAll("false");
            return .now;
        }
    };
    if (field(d, "permissions") == .array) for (field(d, "permissions").array.items) |x| {
        if (!a.has(x.string)) try a.granted.append(a.allocator(), try a.allocator().dupe(u8, x.string));
    };
    try cl.out.writeAll("true");
    return .now;
}

// ---- webNavigation ----

pub const NavEvent = enum { before, committed, completed, failed };

/// webNavigation for tab `t`'s top frame, from its web view's loads.
pub fn navigation(e: *Engine, t: *Tab, ev: NavEvent, url_now: []const u8, err: ?[]const u8) void {
    const opened = if (t.view) |v| v.opened_url else null;
    defer if (ev != .before) if (t.view) |v| if (v.opened_url) |u| {
        gpa.free(u);
        v.opened_url = null;
    };
    const url = if (url_now.len == 0) opened orelse url_now else url_now;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    w.print("{{\"tabId\":{d},\"frameId\":0,\"parentFrameId\":-1,\"processId\":-1,\"timeStamp\":{d},\"url\":", .{ t.id, milliNow() }) catch return;
    jstr(w, url) catch return;
    if (ev == .committed) w.writeAll(",\"transitionType\":\"link\",\"transitionQualifiers\":[]") catch return;
    if (err) |m| {
        w.writeAll(",\"error\":") catch return;
        jstr(w, m) catch return;
    }
    w.writeByte('}') catch return;
    if (t.view) |v| switch (ev) {
        .failed => v.nav_after_error = .finish,
        .completed => switch (v.nav_after_error) {
            .finish => {
                v.nav_after_error = .error_page;
                return;
            },
            .in_error_page => {
                v.nav_after_error = .none;
                return;
            },
            else => {},
        },
        .before => switch (v.nav_after_error) {
            .error_page => {
                v.nav_after_error = .in_error_page;
                return;
            },
            else => v.nav_after_error = .none,
        },
        .committed => if (v.nav_after_error == .in_error_page) return,
    };
    for (e.addons.items) |a| {
        if (!a.enabled or !a.has("webNavigation")) continue;
        switch (ev) {
            .before => emit(e, a, "webNavigation.onBeforeNavigate", &.{out.written()}, .pages),
            .committed => emit(e, a, "webNavigation.onCommitted", &.{out.written()}, .pages),
            .completed => {
                emit(e, a, "webNavigation.onDOMContentLoaded", &.{out.written()}, .pages);
                emit(e, a, "webNavigation.onCompleted", &.{out.written()}, .pages);
            },
            .failed => emit(e, a, "webNavigation.onErrorOccurred", &.{out.written()}, .pages),
        }
    }
}

/// Tab `t` was opened by a page for `url`.
pub fn tabOpened(t: *Tab, url: []const u8) void {
    const v = t.view orelse return;
    if (v.opened_url != null or url.len == 0) return;
    v.opened_url = gpa.dupe(u8, url) catch null;
}

/// webNavigation events `names` for frame `f`, a content script's frame
/// within a page: the browser learns of it only from its script, so its
/// tab and frameId are the ones scripting and tabs.sendMessage use.
fn subframeNav(e: *Engine, f: *const Frame, names: []const []const u8) void {
    const t = f.tab() orelse return;
    const a = f.addon;
    if (!a.enabled or !a.has("webNavigation")) return;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    for (names) |n| {
        out.clearRetainingCapacity();
        w.print("{{\"tabId\":{d},\"frameId\":{d},\"parentFrameId\":{d},\"processId\":-1,\"timeStamp\":{d},\"url\":", .{ t.id, f.id, f.parent, milliNow() }) catch return;
        jstr(w, f.url) catch return;
        if (std.mem.endsWith(u8, n, "onCommitted")) w.writeAll(",\"transitionType\":\"auto_subframe\",\"transitionQualifiers\":[]") catch return;
        w.writeByte('}') catch return;
        emit(e, a, n, &.{out.written()}, .pages);
    }
}

/// A content script's frame within a page loaded its document, or all.
fn callNav(cl: *Call) !Answer {
    const f = cl.frame;
    if (f.page or f.top) return .now;
    const what = try cl.str(0);
    if (std.mem.eql(u8, what, "dom")) subframeNav(cl.e, f, &.{"webNavigation.onDOMContentLoaded"});
    if (std.mem.eql(u8, what, "load")) subframeNav(cl.e, f, &.{"webNavigation.onCompleted"});
    return .now;
}

fn writeFrame(w: *std.Io.Writer, id: i32, parent: i32, url: []const u8) !void {
    try w.print("{{\"frameId\":{d},\"parentFrameId\":{d},\"errorOccurred\":false,\"url\":", .{ id, parent });
    try jstr(w, url);
    try w.writeByte('}');
}

/// The frames of tab `t` the add-on's content-script world knows, the
/// top one first, as webNavigation describes them.
fn writeFrames(cl: *Call, t: *Tab, only: ?i64) !void {
    var first = true;
    if (only == null) try cl.out.writeByte('[');
    if (only == null or only.? == 0) {
        try writeFrame(cl.out, 0, -1, tabUrl(t));
        first = false;
        if (only != null) return;
    }
    for (cl.e.frames.items) |f| {
        if (f.page or f.top or f.addon != cl.addon or f.tab() != t) continue;
        if (only) |o| if (o != f.id) continue;
        if (!first) try cl.out.writeByte(',');
        first = false;
        try writeFrame(cl.out, f.id, f.parent, f.url);
        if (only != null) return;
    }
    if (only != null) return cl.out.writeAll("null");
    try cl.out.writeByte(']');
}

fn navTab(cl: *Call) !*Tab {
    try cl.need("webNavigation");
    const d = try cl.obj(0);
    // The webNavigation permission shows frames' addresses by itself.
    return tabById(cl.e, intOf(field(d, "tabId")) orelse -1) orelse cl.fail("Invalid tab ID", .{});
}

fn navGetAllFrames(cl: *Call) !Answer {
    try writeFrames(cl, try navTab(cl), null);
    return .now;
}

fn navGetFrame(cl: *Call) !Answer {
    const t = try navTab(cl);
    try writeFrames(cl, t, intOf(field(try cl.obj(0), "frameId")) orelse 0);
    return .now;
}

// ---- idle ----

fn idleState(e: *const Engine, interval: i64) []const u8 {
    const idle_ms = milliNow() - e.last_input;
    return if (idle_ms >= interval * 1000) "idle" else "active";
}

fn idleQuery(cl: *Call) !Answer {
    try cl.need("idle");
    const interval = @max(15, intOf(cl.arg(0)) orelse 60);
    try cl.out.print("\"{s}\"", .{idleState(cl.e, interval)});
    return .now;
}

fn idleSetInterval(cl: *Call) !Answer {
    try cl.need("idle");
    cl.e.idle_interval = @max(15, try cl.int(0));
    return .now;
}

fn idleAutoLock(cl: *Call) !Answer {
    try cl.out.writeAll("0");
    return .now;
}

fn tellIdle(e: *Engine, state: []const u8) void {
    if (std.mem.eql(u8, state, e.idle_state)) return;
    e.idle_state = state;
    var buf: [16]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "\"{s}\"", .{state}) catch return;
    for (e.addons.items) |a| if (a.enabled and a.has("idle")) emit(e, a, "idle.onStateChanged", &.{s}, .pages);
}

fn onIdleTimer(data: ?*anyopaque) callconv(.c) c.gboolean {
    const e: *Engine = @ptrCast(@alignCast(data));
    tellIdle(e, idleState(e, e.idle_interval));
    return 1;
}

/// The user did something in the window.
pub fn noteInput(e: *Engine) void {
    e.last_input = milliNow();
    if (!std.mem.eql(u8, e.idle_state, "active")) tellIdle(e, "active");
}

// ---- privacy ----

fn privacyDefault(name: []const u8) []const u8 {
    if (std.mem.endsWith(u8, name, "webRTCIPHandlingPolicy")) return "\"default\"";
    if (std.mem.endsWith(u8, name, "trackingProtectionMode")) return "\"private_browsing\"";
    if (std.mem.endsWith(u8, name, "cookieConfig")) return "{\"behavior\":\"reject_trackers\",\"nonPersistentCookies\":false}";
    if (std.mem.endsWith(u8, name, "resistFingerprinting") or std.mem.endsWith(u8, name, "firstPartyIsolate") or std.mem.endsWith(u8, name, "httpsOnlyMode") or std.mem.endsWith(u8, name, "globalPrivacyControl")) return "false";
    // The browser saves no passwords and fills no forms itself.
    if (std.mem.startsWith(u8, name, "services.")) return "false";
    return "true";
}

fn privacyGet(cl: *Call) !Answer {
    try cl.need("privacy");
    const name = try cl.str(0);
    const v = cl.e.privacy.get(name) orelse privacyDefault(name);
    try cl.out.print("{{\"value\":{s},\"levelOfControl\":\"controllable_by_this_extension\"}}", .{v});
    return .now;
}

fn privacySet(cl: *Call) !Answer {
    try cl.need("privacy");
    const name = try cl.str(0);
    const d = try cl.obj(1);
    const json = try std.json.Stringify.valueAlloc(gpa, field(d, "value"), .{});
    const gop = try cl.e.privacy.getOrPut(gpa, name);
    if (gop.found_existing) gpa.free(gop.value_ptr.*) else gop.key_ptr.* = try gpa.dupe(u8, name);
    gop.value_ptr.* = json;
    cl.addon.logOnce("sets privacy.{s}, which the browser keeps but does not act on", name);
    try cl.out.writeAll("true");
    return .now;
}

fn privacyClear(cl: *Call) !Answer {
    try cl.need("privacy");
    if (cl.e.privacy.fetchRemove(try cl.str(0))) |kv| {
        gpa.free(kv.key);
        gpa.free(kv.value);
    }
    try cl.out.writeAll("true");
    return .now;
}

// ---- management ----

fn writeInfo(w: *std.Io.Writer, a: *const AddOn) !void {
    try w.writeAll("{\"id\":");
    try jstr(w, a.id);
    try w.writeAll(",\"name\":");
    try jstr(w, a.name);
    try w.writeAll(",\"shortName\":");
    try jstr(w, if (a.manifest.short_name.len > 0) a.manifest.short_name else a.name);
    try w.writeAll(",\"description\":");
    try jstr(w, a.description);
    try w.writeAll(",\"version\":");
    try jstr(w, a.manifest.version);
    try w.print(",\"mayDisable\":true,\"enabled\":{},\"installType\":\"normal\",\"type\":\"extension\",\"offlineEnabled\":false,\"optionsUrl\":", .{a.enabled});
    if (a.manifest.options_page) |p| {
        var buf: [512]u8 = undefined;
        try jstr(w, std.fmt.bufPrint(&buf, "{s}{s}", .{ a.base, std.mem.trimStart(u8, p, "/") }) catch "");
    } else try w.writeAll("\"\"");
    try w.writeAll(",\"permissions\":[");
    for (a.manifest.permissions, 0..) |p, i| {
        if (i > 0) try w.writeByte(',');
        try jstr(w, p);
    }
    try w.writeAll("],\"hostPermissions\":[");
    for (a.manifest.host_strings, 0..) |p, i| {
        if (i > 0) try w.writeByte(',');
        try jstr(w, p);
    }
    try w.writeAll("],\"icons\":[");
    for (a.manifest.icons, 0..) |ic, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("{{\"size\":{d},\"url\":\"{s}{s}\"}}", .{ ic.size, a.base, std.mem.trimStart(u8, ic.path, "/") });
    }
    try w.writeAll("]}");
}

/// The browser's one look, listed as Firefox lists its built-in themes:
/// add-ons that switch themes find it, and switching to it changes
/// nothing.
const default_theme = "default-theme@mozilla.org";
const default_theme_json = "{\"id\":\"" ++ default_theme ++ "\",\"name\":\"System theme\",\"shortName\":\"System theme\",\"description\":\"The browser's own look\",\"version\":\"1.0\",\"mayDisable\":false,\"enabled\":true,\"installType\":\"normal\",\"type\":\"theme\",\"offlineEnabled\":false,\"optionsUrl\":\"\",\"permissions\":[],\"hostPermissions\":[],\"icons\":[]}";

fn managementGetSelf(cl: *Call) !Answer {
    try writeInfo(cl.out, cl.addon);
    return .now;
}

fn managementGetAll(cl: *Call) !Answer {
    try cl.need("management");
    try cl.out.writeByte('[');
    for (cl.e.addons.items) |a| {
        try writeInfo(cl.out, a);
        try cl.out.writeByte(',');
    }
    try cl.out.writeAll(default_theme_json ++ "]");
    return .now;
}

fn managementGet(cl: *Call) !Answer {
    const id = try cl.str(0);
    if (!std.mem.eql(u8, id, cl.addon.id)) try cl.need("management");
    if (std.mem.eql(u8, id, default_theme)) {
        try cl.out.writeAll(default_theme_json);
        return .now;
    }
    const a = cl.e.find(id) orelse return cl.fail("No such addon {s}", .{id});
    try writeInfo(cl.out, a);
    return .now;
}

/// Firefox lets add-ons turn only themes on and off, and the browser
/// has none.
fn managementSetEnabled(cl: *Call) !Answer {
    try cl.need("management");
    const id = try cl.str(0);
    if (std.mem.eql(u8, id, default_theme)) {
        if (cl.arg(1) == .bool and !cl.arg(1).bool) return cl.fail("The system theme cannot be disabled", .{});
        return .now;
    }
    const a = cl.e.find(id) orelse return cl.fail("No such addon {s}", .{id});
    return cl.fail("setEnabled can only be used for themes, and {s} is not one", .{a.id});
}

fn emptyList(cl: *Call) !Answer {
    try cl.out.writeAll("[]");
    return .now;
}

// ---- declarativeNetRequest ----

/// Each add-on's static rulesets, dynamic and session rules become
/// content rule lists (src/dnr.zig) that WebKit checks every request of
/// every tab against. Compiled lists are kept in the filter store by
/// `<key>-<hash of what made them>-<n>`, so a start with the same rules
/// only loads them; new rules are translated on a thread and compiled
/// by WebKit, and the tabs take them once they are ready.

/// The rules an add-on's compile reads, gathered on the main thread.
const FilterJob = struct {
    e: *Engine,
    key: []u8 = &.{},
    gen: u32,
    /// `<key>-<hash>-`, the start of its lists' identifiers.
    prefix: [:0]u8 = @constCast(""),
    /// Its enabled rulesets' files, and the ids each has turned off.
    files: std.ArrayList([:0]u8) = .empty,
    disabled: std.ArrayList([]u8) = .empty,
    dynamic: []u8 = &.{},
    session: []u8 = &.{},
    /// The lists' JSON, once translated; then the compiled lists.
    lists: []const []const u8 = &.{},
    arena: std.heap.ArenaAllocator,
    filters: std.ArrayList(*c.WebKitUserContentFilter) = .empty,
    waiting: usize = 0,
    failed: bool = false,
    stats: dnr_mod.Stats = .{},

    fn destroy(j: *FilterJob) void {
        for (j.files.items) |f| gpa.free(f);
        j.files.deinit(gpa);
        for (j.disabled.items) |d| gpa.free(d);
        j.disabled.deinit(gpa);
        for (j.filters.items) |f| c.webkit_user_content_filter_unref(f);
        j.filters.deinit(gpa);
        gpa.free(j.dynamic);
        gpa.free(j.session);
        gpa.free(j.prefix);
        gpa.free(j.key);
        j.arena.deinit();
        gpa.destroy(j);
    }
};

fn hasDnr(a: *const AddOn) bool {
    return a.has("declarativeNetRequest") or a.has("declarativeNetRequestWithHostAccess");
}

/// The static rulesets of `a` that are on.
fn rulesetEnabled(a: *const AddOn, rs: manifest_mod.Ruleset) bool {
    const json = a.dnr.map.get("enabled") orelse return rs.enabled;
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    jstr(&w, rs.id) catch return false;
    return std.mem.indexOf(u8, json, w.buffered()) != null;
}

fn dropFilters(a: *AddOn) void {
    for (a.filters.items) |f| c.webkit_user_content_filter_unref(f);
    a.filters.clearRetainingCapacity();
}

/// Compiles `a`'s rules anew, or loads them as compiled before, and
/// gives them to the tabs.
fn updateFilters(e: *Engine, a: *AddOn) void {
    a.filter_gen +%= 1;
    if (!a.running or !hasDnr(a)) {
        if (a.filters.items.len > 0) {
            dropFilters(a);
            refill(e);
        }
        return;
    }
    const j = gpa.create(FilterJob) catch return;
    j.* = .{ .e = e, .gen = a.filter_gen, .arena = .init(gpa) };
    j.key = gpa.dupe(u8, a.key) catch return j.destroy();
    j.dynamic = gpa.dupe(u8, a.dnr.map.get("dynamic") orelse "[]") catch return j.destroy();
    j.session = gpa.dupe(u8, a.dnr_session.map.get("rules") orelse "[]") catch return j.destroy();
    // What the lists are made from: the add-on as installed, its
    // rulesets turned on and rules turned off, and its other rules.
    var h = std.hash.Wyhash.init(dnr_mod.version);
    h.update(a.manifest_json);
    h.update(a.manifest.version);
    for (a.manifest.rulesets) |rs| {
        if (!rulesetEnabled(a, rs)) continue;
        const path = filePath(gpa, a, rs.path) orelse continue;
        j.files.append(gpa, path) catch return j.destroy();
        h.update(rs.id);
        h.update(&.{0});
        const off = disabledIds(j.arena.allocator(), a, rs.id);
        j.disabled.append(gpa, gpa.dupe(u8, off) catch return j.destroy()) catch return j.destroy();
        h.update(off);
    }
    h.update(j.dynamic);
    h.update(&.{0});
    h.update(j.session);
    j.prefix = std.fmt.allocPrintSentinel(gpa, "{s}-{x:0>16}-", .{ a.key, h.final() }, 0) catch return j.destroy();
    c.webkit_user_content_filter_store_fetch_identifiers(e.filter_store, null, &onFilterIds, j);
}

/// The ids ruleset `id` of `a` has turned off, as a JSON list.
fn disabledIds(ar: std.mem.Allocator, a: *const AddOn, id: []const u8) []const u8 {
    const json = a.dnr.map.get("disabled") orelse return "[]";
    const v = std.json.parseFromSliceLeaky(Value, ar, json, .{}) catch return "[]";
    if (v != .object) return "[]";
    const ids = v.object.get(id) orelse return "[]";
    return std.json.Stringify.valueAlloc(ar, ids, .{}) catch "[]";
}

/// The job's add-on, if it is still there and its rules have not
/// changed since.
fn jobAddOn(j: *FilterJob) ?*AddOn {
    const a = j.e.byKey(j.key) orelse return null;
    return if (a.filter_gen == j.gen and a.running) a else null;
}

fn onFilterIds(src: ?*c.GObject, res: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
    const j: *FilterJob = @ptrCast(@alignCast(data));
    const ids = c.webkit_user_content_filter_store_fetch_identifiers_finish(@ptrCast(src), res);
    defer c.g_strfreev(ids);
    if (jobAddOn(j) == null) return j.destroy();
    // Compiled before: load them.
    var n: usize = 0;
    if (ids) |list| {
        var i: usize = 0;
        while (list[i]) |id| : (i += 1) {
            if (!std.mem.startsWith(u8, std.mem.span(id), j.prefix)) continue;
            n += 1;
        }
        if (n > 0) {
            j.waiting = n;
            i = 0;
            while (list[i]) |id| : (i += 1) if (std.mem.startsWith(u8, std.mem.span(id), j.prefix))
                c.webkit_user_content_filter_store_load(j.e.filter_store, id, null, &onFilterLoaded, j);
            return;
        }
    }
    _ = std.Thread.spawn(.{}, translateFilters, .{j}) catch {
        log("[{s}] its declarativeNetRequest rules could not be translated", .{j.key});
        return j.destroy();
    };
}

/// On its own thread: reads and translates the job's rules, then goes
/// back to the main loop to have them compiled.
fn translateFilters(j: *FilterJob) void {
    const ar = j.arena.allocator();
    var rules: std.ArrayList(Value) = .empty;
    for (j.files.items, j.disabled.items) |path, off| {
        const text = history.readFile(ar, path) orelse continue;
        const v = std.json.parseFromSliceLeaky(Value, ar, text, .{}) catch continue;
        const ids = std.json.parseFromSliceLeaky(Value, ar, off, .{}) catch Value{ .array = .init(ar) };
        if (v != .array) continue;
        for (v.array.items) |r| {
            if (ids == .array and r == .object) if (r.object.get("id")) |id| {
                const skip = for (ids.array.items) |x| {
                    if (x == .integer and id == .integer and x.integer == id.integer) break true;
                } else false;
                if (skip) continue;
            };
            rules.append(ar, r) catch {};
        }
    }
    for ([_][]const u8{ j.dynamic, j.session }) |text| {
        const v = std.json.parseFromSliceLeaky(Value, ar, text, .{}) catch continue;
        if (v == .array) rules.appendSlice(ar, v.array.items) catch {};
    }
    j.stats = dnr_mod.translate(ar, rules.items) catch .{};
    j.lists = j.stats.lists;
    _ = c.g_idle_add(&compileFilters, j);
}

fn compileFilters(data: ?*anyopaque) callconv(.c) c.gboolean {
    const j: *FilterJob = @ptrCast(@alignCast(data));
    const a = jobAddOn(j) orelse {
        j.destroy();
        return 0;
    };
    if (j.stats.skipped > 0) log("[{s}] {d} of its {d} declarativeNetRequest rules are not supported and are left out", .{ a.name, j.stats.skipped, j.stats.read });
    if (j.lists.len == 0) {
        finishFilters(j);
        return 0;
    }
    j.waiting = j.lists.len;
    for (j.lists, 0..) |list, i| {
        const id = std.fmt.allocPrintSentinel(j.arena.allocator(), "{s}{d}", .{ j.prefix, i }, 0) catch {
            j.waiting -= 1;
            j.failed = true;
            continue;
        };
        const bytes = c.g_bytes_new(list.ptr, list.len);
        defer c.g_bytes_unref(bytes);
        c.webkit_user_content_filter_store_save(j.e.filter_store, id.ptr, bytes, null, &onFilterLoaded, j);
    }
    return 0;
}

/// One list compiled or loaded; once all are, the add-on has them.
fn onFilterLoaded(src: ?*c.GObject, res: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
    const j: *FilterJob = @ptrCast(@alignCast(data));
    var err: ?*c.GError = null;
    // The same result type answers load and save.
    const f = c.webkit_user_content_filter_store_load_finish(@ptrCast(src), res, &err);
    if (f) |x| {
        j.filters.append(gpa, x) catch c.webkit_user_content_filter_unref(x);
    } else {
        j.failed = true;
        if (err) |x| {
            log("[{s}] its declarativeNetRequest rules could not be compiled: {s}", .{ j.key, std.mem.span(x.message) });
            c.g_error_free(x);
        }
    }
    j.waiting -= 1;
    if (j.waiting == 0) finishFilters(j);
}

fn finishFilters(j: *FilterJob) void {
    // A translation holds tens of megabytes it gives back on the way
    // out, which malloc otherwise keeps.
    defer _ = c.malloc_trim(0);
    defer j.destroy();
    const a = jobAddOn(j) orelse return;
    if (j.failed) return;
    dropFilters(a);
    a.filters.appendSlice(gpa, j.filters.items) catch return;
    j.filters.clearRetainingCapacity();
    forgetFilters(j.e, a.key, j.prefix);
    refill(j.e);
}

/// Removes the compiled lists of the add-on with `key` but those
/// starting with `keep`.
fn forgetFilters(e: *Engine, key: []const u8, keep: []const u8) void {
    const ctx = gpa.create(Forget) catch return;
    ctx.* = .{ .e = e, .key = gpa.dupe(u8, key) catch return gpa.destroy(ctx), .keep = gpa.dupe(u8, keep) catch return gpa.destroy(ctx) };
    c.webkit_user_content_filter_store_fetch_identifiers(e.filter_store, null, &onForgetIds, ctx);
}

const Forget = struct { e: *Engine, key: []u8, keep: []u8 };

fn onFilterRemoved(src: ?*c.GObject, res: ?*c.GAsyncResult, _: ?*anyopaque) callconv(.c) void {
    _ = c.webkit_user_content_filter_store_remove_finish(@ptrCast(src), res, null);
}

fn onForgetIds(src: ?*c.GObject, res: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
    const ctx: *Forget = @ptrCast(@alignCast(data));
    defer {
        gpa.free(ctx.key);
        gpa.free(ctx.keep);
        gpa.destroy(ctx);
    }
    const ids = c.webkit_user_content_filter_store_fetch_identifiers_finish(@ptrCast(src), res) orelse return;
    defer c.g_strfreev(ids);
    var i: usize = 0;
    while (ids[i]) |id| : (i += 1) {
        const s = std.mem.span(id);
        if (s.len <= ctx.key.len or !std.mem.startsWith(u8, s, ctx.key) or s[ctx.key.len] != '-') continue;
        if (ctx.keep.len > 0 and std.mem.startsWith(u8, s, ctx.keep)) continue;
        c.webkit_user_content_filter_store_remove(ctx.e.filter_store, id, null, &onFilterRemoved, null);
    }
}

// ---- declarativeNetRequest calls ----

/// A DNR rule checked as Chrome checks one, its message when it is not.
fn ruleProblem(r: Value) ?[]const u8 {
    if (r != .object) return "a rule must be an object";
    const id = r.object.get("id") orelse return "a rule needs an id";
    if (id != .integer or id.integer < 1) return "a rule's id must be a positive integer";
    if (r.object.get("priority")) |p| if (p != .integer or p.integer < 1) return "a rule's priority must be a positive integer";
    const action = r.object.get("action") orelse return "a rule needs an action";
    if (action != .object) return "a rule's action must be an object";
    const kind = fieldStr(action.object, "type") orelse return "a rule's action needs a type";
    const kinds = [_][]const u8{ "block", "redirect", "allow", "upgradeScheme", "modifyHeaders", "allowAllRequests" };
    if (!containsStr(&kinds, kind)) return "a rule's action type is not known";
    if (r.object.get("condition")) |cnd| if (cnd != .object) return "a rule's condition must be an object";
    return null;
}

/// The rule list `json` holds, with those whose ids are in `remove`
/// taken out and `add` checked and put in.
fn updateRules(cl: *Call, json: []const u8, remove: Value, add: Value, max: usize) ![]const u8 {
    const now = try std.json.parseFromSliceLeaky(Value, cl.a, json, .{});
    var out: std.ArrayList(Value) = .empty;
    for (now.array.items) |r| {
        const id = r.object.get("id").?.integer;
        const gone = remove == .array and for (remove.array.items) |x| {
            if (x == .integer and x.integer == id) break true;
        } else false;
        if (!gone) try out.append(cl.a, r);
    }
    if (add != .null and add != .array) return cl.fail("addRules must be a list", .{});
    if (add == .array) for (add.array.items) |r| {
        if (ruleProblem(r)) |m| return cl.fail("{s}", .{m});
        const id = r.object.get("id").?.integer;
        for (out.items) |x| if (x.object.get("id").?.integer == id) return cl.fail("Rule with id {d} does not have a unique ID.", .{id});
        try out.append(cl.a, r);
    };
    if (out.items.len > max) return cl.fail("The number of rules exceeds the maximum of {d}.", .{max});
    return std.json.Stringify.valueAlloc(cl.a, out.items, .{});
}

/// `rules` (JSON) but those `filter.ruleIds` leaves out.
fn writeRules(cl: *Call, rules: []const u8) !Answer {
    const f = try cl.obj(0);
    const ids = field(f, "ruleIds");
    if (ids != .array) {
        try cl.out.writeAll(rules);
        return .now;
    }
    const v = try std.json.parseFromSliceLeaky(Value, cl.a, rules, .{});
    try cl.out.writeByte('[');
    var first = true;
    for (v.array.items) |r| {
        const id = r.object.get("id").?.integer;
        const want = for (ids.array.items) |x| {
            if (x == .integer and x.integer == id) break true;
        } else false;
        if (!want) continue;
        if (!first) try cl.out.writeByte(',');
        first = false;
        try std.json.Stringify.value(r, .{}, cl.out);
    }
    try cl.out.writeByte(']');
    return .now;
}

fn setRules(cl: *Call, area: *Area, key: []const u8, json: []const u8) !void {
    var obj: std.json.ObjectMap = .{};
    try obj.put(cl.a, key, try std.json.parseFromSliceLeaky(Value, cl.a, json, .{}));
    var ch: std.Io.Writer.Discarding = .init(&.{});
    try area.set(.{ .object = obj }, &ch.writer);
    updateFilters(cl.e, cl.addon);
}

const max_dynamic_rules = 30000;
const max_session_rules = 5000;

fn dnrUpdateDynamic(cl: *Call) !Answer {
    const o = try cl.obj(0);
    const json = try updateRules(cl, cl.addon.dnr.map.get("dynamic") orelse "[]", field(o, "removeRuleIds"), field(o, "addRules"), max_dynamic_rules);
    try setRules(cl, &cl.addon.dnr, "dynamic", json);
    return .now;
}

fn dnrGetDynamic(cl: *Call) !Answer {
    return writeRules(cl, cl.addon.dnr.map.get("dynamic") orelse "[]");
}

fn dnrUpdateSession(cl: *Call) !Answer {
    const o = try cl.obj(0);
    const json = try updateRules(cl, cl.addon.dnr_session.map.get("rules") orelse "[]", field(o, "removeRuleIds"), field(o, "addRules"), max_session_rules);
    try setRules(cl, &cl.addon.dnr_session, "rules", json);
    return .now;
}

fn dnrGetSession(cl: *Call) !Answer {
    return writeRules(cl, cl.addon.dnr_session.map.get("rules") orelse "[]");
}

fn dnrUpdateEnabledRulesets(cl: *Call) !Answer {
    const a = cl.addon;
    const o = try cl.obj(0);
    const off = try stringsOf(cl.a, field(o, "disableRulesetIds"));
    const on = try stringsOf(cl.a, field(o, "enableRulesetIds"));
    for ([_][]const []const u8{ off, on }) |ids| for (ids) |id| {
        const known = for (a.manifest.rulesets) |rs| {
            if (std.mem.eql(u8, rs.id, id)) break true;
        } else false;
        if (!known) return cl.fail("Invalid ruleset id: {s}.", .{id});
    };
    var list: std.ArrayList(Value) = .empty;
    for (a.manifest.rulesets) |rs| {
        const want = if (containsStr(on, rs.id)) true else if (containsStr(off, rs.id)) false else rulesetEnabled(a, rs);
        if (want) try list.append(cl.a, .{ .string = rs.id });
    }
    const json = try std.json.Stringify.valueAlloc(cl.a, list.items, .{});
    try setRules(cl, &a.dnr, "enabled", json);
    return .now;
}

fn dnrGetEnabledRulesets(cl: *Call) !Answer {
    try cl.out.writeByte('[');
    var first = true;
    for (cl.addon.manifest.rulesets) |rs| if (rulesetEnabled(cl.addon, rs)) {
        if (!first) try cl.out.writeByte(',');
        first = false;
        try jstr(cl.out, rs.id);
    };
    try cl.out.writeByte(']');
    return .now;
}

fn dnrUpdateStaticRules(cl: *Call) !Answer {
    const a = cl.addon;
    const o = try cl.obj(0);
    const id = fieldStr(o, "rulesetId") orelse return cl.fail("rulesetId must be given", .{});
    const known = for (a.manifest.rulesets) |rs| {
        if (std.mem.eql(u8, rs.id, id)) break true;
    } else false;
    if (!known) return cl.fail("Invalid ruleset id: {s}.", .{id});
    var all: std.json.ObjectMap = .{};
    if (a.dnr.map.get("disabled")) |json| {
        const v = try std.json.parseFromSliceLeaky(Value, cl.a, json, .{});
        if (v == .object) all = v.object;
    }
    var ids: std.ArrayList(Value) = .empty;
    if (all.get(id)) |v| if (v == .array) try ids.appendSlice(cl.a, v.array.items);
    const enable = field(o, "enableRuleIds");
    const disable = field(o, "disableRuleIds");
    var keep: std.ArrayList(Value) = .empty;
    for (ids.items) |x| {
        const back = enable == .array and for (enable.array.items) |y| {
            if (y == .integer and x == .integer and y.integer == x.integer) break true;
        } else false;
        if (!back) try keep.append(cl.a, x);
    }
    if (disable == .array) for (disable.array.items) |y| if (y == .integer) {
        const have = for (keep.items) |x| {
            if (x == .integer and x.integer == y.integer) break true;
        } else false;
        if (!have) try keep.append(cl.a, y);
    };
    try all.put(cl.a, id, .{ .array = .fromOwnedSlice(cl.a, keep.items) });
    const json = try std.json.Stringify.valueAlloc(cl.a, Value{ .object = all }, .{});
    try setRules(cl, &a.dnr, "disabled", json);
    return .now;
}

fn dnrGetDisabledRuleIds(cl: *Call) !Answer {
    const id = fieldStr(try cl.obj(0), "rulesetId") orelse return cl.fail("rulesetId must be given", .{});
    try cl.out.writeAll(disabledIds(cl.a, cl.addon, id));
    return .now;
}

fn dnrIsRegexSupported(cl: *Call) !Answer {
    const re = fieldStr(try cl.obj(0), "regex") orelse return cl.fail("regex must be given", .{});
    try cl.out.writeAll(if (dnr_mod.regexSupported(re)) "{\"isSupported\":true}" else "{\"isSupported\":false,\"reason\":\"syntaxError\"}");
    return .now;
}

fn dnrAvailableStaticRuleCount(cl: *Call) !Answer {
    try cl.out.writeAll("300000");
    return .now;
}

/// What is not done: matched-rule reports, as WebKit does not say
/// which rule matched.
fn dnrUnsupported(cl: *Call) !Answer {
    cl.addon.logOnce("calls browser.{s}, which is not supported", cl.name);
    const n = cl.name["declarativeNetRequest.".len..];
    if (std.mem.eql(u8, n, "testMatchOutcome")) {
        try cl.out.writeAll("{\"matchedRules\":[]}");
    } else if (std.mem.eql(u8, n, "getMatchedRules")) {
        try cl.out.writeAll("{\"rulesMatchedInfo\":[]}");
    }
    return .now;
}

// ---- the table ----

const handlers = std.StaticStringMap(Handler).initComptime(.{
    .{ "hello", callHello },
    .{ "poll", callPoll },
    .{ "bye", callBye },
    .{ "log", callLog },
    .{ "missing", callMissing },
    .{ "popup.size", callPopupSize },
    .{ "overlay", callOverlay },
    .{ "overlay.focus", callOverlayFocus },
    .{ "unsupported", callUnsupported },
    .{ "unsupported-listener", callUnsupportedListener },
    .{ "runtime.sendMessage", rtSendMessage },
    .{ "runtime.reply", rtReply },
    .{ "runtime.connect", rtConnect },
    .{ "port.post", portPost },
    .{ "port.disconnect", portDisconnect },
    .{ "port.accept", portAccept },
    .{ "exec.result", execResult },
    .{ "runtime.getBrowserInfo", rtBrowserInfo },
    .{ "runtime.getPlatformInfo", rtPlatformInfo },
    .{ "runtime.openOptionsPage", rtOpenOptionsPage },
    .{ "runtime.setUninstallURL", rtSetUninstallUrl },
    .{ "runtime.reload", rtReload },
    .{ "runtime.requestUpdateCheck", rtUpdateCheck },
    .{ "extension.isAllowedIncognitoAccess", no },
    .{ "extension.isAllowedFileSchemeAccess", no },
    .{ "i18n.getAcceptLanguages", acceptLanguages },
    .{ "i18n.detectLanguage", detectLanguage },
    .{ "storage.local.get", storageHandler("local", .get) },
    .{ "storage.local.set", storageHandler("local", .set) },
    .{ "storage.local.remove", storageHandler("local", .remove) },
    .{ "storage.local.clear", storageHandler("local", .clear) },
    .{ "storage.local.getBytesInUse", storageHandler("local", .bytes) },
    .{ "storage.sync.get", storageHandler("sync", .get) },
    .{ "storage.sync.set", storageHandler("sync", .set) },
    .{ "storage.sync.remove", storageHandler("sync", .remove) },
    .{ "storage.sync.clear", storageHandler("sync", .clear) },
    .{ "storage.sync.getBytesInUse", storageHandler("sync", .bytes) },
    .{ "storage.session.get", storageHandler("session", .get) },
    .{ "storage.session.set", storageHandler("session", .set) },
    .{ "storage.session.remove", storageHandler("session", .remove) },
    .{ "storage.session.clear", storageHandler("session", .clear) },
    .{ "storage.session.getBytesInUse", storageHandler("session", .bytes) },
    .{ "storage.session.setAccessLevel", nothing },
    .{ "storage.local.setAccessLevel", nothing },
    .{ "storage.sync.setAccessLevel", nothing },
    .{ "storage.managed.get", storageManagedGet },
    .{ "tabs.query", tabsQuery },
    .{ "tabs.get", tabsGet },
    .{ "tabs.getCurrent", tabsGetCurrent },
    .{ "tabs.create", tabsCreate },
    .{ "tabs.update", tabsUpdate },
    .{ "tabs.remove", tabsRemove },
    .{ "tabs.reload", tabsReload },
    .{ "tabs.duplicate", tabsDuplicate },
    .{ "tabs.executeScript", tabsExecuteScript },
    .{ "nav", callNav },
    .{ "runtime.connectNative", rtConnectNative },
    .{ "runtime.sendNativeMessage", rtSendNativeMessage },
    .{ "webNavigation.getFrame", navGetFrame },
    .{ "webNavigation.getAllFrames", navGetAllFrames },
    .{ "idle.queryState", idleQuery },
    .{ "idle.setDetectionInterval", idleSetInterval },
    .{ "idle.getAutoLockDelay", idleAutoLock },
    .{ "privacy.get", privacyGet },
    .{ "privacy.set", privacySet },
    .{ "privacy.clear", privacyClear },
    .{ "management.getSelf", managementGetSelf },
    .{ "management.getAll", managementGetAll },
    .{ "management.get", managementGet },
    .{ "management.setEnabled", managementSetEnabled },
    .{ "management.getPermissionWarningsByManifest", emptyList },
    .{ "webRequest.handlerBehaviorChanged", nothing },
    .{ "declarativeNetRequest.updateDynamicRules", dnrUpdateDynamic },
    .{ "declarativeNetRequest.getDynamicRules", dnrGetDynamic },
    .{ "declarativeNetRequest.updateSessionRules", dnrUpdateSession },
    .{ "declarativeNetRequest.getSessionRules", dnrGetSession },
    .{ "declarativeNetRequest.updateEnabledRulesets", dnrUpdateEnabledRulesets },
    .{ "declarativeNetRequest.getEnabledRulesets", dnrGetEnabledRulesets },
    .{ "declarativeNetRequest.updateStaticRules", dnrUpdateStaticRules },
    .{ "declarativeNetRequest.getDisabledRuleIds", dnrGetDisabledRuleIds },
    .{ "declarativeNetRequest.getAvailableStaticRuleCount", dnrAvailableStaticRuleCount },
    .{ "declarativeNetRequest.isRegexSupported", dnrIsRegexSupported },
    .{ "declarativeNetRequest.testMatchOutcome", dnrUnsupported },
    .{ "declarativeNetRequest.setExtensionActionOptions", nothing },
    .{ "declarativeNetRequest.getMatchedRules", dnrUnsupported },
    .{ "scripting.executeScript", scriptingExecuteScript },
    .{ "scripting.insertCSS", scriptingInsertCss },
    .{ "scripting.removeCSS", scriptingRemoveCss },
    .{ "scripting.getRegisteredContentScripts", scriptingRegistered },
    .{ "scripting.registerContentScripts", scriptingRegister },
    .{ "scripting.updateContentScripts", scriptingUpdate },
    .{ "scripting.unregisterContentScripts", scriptingUnregister },
    .{ "tabs.insertCSS", tabsInsertCss },
    .{ "tabs.removeCSS", tabsRemoveCss },
    .{ "tabs.sendMessage", tabsSendMessage },
    .{ "tabs.connect", tabsConnect },
    .{ "tabs.getZoom", tabsGetZoom },
    .{ "tabs.setZoom", tabsSetZoom },
    .{ "tabs.getZoomSettings", tabsGetZoomSettings },
    .{ "tabs.detectLanguage", tabsDetectLanguage },
    .{ "tabs.highlight", tabsHighlight },
    .{ "windows.get", windowsGet },
    .{ "windows.getCurrent", windowsCurrent },
    .{ "windows.getLastFocused", windowsCurrent },
    .{ "windows.getAll", windowsGetAll },
    .{ "windows.create", windowsCreate },
    .{ "windows.update", windowsUpdate },
    .{ "permissions.contains", permissionsContains },
    .{ "permissions.getAll", permissionsGetAll },
    .{ "permissions.request", permissionsRequest },
    .{ "permissions.remove", no },
    .{ "commands.getAll", commandsGetAll },
    .{ "browserAction.setTitle", baSetTitle },
    .{ "browserAction.getTitle", baGetTitle },
    .{ "browserAction.setPopup", baSetPopup },
    .{ "browserAction.getPopup", baGetPopup },
    .{ "browserAction.setBadgeText", baSetBadgeText },
    .{ "browserAction.getBadgeText", baGetBadgeText },
    .{ "browserAction.setBadgeBackgroundColor", baSetBadgeColor },
    .{ "browserAction.getBadgeBackgroundColor", baGetBadgeColor },
    .{ "browserAction.setBadgeTextColor", baBadgeTextColor },
    .{ "browserAction.getBadgeTextColor", baBadgeTextColor },
    .{ "browserAction.setIcon", baSetIcon },
    .{ "browserAction.enable", baEnable },
    .{ "browserAction.disable", baEnable },
    .{ "browserAction.isEnabled", baIsEnabled },
    .{ "browserAction.openPopup", baOpenPopup },
    .{ "browserAction.getUserSettings", baUserSettings },
    .{ "alarms.create", alarmsCreate },
    .{ "alarms.get", alarmsGet },
    .{ "alarms.getAll", alarmsGetAll },
    .{ "alarms.clear", alarmsClear },
    .{ "alarms.clearAll", alarmsClearAll },
    .{ "menus.create", menusCreate },
    .{ "menus.update", menusUpdate },
    .{ "menus.remove", menusRemove },
    .{ "menus.removeAll", menusRemoveAll },
    .{ "menus.refresh", nothing },
    .{ "notifications.create", notificationsCreate },
    .{ "notifications.update", no },
    .{ "notifications.clear", notificationsClear },
    .{ "notifications.getAll", notificationsGetAll },
    .{ "notifications.getPermissionLevel", notificationsLevel },
    .{ "cookies.get", cookiesGet },
    .{ "cookies.getAll", cookiesGetAll },
    .{ "cookies.set", cookiesSet },
    .{ "cookies.remove", cookiesRemove },
    .{ "cookies.getAllCookieStores", cookieStores },
    .{ "downloads.download", downloadsDownload },
    .{ "downloads.search", downloadsSearch },
    .{ "downloads.cancel", downloadsCancel },
    .{ "downloads.erase", downloadsErase },
    .{ "downloads.open", downloadsOpen },
    .{ "downloads.show", downloadsShow },
    .{ "downloads.showDefaultFolder", downloadsShowFolder },
});

// ---- the add-ons' own views ----

fn onExtensionLoad(wv: *c.WebKitWebView, event: c.WebKitLoadEvent, v: *View) callconv(.c) void {
    const a = v.owner() orelse return;
    const u = cText(c.webkit_web_view_get_uri(wv));
    if (event == c.WEBKIT_LOAD_STARTED or event == c.WEBKIT_LOAD_COMMITTED) {
        // An add-on's view stays on its own origin; a web address opens
        // in a tab instead.
        if (u.len > 0 and !std.mem.startsWith(u8, u, a.base) and !std.mem.eql(u8, u, "about:blank")) {
            c.webkit_web_view_stop_loading(wv);
            log("[{s}] its {s} page may not go to {s}", .{ a.name, v.kindName(), u });
            if (std.mem.startsWith(u8, u, "http://") or std.mem.startsWith(u8, u, "https://")) v.e.app.openInTab(u);
            return;
        }
    }
    // Its page script reports the pop-up's size once it has one.
    if ((event == c.WEBKIT_LOAD_COMMITTED or event == c.WEBKIT_LOAD_FINISHED) and v.kind == .popup) measurePopup(v.e);
}

fn onExtensionPolicy(_: *c.WebKitWebView, d: *c.WebKitPolicyDecision, kind: c.WebKitPolicyDecisionType, v: *View) callconv(.c) c.gboolean {
    if (kind != c.WEBKIT_POLICY_DECISION_TYPE_NEW_WINDOW_ACTION) return 0;
    const a = v.owner() orelse return 0;
    const na = c.webkit_navigation_policy_decision_get_navigation_action(@ptrCast(d)) orelse return 0;
    const req = c.webkit_navigation_action_get_request(na) orelse return 0;
    const u = cText(c.webkit_uri_request_get_uri(req));
    c.webkit_policy_decision_ignore(d);
    // A window an add-on's page opens is a tab, on the web or on its
    // own origin.
    if (std.mem.startsWith(u8, u, "http://") or std.mem.startsWith(u8, u, "https://") or std.mem.startsWith(u8, u, a.base)) {
        v.e.app.openInTab(u);
        if (v.e.app.tabs.items.len > 0) v.e.app.select(v.e.app.tabs.items.len - 1);
        if (v.kind == .popup) closePopup(v.e);
    }
    return 1;
}

/// The background page opened one of the add-on's pages it was asked
/// to (see `Opening`): the new view is the pop-up or a tab. Pages
/// cannot open other windows.
fn onExtensionCreate(_: *c.WebKitWebView, nav: *c.WebKitNavigationAction, v: *View) callconv(.c) ?*c.WebKitWebView {
    const e = v.e;
    if (v.kind != .background) return null;
    const a = v.owner().?;
    if (a.opening.items.len == 0) return null;
    const req = c.webkit_navigation_action_get_request(nav);
    const want: []const u8 = if (req) |r| std.mem.span(c.webkit_uri_request_get_uri(r)) else "";
    var at: usize = 0;
    for (a.opening.items, 0..) |o, i| if (std.mem.eql(u8, o.url, want)) {
        at = i;
        break;
    };
    const o = a.opening.orderedRemove(at);
    defer gpa.free(o.url);
    if (o.popup) {
        if (e.popup_pending != a) return null;
        e.popup_pending = null;
        const pv = View.createExtension(e, a, .popup) catch |err| {
            log("[{s}] its pop-up could not be made: {t}", .{ a.name, err });
            return null;
        };
        pv.id = o.id;
        pv.opener = a;
        pv.host = v;
        showPopup(e, a, pv);
        return pv.wv;
    }
    const t = e.app.newTab(null, v.wv) catch |err| {
        if (o.reply) |r| finishError(e, r, @errorName(err));
        return null;
    };
    if (t.view) |tv| {
        tv.id = o.id;
        tv.opener = a;
    }
    if (o.active) e.app.select(e.app.indexOf(t).?);
    if (o.reply) |r| {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        writeTab(e, &out.writer, t, a) catch {};
        finish(e, r, out.written());
    }
    return t.web_view;
}

/// window.close() in the pop-up closes it.
fn onExtensionClose(_: *c.WebKitWebView, v: *View) callconv(.c) void {
    if (v.kind == .popup and v.e.popup == v) closePopup(v.e);
}

fn onExtensionCrash(_: *c.WebKitWebView, _: c.WebKitWebProcessTerminationReason, v: *View) callconv(.c) void {
    const a = v.owner() orelse return;
    log("[{s}] the web process of its {s} page ended", .{ a.name, v.kindName() });
    dropFrames(v.e, v, null);
}

/// A tab's web process ended: its frames are gone.
pub fn tabCrashed(e: *Engine, t: *Tab) void {
    if (t.view) |v| dropFrames(e, v, null);
}

// ---- the pop-up ----

pub const popup_max = [2]i32{ 800, 600 };

/// Opens add-on `a`'s pop-up under its toolbar button.
pub fn openPopup(e: *Engine, a: *AddOn) void {
    closePopup(e);
    const u = std.fmt.allocPrintSentinel(gpa, "{s}{s}", .{ a.base, std.mem.trimStart(u8, a.action.popup, "/") }, 0) catch return;
    defer gpa.free(u);
    // Opened by the background page, when it runs, so they reach each
    // other's windows.
    if (backgroundFrame(e, a)) |f| {
        openByBackground(f, u, true, true, null) catch return;
        e.popup_pending = a;
        return;
    }
    const v = View.createExtension(e, a, .popup) catch |err| {
        log("[{s}] its pop-up could not be made: {t}", .{ a.name, err });
        return;
    };
    showPopup(e, a, v);
    c.webkit_web_view_load_uri(v.wv, u.ptr);
}

fn showPopup(e: *Engine, a: *AddOn, v: *View) void {
    e.popup = v;
    e.popup_addon = a;
    e.popup_size = .{ 1, 1 };
    // It is sized to its content as that changes, which its page script
    // tells once it can (see measure_js); until then it is asked.
    e.popup_timer = c.g_timeout_add(100, &onPopupTimer, e);
    e.app.redraw();
}

pub fn closePopup(e: *Engine) void {
    e.popup_pending = null;
    const v = e.popup orelse return;
    e.popup = null;
    e.popup_addon = null;
    if (e.popup_timer != 0) _ = c.g_source_remove(e.popup_timer);
    e.popup_timer = 0;
    e.app.platform.hidePopup();
    v.destroy();
    e.app.platform.focus(e.app.win.focused and e.app.pageHasKeyboard());
    e.app.redraw();
}

fn onPopupTimer(data: ?*anyopaque) callconv(.c) c.gboolean {
    const e: *Engine = @ptrCast(@alignCast(data));
    if (e.popup == null) return 0;
    measurePopup(e);
    return 1;
}

/// Asks the pop-up's page script for its page's size, null while it is
/// loading, and to tell each change from then on ("popup.size").
const measure_js = "window.__waystepSizePopup ? window.__waystepSizePopup() : null";

fn measurePopup(e: *Engine) void {
    const v = e.popup orelse return;
    c.webkit_web_view_evaluate_javascript(v.wv, measure_js, measure_js.len, null, null, null, &onMeasured, e);
}

fn onMeasured(src: ?*c.GObject, res: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
    const e: *Engine = @ptrCast(@alignCast(data));
    const val = c.webkit_web_view_evaluate_javascript_finish(@ptrCast(src), res, null) orelse return;
    defer c.g_object_unref(val);
    const v = e.popup orelse return;
    if (@as(?*anyopaque, @ptrCast(src)) != @as(?*anyopaque, @ptrCast(v.wv))) return;
    if (c.jsc_value_is_array(val) == 0) return;
    const wv = c.jsc_value_object_get_property_at_index(val, 0);
    defer c.g_object_unref(wv);
    const hv = c.jsc_value_object_get_property_at_index(val, 1);
    defer c.g_object_unref(hv);
    setPopupSize(e, c.jsc_value_to_int32(wv), c.jsc_value_to_int32(hv));
}

fn setPopupSize(e: *Engine, width: i32, height: i32) void {
    const w = std.math.clamp(width, 40, popup_max[0]);
    const h = std.math.clamp(height, 20, popup_max[1]);
    if (w == e.popup_size[0] and h == e.popup_size[1]) return;
    e.popup_size = .{ w, h };
    e.app.redraw();
}

/// Where the pop-up goes: under `button`, kept in the window.
pub fn placePopup(e: *Engine, button: toolkit.ui.Rect) void {
    const v = e.popup orelse return;
    const app = e.app;
    const w = @min(e.popup_size[0], app.win.width - 8);
    const h = @min(e.popup_size[1], app.win.height - button.y - button.h - 8);
    var x = button.x + button.w - w;
    x = std.math.clamp(x, 4, @max(4, app.win.width - w - 4));
    app.platform.showPopup(v.page.?, .{ .x = x, .y = button.y + button.h + 2, .w = w, .h = h });
}

// ---- overlays ----

/// An add-on's page that a content script framed in a tab's page, where
/// the page's content security policy (frame-src) keeps the frame
/// empty: the browser shows the add-on's page itself, in a view of its
/// own over the frame, as if it were there. The content script tells
/// where the frame is as it moves (addon_api.js).
pub const Overlay = struct {
    addon: *AddOn,
    /// The content script's top frame that made it; null once gone.
    frame: ?*Frame,
    tab: *Tab,
    /// The content script's name for it.
    id: []u8,
    url: []u8,
    view: *View,
    /// Where the frame's content is in the page's viewport, in CSS
    /// pixels, and whether it shows.
    rect: [4]f64 = .{ 0, 0, 0, 0 },
    visible: bool = false,
    /// The zoom its view renders at, its tab's.
    zoom: f64 = 1,
};

/// "overlay" [id, url, x, y, width, height, visible]: the frame `id` of
/// the content script's page, showing the add-on's page `url`, is at
/// that place in the viewport; a null url means it is gone.
fn callOverlay(cl: *Call) !Answer {
    const e = cl.e;
    const f = cl.frame;
    const t = f.tab() orelse return cl.fail("not in a tab", .{});
    if (f.page or !f.top) return cl.fail("only a tab's top frame may frame an add-on page so", .{});
    const id = try cl.str(0);
    if (id.len == 0 or id.len > 64) return cl.fail("bad frame id", .{});
    const found: ?*Overlay = for (e.overlays.items) |o| {
        if (o.frame == f and std.mem.eql(u8, o.id, id)) break o;
    } else null;
    if (cl.arg(1) == .null) {
        if (found) |o| removeOverlay(e, o);
        return .now;
    }
    const url = try cl.str(1);
    // Only what the add-on lets web pages frame.
    const parts = splitUrl(cl.a, url) orelse return cl.fail("not an add-on page", .{});
    if (!std.mem.eql(u8, parts.key, cl.addon.key) or !match_pattern.accessible(cl.addon.manifest.web_accessible, parts.path))
        return cl.fail("{s} is not a web-accessible page of the add-on", .{url});
    var rect: [4]f64 = undefined;
    for (&rect, 2..) |*r, i| r.* = switch (cl.arg(i)) {
        .integer => |n| @floatFromInt(n),
        .float => |x| x,
        else => return cl.fail("argument {d} must be a number", .{i + 1}),
    };
    for (rect) |r| if (!(@abs(r) < 1e6)) return cl.fail("the frame is out of reach", .{});
    if (rect[2] < 0 or rect[3] < 0) return cl.fail("the frame's size is negative", .{});
    const o = found orelse blk: {
        const v = try View.createExtension(e, cl.addon, .overlay);
        v.over = t;
        // Transparent, as a frame is where its page draws nothing.
        var clear: c.WebKitColor = .{ .red = 0, .green = 0, .blue = 0, .alpha = 0 };
        c.webkit_web_view_set_background_color(v.wv, &clear);
        const o = try gpa.create(Overlay);
        o.* = .{ .addon = cl.addon, .frame = f, .tab = t, .id = try gpa.dupe(u8, id), .url = &.{}, .view = v };
        try e.overlays.append(gpa, o);
        break :blk o;
    };
    if (!std.mem.eql(u8, o.url, url)) {
        gpa.free(o.url);
        o.url = try gpa.dupe(u8, url);
        const z = try gpa.dupeSentinel(u8, url, 0);
        defer gpa.free(z);
        c.webkit_web_view_load_uri(o.view.wv, z.ptr);
    }
    o.rect = rect;
    o.visible = cl.arg(6) == .bool and cl.arg(6).bool;
    e.app.redraw();
    return .now;
}

/// "overlay.focus" [id]: the page focused the frame, so its overlay
/// takes the keyboard, as the frame would.
fn callOverlayFocus(cl: *Call) !Answer {
    const id = try cl.str(0);
    for (cl.e.overlays.items) |o| if (o.frame == cl.frame and std.mem.eql(u8, o.id, id)) {
        if (o.view.page) |pg| if (pg.over.w > 0) cl.e.app.platform.giveKeyboard(pg);
    };
    return .now;
}

fn removeOverlay(e: *Engine, o: *Overlay) void {
    for (e.overlays.items, 0..) |x, i| if (x == o) {
        _ = e.overlays.orderedRemove(i);
        break;
    };
    o.view.destroy();
    gpa.free(o.id);
    gpa.free(o.url);
    gpa.destroy(o);
    e.app.redraw();
}

fn reapOverlays(data: ?*anyopaque) callconv(.c) c.gboolean {
    const e: *Engine = @ptrCast(@alignCast(data));
    e.overlay_reap = 0;
    var i = e.overlays.items.len;
    while (i > 0) {
        i -= 1;
        if (e.overlays.items[i].frame == null) removeOverlay(e, e.overlays.items[i]);
    }
    return 0;
}

/// Shows the overlays of tab `shown`, whose page is at `page` of the
/// window, where their frames are, and hides the others. Null when no
/// tab's page shows.
pub fn placeOverlays(e: *Engine, shown: ?*Tab, page: toolkit.ui.Rect) void {
    const pl = &e.app.platform;
    for (e.overlays.items) |o| {
        const pg = o.view.page orelse continue;
        if (o.tab != shown or !o.visible or o.frame == null) {
            pl.hideOverlay(pg);
            continue;
        }
        const zoom = c.webkit_web_view_get_zoom_level(o.tab.web_view);
        if (zoom != o.zoom) {
            o.zoom = zoom;
            c.webkit_web_view_set_zoom_level(o.view.wv, zoom);
        }
        // In the window. Its surface cannot be cut to the page, so one
        // partly out of it is moved in, whole, as far as it fits; one
        // wholly out of it is hidden.
        const x = page.x + @as(i32, @intFromFloat(@round(o.rect[0] * zoom)));
        const y = page.y + @as(i32, @intFromFloat(@round(o.rect[1] * zoom)));
        const w = @min(page.w, @as(i32, @intFromFloat(@round(o.rect[2] * zoom))));
        const h = @min(page.h, @as(i32, @intFromFloat(@round(o.rect[3] * zoom))));
        if (x + w <= page.x or y + h <= page.y or x >= page.x + page.w or y >= page.y + page.h) {
            pl.hideOverlay(pg);
            continue;
        }
        pl.showOverlay(pg, .{
            .x = std.math.clamp(x, page.x, page.x + page.w - w),
            .y = std.math.clamp(y, page.y, page.y + page.h - h),
            .w = w,
            .h = h,
        });
    }
}
