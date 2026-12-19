//! The pages visited, kept in a file in the data directory, and the
//! address field's completions from them.
//!
//! The file has one line a page: visits, last visit (Unix seconds), URI
//! and title, separated by tabs.

const std = @import("std");
const c = @import("c");
const Allocator = std.mem.Allocator;
const hostOf = @import("script_dialog.zig").hostOf;

pub const Entry = struct {
    uri: []u8,
    title: []u8,
    visits: u32,
    /// The last visit, in Unix seconds.
    last: i64,
};

pub const History = struct {
    gpa: Allocator,
    entries: std.ArrayList(Entry) = .empty,
    /// The file it is kept in, or null to keep it in memory only.
    path: ?[:0]const u8 = null,

    /// The history kept in `path`, empty when it cannot be read.
    pub fn load(gpa: Allocator, path: ?[:0]const u8) History {
        var h: History = .{ .gpa = gpa, .path = path };
        const p = path orelse return h;
        const data = readFile(gpa, p) orelse return h;
        defer gpa.free(data);
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            var f = std.mem.splitScalar(u8, line, '\t');
            const visits = std.fmt.parseInt(u32, f.next() orelse continue, 10) catch continue;
            const last = std.fmt.parseInt(i64, f.next() orelse continue, 10) catch continue;
            const uri = f.next() orelse continue;
            if (uri.len == 0 or h.find(uri) != null) continue;
            h.add(uri, f.rest(), visits, last) catch break;
        }
        return h;
    }

    pub fn deinit(h: *History) void {
        for (h.entries.items) |e| {
            h.gpa.free(e.uri);
            h.gpa.free(e.title);
        }
        h.entries.deinit(h.gpa);
    }

    fn find(h: *const History, uri: []const u8) ?usize {
        for (h.entries.items, 0..) |e, i| if (std.mem.eql(u8, e.uri, uri)) return i;
        return null;
    }

    fn add(h: *History, uri: []const u8, title: []const u8, visits: u32, last: i64) Allocator.Error!void {
        const u = try h.gpa.dupe(u8, uri);
        errdefer h.gpa.free(u);
        const t = try h.gpa.dupe(u8, title);
        errdefer h.gpa.free(t);
        try h.entries.append(h.gpa, .{ .uri = u, .title = t, .visits = visits, .last = last });
    }

    /// Records a visit to `uri` at `now`. Entries keep their indices.
    pub fn visit(h: *History, uri: []const u8, now: i64) void {
        if (h.find(uri)) |i| {
            h.entries.items[i].visits +|= 1;
            h.entries.items[i].last = now;
        } else h.add(uri, "", 1, now) catch return;
        h.save();
    }

    /// Names `uri`'s page, if it was visited.
    pub fn setTitle(h: *History, uri: []const u8, title: []const u8) void {
        const i = h.find(uri) orelse return;
        const e = &h.entries.items[i];
        if (std.mem.eql(u8, e.title, title)) return;
        const t = h.gpa.dupe(u8, title) catch return;
        // Tabs and line breaks would break the file's lines.
        for (t) |*ch| if (ch.* == '\t' or ch.* == '\n' or ch.* == '\r') {
            ch.* = ' ';
        };
        h.gpa.free(e.title);
        e.title = t;
        h.save();
    }

    /// The indices of the pages visited last, latest first, into `out`.
    pub fn recent(h: *const History, out: []usize) []usize {
        var n: usize = 0;
        for (h.entries.items, 0..) |e, i| {
            // Insert in order, dropping the oldest once `out` is full.
            var at = n;
            while (at > 0 and h.entries.items[out[at - 1]].last < e.last) at -= 1;
            if (at == out.len) continue;
            if (n < out.len) n += 1;
            std.mem.copyBackwards(usize, out[at + 1 .. n], out[at .. n - 1]);
            out[at] = i;
        }
        return out[0..n];
    }

    /// The sites visited most, one entry each, into `out`: pages are
    /// grouped by host (with or without "www."), the hosts ranked by
    /// their pages' visits together, the later visited first on a tie,
    /// and each given by its page visited most.
    pub fn topSites(h: *const History, out: []usize) []usize {
        const Site = struct { visits: u64 = 0, last: i64 = 0, best: usize = 0 };
        var sites: std.StringArrayHashMapUnmanaged(Site) = .empty;
        defer sites.deinit(h.gpa);
        for (h.entries.items, 0..) |e, i| {
            if (!std.ascii.startsWithIgnoreCase(e.uri, "http:") and !std.ascii.startsWithIgnoreCase(e.uri, "https:")) continue;
            var host = hostOf(e.uri);
            if (std.ascii.startsWithIgnoreCase(host, "www.")) host = host[4..];
            if (host.len == 0) continue;
            const gop = sites.getOrPut(h.gpa, host) catch return out[0..0];
            if (!gop.found_existing) gop.value_ptr.* = .{ .best = i };
            const s = gop.value_ptr;
            s.visits += e.visits;
            s.last = @max(s.last, e.last);
            const b = h.entries.items[s.best];
            if (e.visits > b.visits or (e.visits == b.visits and e.last > b.last)) s.best = i;
        }
        const all = sites.values();
        std.mem.sort(Site, all, {}, struct {
            fn more(_: void, a: Site, b: Site) bool {
                return a.visits > b.visits or (a.visits == b.visits and a.last > b.last);
            }
        }.more);
        const n = @min(out.len, all.len);
        for (all[0..n], out[0..n]) |s, *o| o.* = s.best;
        return out[0..n];
    }

    /// Forgets every page visited.
    pub fn clear(h: *History) void {
        for (h.entries.items) |e| {
            h.gpa.free(e.uri);
            h.gpa.free(e.title);
        }
        h.entries.clearRetainingCapacity();
        h.save();
    }

    /// Writes the file whole (see `writeFile`).
    pub fn save(h: *const History) void {
        const p = h.path orelse return;
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(h.gpa);
        for (h.entries.items) |e| buf.print(h.gpa, "{d}\t{d}\t{s}\t{s}\n", .{ e.visits, e.last, e.uri, e.title }) catch return;
        writeFile(h.gpa, p, buf.items);
    }

    /// The entries matching what was typed, best first, into `out`. Each
    /// word must be in an entry's URI or title, ignoring case; a URI
    /// that starts with the text (past its scheme and "www.") ranks
    /// first, then the pages visited most often and most lately.
    pub fn complete(h: *const History, typed: []const u8, now: i64, out: []usize) []usize {
        const q = std.mem.trim(u8, typed, " \t");
        if (q.len == 0) return out[0..0];
        var scores: [64]f64 = undefined;
        const max = @min(out.len, scores.len);
        var n: usize = 0;
        entries: for (h.entries.items, 0..) |e, i| {
            var words = std.mem.tokenizeAny(u8, q, " \t");
            while (words.next()) |w| {
                if (std.ascii.findIgnoreCase(e.uri, w) == null and std.ascii.findIgnoreCase(e.title, w) == null) continue :entries;
            }
            const prefix = std.ascii.startsWithIgnoreCase(bare(e.uri), q) or std.ascii.startsWithIgnoreCase(e.uri, q);
            const score = frecency(e, now) + if (prefix) @as(f64, 1e9) else 0;
            // Insert in order, dropping the worst when full.
            var at = n;
            while (at > 0 and scores[at - 1] < score) at -= 1;
            if (at >= max) continue;
            if (n < max) n += 1;
            var k = n - 1;
            while (k > at) : (k -= 1) {
                scores[k] = scores[k - 1];
                out[k] = out[k - 1];
            }
            scores[at] = score;
            out[at] = i;
        }
        return out[0..n];
    }
};

