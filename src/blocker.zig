//! The browser's own blocker of ads and trackers. It keeps the filter
//! lists below in the data directory's filter-lists/, fetches each again
//! once it is four days old, and compiles them (src/filters.zig) into
//! WebKit content rule lists. Those are kept compiled in
//! filter-lists/compiled/ under a hash of the lists that made them, so a
//! start with the same lists only loads them.
//!
//! Each tab has a content manager of its own, which carries the rule
//! lists while blocking is on for the tab's site. The user can turn
//! blocking off for a site, and its pages and those of the names under
//! it then load unfiltered; the sites are kept in filter-lists/allowed,
//! one a line. A tab's lists follow the site it loads: they are set as
//! each load starts or is redirected, which is before the page asks for
//! anything else, as WebKit waits for the browser's word on the page's
//! response first.
//!
//! A private window uses the lists and sites a normal window keeps, but
//! fetches nothing and keeps no change to the sites.

const std = @import("std");
const c = @import("c");
const filters = @import("filters.zig");
const history = @import("history.zig");

const gpa = std.heap.c_allocator;

pub const List = struct { id: []const u8, url: [:0]const u8 };

/// The lists blocked by, in the order they are read.
pub const lists = [_]List{
    .{ .id = "easylist", .url = "https://easylist.to/easylist/easylist.txt" },
    .{ .id = "easyprivacy", .url = "https://easylist.to/easylist/easyprivacy.txt" },
    .{ .id = "peter-lowe", .url = "https://pgl.yoyo.org/adservers/serverlist.php?hostformat=adblockplus&showintro=0&mimetype=plaintext" },
    .{ .id = "ublock-filters", .url = "https://ublockorigin.github.io/uAssets/filters/filters.txt" },
    .{ .id = "ublock-privacy", .url = "https://ublockorigin.github.io/uAssets/filters/privacy.txt" },
    .{ .id = "ublock-badware", .url = "https://ublockorigin.github.io/uAssets/filters/badware.txt" },
    .{ .id = "ublock-unbreak", .url = "https://ublockorigin.github.io/uAssets/filters/unbreak.txt" },
};

/// How old a list may get, as EasyList asks, and how often that is
/// asked.
const max_age_s = 4 * 24 * 60 * 60;
const check_s = 6 * 60 * 60;
/// The first check, after the start has settled.
const first_check_s = 20;

const Tab = struct {
    ucm: *c.WebKitUserContentManager,
    /// The host of the site it loads.
    host: []u8 = &.{},
    /// Whether it carries the rule lists.
    on: bool = false,
};

