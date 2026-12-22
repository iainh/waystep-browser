//! What the address field suggests as it is typed in, and the list that
//! shows it under the field.
//!
//! The first row says what Enter does: visit the address typed, or the
//! site autofill completed it to, or search for it. The rows after it
//! are the pages visited, bookmarked and open in other tabs whose
//! address or title has every word typed, best first: addresses that
//! start with the text, then bookmarks, then the pages visited most
//! often and most lately. A page open in another tab offers to switch
//! to it instead of loading it again.
//!
//! Autofill completes the text, as it is typed at its end, to the site
//! or the next part of an address visited before, selected, so typing
//! on replaces it and Backspace takes it away.
//!
//! When the search engine suggests searches, the first few it suggests
//! for words typed (not an address) follow the first row.
//!
//! A token as a word of its own at either end of the text keeps the
//! rows to one kind: "*" bookmarks, "%" open tabs, "^" pages visited,
//! and "?" a search alone; so do "@bookmarks", "@tabs" and "@history"
//! first. With nothing typed, the list shows the sites visited most.

const std = @import("std");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Rect = ui.Rect;
const raster = toolkit.raster;
const History = @import("history.zig").History;
const history = @import("history.zig");
const Bookmark = @import("bookmarks.zig").Bookmark;
const url = @import("url.zig");

/// The first row and the suggestions after it.
pub const max_rows = 9;
/// How many of the search engine's suggestions are listed.
pub const max_suggestions = 4;

pub const Kind = enum {
    /// The first row: Enter loads the address.
    visit,
    /// The first row: Enter searches for the text.
    search,
    /// A search the search engine suggests.
    suggestion,
    history,
    bookmark,
    /// A page open in another tab, `tab`.
    tab,
};

pub const Row = struct {
    kind: Kind,
    /// The page's address, or the search's.
    uri: []const u8,
    /// The page's title; for the first row, the text typed.
    title: []const u8,
    tab: usize = 0,
};

/// A page open in a tab.
pub const Tab = struct { uri: []const u8, title: []const u8, index: usize };

/// Where the suggestions come from.
pub const Sources = struct {
    history: *const History,
    bookmarks: []const Bookmark,
    /// The tabs other than the one shown.
    tabs: []const Tab = &.{},
    /// The search engine's name and the address its searches start with.
    engine: []const u8 = "DuckDuckGo",
    search_prefix: []const u8 = url.search_prefix,
    /// What the search engine suggests for the words typed, best first.
    suggestions: []const []const u8 = &.{},
    home: ?[]const u8 = null,
    now: i64 = 0,
};

/// What autofill completes the text to.
pub const Fill = struct {
    /// The text with the completion after it, in the case it was typed.
    text: []const u8,
    /// The address to load, with the scheme and "www." of the page it
    /// came from.
    uri: []const u8,
};

/// The completion of `typed` to the site, or the next part of an
/// address, visited most: "git" to "github.com/", "github.com/ia" to
/// "github.com/iainh/". Null when nothing visited starts with it, or the
/// text has a space or a scheme.
pub fn autofill(ar: std.mem.Allocator, h: *const History, typed: []const u8, now: i64) !?Fill {
    if (typed.len == 0 or std.mem.indexOfAny(u8, typed, " \t") != null or std.mem.indexOf(u8, typed, "://") != null) return null;
    const Best = struct { score: f64 = 0, best: f64 = -1, entry: usize = 0, end: usize = 0 };
    var groups: std.StringArrayHashMapUnmanaged(Best) = .empty;
    defer groups.deinit(ar);
    for (h.entries.items, 0..) |e, i| {
        if (!std.ascii.startsWithIgnoreCase(e.uri, "http://") and !std.ascii.startsWithIgnoreCase(e.uri, "https://")) continue;
        const b = history.bare(e.uri);
        if (b.len <= typed.len or !std.ascii.startsWithIgnoreCase(b, typed)) continue;
        // Up to the next "/", taking it.
        const end = if (std.mem.indexOfScalarPos(u8, b, typed.len, '/')) |s| s + 1 else b.len;
        // Pages with and without "www." or "https" count as one.
        const gop = try groups.getOrPut(ar, b[0..end]);
        if (!gop.found_existing) gop.value_ptr.* = .{};
        const f = history.frecency(e, now);
        gop.value_ptr.score += f;
        if (f > gop.value_ptr.best) gop.value_ptr.* = .{ .score = gop.value_ptr.score, .best = f, .entry = i, .end = end };
    }
    var most: ?Best = null;
    for (groups.values()) |g| {
        if (most == null or g.score > most.?.score) most = g;
    }
    const g = most orelse return null;
    const uri = h.entries.items[g.entry].uri;
    const b = history.bare(uri);
    const scheme_len = uri.len - b.len;
    return .{
        .text = try std.mem.concat(ar, u8, &.{ typed, b[typed.len..g.end] }),
        .uri = uri[0 .. scheme_len + g.end],
    };
}

