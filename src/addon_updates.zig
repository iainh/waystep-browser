//! Finding and fetching add-ons' updates, and add-ons from the web.
//! An add-on's updates are listed where its manifest's `update_url`
//! says, as Firefox's update manifests are, or else by
//! addons.mozilla.org's API. An update, or an .xpi a page links to, is
//! downloaded and unpacked (`Engine.stage`) and handed to the browser,
//! which installs it or asks first. While the setting allows, every
//! add-on is checked once a day and updated without asking, unless the
//! update asks for more than the add-on had.

const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("c");
const addons = @import("addons.zig");
const history = @import("history.zig");

const gpa = std.heap.c_allocator;

const amo_api = "https://addons.mozilla.org/api/v5/addons/addon/";

/// A newer version on offer, and where its .xpi is.
pub const Offer = struct { version: []const u8, link: []const u8 };

pub const Status = union(enum) {
    checking,
    current,
    available: Offer,
    /// The offer being downloaded.
    downloading: Offer,
    failed: []const u8,
};

/// What an add-on downloaded is for: `auto_update` was not asked for,
/// so it is installed only when it asks for nothing new, and its
/// failures are only logged.
pub const Kind = enum { install, update, auto_update };

/// How long after one daily check the next is due, and how often and
/// how soon after start-up whether it is due is asked.
const day_s = 24 * 60 * 60;
const tick_s = 60 * 60;
const first_s = 60;

const Entry = struct {
    id: []u8,
    status: Status,
    /// A request for it is going.
    busy: bool = false,
    /// The last check was the daily one: what it finds is updated.
    auto: bool = false,
    /// Owns the strings `status` points at.
    arena: std.heap.ArenaAllocator,

    fn set(en: *Entry, s: Status) void {
        en.status = switch (s) {
            .available => |o| blk: {
                const a = en.arena.allocator();
                break :blk .{ .available = .{ .version = a.dupe(u8, o.version) catch "", .link = a.dupe(u8, o.link) catch "" } };
            },
            else => s,
        };
    }
};