pub const Blocker = struct {
    dir: [:0]const u8,
    store: *c.WebKitUserContentFilterStore,
    /// Null in a private window.
    session: ?*c.SoupSession,
    enabled: bool,
    /// The sites blocking is off for, by host.
    allowed: std.ArrayList([]u8) = .empty,
    filters: std.ArrayList(*c.WebKitUserContentFilter) = .empty,
    tabs: std.ArrayList(Tab) = .empty,
    /// Counts compiles started, so one overtaken does nothing.
    gen: u32 = 0,
    /// Lists being fetched, and whether one fetched has changed.
    fetching: usize = 0,
    fetched_new: bool = false,
    timer: c_uint = 0,

    /// A blocker keeping its lists in `dir` (filter-lists/), blocking
    /// while `enabled`.
    pub fn create(dir: [:0]const u8, enabled: bool, private: bool) !*Blocker {
        const compiled = try std.fmt.allocPrintSentinel(gpa, "{s}/compiled", .{dir}, 0);
        defer gpa.free(compiled);
        const b = try gpa.create(Blocker);
        b.* = .{
            .dir = try gpa.dupeSentinel(u8, dir, 0),
            .store = c.webkit_user_content_filter_store_new(compiled.ptr) orelse return error.NoFilterStore,
            .session = if (private) null else c.soup_session_new(),
            .enabled = enabled,
        };
        b.loadAllowed();
        if (b.enabled) b.compile();
        if (b.session != null) b.timer = c.g_timeout_add_seconds(first_check_s, &onTimer, b);
        return b;
    }

    // ---- tabs ----

    /// Tab content manager `ucm` is new; it blocks until it loads a site
    /// blocking is off for.
    pub fn attach(b: *Blocker, ucm: *c.WebKitUserContentManager) void {
        b.tabs.append(gpa, .{ .ucm = ucm }) catch return;
        b.set(&b.tabs.items[b.tabs.items.len - 1], b.enabled);
    }

    pub fn detach(b: *Blocker, ucm: *c.WebKitUserContentManager) void {
        for (b.tabs.items, 0..) |*t, i| if (t.ucm == ucm) {
            gpa.free(t.host);
            _ = b.tabs.swapRemove(i);
            return;
        };
    }

    /// The tab with `ucm` starts loading `uri`, or was sent there.
    pub fn navigate(b: *Blocker, ucm: *c.WebKitUserContentManager, uri: []const u8) void {
        const t = b.tab(ucm) orelse return;
        const h = gpa.dupe(u8, hostOf(uri)) catch return;
        gpa.free(t.host);
        t.host = h;
        b.set(t, b.enabled and !b.siteAllowed(h));
    }

    /// Puts the rule lists back in `ucm` after all its filters were taken
    /// out, if it should have them.
    pub fn fill(b: *Blocker, ucm: *c.WebKitUserContentManager) void {
        const t = b.tab(ucm) orelse return;
        if (t.on) for (b.filters.items) |f| c.webkit_user_content_manager_add_filter(ucm, f);
    }

    fn tab(b: *Blocker, ucm: *c.WebKitUserContentManager) ?*Tab {
        for (b.tabs.items) |*t| if (t.ucm == ucm) return t;
        return null;
    }

    fn set(b: *Blocker, t: *Tab, on: bool) void {
        if (t.on == on) return;
        t.on = on;
        for (b.filters.items) |f| {
            if (on) c.webkit_user_content_manager_add_filter(t.ucm, f) else c.webkit_user_content_manager_remove_filter(t.ucm, f);
        }
    }

    /// Gives the tabs that block `new` in place of the lists they had.
    fn replaceFilters(b: *Blocker, new: []const *c.WebKitUserContentFilter) void {
        for (b.tabs.items) |t| if (t.on) {
            for (b.filters.items) |f| c.webkit_user_content_manager_remove_filter(t.ucm, f);
            for (new) |f| c.webkit_user_content_manager_add_filter(t.ucm, f);
        };
        for (b.filters.items) |f| c.webkit_user_content_filter_unref(f);
        b.filters.clearRetainingCapacity();
        b.filters.appendSlice(gpa, new) catch {};
    }

    // ---- the sites blocking is off for ----

    /// Whether blocking is off for the site of host `h`: it or a name it
    /// is under is allowed.
    pub fn siteAllowed(b: *const Blocker, h: []const u8) bool {
        for (b.allowed.items) |a| {
            if (std.mem.eql(u8, h, a)) return true;
            if (h.len > a.len and std.mem.endsWith(u8, h, a) and h[h.len - a.len - 1] == '.') return true;
        }
        return false;
    }

    /// Turns blocking off for the site of `uri`, or back on; returns
    /// whether it blocks now. Its tabs follow from their next load.
    pub fn toggleSite(b: *Blocker, uri: []const u8) bool {
        const h = hostOf(uri);
        if (h.len == 0) return b.enabled;
        var removed = false;
        var i: usize = b.allowed.items.len;
        while (i > 0) {
            i -= 1;
            const a = b.allowed.items[i];
            if (std.mem.eql(u8, h, a) or (h.len > a.len and std.mem.endsWith(u8, h, a) and h[h.len - a.len - 1] == '.')) {
                gpa.free(b.allowed.orderedRemove(i));
                removed = true;
            }
        }
        if (!removed) {
            const site = if (std.mem.startsWith(u8, h, "www.")) h[4..] else h;
            if (gpa.dupe(u8, site)) |s| b.allowed.append(gpa, s) catch gpa.free(s) else |_| {}
        }
        b.saveAllowed();
        for (b.tabs.items) |*t| b.set(t, b.enabled and !b.siteAllowed(t.host));
        return !b.siteAllowed(h);
    }

    fn allowedPath(b: *const Blocker, buf: []u8) ?[:0]const u8 {
        return std.fmt.bufPrintSentinel(buf, "{s}/allowed", .{b.dir}, 0) catch null;
    }

    fn loadAllowed(b: *Blocker) void {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const data = history.readFile(gpa, b.allowedPath(&buf) orelse return) orelse return;
        defer gpa.free(data);
        var it = std.mem.tokenizeAny(u8, data, "\r\n");
        while (it.next()) |line| {
            const h = std.mem.trim(u8, line, " \t");
            if (h.len == 0) continue;
            const s = gpa.dupe(u8, h) catch return;
            b.allowed.append(gpa, s) catch gpa.free(s);
        }
    }

    fn saveAllowed(b: *const Blocker) void {
        if (b.session == null) return;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = b.allowedPath(&buf) orelse return;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        for (b.allowed.items) |a| out.print(gpa, "{s}\n", .{a}) catch return;
        history.writeFile(gpa, path, out.items);
    }

    /// The setting changed: blocking on or off everywhere.
    pub fn setEnabled(b: *Blocker, on: bool) void {
        if (b.enabled == on) return;
        b.enabled = on;
        for (b.tabs.items) |*t| b.set(t, on and !b.siteAllowed(t.host));
        if (on and b.filters.items.len == 0) b.compile();
    }

    // ---- fetching the lists ----

    fn listPath(b: *const Blocker, buf: []u8, l: List) ?[:0]const u8 {
        return std.fmt.bufPrintSentinel(buf, "{s}/{s}.txt", .{ b.dir, l.id }, 0) catch null;
    }

    fn onTimer(data: ?*anyopaque) callconv(.c) c.gboolean {
        const b: *Blocker = @ptrCast(@alignCast(data));
        b.timer = c.g_timeout_add_seconds(check_s, &onTimer, b);
        b.fetchStale();
        return 0;
    }

    /// Fetches the lists missing or too old, while blocking is on.
    fn fetchStale(b: *Blocker) void {
        const session = b.session orelse return;
        if (!b.enabled or b.fetching > 0) return;
        const now = @divTrunc(c.g_get_real_time(), std.time.us_per_s);
        for (lists) |l| {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const path = b.listPath(&buf, l) orelse continue;
            var st: c.struct_stat = undefined;
            if (c.stat(path.ptr, &st) == 0 and now - st.st_mtim.tv_sec < max_age_s) continue;
            const msg = c.soup_message_new("GET", l.url.ptr) orelse continue;
            const r = gpa.create(Fetch) catch {
                c.g_object_unref(msg);
                continue;
            };
            r.* = .{ .b = b, .msg = msg, .list = l };
            b.fetching += 1;
            c.soup_session_send_and_read_async(session, msg, c.G_PRIORITY_LOW, null, @ptrCast(&onFetched), r);
        }
    }

    const Fetch = struct { b: *Blocker, msg: *c.SoupMessage, list: List };

    fn onFetched(source: ?*c.GObject, res: ?*c.GAsyncResult, r: *Fetch) callconv(.c) void {
        const b = r.b;
        defer {
            c.g_object_unref(r.msg);
            gpa.destroy(r);
            b.fetching -= 1;
            if (b.fetching == 0 and b.fetched_new) {
                b.fetched_new = false;
                if (b.enabled) b.compile();
            }
        }
        var err: ?*c.GError = null;
        const bytes = c.soup_session_send_and_read_finish(@ptrCast(source), res, &err);
        defer if (bytes) |x| c.g_bytes_unref(x);
        if (err) |x| {
            defer c.g_error_free(x);
            std.log.warn("filter list {s} could not be fetched: {s}", .{ r.list.id, std.mem.span(x.message) });
            return;
        }
        const code = c.soup_message_get_status(r.msg);
        var len: usize = 0;
        const p: ?[*]const u8 = @ptrCast(c.g_bytes_get_data(bytes, &len));
        const body = if (p) |q| q[0..len] else "";
        // A list, not an error page.
        const start = std.mem.trimStart(u8, body, " \t\r\n\xef\xbb\xbf");
        if (code != 200 or start.len == 0 or start[0] == '<') {
            std.log.warn("filter list {s} could not be fetched: the server answered {d}", .{ r.list.id, code });
            return;
        }
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = b.listPath(&buf, r.list) orelse return;
        if (history.readFile(gpa, path)) |old| {
            defer gpa.free(old);
            // The same, written again only to be fresh.
            if (std.mem.eql(u8, old, body)) return history.writeFile(gpa, path, body);
        }
        history.writeFile(gpa, path, body);
        b.fetched_new = true;
    }

    // ---- compiling ----

    /// Compiles the lists anew, or loads them as compiled before, on a
    /// thread, and gives them to the tabs. With no lists yet, fetches
    /// them first.
    fn compile(b: *Blocker) void {
        b.gen +%= 1;
        const j = gpa.create(Job) catch return;
        j.* = .{ .b = b, .gen = b.gen, .arena = .init(gpa) };
        _ = std.Thread.spawn(.{}, readLists, .{j}) catch {
            j.destroy();
            return;
        };
    }
};