/// What a token in the text keeps the rows to.
pub const Restrict = enum { none, bookmarks, tabs, history, search };

const tokens = [_]struct { []const u8, Restrict }{
    .{ "*", .bookmarks },          .{ "%", .tabs },          .{ "^", .history }, .{ "?", .search },
    .{ "@bookmarks", .bookmarks }, .{ "@tabs", .tabs },      .{ "@history", .history },
};

/// The restriction a token in `typed` asks for, and the text without the
/// token. A token counts as a word of its own first or last; the words
/// starting with "@" only first.
pub fn restriction(typed: []const u8) struct { Restrict, []const u8 } {
    const q = std.mem.trim(u8, typed, " \t");
    for (tokens) |t| {
        const word, const r = t;
        if (std.mem.eql(u8, q, word)) return .{ r, "" };
        if (std.mem.startsWith(u8, q, word) and std.mem.indexOfScalar(u8, " \t", q[word.len]) != null)
            return .{ r, std.mem.trim(u8, q[word.len..], " \t") };
        if (word[0] != '@' and std.mem.endsWith(u8, q, word) and std.mem.indexOfScalar(u8, " \t", q[q.len - word.len - 1]) != null)
            return .{ r, std.mem.trim(u8, q[0 .. q.len - word.len], " \t") };
    }
    return .{ .none, q };
}

/// Whether every word of `typed` is in `uri` or `title`, ignoring case.
fn matches(typed: []const u8, uri: []const u8, title: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, typed, " \t");
    while (words.next()) |w| {
        if (std.ascii.findIgnoreCase(uri, w) == null and std.ascii.findIgnoreCase(title, w) == null) return false;
    }
    return true;
}