/// `uri` past its scheme and "www.", as people type it.
pub fn bare(uri: []const u8) []const u8 {
    var s = uri;
    if (std.mem.indexOf(u8, s, "://")) |i| s = s[i + 3 ..];
    if (std.ascii.startsWithIgnoreCase(s, "www.")) s = s[4..];
    return s;
}

/// Visits, worth less the longer ago the last one was.
fn frecency(e: Entry, now: i64) f64 {
    const days = @divTrunc(now - e.last, 86400);
    const weight: f64 = if (days < 4) 100 else if (days < 14) 70 else if (days < 31) 50 else if (days < 90) 30 else 10;
    return @as(f64, @floatFromInt(e.visits)) * weight;
}

/// Writes `path` whole, through a temporary file, so a crash leaves the
/// old one.
pub fn writeFile(gpa: Allocator, path: [:0]const u8, data: []const u8) void {
    const tmp = std.fmt.allocPrintSentinel(gpa, "{s}.new", .{path}, 0) catch return;
    defer gpa.free(tmp);
    const fd = c.open(tmp.ptr, c.O_WRONLY | c.O_CREAT | c.O_TRUNC | c.O_CLOEXEC, @as(c_uint, 0o600));
    if (fd < 0) return;
    var rest = data;
    while (rest.len > 0) {
        const n = c.write(fd, rest.ptr, rest.len);
        if (n <= 0) {
            _ = c.close(fd);
            _ = c.unlink(tmp.ptr);
            return;
        }
        rest = rest[@intCast(n)..];
    }
    _ = c.close(fd);
    _ = c.rename(tmp.ptr, path.ptr);
}