/// One compile of the lists.
const Job = struct {
    b: *Blocker,
    gen: u32,
    arena: std.heap.ArenaAllocator,
    texts: []const []const u8 = &.{},
    /// `blocker-<hash>-`, the start of the compiled lists' identifiers.
    prefix: [:0]const u8 = "",
    lists: []const []const u8 = &.{},
    stats: filters.Stats = .{},
    filters: std.ArrayList(*c.WebKitUserContentFilter) = .empty,
    waiting: usize = 0,
    failed: bool = false,

    fn destroy(j: *Job) void {
        for (j.filters.items) |f| c.webkit_user_content_filter_unref(f);
        j.filters.deinit(gpa);
        j.arena.deinit();
        gpa.destroy(j);
    }

    fn current(j: *const Job) bool {
        return j.b.gen == j.gen;
    }
};

/// On its own thread: reads the lists and hashes them.
fn readLists(j: *Job) void {
    const ar = j.arena.allocator();
    var texts: std.ArrayList([]const u8) = .empty;
    var h = std.hash.Wyhash.init(filters.version);
    for (lists) |l| {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = j.b.listPath(&buf, l) orelse continue;
        const text = history.readFile(ar, path) orelse continue;
        texts.append(ar, text) catch return;
        h.update(l.id);
        h.update(text);
    }
    j.texts = texts.items;
    j.prefix = std.fmt.allocPrintSentinel(ar, "blocker-{x:0>16}-", .{h.final()}, 0) catch "";
    _ = c.g_idle_add(&lookUp, j);
}

