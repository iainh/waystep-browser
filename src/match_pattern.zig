//! Match patterns, which say which pages an add-on's content scripts
//! run on and which hosts it may reach, as MDN's "Match patterns" page
//! describes them: `<all_urls>`, or `scheme://host/path`, where the
//! scheme `*` means http or https, a host `*.example.com` also matches
//! example.com itself, a host `*` matches any host, the path is a glob
//! over the path and query, and ports are ignored. Also the globs that
//! list an add-on's web-accessible resources.

const std = @import("std");

pub const Scheme = enum { http_or_https, http, https, ws, wss, ftp, data, file };

pub const Pattern = struct {
    all_urls: bool = false,
    scheme: Scheme = .http_or_https,
    /// Empty with `any_host`, and for file: URLs.
    host: []const u8 = "",
    any_host: bool = false,
    /// `*.host`: the host and any name under it.
    subdomains: bool = false,
    /// A glob from the leading slash.
    path: []const u8 = "/*",

    /// Parses `s`, keeping slices of it.
    pub fn parse(s: []const u8) error{InvalidPattern}!Pattern {
        if (std.mem.eql(u8, s, "<all_urls>")) return .{ .all_urls = true };
        const sep = std.mem.indexOf(u8, s, "://") orelse return error.InvalidPattern;
        const scheme_s = s[0..sep];
        const scheme: Scheme = if (std.mem.eql(u8, scheme_s, "*"))
            .http_or_https
        else
            std.meta.stringToEnum(Scheme, scheme_s) orelse return error.InvalidPattern;
        if (scheme == .http_or_https and !std.mem.eql(u8, scheme_s, "*")) return error.InvalidPattern;
        const rest = s[sep + 3 ..];
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return error.InvalidPattern;
        var p: Pattern = .{ .scheme = scheme, .path = rest[slash..] };
        const host = rest[0..slash];
        if (scheme == .file) {
            // file:///path has no host.
            if (host.len > 0) return error.InvalidPattern;
            return p;
        }
        if (host.len == 0) return error.InvalidPattern;
        if (std.mem.eql(u8, host, "*")) {
            p.any_host = true;
        } else if (std.mem.startsWith(u8, host, "*.")) {
            p.subdomains = true;
            p.host = host[2..];
        } else p.host = host;
        // A wildcard anywhere else in the host is not allowed, nor a port.
        if (std.mem.indexOfScalar(u8, p.host, '*') != null) return error.InvalidPattern;
        if (std.mem.indexOfScalar(u8, p.host, ':') != null and p.host[0] != '[') return error.InvalidPattern;
        return p;
    }

    /// Whether the URL `u` matches.
    pub fn matches(p: Pattern, u: []const u8) bool {
        const parts = Url.split(u) orelse return false;
        if (p.all_urls) return std.meta.stringToEnum(Scheme, parts.scheme) != null and !std.mem.eql(u8, parts.scheme, "http_or_https");
        switch (p.scheme) {
            .http_or_https => if (!std.ascii.eqlIgnoreCase(parts.scheme, "http") and !std.ascii.eqlIgnoreCase(parts.scheme, "https")) return false,
            else => if (!std.ascii.eqlIgnoreCase(parts.scheme, @tagName(p.scheme))) return false,
        }
        if (p.scheme != .file and p.scheme != .data and !p.hostMatches(parts.host)) return false;
        return glob(p.path, parts.path);
    }

    /// Whether the pattern covers host `h` (lowercase, without its port).
    pub fn hostMatches(p: Pattern, h: []const u8) bool {
        if (p.all_urls) return true;
        if (p.any_host) return h.len > 0;
        if (std.ascii.eqlIgnoreCase(h, p.host)) return true;
        if (!p.subdomains or h.len <= p.host.len) return false;
        return h[h.len - p.host.len - 1] == '.' and std.ascii.eqlIgnoreCase(h[h.len - p.host.len ..], p.host);
    }

    /// Whether every URL `p` matches, `h` matches too. A path with stars
    /// counts as within `h` when `h`'s glob takes it as written.
    pub fn within(p: Pattern, h: Pattern) bool {
        if (h.all_urls) return true;
        if (p.all_urls) return false;
        if (p.scheme != h.scheme and !(h.scheme == .http_or_https and (p.scheme == .http or p.scheme == .https))) return false;
        if (p.scheme != .file and p.scheme != .data and !h.any_host) {
            if (p.any_host or (p.subdomains and !h.subdomains) or !h.hostMatches(p.host)) return false;
        }
        return glob(h.path, p.path);
    }

    /// The pattern as WebKit's user scripts and CORS allowlists take it,
    /// which have no `<all_urls>` and read a `*` scheme loosely: one or
    /// more strings, written to `out`.
    pub fn webkitForms(p: Pattern, a: std.mem.Allocator, out: *std.ArrayList([:0]const u8)) !void {
        if (p.all_urls) {
            for ([_][:0]const u8{ "http://*/*", "https://*/*", "file:///*" }) |s| try out.append(a, try a.dupeSentinel(u8, s, 0));
            return;
        }
        const host = if (p.any_host) "*" else p.host;
        const pre = if (p.subdomains) "*." else "";
        const schemes: []const []const u8 = switch (p.scheme) {
            .http_or_https => &.{ "http", "https" },
            else => &.{@tagName(p.scheme)},
        };
        for (schemes) |s| try out.append(a, try std.fmt.allocPrintSentinel(a, "{s}://{s}{s}{s}", .{ s, pre, host, p.path }, 0));
    }
};