/// `path`'s contents, or null when it cannot be read.
pub fn readFile(gpa: Allocator, path: [:0]const u8) ?[]u8 {
    const fd = c.open(path.ptr, c.O_RDONLY | c.O_CLOEXEC);
    if (fd < 0) return null;
    defer _ = c.close(fd);
    var out: std.ArrayList(u8) = .empty;
    var buf: [16384]u8 = undefined;
    while (true) {
        const n = c.read(fd, &buf, buf.len);
        if (n < 0) {
            out.deinit(gpa);
            return null;
        }
        if (n == 0) break;
        out.appendSlice(gpa, buf[0..@intCast(n)]) catch {
            out.deinit(gpa);
            return null;
        };
    }
    return out.toOwnedSlice(gpa) catch null;
}

const day = 86400;

fn uris(h: *const History, idx: []const usize, buf: *[8][]const u8) []const []const u8 {
    for (idx, 0..) |i, k| buf[k] = h.entries.items[i].uri;
    return buf[0..idx.len];
}

fn expectCompletions(h: *const History, typed: []const u8, want: []const []const u8) !void {
    var out: [8]usize = undefined;
    var buf: [8][]const u8 = undefined;
    const got = uris(h, h.complete(typed, 100 * day, &out), &buf);
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try std.testing.expectEqualStrings(w, g);
}

test "completion ranks typed prefixes first, then visits weighed by age" {
    var h: History = .{ .gpa = std.testing.allocator };
    defer h.deinit();
    try h.add("https://example.org/git", "Notes on Git", 50, 100 * day);
    try h.add("https://www.github.com/", "GitHub", 2, 100 * day);
    try h.add("http://git.example.net/", "", 1, 100 * day);
    try h.add("https://old.org/git", "", 40, 0);
    try h.add("https://unrelated.org/", "Something", 90, 100 * day);
    // Prefixes past the scheme and "www." first; within each group, the
    // 50 recent visits beat 40 a hundred days old.
    try expectCompletions(&h, "Git", &.{ "https://www.github.com/", "http://git.example.net/", "https://example.org/git", "https://old.org/git" });
    // Every word must match, in the URI or the title.
    try expectCompletions(&h, "notes example", &.{"https://example.org/git"});
    try expectCompletions(&h, "notes github", &.{});
    try expectCompletions(&h, "  ", &.{});
}

