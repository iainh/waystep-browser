//! What the address field's text means: a URL as typed, a host to open,
//! a file path, or words to search the web for.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Words typed in the address field are searched for here unless the
/// settings choose another engine.
pub const search_prefix = "https://duckduckgo.com/?q=";

/// The URI to load for `text`, or null for blank text. `home` expands a
/// leading "~/"; words are searched for at `search`, the query appended.
///
///   "https://a.org/x", "about:blank"  as typed
///   "a.org/x"                          https://a.org/x
///   "localhost:8080", "10.0.0.1"       http://localhost:8080, http://10.0.0.1
///   "/tmp/a b.html", "~/x.html"        file:///tmp/a%20b.html, file://HOME/x.html
///   "zig docs", "zig"                  a search for the words
pub fn fromEntry(gpa: Allocator, text: []const u8, home: ?[]const u8, search: []const u8) Allocator.Error!?[:0]u8 {
    const t = std.mem.trim(u8, text, " \t\r\n");
    if (t.len == 0) return null;
    if (hasScheme(t)) return try gpa.dupeSentinel(u8, t, 0);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    if (t[0] == '/' or (home != null and std.mem.startsWith(u8, t, "~/"))) {
        try out.appendSlice(gpa, "file://");
        if (t[0] == '~') {
            try percentEncode(gpa, &out, home.?, "/");
            try percentEncode(gpa, &out, t[1..], "/");
        } else try percentEncode(gpa, &out, t, "/");
    } else if (std.mem.indexOfAny(u8, t, " \t") == null and looksLikeHost(hostOf(t))) {
        try out.appendSlice(gpa, if (isLocal(hostOf(t))) "http://" else "https://");
        try out.appendSlice(gpa, t);
    } else {
        try out.appendSlice(gpa, search);
        try percentEncode(gpa, &out, t, "");
    }
    return try out.toOwnedSliceSentinel(gpa, 0);
}

/// "scheme://..." or a scheme whose URIs have no "//".
fn hasScheme(t: []const u8) bool {
    const colon = std.mem.indexOfScalar(u8, t, ':') orelse return false;
    const scheme = t[0..colon];
    if (scheme.len == 0 or !std.ascii.isAlphabetic(scheme[0])) return false;
    for (scheme) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '+' or ch == '-' or ch == '.')) return false;
    if (std.mem.startsWith(u8, t[colon..], "://")) return true;
    for ([_][]const u8{ "about", "data", "mailto", "javascript", "view-source" }) |s| {
        if (std.ascii.eqlIgnoreCase(scheme, s)) return true;
    }
    return false;
}

/// The host and port of a URL typed without its scheme.
fn hostOf(t: []const u8) []const u8 {
    return t[0 .. std.mem.indexOfAny(u8, t, "/?#") orelse t.len];
}

/// `h` (with any port) without its port.
fn withoutPort(h: []const u8) []const u8 {
    if (h.len > 0 and h[0] == '[') return h[0 .. (std.mem.indexOfScalar(u8, h, ']') orelse h.len - 1) + 1];
    return h[0 .. std.mem.lastIndexOfScalar(u8, h, ':') orelse h.len];
}

fn looksLikeHost(h: []const u8) bool {
    const name = withoutPort(h);
    if (name.len == 0) return false;
    if (name[0] == '[' or std.ascii.eqlIgnoreCase(name, "localhost")) return true;
    // A dotted name, not ending in a dot: "a.org", "10.0.0.1".
    const dot = std.mem.indexOfScalar(u8, name, '.') orelse return false;
    return dot > 0 and name[name.len - 1] != '.';
}

/// Local names and addresses, which seldom serve HTTPS.
fn isLocal(h: []const u8) bool {
    const name = withoutPort(h);
    if (name[0] == '[' or std.ascii.eqlIgnoreCase(name, "localhost")) return true;
    for (name) |ch| if (!(std.ascii.isDigit(ch) or ch == '.')) return false;
    return true;
}

/// Appends `s`, escaping all but unreserved characters and `keep`; a
/// space is "+" in a query (`keep` empty) and "%20" in a path.
pub fn percentEncode(gpa: Allocator, out: *std.ArrayList(u8), s: []const u8, keep: []const u8) Allocator.Error!void {
    for (s) |ch| {
        if (std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, "-._~", ch) != null or std.mem.indexOfScalar(u8, keep, ch) != null) {
            try out.append(gpa, ch);
        } else if (ch == ' ' and keep.len == 0) {
            try out.append(gpa, '+');
        } else {
            try out.print(gpa, "%{X:0>2}", .{ch});
        }
    }
}

fn expectEntry(want: ?[]const u8, text: []const u8) !void {
    const got = try fromEntry(std.testing.allocator, text, "/home/me", search_prefix);
    defer if (got) |g| std.testing.allocator.free(g);
    if (want) |w| {
        try std.testing.expect(got != null);
        try std.testing.expectEqualStrings(w, got.?);
    } else try std.testing.expect(got == null);
}

test fromEntry {
    try expectEntry(null, "  \t");
    try expectEntry("https://a.org/x?y#z", "https://a.org/x?y#z");
    try expectEntry("about:blank", "about:blank");
    try expectEntry("https://a.org/x", " a.org/x ");
    try expectEntry("https://www.example.com", "www.example.com");
    // A port is not a scheme.
    try expectEntry("http://localhost:8080/app", "localhost:8080/app");
    try expectEntry("http://10.0.0.1", "10.0.0.1");
    try expectEntry("http://[::1]:3000", "[::1]:3000");
    try expectEntry("file:///tmp/a%20b%23.html", "/tmp/a b#.html");
    try expectEntry("file:///home/me/x.html", "~/x.html");
    try expectEntry(search_prefix ++ "zig", "zig");
    try expectEntry(search_prefix ++ "zig+docs%3F", "zig docs?");
    // Words with a dot are still words when they have a space.
    try expectEntry(search_prefix ++ "what+is+a.org", "what is a.org");
    // A trailing dot is a sentence, not a host.
    try expectEntry(search_prefix ++ "hello.", "hello.");
}