/// The parts of a URL that matching looks at.
pub const Url = struct {
    scheme: []const u8,
    /// Without user info or port.
    host: []const u8,
    /// The path and query, without the fragment; "/" when empty.
    path: []const u8,

    pub fn split(u: []const u8) ?Url {
        const colon = std.mem.indexOfScalar(u8, u, ':') orelse return null;
        const scheme = u[0..colon];
        if (scheme.len == 0) return null;
        var rest = u[colon + 1 ..];
        if (std.mem.indexOfScalar(u8, rest, '#')) |h| rest = rest[0..h];
        if (!std.mem.startsWith(u8, rest, "//")) return .{ .scheme = scheme, .host = "", .path = rest };
        rest = rest[2..];
        const end = std.mem.indexOfAny(u8, rest, "/?") orelse rest.len;
        var host = rest[0..end];
        if (std.mem.lastIndexOfScalar(u8, host, '@')) |at| host = host[at + 1 ..];
        if (host.len > 0 and host[0] == '[') {
            if (std.mem.indexOfScalar(u8, host, ']')) |b| host = host[0 .. b + 1];
        } else if (std.mem.lastIndexOfScalar(u8, host, ':')) |p| host = host[0..p];
        const path = rest[end..];
        return .{ .scheme = scheme, .host = host, .path = if (path.len == 0 or path[0] == '?') "/" else path };
    }
};