pub const Updates = struct {
    e: *addons.Engine,
    session: *c.SoupSession,
    entries: std.ArrayList(*Entry) = .empty,
    /// Told of an add-on downloaded and unpacked, which it then owns.
    ctx: *anyopaque,
    staged: *const fn (ctx: *anyopaque, st: *addons.Staged, kind: Kind) void,
    /// Told what went wrong with a download, or that a check found
    /// nothing; and that the statuses changed.
    note: *const fn (ctx: *anyopaque, msg: []const u8) void,
    changed: *const fn (ctx: *anyopaque) void,
    serial: u32 = 0,
    /// Where the time of the last daily check is kept, and whether the
    /// daily check is on (the setting), once `startDaily` runs.
    checked_path: ?[:0]const u8 = null,
    daily: ?*const bool = null,
    timer: c_uint = 0,

    pub fn create(e: *addons.Engine, ctx: *anyopaque, staged: *const fn (*anyopaque, *addons.Staged, Kind) void, note: *const fn (*anyopaque, []const u8) void, changed: *const fn (*anyopaque) void) !*Updates {
        const u = try gpa.create(Updates);
        const session = c.soup_session_new() orelse {
            gpa.destroy(u);
            return error.NoSession;
        };
        u.* = .{ .e = e, .session = session, .ctx = ctx, .staged = staged, .note = note, .changed = changed };
        return u;
    }

    /// `id`'s status, when it was checked. An offer it has installed
    /// since is no longer one.
    pub fn status(u: *const Updates, id: []const u8) ?Status {
        for (u.entries.items) |en| if (std.mem.eql(u8, en.id, id)) {
            if (en.status == .available) if (u.e.find(id)) |a| {
                if (compareVersions(en.status.available.version, a.manifest.version) != .gt) return .current;
            };
            return en.status;
        };
        return null;
    }

    /// Whether any check is still going.
    pub fn checking(u: *const Updates) bool {
        for (u.entries.items) |en| if (en.status == .checking) return true;
        return false;
    }

    /// The add-ons with an update on offer.
    pub fn available(u: *const Updates) usize {
        var n: usize = 0;
        for (u.entries.items) |en| if (u.e.find(en.id) != null) if (u.status(en.id)) |st| if (st == .available) {
            n += 1;
        };
        return n;
    }

    fn entry(u: *Updates, id: []const u8) ?*Entry {
        for (u.entries.items) |en| if (std.mem.eql(u8, en.id, id)) return en;
        const en = gpa.create(Entry) catch return null;
        en.* = .{ .id = gpa.dupe(u8, id) catch {
            gpa.destroy(en);
            return null;
        }, .status = .checking, .arena = .init(gpa) };
        u.entries.append(gpa, en) catch {
            gpa.free(en.id);
            gpa.destroy(en);
            return null;
        };
        return en;
    }

    /// Checks for updates once a day while `on` is set, keeping the
    /// time of the last check in `path`.
    pub fn startDaily(u: *Updates, path: ?[:0]const u8, on: *const bool) void {
        u.checked_path = path;
        u.daily = on;
        _ = c.g_timeout_add_seconds(first_s, &onFirstTick, u);
    }

    fn onFirstTick(data: ?*anyopaque) callconv(.c) c.gboolean {
        const u: *Updates = @ptrCast(@alignCast(data));
        u.tick();
        u.timer = c.g_timeout_add_seconds(tick_s, &onTick, u);
        return 0;
    }

    fn onTick(data: ?*anyopaque) callconv(.c) c.gboolean {
        const u: *Updates = @ptrCast(@alignCast(data));
        u.tick();
        return 1;
    }

    /// The daily check, when it is on and due.
    fn tick(u: *Updates) void {
        const on = u.daily orelse return;
        if (!on.* or u.e.addons.items.len == 0) return;
        const now: i64 = c.time(null);
        if (u.checked_path) |p| {
            if (history.readFile(gpa, p)) |data| {
                defer gpa.free(data);
                const last = std.fmt.parseInt(i64, std.mem.trim(u8, data, " \n"), 10) catch 0;
                if (!due(last, now)) return;
            }
            var buf: [24]u8 = undefined;
            history.writeFile(gpa, p, std.fmt.bufPrint(&buf, "{d}\n", .{now}) catch return);
        }
        std.log.info("checking add-ons for updates", .{});
        u.checkAll(true);
    }

    /// Asks where each add-on's updates are listed for a newer version.
    pub fn check(u: *Updates) void {
        u.checkAll(false);
    }

    fn checkAll(u: *Updates, auto: bool) void {
        for (u.e.addons.items) |a| {
            const en = u.entry(a.id) orelse continue;
            if (en.busy) continue;
            _ = en.arena.reset(.free_all);
            en.set(.checking);
            en.auto = auto;
            const uri = if (a.manifest.update_url) |x|
                gpa.dupeSentinel(u8, x, 0) catch continue
            else blk: {
                const idz = gpa.dupeSentinel(u8, a.id, 0) catch continue;
                defer gpa.free(idz);
                const esc = c.g_uri_escape_string(idz.ptr, null, 0) orelse continue;
                defer c.g_free(esc);
                break :blk std.fmt.allocPrintSentinel(gpa, "{s}{s}/", .{ amo_api, std.mem.span(esc) }, 0) catch continue;
            };
            defer gpa.free(uri);
            u.get(uri, .{ .check = en });
        }
        u.changed(u.ctx);
    }

    /// Downloads and unpacks `id`'s update, found by `check`.
    pub fn update(u: *Updates, id: []const u8) void {
        u.updateAs(id, .update);
    }

    fn updateAs(u: *Updates, id: []const u8, kind: Kind) void {
        const en = u.entry(id) orelse return;
        if (en.busy) return;
        const offer = switch (u.status(id) orelse return) {
            .available => |o| o,
            else => return,
        };
        const uri = gpa.dupeSentinel(u8, offer.link, 0) catch return;
        defer gpa.free(uri);
        en.status = .{ .downloading = offer };
        u.get(uri, .{ .xpi = .{ .kind = kind, .entry = en } });
        u.changed(u.ctx);
    }

    /// Downloads and unpacks the add-on at `uri`, to install.
    pub fn fetch(u: *Updates, uri: [:0]const u8) void {
        u.get(uri, .{ .xpi = .{ .kind = .install, .entry = null } });
    }

    const For = union(enum) {
        check: *Entry,
        xpi: struct { kind: Kind, entry: ?*Entry },
    };

    const Request = struct {
        u: *Updates,
        msg: *c.SoupMessage,
        what: For,
    };

    fn get(u: *Updates, uri: [:0]const u8, what: For) void {
        const msg = c.soup_message_new("GET", uri.ptr) orelse return u.done(what, null, "its address is not valid");
        const r = gpa.create(Request) catch return;
        switch (what) {
            .check => |en| en.busy = true,
            .xpi => |x| if (x.entry) |en| {
                en.busy = true;
            },
        }
        r.* = .{ .u = u, .msg = msg, .what = what };
        c.soup_session_send_and_read_async(u.session, msg, c.G_PRIORITY_DEFAULT, null, @ptrCast(&onRead), r);
    }

    fn onRead(source: ?*c.GObject, res: ?*c.GAsyncResult, r: *Request) callconv(.c) void {
        const u = r.u;
        defer {
            c.g_object_unref(r.msg);
            gpa.destroy(r);
        }
        var err: ?*c.GError = null;
        const bytes = c.soup_session_send_and_read_finish(@ptrCast(source), res, &err);
        defer if (bytes) |b| c.g_bytes_unref(b);
        if (err) |x| {
            defer c.g_error_free(x);
            return u.done(r.what, null, std.mem.span(x.message));
        }
        const code = c.soup_message_get_status(r.msg);
        if (code == 404 and r.what == .check) return u.done(r.what, null, "not listed on addons.mozilla.org");
        if (code < 200 or code >= 300) {
            var buf: [64]u8 = undefined;
            return u.done(r.what, null, std.fmt.bufPrint(&buf, "the server answered {d}", .{code}) catch "the server refused");
        }
        var len: usize = 0;
        const p: ?[*]const u8 = @ptrCast(c.g_bytes_get_data(bytes, &len));
        u.done(r.what, if (p) |q| q[0..len] else "", null);
    }

    /// A request came to `body`, or failed for `why`.
    fn done(u: *Updates, what: For, body: ?[]const u8, why: ?[]const u8) void {
        defer u.changed(u.ctx);
        switch (what) {
            .check => |en| en.busy = false,
            .xpi => |x| if (x.entry) |en| {
                en.busy = false;
            },
        }
        switch (what) {
            .check => |en| {
                _ = en.arena.reset(.free_all);
                const b = body orelse return en.set(.{ .failed = en.arena.allocator().dupe(u8, why.?) catch "" });
                const a = u.e.find(en.id) orelse return en.set(.current);
                var arena = std.heap.ArenaAllocator.init(gpa);
                defer arena.deinit();
                const offer = if (a.manifest.update_url != null)
                    fromUpdateManifest(arena.allocator(), b, a.id)
                else
                    fromAmo(arena.allocator(), b);
                if (offer) |o| if (compareVersions(o.version, a.manifest.version) == .gt) {
                    en.set(.{ .available = o });
                    if (en.auto) {
                        en.auto = false;
                        u.updateAs(a.id, .auto_update);
                    }
                    return;
                };
                en.set(.current);
            },
            .xpi => |x| {
                const failed = struct {
                    fn f(uu: *Updates, en: ?*Entry, kind: Kind, msg: []const u8) void {
                        if (en) |e| e.set(.{ .failed = e.arena.allocator().dupe(u8, msg) catch "" });
                        if (kind == .auto_update) return std.log.warn("an add-on's update could not be downloaded: {s}", .{msg});
                        var buf: [512]u8 = undefined;
                        uu.note(uu.ctx, std.fmt.bufPrint(&buf, "The add-on could not be downloaded: {s}", .{msg[0..@min(msg.len, 400)]}) catch "The add-on could not be downloaded.");
                    }
                }.f;
                const b = body orelse return failed(u, x.entry, x.kind, why.?);
                u.serial +%= 1;
                const path = std.fmt.allocPrintSentinel(gpa, "{s}/.download-{d}-{d}.xpi", .{ u.e.dir, c.getpid(), u.serial }, 0) catch return;
                defer gpa.free(path);
                history.writeFile(gpa, path, b);
                defer _ = c.unlink(path.ptr);
                const st = u.e.stage(path) catch |err| {
                    var buf: [64]u8 = undefined;
                    return failed(u, x.entry, x.kind, std.fmt.bufPrint(&buf, "it is not an add-on ({t})", .{err}) catch "it is not an add-on");
                };
                // Still on offer until it is installed: the browser may
                // ask first, and the answer may be no.
                if (x.entry) |en| if (en.status == .downloading) {
                    const o = en.status.downloading;
                    en.status = .{ .available = o };
                };
                u.staged(u.ctx, st, x.kind);
            },
        }
    }
};