/// The rows for `typed`, into `out`, their text in `ar`; `fill` is
/// what autofill completed it to, if anything.
pub fn suggest(ar: std.mem.Allocator, typed: []const u8, fill: ?Fill, src: Sources, out: *[max_rows]Row) ![]Row {
    const restrict, const q = restriction(typed);
    if (q.len == 0 and (restrict == .none or restrict == .search)) return out[0..0];
    // The first row, which a restriction to one kind leaves out.
    var n: usize = 0;
    if (fill) |f| {
        out[0] = .{ .kind = .visit, .uri = f.uri, .title = f.text };
        n = 1;
    } else if (restrict == .search) {
        var uri: std.ArrayList(u8) = .empty;
        try uri.appendSlice(ar, src.search_prefix);
        try url.percentEncode(ar, &uri, q, "");
        out[0] = .{ .kind = .search, .uri = uri.items, .title = q };
        return out[0 .. 1 + try suggestions(ar, q, src, out[1..])];
    } else if (restrict == .none) {
        const uri = try url.fromEntry(ar, q, src.home, src.search_prefix) orelse return out[0..0];
        const search = std.mem.startsWith(u8, uri, src.search_prefix) and !std.mem.startsWith(u8, q, src.search_prefix);
        out[0] = .{ .kind = if (search) .search else .visit, .uri = uri, .title = q };
        n = 1;
        if (search) n += try suggestions(ar, q, src, out[1..]);
    }
    const first = n;
    var scores: [max_rows]f64 = undefined;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(ar);
    var marked: std.StringHashMapUnmanaged(void) = .empty;
    defer marked.deinit(ar);
    for (src.bookmarks) |b| try marked.put(ar, b.uri, {});

    const Cand = struct { uri: []const u8, title: []const u8, visited: f64 };
    const rank = struct {
        fn place(o: *[max_rows]Row, s: *[max_rows]f64, len: *usize, from: usize, row: Row, score: f64) void {
            var at = len.*;
            while (at > from and s[at - 1] < score) at -= 1;
            if (at >= max_rows) return;
            if (len.* < max_rows) len.* += 1;
            var k = len.* - 1;
            while (k > at) : (k -= 1) {
                s[k] = s[k - 1];
                o[k] = o[k - 1];
            }
            s[at] = score;
            o[at] = row;
        }
    };
    // History, then the bookmarks and tabs never visited.
    const total = src.history.entries.items.len + src.bookmarks.len + src.tabs.len;
    var i: usize = 0;
    while (i < total) : (i += 1) {
        const cand: Cand = if (i < src.history.entries.items.len) blk: {
            const e = src.history.entries.items[i];
            break :blk .{ .uri = e.uri, .title = e.title, .visited = history.frecency(e, src.now) };
        } else if (i < src.history.entries.items.len + src.bookmarks.len) blk: {
            const b = src.bookmarks[i - src.history.entries.items.len];
            break :blk .{ .uri = b.uri, .title = b.title, .visited = 0 };
        } else blk: {
            const t = src.tabs[i - src.history.entries.items.len - src.bookmarks.len];
            break :blk .{ .uri = t.uri, .title = t.title, .visited = 0 };
        };
        if (cand.uri.len == 0 or seen.contains(cand.uri) or !matches(q, cand.uri, cand.title)) continue;
        try seen.put(ar, cand.uri, {});
        const prefix = std.ascii.startsWithIgnoreCase(history.bare(cand.uri), q) or std.ascii.startsWithIgnoreCase(cand.uri, q);
        const bookmarked = marked.contains(cand.uri);
        var row: Row = .{ .kind = if (bookmarked) .bookmark else .history, .uri = cand.uri, .title = cand.title };
        for (src.tabs) |t| if (std.mem.eql(u8, t.uri, cand.uri)) {
            row.kind = .tab;
            row.tab = t.index;
            break;
        };
        // The first row loads it already, unless it is open in a tab.
        if (first > 0 and row.kind != .tab and std.mem.eql(u8, cand.uri, out[0].uri)) continue;
        switch (restrict) {
            .bookmarks => if (!bookmarked) continue,
            .tabs => if (row.kind != .tab) continue,
            .history => if (i >= src.history.entries.items.len) continue,
            .none, .search => {},
        }
        const score = cand.visited + (if (prefix) @as(f64, 1e12) else 0) + (if (bookmarked) @as(f64, 1e9) else 0);
        rank.place(out, &scores, &n, first, row, score);
    }
    // The text is the history's and the bookmarks', which may change
    // while the rows show.
    for (out[first..n]) |*r| {
        r.uri = try ar.dupe(u8, r.uri);
        r.title = try ar.dupe(u8, r.title);
    }
    return out[0..n];
}

/// The search engine's suggestions for `q` into `out`, but `q` itself;
/// returns how many.
fn suggestions(ar: std.mem.Allocator, q: []const u8, src: Sources, out: []Row) !usize {
    var n: usize = 0;
    for (src.suggestions) |sug| {
        if (n == @min(out.len, max_suggestions)) break;
        const t = std.mem.trim(u8, sug, " \t");
        if (t.len == 0 or std.ascii.eqlIgnoreCase(t, q)) continue;
        var uri: std.ArrayList(u8) = .empty;
        try uri.appendSlice(ar, src.search_prefix);
        try url.percentEncode(ar, &uri, t, "");
        out[n] = .{ .kind = .suggestion, .uri = uri.items, .title = try ar.dupe(u8, t) };
        n += 1;
    }
    return n;
}