/// Back on the main loop: loads the lists if they were compiled before.
fn lookUp(data: ?*anyopaque) callconv(.c) c.gboolean {
    const j: *Job = @ptrCast(@alignCast(data));
    if (!j.current() or j.prefix.len == 0) {
        j.destroy();
        return 0;
    }
    if (j.texts.len == 0) {
        // Nothing fetched yet: what is fetched is compiled then.
        j.b.fetchStale();
        j.destroy();
        return 0;
    }
    c.webkit_user_content_filter_store_fetch_identifiers(j.b.store, null, &onIds, j);
    return 0;
}

fn onIds(src: ?*c.GObject, res: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
    const j: *Job = @ptrCast(@alignCast(data));
    const ids = c.webkit_user_content_filter_store_fetch_identifiers_finish(@ptrCast(src), res);
    defer c.g_strfreev(ids);
    if (!j.current()) return j.destroy();
    if (ids) |list| {
        var n: usize = 0;
        var i: usize = 0;
        while (list[i]) |id| : (i += 1) n += @intFromBool(std.mem.startsWith(u8, std.mem.span(id), j.prefix));
        if (n > 0) {
            j.waiting = n;
            i = 0;
            while (list[i]) |id| : (i += 1) if (std.mem.startsWith(u8, std.mem.span(id), j.prefix))
                c.webkit_user_content_filter_store_load(j.b.store, id, null, &onCompiled, j);
            return;
        }
    }
    _ = std.Thread.spawn(.{}, translate, .{j}) catch return j.destroy();
}

/// On its own thread: the lists as rule lists.
fn translate(j: *Job) void {
    j.stats = filters.compile(j.arena.allocator(), j.texts) catch |err| blk: {
        std.log.err("the filter lists could not be translated: {t}", .{err});
        break :blk .{};
    };
    j.lists = j.stats.lists;
    _ = c.g_idle_add(&save, j);
}