/// Whether a daily check is due at `now`, the last having been at
/// `last` (Unix seconds); one in the future, as after the clock was set
/// back, does not hold the next off.
fn due(last: i64, now: i64) bool {
    return now - last >= day_s or last > now;
}

/// The current version addons.mozilla.org lists in an add-on's API
/// entry, with its file.
pub fn fromAmo(a: Allocator, body: []const u8) ?Offer {
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, body, .{}) catch return null;
    const v = member(member(root, "current_version") orelse return null, "version") orelse return null;
    const f = member(member(member(root, "current_version").?, "file") orelse return null, "url") orelse return null;
    if (v != .string or f != .string) return null;
    return .{ .version = v.string, .link = f.string };
}

/// The newest version an update manifest lists for `id`.
pub fn fromUpdateManifest(a: Allocator, body: []const u8, id: []const u8) ?Offer {
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, body, .{}) catch return null;
    const list = member(member(member(root, "addons") orelse return null, id) orelse return null, "updates") orelse return null;
    if (list != .array) return null;
    var best: ?Offer = null;
    for (list.array.items) |item| {
        const v = member(item, "version") orelse continue;
        const l = member(item, "update_link") orelse continue;
        if (v != .string or l != .string) continue;
        if (best == null or compareVersions(v.string, best.?.version) == .gt) best = .{ .version = v.string, .link = l.string };
    }
    return best;
}