/// The sites visited most, into `out`, as rows of the pages visited,
/// bookmarked or open in a tab, their text in `ar`.
pub fn top(ar: std.mem.Allocator, src: Sources, out: *[max_rows]Row) ![]Row {
    var idx: [max_rows]usize = undefined;
    const sites = src.history.topSites(&idx);
    for (sites, out[0..sites.len]) |i, *r| {
        const e = src.history.entries.items[i];
        r.* = .{ .kind = .history, .uri = try ar.dupe(u8, e.uri), .title = try ar.dupe(u8, e.title) };
        for (src.bookmarks) |b| if (std.mem.eql(u8, b.uri, e.uri)) {
            r.kind = .bookmark;
        };
        for (src.tabs) |t| if (std.mem.eql(u8, t.uri, e.uri)) {
            r.kind = .tab;
            r.tab = t.index;
        };
    }
    return out[0..sites.len];
}

/// `uri` as the field shows it while it does not have the keyboard, and
/// as a row shows it: without "https://", or the "/" of a site's front
/// page. Any other scheme stays, so a page not sent over TLS says so.
pub fn trimmed(uri: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, uri, "https://")) return uri;
    const s = uri["https://".len..];
    if (std.mem.indexOfScalar(u8, s, '/')) |i| if (i == s.len - 1) return s[0..i];
    return s;
}