fn save(data: ?*anyopaque) callconv(.c) c.gboolean {
    const j: *Job = @ptrCast(@alignCast(data));
    if (!j.current() or j.lists.len == 0) {
        j.destroy();
        return 0;
    }
    std.log.info("blocking with {d} of {d} filters, as {d} rules", .{ j.stats.read - j.stats.skipped, j.stats.read, j.stats.written });
    j.waiting = j.lists.len;
    for (j.lists, 0..) |list, i| {
        const id = std.fmt.allocPrintSentinel(j.arena.allocator(), "{s}{d}", .{ j.prefix, i }, 0) catch {
            j.waiting -= 1;
            j.failed = true;
            continue;
        };
        const bytes = c.g_bytes_new(list.ptr, list.len);
        defer c.g_bytes_unref(bytes);
        c.webkit_user_content_filter_store_save(j.b.store, id.ptr, bytes, null, &onCompiled, j);
    }
    return 0;
}

/// One list compiled or loaded; once all are, the tabs have them.
fn onCompiled(src: ?*c.GObject, res: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
    const j: *Job = @ptrCast(@alignCast(data));
    var err: ?*c.GError = null;
    // The same result type answers load and save.
    if (c.webkit_user_content_filter_store_load_finish(@ptrCast(src), res, &err)) |f| {
        j.filters.append(gpa, f) catch c.webkit_user_content_filter_unref(f);
    } else {
        j.failed = true;
        if (err) |x| {
            std.log.err("the filter lists could not be compiled: {s}", .{std.mem.span(x.message)});
            c.g_error_free(x);
        }
    }
    j.waiting -= 1;
    if (j.waiting > 0) return;
    defer {
        j.destroy();
        // The translation's tens of megabytes go back.
        _ = c.malloc_trim(0);
    }
    if (!j.current() or j.failed) return;
    j.b.replaceFilters(j.filters.items);
    j.filters.clearRetainingCapacity();
    forget(j.b, j.prefix);
}

/// Removes the compiled lists not starting with `keep`.
fn forget(b: *Blocker, keep: [:0]const u8) void {
    const k = gpa.dupeSentinel(u8, keep, 0) catch return;
    const ctx = gpa.create(Forget) catch return gpa.free(k);
    ctx.* = .{ .b = b, .keep = k };
    c.webkit_user_content_filter_store_fetch_identifiers(b.store, null, &onForgetIds, ctx);
}

const Forget = struct { b: *Blocker, keep: [:0]u8 };

fn onForgetIds(src: ?*c.GObject, res: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
    const ctx: *Forget = @ptrCast(@alignCast(data));
    defer {
        gpa.free(ctx.keep);
        gpa.destroy(ctx);
    }
    const ids = c.webkit_user_content_filter_store_fetch_identifiers_finish(@ptrCast(src), res) orelse return;
    defer c.g_strfreev(ids);
    var i: usize = 0;
    while (ids[i]) |id| : (i += 1) {
        if (std.mem.startsWith(u8, std.mem.span(id), ctx.keep)) continue;
        c.webkit_user_content_filter_store_remove(ctx.b.store, id, null, &onRemoved, null);
    }
}

fn onRemoved(src: ?*c.GObject, res: ?*c.GAsyncResult, _: ?*anyopaque) callconv(.c) void {
    _ = c.webkit_user_content_filter_store_remove_finish(@ptrCast(src), res, null);
}

/// The host of `uri`, lower case as WebKit gives it; empty for one
/// that is not a web page's, such as about:blank.
pub fn hostOf(uri: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, uri, "http://") and !std.mem.startsWith(u8, uri, "https://")) return "";
    const rest = uri[std.mem.indexOf(u8, uri, "://").? + 3 ..];
    const auth = rest[0 .. std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len];
    const h = auth[if (std.mem.lastIndexOfScalar(u8, auth, '@')) |i| i + 1 else 0..];
    if (h.len > 0 and h[0] == '[') return h[0 .. (std.mem.indexOfScalar(u8, h, ']') orelse h.len - 1) + 1];
    return h[0 .. std.mem.lastIndexOfScalar(u8, h, ':') orelse h.len];
}

test hostOf {
    try std.testing.expectEqualStrings("www.example.com", hostOf("https://www.example.com/a?b"));
    try std.testing.expectEqualStrings("a.org", hostOf("http://user:pw@a.org:8080/"));
    try std.testing.expectEqualStrings("[::1]", hostOf("http://[::1]:80/x"));
    try std.testing.expectEqualStrings("", hostOf("about:blank"));
    try std.testing.expectEqualStrings("", hostOf("file:///home/x"));
}