fn member(v: std.json.Value, name: []const u8) ?std.json.Value {
    if (v != .object) return null;
    return v.object.get(name);
}

/// Orders versions as Firefox does: dot-separated parts compared in
/// turn, a missing part as 0, each by its number and then the text
/// after it, where no text comes after any ("1.0b1" before "1.0").
pub fn compareVersions(a: []const u8, b: []const u8) std.math.Order {
    var ia = std.mem.splitScalar(u8, a, '.');
    var ib = std.mem.splitScalar(u8, b, '.');
    while (true) {
        const pa = ia.next();
        const pb = ib.next();
        if (pa == null and pb == null) return .eq;
        const o = comparePart(pa orelse "0", pb orelse "0");
        if (o != .eq) return o;
    }
}

fn comparePart(a: []const u8, b: []const u8) std.math.Order {
    const na = leadingNumber(a);
    const nb = leadingNumber(b);
    if (na.n != nb.n) return std.math.order(na.n, nb.n);
    const ra = a[na.len..];
    const rb = b[nb.len..];
    if (ra.len == 0 or rb.len == 0) return std.math.order(rb.len, ra.len);
    return std.mem.order(u8, ra, rb);
}

fn leadingNumber(s: []const u8) struct { n: u64, len: usize } {
    var n: u64 = 0;
    var i: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) n = n *| 10 +| (s[i] - '0');
    return .{ .n = n, .len = i };
}

const t = std.testing;

test "a daily check is due a day after the last" {
    try t.expect(due(0, 1_700_000_000));
    try t.expect(!due(1_700_000_000, 1_700_000_000 + day_s - 1));
    try t.expect(due(1_700_000_000, 1_700_000_000 + day_s));
    try t.expect(due(1_700_000_000 + 5000, 1_700_000_000));
}

test "versions order as Firefox orders them" {
    try t.expectEqual(.gt, compareVersions("1.10", "1.9"));
    try t.expectEqual(.eq, compareVersions("1.0", "1"));
    try t.expectEqual(.eq, compareVersions("2.0.0", "2"));
    try t.expectEqual(.lt, compareVersions("1.0b1", "1.0"));
    try t.expectEqual(.lt, compareVersions("1.0a2", "1.0b1"));
    try t.expectEqual(.gt, compareVersions("2025.1.3", "2025.1.2"));
    try t.expectEqual(.lt, compareVersions("4.9.9", "4.10"));
}

test "offers from addons.mozilla.org and update manifests" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const amo = fromAmo(a,
        \\{"guid":"x@y","current_version":{"version":"4.9.1","file":{"id":1,"url":"https://addons.mozilla.org/f/x.xpi"}}}
    ).?;
    try t.expectEqualStrings("4.9.1", amo.version);
    try t.expectEqualStrings("https://addons.mozilla.org/f/x.xpi", amo.link);
    try t.expect(fromAmo(a, "{\"detail\":\"Not found.\"}") == null);
    // The newest for this id, whatever order they come in.
    const um = fromUpdateManifest(a,
        \\{"addons":{"other@y":{"updates":[{"version":"9","update_link":"o"}]},
        \\ "x@y":{"updates":[{"version":"1.2","update_link":"a"},{"version":"1.10","update_link":"b"},{"version":"1.9","update_link":"c"}]}}}
    , "x@y").?;
    try t.expectEqualStrings("1.10", um.version);
    try t.expectEqualStrings("b", um.link);
    try t.expect(fromUpdateManifest(a, "{\"addons\":{}}", "x@y") == null);
}