/// The list under the address field.
pub const List = struct {
    open: bool = false,
    rows: [max_rows]Row = undefined,
    n: usize = 0,
    /// The row Enter takes: the first unless the keys or the pointer
    /// moved it, and none at first among the sites visited most.
    highlighted: ?usize = null,
    /// It lists the sites visited most, not what was typed.
    top: bool = false,
    /// The text as typed, without what autofill added.
    typed: std.ArrayList(u8) = .empty,
    /// What autofill added, if anything.
    fill: ?Fill = null,
    /// Where it is, laid out.
    rect: Rect = .{},
    row_h: i32 = 0,
    /// The width of the field's padlock and where its text starts after
    /// it, from the list's left, which the rows' icons and text follow.
    lock_w: i32 = 0,
    text_x: i32 = 0,
    /// Holds the rows' text, from one update to the next.
    arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator),

    /// Suggests for `text`, the field's text. When `may_fill`, as when a
    /// character was typed at the end, autofill may complete it; the
    /// caller then shows `fill`, selecting what it added.
    pub fn update(l: *List, text: []const u8, may_fill: bool, src: Sources) void {
        if (std.mem.trim(u8, text, " \t").len == 0) return l.showTop(src);
        const gpa = std.heap.c_allocator;
        _ = l.arena.reset(.retain_capacity);
        const ar = l.arena.allocator();
        l.typed.clearRetainingCapacity();
        l.typed.appendSlice(gpa, text) catch {};
        l.fill = if (may_fill and restriction(text)[0] == .none) autofill(ar, src.history, l.typed.items, src.now) catch null else null;
        l.n = if (suggest(ar, l.typed.items, l.fill, src, &l.rows)) |rows| rows.len else |_| 0;
        l.open = l.n > 0;
        l.top = false;
        l.highlighted = if (l.n > 0) 0 else null;
    }

    /// Lists the rows again for the same text, as when the search
    /// engine's suggestions came, keeping the row lit lit.
    pub fn refresh(l: *List, src: Sources) void {
        if (!l.open or l.top) return;
        const ar = l.arena.allocator();
        const lit: ?[]const u8 = if (l.highlighted) |h| ar.dupe(u8, l.rows[h].uri) catch null else null;
        l.n = if (suggest(ar, l.typed.items, l.fill, src, &l.rows)) |rows| rows.len else |_| 0;
        l.open = l.n > 0;
        l.highlighted = if (l.n > 0) 0 else null;
        if (lit) |u| for (l.rows[0..l.n], 0..) |r, i| if (std.mem.eql(u8, r.uri, u)) {
            l.highlighted = i;
            break;
        };
    }

    /// Lists the sites visited most, none lit.
    pub fn showTop(l: *List, src: Sources) void {
        _ = l.arena.reset(.retain_capacity);
        l.typed.clearRetainingCapacity();
        l.fill = null;
        l.n = if (top(l.arena.allocator(), src, &l.rows)) |rows| rows.len else |_| 0;
        l.open = l.n > 0;
        l.top = true;
        l.highlighted = null;
    }

    pub fn close(l: *List) void {
        l.open = false;
        l.n = 0;
        l.fill = null;
        l.typed.clearRetainingCapacity();
    }

    /// Moves the highlight a row down or up, staying in the list.
    pub fn step(l: *List, down: bool) void {
        if (l.highlighted) |h| {
            l.highlighted = if (down) @min(h + 1, l.n - 1) else h -| 1;
        } else if (down) l.highlighted = 0;
    }

    /// The list `row_h` a row, under `field` and as wide, lined up with
    /// its padlock, `lock_w` wide, and its text, `text_x` in.
    pub fn place(l: *List, field: Rect, row_h: i32, lock_w: i32, text_x: i32) void {
        l.row_h = row_h;
        l.lock_w = lock_w;
        l.text_x = text_x;
        l.rect = .{ .x = field.x, .y = field.y + field.h, .w = field.w, .h = @as(i32, @intCast(l.n)) * row_h + 2 };
    }

    pub fn rowAt(l: *const List, x: i32, y: i32) ?usize {
        const r = l.rect;
        if (x < r.x or x >= r.x + r.w or y < r.y + 1 or y >= r.y + r.h - 1) return null;
        const i: usize = @intCast(@divTrunc(y - r.y - 1, l.row_h));
        return if (i < l.n) i else null;
    }

    /// The images a row shows, which the browser keeps.
    pub const Images = struct {
        ctx: *anyopaque,
        /// The page's icon, or null for none (yet).
        favicon: *const fn (ctx: *anyopaque, uri: []const u8) ?*raster.Image,
        search: ?*raster.Image,
        star: ?*raster.Image,
        /// For a page without an icon of its own.
        page: ?*raster.Image,
    };

    /// Draws the list: each row an icon, its title with the words typed
    /// in bold, then what it is: its address, Switch to Tab, or the
    /// search engine's name; a bookmark's ends in a star.
    pub fn draw(l: *const List, u: *ui.Context, cv: anytype, engine: []const u8, img: Images) void {
        const pal = &u.theme.palette;
        const f = u.theme.fonts.normal;
        const bold = u.theme.fonts.bold;
        const icon: i32 = @max(16, @as(i32, @intCast(f.height)) + 2);
        cv.fill(l.rect, pal.menu);
        cv.outline(l.rect, pal.outline);
        const typed = restriction(l.typed.items)[1];
        for (l.rows[0..l.n], 0..) |r, i| {
            const row: Rect = .{ .x = l.rect.x + 1, .y = l.rect.y + 1 + @as(i32, @intCast(i)) * l.row_h, .w = l.rect.w - 2, .h = l.row_h };
            if (l.highlighted == i) cv.fill(row, pal.menu_highlight);
            // Mid gray is lost on the chosen row's band.
            const dim = if (l.highlighted == i) pal.mark else pal.dark_gray;
            const ty = row.y + @divTrunc(row.h - @as(i32, @intCast(f.height)), 2);
            const pad = @divTrunc(row.h - icon, 2);
            const image = switch (r.kind) {
                .search, .suggestion => img.search,
                else => img.favicon(img.ctx, r.uri) orelse img.page,
            };
            const ix = l.rect.x + @divTrunc(l.lock_w - icon, 2) + 2;
            if (image) |im| u.image(im, .{ .x = ix, .y = row.y + pad, .w = icon, .h = icon });
            var x = l.rect.x + l.text_x;
            var right = row.x + row.w - pad;
            if (r.kind == .bookmark) if (img.star) |s| {
                right -= icon;
                u.image(s, .{ .x = right, .y = row.y + pad, .w = icon, .h = icon });
                right -= pad;
            };
            var buf: [256]u8 = undefined;
            // The first row: what was typed, then what Enter does with it.
            const title, const words = switch (r.kind) {
                .visit => .{ if (l.fill) |fl| fl.text else r.title, "" },
                .search, .suggestion => .{ r.title, "" },
                else => .{ if (r.title.len > 0) r.title else trimmed(r.uri), typed },
            };
            const tw = @divTrunc((right - x) * 3, 5);
            x += boldMatches(u, f, bold, x, ty, tw, title, words, pal.black, &buf);
            var sbuf: [256]u8 = undefined;
            const second: []const u8, const col = switch (r.kind) {
                .visit => .{ "Visit", dim },
                .search => .{ std.fmt.bufPrint(&sbuf, "Search with {s}", .{engine}) catch "Search", dim },
                .suggestion => .{ "", dim },
                .tab => .{ "Switch to Tab", pal.focus },
                .history, .bookmark => .{ if (r.title.len > 0) trimmed(r.uri) else "", dim },
            };
            if (second.len == 0) continue;
            const dash = " \u{2014} ";
            u.text(f, x, ty, dim, dash);
            x += ui.textWidth(f, dash);
            _ = boldMatches(u, f, bold, x, ty, right - x, second, if (r.kind == .history or r.kind == .bookmark) words else "", col, &buf);
        }
    }
};