test "top sites rank hosts by all their pages' visits, each by its page visited most" {
    var h: History = .{ .gpa = std.testing.allocator };
    defer h.deinit();
    // news.org's one page has the most visits of any page, but
    // github.com's pages, with and without "www.", have more together.
    try h.add("https://news.org/", "News", 30, 5 * day);
    try h.add("https://github.com/", "GitHub", 5, 9 * day);
    try h.add("https://www.github.com/notifications", "Notifications", 20, 2 * day);
    try h.add("http://github.com/old", "", 10, 1 * day);
    // A tie on visits goes to the site visited later.
    try h.add("https://early.org/", "", 7, 1 * day);
    try h.add("https://late.org/", "", 7, 8 * day);
    // Pages without a web host are left out, however often visited.
    try h.add("file:///home/me/notes.html", "", 99, 9 * day);
    var out: [8]usize = undefined;
    var buf: [8][]const u8 = undefined;
    const got = uris(&h, h.topSites(&out), &buf);
    const want = [_][]const u8{ "https://www.github.com/notifications", "https://news.org/", "https://late.org/", "https://early.org/" };
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try std.testing.expectEqualStrings(w, g);
    // As many as fit.
    var two: [2]usize = undefined;
    try std.testing.expectEqualStrings("https://news.org/", h.entries.items[h.topSites(&two)[1]].uri);
}

test "recent lists the latest visits first, as many as fit" {
    const gpa = std.testing.allocator;
    var h: History = .{ .gpa = gpa };
    defer h.deinit();
    // Visited out of order: c, a, d, b from latest to oldest.
    h.visit("https://a.org/", 30);
    h.visit("https://b.org/", 10);
    h.visit("https://c.org/", 40);
    h.visit("https://d.org/", 20);
    var out: [3]usize = undefined;
    var buf: [8][]const u8 = undefined;
    const got = uris(&h, h.recent(&out), &buf);
    try std.testing.expectEqual(@as(usize, 3), got.len);
    try std.testing.expectEqualStrings("https://c.org/", got[0]);
    try std.testing.expectEqualStrings("https://a.org/", got[1]);
    try std.testing.expectEqualStrings("https://d.org/", got[2]);
    h.clear();
    try std.testing.expectEqual(@as(usize, 0), h.recent(&out).len);
}

test "completion keeps only the best when there are more than asked for" {
    var h: History = .{ .gpa = std.testing.allocator };
    defer h.deinit();
    try h.add("https://a.org/1", "", 1, 0);
    try h.add("https://a.org/2", "", 3, 0);
    try h.add("https://a.org/3", "", 2, 0);
    var out: [2]usize = undefined;
    const got = h.complete("a.org", 0, &out);
    try std.testing.expectEqualSlices(usize, &.{ 1, 2 }, got);
}

test "visits and titles survive a save and a load" {
    var dir_buf = "/tmp/waystep-browser-test.XXXXXX".*;
    const dir = c.mkdtemp(&dir_buf) orelse return error.NoTempDir;
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/history", .{std.mem.span(dir)}, 0);
    defer std.testing.allocator.free(path);
    defer {
        _ = c.unlink(path.ptr);
        _ = c.rmdir(dir);
    }
    {
        var h: History = .{ .gpa = std.testing.allocator, .path = path };
        defer h.deinit();
        h.visit("https://a.org/", 10);
        h.visit("https://b.org/", 20);
        h.visit("https://a.org/", 30);
        h.setTitle("https://a.org/", "A\tpage");
        h.setTitle("https://never.org/", "ignored");
    }
    var h = History.load(std.testing.allocator, path);
    defer h.deinit();
    try std.testing.expectEqual(@as(usize, 2), h.entries.items.len);
    const a = h.entries.items[0];
    try std.testing.expectEqualStrings("https://a.org/", a.uri);
    try std.testing.expectEqualStrings("A page", a.title);
    try std.testing.expectEqual(@as(u32, 2), a.visits);
    try std.testing.expectEqual(@as(i64, 30), a.last);
}