/// Whether `s` matches `pattern`, where `*` matches any run of
/// characters, slashes too, and everything else matches itself.
pub fn glob(pattern: []const u8, s: []const u8) bool {
    var p: usize = 0;
    var i: usize = 0;
    // Where to go back to after the last star: its place in the
    // pattern, and how much of `s` it took.
    var star: ?usize = null;
    var star_i: usize = 0;
    while (i < s.len) {
        if (p < pattern.len and pattern[p] == '*') {
            star = p;
            star_i = i;
            p += 1;
        } else if (p < pattern.len and pattern[p] == s[i]) {
            p += 1;
            i += 1;
        } else if (star) |st| {
            p = st + 1;
            star_i += 1;
            i = star_i;
        } else return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

/// Whether the add-on file `path` (from its root, with or without a
/// leading slash) is listed in `resources`, a web_accessible_resources
/// list of globs.
pub fn accessible(resources: []const []const u8, path: []const u8) bool {
    const p = std.mem.trimStart(u8, path, "/");
    for (resources) |r| if (glob(std.mem.trimStart(u8, r, "/"), p)) return true;
    return false;
}

const t = std.testing;

fn m(pattern: []const u8, u: []const u8) !bool {
    return (try Pattern.parse(pattern)).matches(u);
}

test "scheme * is http and https only" {
    try t.expect(try m("*://*/*", "http://a.org/"));
    try t.expect(try m("*://*/*", "https://a.org/x?y"));
    try t.expect(!try m("*://*/*", "ftp://a.org/"));
    try t.expect(!try m("*://*/*", "file:///etc/passwd"));
    try t.expect(!try m("*://*/*", "ws://a.org/"));
    try t.expect(!try m("https://*/*", "http://a.org/"));
}

test "*. matches the bare domain and names under it, not look-alikes" {
    try t.expect(try m("*://*.mozilla.org/*", "https://mozilla.org/"));
    try t.expect(try m("*://*.mozilla.org/*", "https://a.b.mozilla.org/x"));
    try t.expect(!try m("*://*.mozilla.org/*", "https://notmozilla.org/"));
    try t.expect(!try m("*://*.mozilla.org/*", "https://mozilla.org.evil.com/"));
    try t.expect(!try m("*://mozilla.org/*", "https://a.mozilla.org/"));
    // Ports and user info are not part of the host.
    try t.expect(try m("*://mozilla.org/*", "https://user:pw@mozilla.org:8443/"));
    try t.expect(try m("https://MOZILLA.org/*", "https://mozilla.org/"));
}

test "paths are globs over the path and query" {
    try t.expect(try m("https://a.org/a/*/c", "https://a.org/a/b/x/c"));
    try t.expect(!try m("https://a.org/a/*/c", "https://a.org/a/b/c/d"));
    try t.expect(try m("https://a.org/*?q=1", "https://a.org/x?q=1"));
    try t.expect(!try m("https://a.org/x", "https://a.org/x?q=1"));
    try t.expect(try m("https://a.org/", "https://a.org"));
    try t.expect(try m("https://a.org/x", "https://a.org/x#frag"));
}

test "file URLs and <all_urls>" {
    try t.expect(try m("file:///home/*", "file:///home/me/a.html"));
    try t.expect(!try m("file:///home/*", "file:///etc/a"));
    try t.expect(try m("<all_urls>", "file:///etc/a"));
    try t.expect(try m("<all_urls>", "https://a.org/"));
    try t.expect(!try m("<all_urls>", "about:blank"));
    try t.expect(!try m("<all_urls>", "waystep-extension://abc/x.html"));
}

test "bad patterns are refused" {
    for ([_][]const u8{ "https://a.org", "https://*a.org/", "https://a.*.org/", "file://host/x", "chrome://a/", "http://a.org:80/", "https:///x", "*" }) |s| {
        try t.expectError(error.InvalidPattern, Pattern.parse(s));
    }
}

fn in(p: []const u8, h: []const u8) !bool {
    return (try Pattern.parse(p)).within(try Pattern.parse(h));
}

test "within: a pattern lies inside another only when all it matches does" {
    try t.expect(try in("https://a.org/*", "<all_urls>"));
    try t.expect(!try in("<all_urls>", "*://*/*"));
    try t.expect(try in("https://a.org/x", "*://*/*"));
    try t.expect(!try in("ftp://a.org/*", "*://*/*"));
    try t.expect(!try in("*://a.org/*", "https://a.org/*"));
    try t.expect(try in("https://b.a.org/*", "https://*.a.org/*"));
    try t.expect(try in("https://*.b.a.org/*", "https://*.a.org/*"));
    try t.expect(!try in("https://*.a.org/*", "https://a.org/*"));
    try t.expect(!try in("https://*/*", "https://*.a.org/*"));
    try t.expect(!try in("https://notb.org/*", "https://*.b.org/*"));
    try t.expect(try in("https://a.org/x/*", "https://a.org/*"));
    try t.expect(!try in("https://a.org/*", "https://a.org/x/*"));
}

test "WebKit forms" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var out: std.ArrayList([:0]const u8) = .empty;
    try (try Pattern.parse("*://*.a.org/x*")).webkitForms(arena.allocator(), &out);
    try t.expectEqual(@as(usize, 2), out.items.len);
    try t.expectEqualStrings("http://*.a.org/x*", out.items[0]);
    try t.expectEqualStrings("https://*.a.org/x*", out.items[1]);
}

test glob {
    try t.expect(glob("*", ""));
    try t.expect(glob("a*b*c", "aXXbYYc"));
    try t.expect(!glob("a*b*c", "aXXbYY"));
    try t.expect(glob("*.png", "dir/x.png"));
    try t.expect(glob("**x", "abx"));
}

test accessible {
    const war = [_][]const u8{ "images/*.png", "/inline/menu.html", "fonts/*" };
    try t.expect(accessible(&war, "/images/a.png"));
    try t.expect(accessible(&war, "images/sub/a.png"));
    try t.expect(accessible(&war, "inline/menu.html"));
    try t.expect(!accessible(&war, "inline/menu.js"));
    try t.expect(!accessible(&war, "background.html"));
}