/// Draws `s` at (`x`, `y`), cut to `w`, with each word of `words` in it
/// in `bold`. Returns the width drawn.
fn boldMatches(u: *ui.Context, f: anytype, bold: anytype, x: i32, y: i32, w: i32, s: []const u8, words: []const u8, col: anytype, buf: *[256]u8) i32 {
    // Measured in bold, which is the wider, so the bold runs fit too.
    const t = ui.fit(bold, s, w, buf);
    var marks: [256]bool = @splat(false);
    var it = std.mem.tokenizeAny(u8, words, " \t");
    while (it.next()) |word| {
        var from: usize = 0;
        while (from < t.len) {
            const at = std.ascii.findIgnoreCasePos(t, from, word) orelse break;
            @memset(marks[at..@min(t.len, at + word.len)], true);
            from = at + word.len;
        }
    }
    var cx = x;
    var start: usize = 0;
    while (start < t.len) {
        var end = start;
        while (end < t.len and marks[end] == marks[start]) end += 1;
        const font = if (marks[start]) bold else f;
        u.text(font, cx, y, col, t[start..end]);
        cx += ui.textWidth(font, t[start..end]);
        start = end;
    }
    return cx - x;
}

const day = 86400;

fn testHistory(gpa: std.mem.Allocator) !History {
    var h: History = .{ .gpa = gpa };
    h.visit("https://example.org/git", 100 * day);
    h.setTitle("https://example.org/git", "Notes on Git");
    for (0..2) |_| h.visit("https://www.github.com/", 100 * day);
    h.setTitle("https://www.github.com/", "GitHub");
    for (0..5) |_| h.visit("https://github.com/iainh/wstk", 100 * day);
    h.visit("http://git.example.net/", 100 * day);
    for (0..40) |_| h.visit("https://old.org/git", 0);
    for (0..90) |_| h.visit("https://unrelated.org/", 100 * day);
    return h;
}

fn expectRows(got: []const Row, want: []const struct { Kind, []const u8 }) !void {
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| {
        try std.testing.expectEqual(w[0], g.kind);
        try std.testing.expectEqualStrings(w[1], g.uri);
    }
}

test "autofill completes to the site visited most, then to the next part of its address" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    var h = try testHistory(std.testing.allocator);
    defer h.deinit();
    // github.com's pages, with and without "www.", outweigh
    // git.example.net; the address keeps the scheme and "www." of
    // github.com's page visited most, and the text the case typed.
    const f = (try autofill(ar, &h, "GitH", 100 * day)).?;
    try std.testing.expectEqualStrings("GitHub.com/", f.text);
    try std.testing.expectEqualStrings("https://github.com/", f.uri);
    const p = (try autofill(ar, &h, "github.com/i", 100 * day)).?;
    try std.testing.expectEqualStrings("github.com/iainh/", p.text);
    try std.testing.expectEqualStrings("https://github.com/iainh/", p.uri);
    // Only from the start of a site, and not a search or an address with
    // its scheme.
    try std.testing.expect(try autofill(ar, &h, "ithub", 100 * day) == null);
    try std.testing.expect(try autofill(ar, &h, "git hub", 100 * day) == null);
    try std.testing.expect(try autofill(ar, &h, "https://git", 100 * day) == null);
    // Nothing to add to an address typed whole.
    try std.testing.expect(try autofill(ar, &h, "unrelated.org/", 100 * day) == null);
}

