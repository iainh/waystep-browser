//! Kagi, for those who search with it: its search addresses, signing
//! every window in with a Session Link, the searches it suggests as the
//! address field is typed in, and the addresses of its Summarizer and
//! Translate for a page, a link or the words selected.
//!
//! A Session Link (kagi.com/settings/user_details) holds the token of a
//! Kagi session, which is the value of the `kagi_session` cookie. The
//! browser sets that cookie itself, as kagi.com would, so pages and
//! private windows are signed in without the token in any address, the
//! history or the session.

const std = @import("std");
const c = @import("c");
const url = @import("url.zig");

const gpa = std.heap.c_allocator;

pub const search_prefix = "https://kagi.com/search?q=";
/// Kagi's public suggestions, which need no session: the answer is
/// `["query", ["suggestion", ...]]`.
pub const suggest_prefix = "https://kagisuggest.com/api/autosuggest?q=";

/// The token in `link`, a Session Link ("https://kagi.com/search?token=
/// T&q=%s") or the token alone; null when it holds none, or one with
/// characters a cookie cannot carry.
pub fn token(link: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, link, " \t\r\n");
    const v = if (std.mem.indexOf(u8, t, "token=")) |i| blk: {
        const rest = t[i + "token=".len ..];
        break :blk rest[0 .. std.mem.indexOfAny(u8, rest, "&#") orelse rest.len];
    } else if (std.mem.indexOfAny(u8, t, ":/?") != null) return null else t;
    if (v.len == 0) return null;
    for (v) |ch| if (!(std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, "-._~%", ch) != null)) return null;
    return v;
}

/// Signs `net`'s pages into Kagi with `tok`, the token of a Session
/// Link: kagi.com's own `kagi_session` cookie, for kagi.com alone as it
/// sets it, so it replaces the one kagi.com set, if any.
pub fn signIn(net: *c.WebKitNetworkSession, tok: []const u8) void {
    const z = gpa.dupeSentinel(u8, tok, 0) catch return;
    defer gpa.free(z);
    const ck = c.soup_cookie_new("kagi_session", z.ptr, "kagi.com", "/", c.SOUP_COOKIE_MAX_AGE_ONE_DAY * 365) orelse return;
    defer c.soup_cookie_free(ck);
    c.soup_cookie_set_secure(ck, 1);
    c.soup_cookie_set_http_only(ck, 1);
    c.soup_cookie_set_same_site_policy(ck, c.SOUP_SAME_SITE_POLICY_LAX);
    c.webkit_cookie_manager_add_cookie(c.webkit_network_session_get_cookie_manager(net), ck, null, null, null);
}

/// What Kagi does with a page, a link or the words selected.
pub const Action = enum { summarize, translate };

/// The address of Kagi's Summarizer or Translate for the page at `page`.
pub fn pageUri(a: std.mem.Allocator, action: Action, page: []const u8) ![:0]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, switch (action) {
        .summarize => "https://kagi.com/summarizer/index.html?url=",
        // Translate takes the page's address as its path.
        .translate => "https://translate.kagi.com/",
    });
    try url.percentEncode(a, &out, page, "");
    return out.toOwnedSliceSentinel(a, 0);
}

/// The address that searches for `text` at `search` (the engine's
/// prefix), or translates it with Kagi Translate.
pub fn textUri(a: std.mem.Allocator, search: ?[]const u8, text: []const u8) ![:0]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, search orelse "https://translate.kagi.com/?text=");
    try url.percentEncode(a, &out, std.mem.trim(u8, text, " \t\r\n"), "");
    return out.toOwnedSliceSentinel(a, 0);
}

/// The suggestions in `body`, an OpenSearch answer, in `a`.
pub fn parseSuggestions(a: std.mem.Allocator, body: []const u8) ![]const []const u8 {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
    if (v != .array or v.array.items.len < 2 or v.array.items[1] != .array) return error.NotSuggestions;
    var out: std.ArrayList([]const u8) = .empty;
    for (v.array.items[1].array.items) |s| if (s == .string) try out.append(a, s.string);
    return out.items;
}

