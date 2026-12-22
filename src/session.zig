//! The tabs open in the browser, kept in a file in the data directory as
//! they change, so the next start opens them again even after a crash:
//! the index of the tab shown on the first line, then a line a tab, with
//! its address, whether it is pinned ("pinned" or nothing), its title and
//! WebKit's state for it (the pages behind and ahead of it, how far it
//! was scrolled and what was typed in it) in base64, separated by tabs. A
//! file from before those were kept has the addresses alone.

const std = @import("std");
const Allocator = std.mem.Allocator;
const history = @import("history.zig");

pub const Tab = struct {
    uri: [:0]const u8,
    pinned: bool = false,
    title: []const u8 = "",
    /// As WebKit serialized it, or empty.
    state: []const u8 = "",
};

pub const Session = struct {
    tabs: []Tab,
    current: usize,
    /// What the tabs' strings are in.
    arena: std.heap.ArenaAllocator,

    pub fn deinit(s: *Session) void {
        s.arena.deinit();
    }
};

/// The session kept in `path`, or null when there is none.
pub fn load(gpa: Allocator, path: [:0]const u8) ?Session {
    const data = history.readFile(gpa, path) orelse return null;
    defer gpa.free(data);
    return parse(gpa, data) catch null;
}

const base64 = std.base64.standard;

fn parse(gpa: Allocator, data: []const u8) Allocator.Error!?Session {
    var lines = std.mem.splitScalar(u8, data, '\n');
    const current = std.fmt.parseInt(usize, lines.first(), 10) catch return null;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var tabs: std.ArrayList(Tab) = .empty;
    while (lines.next()) |l| {
        var f = std.mem.splitScalar(u8, l, '\t');
        const uri = f.first();
        if (uri.len == 0) continue;
        var t: Tab = .{ .uri = try a.dupeSentinel(u8, uri, 0) };
        if (f.next()) |p| t.pinned = std.mem.eql(u8, p, "pinned");
        if (f.next()) |title| t.title = try a.dupe(u8, title);
        // A state that does not decode leaves the tab its address.
        if (f.next()) |b| if (base64.Decoder.calcSizeForSlice(b)) |n| {
            const state = try a.alloc(u8, n);
            if (base64.Decoder.decode(state, b)) t.state = state else |_| {}
        } else |_| {};
        try tabs.append(a, t);
    }
    if (tabs.items.len == 0) {
        arena.deinit();
        return null;
    }
    return .{ .current = @min(current, tabs.items.len - 1), .tabs = tabs.items, .arena = arena };
}

/// The file's contents for `tabs`, tab `current` shown; the caller frees
/// them.
pub fn write(gpa: Allocator, tabs: []const Tab, current: usize) Allocator.Error![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    try buf.print(gpa, "{d}\n", .{current});
    for (tabs) |t| {
        try buf.print(gpa, "{s}\t{s}\t", .{ t.uri, if (t.pinned) "pinned" else "" });
        // What separates fields and lines would break them.
        for (t.title) |ch| try buf.append(gpa, if (ch == '\t' or ch == '\n' or ch == '\r') ' ' else ch);
        try buf.append(gpa, '\t');
        const out = try buf.addManyAsSlice(gpa, base64.Encoder.calcSize(t.state.len));
        _ = base64.Encoder.encode(out, t.state);
        try buf.append(gpa, '\n');
    }
    return buf.toOwnedSlice(gpa);
}

test "tabs are read back as they were written" {
    const gpa = std.testing.allocator;
    const tabs = [_]Tab{
        .{ .uri = "https://a.org/", .pinned = true, .title = "One\ttwo\nthree", .state = "\x00\xff\n\t" },
        .{ .uri = "https://b.org/" },
    };
    const data = try write(gpa, &tabs, 1);
    defer gpa.free(data);
    var s = (try parse(gpa, data)).?;
    defer s.deinit();
    try std.testing.expectEqual(@as(usize, 1), s.current);
    try std.testing.expectEqual(@as(usize, 2), s.tabs.len);
    try std.testing.expect(s.tabs[0].pinned and !s.tabs[1].pinned);
    try std.testing.expectEqualStrings("One two three", s.tabs[0].title);
    try std.testing.expectEqualStrings("\x00\xff\n\t", s.tabs[0].state);
    try std.testing.expectEqualStrings("https://b.org/", s.tabs[1].uri);
}

test "older and damaged files" {
    const gpa = std.testing.allocator;
    // Addresses alone, as kept before.
    var s = (try parse(gpa, "1\nhttps://a.org/\n\nhttps://b.org/\n")).?;
    defer s.deinit();
    try std.testing.expectEqual(@as(usize, 2), s.tabs.len);
    try std.testing.expectEqualStrings("https://b.org/", s.tabs[1].uri);
    try std.testing.expectEqual(@as(usize, 1), s.current);
    // A shown tab past the end is the last; a state cut short is none.
    var t = (try parse(gpa, "7\nhttps://a.org/\t\tA\tAAA\n")).?;
    defer t.deinit();
    try std.testing.expectEqual(@as(usize, 0), t.current);
    try std.testing.expectEqualStrings("A", t.tabs[0].title);
    try std.testing.expectEqualStrings("", t.tabs[0].state);
    // No tabs is no session.
    try std.testing.expect(try parse(gpa, "0\n") == null);
    try std.testing.expect(try parse(gpa, "x\nhttps://a.org/\n") == null);
}