test "the first row says what Enter does, then prefixes, bookmarks and visits rank" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    var h = try testHistory(std.testing.allocator);
    defer h.deinit();
    var title = "Old notes".*;
    var uri = "https://old.org/git".*;
    var never = "https://bookmarked.org/git-guide".*;
    var never_title = "".*;
    const marks = [_]Bookmark{ .{ .uri = &uri, .title = &title }, .{ .uri = &never, .title = &never_title } };
    const tabs = [_]Tab{.{ .uri = "https://example.org/git", .title = "Notes on Git", .index = 3 }};
    const src: Sources = .{ .history = &h, .bookmarks = &marks, .tabs = &tabs, .engine = "Test", .search_prefix = "https://s.test/?q=", .now = 100 * day };
    var out: [max_rows]Row = undefined;
    // A word: a search first. Addresses starting with it beat a
    // bookmark, which beats the more visited pages; a page open in
    // another tab offers to switch to it.
    try expectRows(try suggest(ar, "git", null, src, &out), &.{
        .{ .search, "https://s.test/?q=git" },
        .{ .history, "https://github.com/iainh/wstk" },
        .{ .history, "https://www.github.com/" },
        .{ .history, "http://git.example.net/" },
        .{ .bookmark, "https://old.org/git" },
        .{ .bookmark, "https://bookmarked.org/git-guide" },
        .{ .tab, "https://example.org/git" },
    });
    try std.testing.expectEqual(@as(usize, 3), out[6].tab);
    // Every word must match, in the address or the title.
    try expectRows(try suggest(ar, "notes old", null, src, &out), &.{
        .{ .search, "https://s.test/?q=notes+old" },
        .{ .bookmark, "https://old.org/git" },
    });
    // An autofilled site: Enter visits it, and it is not listed again
    // unless it is open in another tab.
    const f = (try autofill(ar, &h, "unrel", 100 * day)).?;
    try expectRows(try suggest(ar, "unrel", f, src, &out), &.{.{ .visit, "https://unrelated.org/" }});
    const open = [_]Tab{.{ .uri = "https://unrelated.org/", .title = "", .index = 1 }};
    var in_tab = src;
    in_tab.tabs = &open;
    try expectRows(try suggest(ar, "unrel", f, in_tab, &out), &.{ .{ .visit, "https://unrelated.org/" }, .{ .tab, "https://unrelated.org/" } });
    // An address: Enter visits it.
    try expectRows(try suggest(ar, "zig.news", null, src, &out), &.{.{ .visit, "https://zig.news" }});
    try std.testing.expectEqual(@as(usize, 0), (try suggest(ar, "  ", null, src, &out)).len);
}

test "the search engine's suggestions follow a search, never an address" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    var h = try testHistory(std.testing.allocator);
    defer h.deinit();
    const sugs = [_][]const u8{ "git", "github", " GIT ", "gitlab", "git rebase", "git stash", "git log" };
    const src: Sources = .{ .history = &h, .bookmarks = &.{}, .search_prefix = "https://s.test/?q=", .suggestions = &sugs, .now = 100 * day };
    var out: [max_rows]Row = undefined;
    // The first four but the words typed, then the pages visited.
    const got = try suggest(ar, "git", null, src, &out);
    try expectRows(got[0..6], &.{
        .{ .search, "https://s.test/?q=git" },
        .{ .suggestion, "https://s.test/?q=github" },
        .{ .suggestion, "https://s.test/?q=gitlab" },
        .{ .suggestion, "https://s.test/?q=git+rebase" },
        .{ .suggestion, "https://s.test/?q=git+stash" },
        .{ .history, "https://github.com/iainh/wstk" },
    });
    try std.testing.expectEqualStrings("git rebase", got[3].title);
    // "?" keeps the list to searches, suggested ones too.
    try std.testing.expectEqual(@as(usize, 1 + max_suggestions), (try suggest(ar, "git ?", null, src, &out)).len);
    // An address, typed or autofilled, gets none.
    try expectRows(try suggest(ar, "zig.news", null, src, &out), &.{.{ .visit, "https://zig.news" }});
    const f = (try autofill(ar, &h, "unrel", 100 * day)).?;
    try expectRows(try suggest(ar, "unrel", f, src, &out), &.{.{ .visit, "https://unrelated.org/" }});
}