/// Asks the search engine what to suggest for the words typed, one request at a
/// time: a newer one cancels the one before. Its own HTTP session sends
/// no cookies, so the suggestions know nothing of who asks.
pub const Suggester = struct {
    session: *c.SoupSession,
    /// The request in flight, cancelled by the next.
    cancel: ?*c.GCancellable = null,
    /// The words the suggestions are for, and the suggestions, in `arena`.
    query: []const u8 = "",
    list: []const []const u8 = &.{},
    arena: std.heap.ArenaAllocator = .init(gpa),
    /// Told when suggestions come.
    ctx: *anyopaque,
    changed: *const fn (ctx: *anyopaque) void,

    pub fn create(ctx: *anyopaque, changed: *const fn (*anyopaque) void) !*Suggester {
        const s = try gpa.create(Suggester);
        s.* = .{ .session = c.soup_session_new() orelse {
            gpa.destroy(s);
            return error.NoSession;
        }, .ctx = ctx, .changed = changed };
        return s;
    }

    const Request = struct { s: *Suggester, msg: *c.SoupMessage, cancel: *c.GCancellable, query: []u8 };

    /// Asks for what to suggest for `query`, at `prefix`.
    pub fn request(s: *Suggester, prefix: []const u8, query: []const u8) void {
        if (std.mem.eql(u8, query, s.query) and s.cancel == null) return;
        s.stop();
        var addr: std.ArrayList(u8) = .empty;
        defer addr.deinit(gpa);
        addr.appendSlice(gpa, prefix) catch return;
        url.percentEncode(gpa, &addr, query, "") catch return;
        addr.append(gpa, 0) catch return;
        const msg = c.soup_message_new("GET", addr.items.ptr) orelse return;
        const r = gpa.create(Request) catch return c.g_object_unref(msg);
        r.* = .{ .s = s, .msg = msg, .cancel = c.g_cancellable_new().?, .query = gpa.dupe(u8, query) catch {
            c.g_object_unref(msg);
            return gpa.destroy(r);
        } };
        s.cancel = r.cancel;
        c.soup_session_send_and_read_async(s.session, msg, c.G_PRIORITY_DEFAULT, r.cancel, @ptrCast(&onRead), r);
    }

    /// Cancels the request in flight, if any.
    fn stop(s: *Suggester) void {
        if (s.cancel) |cl| c.g_cancellable_cancel(cl);
        s.cancel = null;
    }

    /// Forgets the suggestions, as when the address list closes.
    pub fn clear(s: *Suggester) void {
        s.stop();
        _ = s.arena.reset(.retain_capacity);
        s.query = "";
        s.list = &.{};
    }

    fn onRead(source: ?*c.GObject, res: ?*c.GAsyncResult, r: *Request) callconv(.c) void {
        const s = r.s;
        defer {
            c.g_object_unref(r.msg);
            c.g_object_unref(r.cancel);
            gpa.free(r.query);
            gpa.destroy(r);
        }
        var err: ?*c.GError = null;
        const bytes = c.soup_session_send_and_read_finish(@ptrCast(source), res, &err);
        defer if (bytes) |b| c.g_bytes_unref(b);
        if (err) |x| c.g_error_free(x);
        // Cancelled: a newer request, or the list closed.
        if (c.g_cancellable_is_cancelled(r.cancel) != 0) return;
        s.cancel = null;
        const b = bytes orelse return;
        if (c.soup_message_get_status(r.msg) != 200) return;
        var len: usize = 0;
        const p: [*]const u8 = @ptrCast(c.g_bytes_get_data(b, &len) orelse return);
        _ = s.arena.reset(.retain_capacity);
        const ar = s.arena.allocator();
        s.query = ar.dupe(u8, r.query) catch "";
        s.list = parseSuggestions(ar, p[0..len]) catch &.{};
        s.changed(s.ctx);
    }
};

test token {
    try std.testing.expectEqualStrings("abc_1-2.x", token(" https://kagi.com/search?token=abc_1-2.x&q=%s\n").?);
    try std.testing.expectEqualStrings("abc", token("https://kagi.com/search?token=abc").?);
    try std.testing.expectEqualStrings("abc", token("kagi.com/search?q=x&token=abc#top").?);
    try std.testing.expectEqualStrings("RawToken", token("RawToken").?);
    // An address without a token, or one that would break the cookie.
    try std.testing.expect(token("https://kagi.com/search?q=x") == null);
    try std.testing.expect(token("https://kagi.com/search?token=&q=x") == null);
    try std.testing.expect(token("a;b") == null);
    try std.testing.expect(token("") == null);
}

test pageUri {
    const a = std.testing.allocator;
    const s = try pageUri(a, .summarize, "https://a.org/x?y=1&z=2");
    defer a.free(s);
    try std.testing.expectEqualStrings("https://kagi.com/summarizer/index.html?url=https%3A%2F%2Fa.org%2Fx%3Fy%3D1%26z%3D2", s);
    const t = try pageUri(a, .translate, "https://a.org/");
    defer a.free(t);
    try std.testing.expectEqualStrings("https://translate.kagi.com/https%3A%2F%2Fa.org%2F", t);
    const w = try textUri(a, null, " Guten Tag & mehr\n");
    defer a.free(w);
    try std.testing.expectEqualStrings("https://translate.kagi.com/?text=Guten+Tag+%26+mehr", w);
}

test parseSuggestions {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const got = try parseSuggestions(arena.allocator(), "[\"zig\",[\"zig language\",3,\"zig lang news\"]]");
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expectEqualStrings("zig lang news", got[1]);
    try std.testing.expectError(error.NotSuggestions, parseSuggestions(arena.allocator(), "{\"q\":1}"));
}
