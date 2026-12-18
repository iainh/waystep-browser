//! Bookmarks, kept in a file in the data directory beside the history:
//! one line a page, its URI and title separated by a tab, in the order
//! they were added.

const std = @import("std");
const Allocator = std.mem.Allocator;
const history = @import("history.zig");

pub const Bookmark = struct {
    uri: []u8,
    title: []u8,
};

pub const Bookmarks = struct {
    gpa: Allocator,
    items: std.ArrayList(Bookmark) = .empty,
    /// The file they are kept in, or null to keep them in memory only.
    path: ?[:0]const u8 = null,

    /// The bookmarks kept in `path`, none when it cannot be read.
    pub fn load(gpa: Allocator, path: ?[:0]const u8) Bookmarks {
        var b: Bookmarks = .{ .gpa = gpa, .path = path };
        const p = path orelse return b;
        const data = history.readFile(gpa, p) orelse return b;
        defer gpa.free(data);
        b.parse(data);
        return b;
    }

    fn parse(b: *Bookmarks, data: []const u8) void {
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            var f = std.mem.splitScalar(u8, line, '\t');
            const uri = f.next() orelse continue;
            if (uri.len == 0 or b.find(uri) != null) continue;
            b.add(uri, f.rest()) catch break;
        }
    }

    pub fn deinit(b: *Bookmarks) void {
        for (b.items.items) |e| {
            b.gpa.free(e.uri);
            b.gpa.free(e.title);
        }
        b.items.deinit(b.gpa);
    }

    pub fn find(b: *const Bookmarks, uri: []const u8) ?usize {
        for (b.items.items, 0..) |e, i| if (std.mem.eql(u8, e.uri, uri)) return i;
        return null;
    }

    fn add(b: *Bookmarks, uri: []const u8, title: []const u8) Allocator.Error!void {
        const u = try b.gpa.dupe(u8, uri);
        errdefer b.gpa.free(u);
        const t = try b.gpa.dupe(u8, title);
        errdefer b.gpa.free(t);
        // Tabs and line breaks would break the file's lines.
        for (t) |*ch| if (ch.* == '\t' or ch.* == '\n' or ch.* == '\r') {
            ch.* = ' ';
        };
        try b.items.append(b.gpa, .{ .uri = u, .title = t });
    }

    /// Bookmarks `uri` as `title`, or removes its bookmark; returns
    /// whether it is bookmarked now.
    pub fn toggle(b: *Bookmarks, uri: []const u8, title: []const u8) bool {
        if (b.find(uri)) |i| {
            const e = b.items.orderedRemove(i);
            b.gpa.free(e.uri);
            b.gpa.free(e.title);
            b.save();
            return false;
        }
        b.add(uri, title) catch return false;
        b.save();
        return true;
    }

    /// Removes bookmark `i`.
    pub fn remove(b: *Bookmarks, i: usize) void {
        const e = b.items.orderedRemove(i);
        b.gpa.free(e.uri);
        b.gpa.free(e.title);
        b.save();
    }

    /// Gives bookmark `i` a new address and title. An address another
    /// bookmark has already is refused.
    pub fn update(b: *Bookmarks, i: usize, uri: []const u8, title: []const u8) error{ OutOfMemory, Duplicate, Empty }!void {
        if (uri.len == 0) return error.Empty;
        if (b.find(uri)) |j| if (j != i) return error.Duplicate;
        try b.add(uri, title);
        const e = b.items.pop().?;
        const old = b.items.items[i];
        b.items.items[i] = e;
        b.gpa.free(old.uri);
        b.gpa.free(old.title);
        b.save();
    }

    /// Moves bookmark `from` to `to`, the others keeping their order.
    pub fn move(b: *Bookmarks, from: usize, to: usize) void {
        if (from == to or to >= b.items.items.len) return;
        const e = b.items.orderedRemove(from);
        b.items.insertAssumeCapacity(to, e);
        b.save();
    }

    fn save(b: *const Bookmarks) void {
        const p = b.path orelse return;
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(b.gpa);
        for (b.items.items) |e| buf.print(b.gpa, "{s}\t{s}\n", .{ e.uri, e.title }) catch return;
        history.writeFile(b.gpa, p, buf.items);
    }
};

test "bookmarks are read in order, once each, and toggle off and on" {
    const gpa = std.testing.allocator;
    var b: Bookmarks = .{ .gpa = gpa };
    defer b.deinit();
    b.parse("https://a.org/\tA\tpage\n\nhttps://b.org/\t\nhttps://a.org/\tDuplicate\nnot-a-line-with-tab\n");
    try std.testing.expectEqual(@as(usize, 3), b.items.items.len);
    // A tab after the first is part of the title, made a space.
    try std.testing.expectEqualStrings("A page", b.items.items[0].title);
    try std.testing.expectEqualStrings("", b.items.items[1].title);
    try std.testing.expectEqualStrings("not-a-line-with-tab", b.items.items[2].uri);
    try std.testing.expect(!b.toggle("https://a.org/", "A"));
    try std.testing.expectEqual(@as(?usize, null), b.find("https://a.org/"));
    // Added at the end, its title made fit for the file.
    try std.testing.expect(b.toggle("https://a.org/", "Two\tparts\n"));
    try std.testing.expectEqual(@as(?usize, 2), b.find("https://a.org/"));
    try std.testing.expectEqualStrings("Two parts ", b.items.items[2].title);
}

test "bookmarks are edited, moved and removed in place" {
    const gpa = std.testing.allocator;
    var b: Bookmarks = .{ .gpa = gpa };
    defer b.deinit();
    b.parse("https://a.org/\tA\nhttps://b.org/\tB\nhttps://c.org/\tC\n");
    // Another bookmark's address is refused; its own is kept.
    try std.testing.expectError(error.Duplicate, b.update(0, "https://c.org/", "X"));
    try std.testing.expectError(error.Empty, b.update(0, "", "X"));
    try b.update(1, "https://b.org/", "Bee\tline");
    try b.update(0, "https://z.org/", "Zed");
    try std.testing.expectEqualStrings("https://z.org/", b.items.items[0].uri);
    try std.testing.expectEqualStrings("Bee line", b.items.items[1].title);
    // Moved from the front to the back, then one step back.
    b.move(0, 2);
    try std.testing.expectEqualStrings("https://b.org/", b.items.items[0].uri);
    try std.testing.expectEqualStrings("https://z.org/", b.items.items[2].uri);
    b.move(2, 1);
    try std.testing.expectEqualStrings("https://z.org/", b.items.items[1].uri);
    try std.testing.expectEqualStrings("https://c.org/", b.items.items[2].uri);
    b.move(2, 3);
    try std.testing.expectEqualStrings("https://c.org/", b.items.items[2].uri);
    b.remove(0);
    try std.testing.expectEqual(@as(usize, 2), b.items.items.len);
    try std.testing.expectEqualStrings("https://z.org/", b.items.items[0].uri);
}