test "the rows keep only the best when more match" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var h: History = .{ .gpa = std.testing.allocator };
    defer h.deinit();
    var names: [20][32]u8 = undefined;
    for (0..20) |i| {
        const u = try std.fmt.bufPrint(&names[i], "https://a.org/{d}", .{i});
        for (0..i + 1) |_| h.visit(u, 0);
    }
    var out: [max_rows]Row = undefined;
    const got = try suggest(arena.allocator(), "a.org/", null, .{ .history = &h, .bookmarks = &.{} }, &out);
    try std.testing.expectEqual(@as(usize, max_rows), got.len);
    // The most visited first, after the address typed.
    try std.testing.expectEqualStrings("https://a.org/19", got[1].uri);
    try std.testing.expectEqualStrings("https://a.org/12", got[max_rows - 1].uri);
}

test "a token at either end keeps the rows to one kind" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    var h = try testHistory(std.testing.allocator);
    defer h.deinit();
    var uri = "https://old.org/git".*;
    var title = "".*;
    const marks = [_]Bookmark{.{ .uri = &uri, .title = &title }};
    const tabs = [_]Tab{.{ .uri = "https://www.github.com/", .title = "GitHub", .index = 2 }};
    const src: Sources = .{ .history = &h, .bookmarks = &marks, .tabs = &tabs, .search_prefix = "https://s.test/?q=", .now = 100 * day };
    var out: [max_rows]Row = undefined;
    // No first row: Enter takes the best of that kind.
    try expectRows(try suggest(ar, "* git", null, src, &out), &.{.{ .bookmark, "https://old.org/git" }});
    try expectRows(try suggest(ar, "git %", null, src, &out), &.{.{ .tab, "https://www.github.com/" }});
    try expectRows(try suggest(ar, "@tabs", null, src, &out), &.{.{ .tab, "https://www.github.com/" }});
    // Pages visited, open in a tab or not, but not bookmarks never visited.
    const hist = try suggest(ar, "^ example", null, src, &out);
    try expectRows(hist, &.{ .{ .history, "https://example.org/git" }, .{ .history, "http://git.example.net/" } });
    // A search alone, of the words without the token.
    try expectRows(try suggest(ar, "? github.com", null, src, &out), &.{.{ .search, "https://s.test/?q=github.com" }});
    // A token within a word, or "@" last, is a word to find.
    try std.testing.expectEqual(Restrict.none, restriction("a*b")[0]);
    try std.testing.expectEqual(Restrict.none, restriction("git @tabs")[0]);
    try std.testing.expectEqualStrings("git hub", restriction("  git hub ^ ")[1]);
}

test "with nothing typed, the sites visited most, as open tabs and bookmarks" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var h = try testHistory(std.testing.allocator);
    defer h.deinit();
    var uri = "https://unrelated.org/".*;
    var title = "".*;
    const marks = [_]Bookmark{.{ .uri = &uri, .title = &title }};
    const tabs = [_]Tab{.{ .uri = "https://github.com/iainh/wstk", .title = "", .index = 1 }};
    var out: [max_rows]Row = undefined;
    const got = try top(arena.allocator(), .{ .history = &h, .bookmarks = &marks, .tabs = &tabs }, &out);
    try std.testing.expectEqual(Kind.bookmark, got[0].kind);
    try std.testing.expectEqualStrings("https://unrelated.org/", got[0].uri);
    try std.testing.expectEqual(Kind.tab, got[2].kind);
    try std.testing.expectEqualStrings("https://github.com/iainh/wstk", got[2].uri);
}

test "the address loses https:// and a front page's slash, nothing else" {
    try std.testing.expectEqualStrings("example.org", trimmed("https://example.org/"));
    try std.testing.expectEqualStrings("example.org/a/", trimmed("https://example.org/a/"));
    try std.testing.expectEqualStrings("example.org?q=1", trimmed("https://example.org?q=1"));
    try std.testing.expectEqualStrings("http://example.org/", trimmed("http://example.org/"));
    try std.testing.expectEqualStrings("file:///tmp/a", trimmed("file:///tmp/a"));
}
