//! Bookmarks and their folders, kept in a file in the data directory
//! beside the history, in order: a bookmark a line, its URI and title
//! separated by a tab; a folder a line of its name, then what is in it.
//! A line starts with two tabs for each folder it is in, and a folder's
//! with one more.

const std = @import("std");
const Allocator = std.mem.Allocator;
const history = @import("history.zig");

pub const Bookmark = struct {
    uri: []u8,
    title: []u8,
    /// A folder named `title`, holding the entries after it that are
    /// deeper; its `uri` is empty.
    folder: bool = false,
    /// How many folders it is in: 0 on the bar.
    depth: usize = 0,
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
            var tabs: usize = 0;
            while (tabs < line.len and line[tabs] == '\t') tabs += 1;
            const rest = line[tabs..];
            // No deeper than the folder above allows.
            const depth = @min(tabs / 2, b.deepest(b.items.items.len));
            if (tabs % 2 == 1) {
                if (rest.len > 0) b.insert(b.items.items.len, "", rest, true, depth) catch break;
                continue;
            }
            var f = std.mem.splitScalar(u8, rest, '\t');
            const uri = f.next() orelse continue;
            if (uri.len == 0 or b.find(uri) != null) continue;
            b.insert(b.items.items.len, uri, f.rest(), false, depth) catch break;
        }
    }

    pub fn deinit(b: *Bookmarks) void {
        for (b.items.items) |e| {
            b.gpa.free(e.uri);
            b.gpa.free(e.title);
        }
        b.items.deinit(b.gpa);
    }

    /// The bookmark of `uri`, never a folder.
    pub fn find(b: *const Bookmarks, uri: []const u8) ?usize {
        for (b.items.items, 0..) |e, i| if (!e.folder and std.mem.eql(u8, e.uri, uri)) return i;
        return null;
    }

    /// Past entry `i` and, when it is a folder, all it holds: the next
    /// entry beside it, or one less deep.
    pub fn end(b: *const Bookmarks, i: usize) usize {
        const items = b.items.items;
        var j = i + 1;
        if (items[i].folder) while (j < items.len and items[j].depth > items[i].depth) {
            j += 1;
        };
        return j;
    }

    /// The folder entry `i` is in.
    pub fn folderOf(b: *const Bookmarks, i: usize) ?usize {
        const d = b.items.items[i].depth;
        if (d == 0) return null;
        var j = i;
        while (j > 0) {
            j -= 1;
            if (b.items.items[j].depth < d) return j;
        }
        return null;
    }

    /// The deepest an entry at `at` can be: in the folder before it, or
    /// as deep as the entry before it.
    fn deepest(b: *const Bookmarks, at: usize) usize {
        if (at == 0) return 0;
        const e = b.items.items[at - 1];
        return e.depth + @intFromBool(e.folder);
    }

    /// `title`, made fit for the file: tabs and line breaks would break
    /// its lines.
    fn fitted(gpa: Allocator, title: []const u8) Allocator.Error![]u8 {
        const t = try gpa.dupe(u8, title);
        for (t) |*ch| if (ch.* == '\t' or ch.* == '\n' or ch.* == '\r') {
            ch.* = ' ';
        };
        return t;
    }

    fn insert(b: *Bookmarks, at: usize, uri: []const u8, title: []const u8, folder: bool, depth: usize) Allocator.Error!void {
        const u = try b.gpa.dupe(u8, uri);
        errdefer b.gpa.free(u);
        const t = try fitted(b.gpa, title);
        errdefer b.gpa.free(t);
        try b.items.insert(b.gpa, at, .{ .uri = u, .title = t, .folder = folder, .depth = depth });
    }

    /// Bookmarks `uri` as `title`, at the end of the bar, or removes its
    /// bookmark; returns whether it is bookmarked now.
    pub fn toggle(b: *Bookmarks, uri: []const u8, title: []const u8) bool {
        if (b.find(uri)) |i| {
            b.remove(i);
            return false;
        }
        b.insert(b.items.items.len, uri, title, false, 0) catch return false;
        b.save();
        return true;
    }

    /// A folder named `name` at the end of the bar; returns where.
    pub fn addFolder(b: *Bookmarks, name: []const u8) error{ OutOfMemory, Empty }!usize {
        if (name.len == 0) return error.Empty;
        try b.insert(b.items.items.len, "", name, true, 0);
        b.save();
        return b.items.items.len - 1;
    }

    /// Removes entry `i`. What a folder holds stays, a level up, where it
    /// was.
    pub fn remove(b: *Bookmarks, i: usize) void {
        for (b.items.items[i + 1 .. b.end(i)]) |*e| e.depth -= 1;
        const e = b.items.orderedRemove(i);
        b.gpa.free(e.uri);
        b.gpa.free(e.title);
        b.save();
    }

    /// Gives bookmark `i` a new address and title, or folder `i` a new
    /// name. An address another bookmark has already is refused.
    pub fn update(b: *Bookmarks, i: usize, uri: []const u8, title: []const u8) error{ OutOfMemory, Duplicate, Empty }!void {
        const e = &b.items.items[i];
        if (e.folder) {
            if (title.len == 0) return error.Empty;
        } else {
            if (uri.len == 0) return error.Empty;
            if (b.find(uri)) |j| if (j != i) return error.Duplicate;
        }
        const u = try b.gpa.dupe(u8, if (e.folder) "" else uri);
        errdefer b.gpa.free(u);
        const t = try fitted(b.gpa, title);
        b.gpa.free(e.uri);
        b.gpa.free(e.title);
        e.uri = u;
        e.title = t;
        b.save();
    }

    /// Moves entry `from`, with all a folder holds, to before entry `to`
    /// (the end when `to` is their count), `depth` folders deep, the
    /// others keeping their order. It goes only into the folder before
    /// it, or beside the entry before it, and takes in nothing after it;
    /// a folder never goes into itself. Other moves do nothing.
    pub fn moveTo(b: *Bookmarks, from: usize, to: usize, depth: usize) void {
        const items = b.items.items;
        const stop = b.end(from);
        if (to > items.len or (to > from and to < stop)) return;
        // The entries either side of it once moved.
        const before: ?usize = if (to == stop) (if (from > 0) from - 1 else null) else if (to > 0) to - 1 else null;
        const after = if (to == from) stop else to;
        const most = if (before) |p| items[p].depth + @intFromBool(items[p].folder) else 0;
        if (depth > most) return;
        if (after < items.len and items[after].depth > depth) return;
        const old = items[from].depth;
        for (items[from..stop]) |*e| e.depth = e.depth - old + depth;
        if (to < from) {
            std.mem.rotate(Bookmark, items[to..stop], from - to);
        } else if (to > stop) {
            std.mem.rotate(Bookmark, items[from..to], stop - from);
        }
        b.save();
    }

    /// Puts entry `i` last in folder `f`, or, when null, on the bar after
    /// the folder on the bar it is in. A folder never goes into itself.
    pub fn setFolder(b: *Bookmarks, i: usize, f: ?usize) void {
        if (b.folderOf(i) == f) return;
        if (f) |to| {
            if (to >= i and to < b.end(i)) return;
            return b.moveTo(i, b.end(to), b.items.items[to].depth + 1);
        }
        var top = i;
        while (b.folderOf(top)) |up| top = up;
        b.moveTo(i, b.end(top), 0);
    }

    fn write(b: *const Bookmarks, buf: *std.ArrayList(u8)) Allocator.Error!void {
        for (b.items.items) |e| {
            try buf.appendNTimes(b.gpa, '\t', 2 * e.depth + @intFromBool(e.folder));
            if (e.folder) {
                try buf.print(b.gpa, "{s}\n", .{e.title});
            } else {
                try buf.print(b.gpa, "{s}\t{s}\n", .{ e.uri, e.title });
            }
        }
    }

    fn save(b: *const Bookmarks) void {
        const p = b.path orelse return;
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(b.gpa);
        b.write(&buf) catch return;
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
    b.moveTo(0, 3, 0);
    try std.testing.expectEqualStrings("https://b.org/", b.items.items[0].uri);
    try std.testing.expectEqualStrings("https://z.org/", b.items.items[2].uri);
    b.moveTo(2, 1, 0);
    try std.testing.expectEqualStrings("https://z.org/", b.items.items[1].uri);
    try std.testing.expectEqualStrings("https://c.org/", b.items.items[2].uri);
    b.moveTo(2, 4, 0);
    try std.testing.expectEqualStrings("https://c.org/", b.items.items[2].uri);
    b.remove(0);
    try std.testing.expectEqual(@as(usize, 2), b.items.items.len);
    try std.testing.expectEqualStrings("https://z.org/", b.items.items[0].uri);
}

/// The entries of `b` as the file has them.
fn expectFile(b: *const Bookmarks, want: []const u8) !void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(b.gpa);
    try b.write(&buf);
    try std.testing.expectEqualStrings(want, buf.items);
}

test "folders keep the bookmarks indented under them, and are never found" {
    const gpa = std.testing.allocator;
    var b: Bookmarks = .{ .gpa = gpa };
    defer b.deinit();
    // A bookmark indented with no folder above goes on the bar.
    b.parse("\t\thttps://lost.org/\tL\n\tNews\n\t\thttps://a.org/\tA\n\t\thttps://b.org/\tB\nhttps://c.org/\tC\n\tEmpty\n");
    try expectFile(&b, "https://lost.org/\tL\n\tNews\n\t\thttps://a.org/\tA\n\t\thttps://b.org/\tB\nhttps://c.org/\tC\n\tEmpty\n");
    try std.testing.expectEqual(@as(usize, 4), b.end(1));
    try std.testing.expectEqual(@as(usize, 6), b.end(5));
    try std.testing.expectEqual(@as(?usize, 1), b.folderOf(3));
    try std.testing.expectEqual(@as(?usize, null), b.folderOf(4));
    try std.testing.expectEqual(@as(?usize, null), b.find(""));
    try std.testing.expectError(error.Empty, b.update(1, "", ""));
    try b.update(1, "https://ignored.org/", "Read");
    try std.testing.expectEqualStrings("", b.items.items[1].uri);
    try std.testing.expectError(error.Empty, b.addFolder(""));
    try std.testing.expectEqual(@as(usize, 6), try b.addFolder("Work"));
}

test "bookmarks move into and out of folders, and folders move whole" {
    const gpa = std.testing.allocator;
    var b: Bookmarks = .{ .gpa = gpa };
    defer b.deinit();
    b.parse("https://x.org/\tX\n\tF\n\t\thttps://a.org/\tA\n\t\thttps://b.org/\tB\nhttps://c.org/\tC\n\tG\n");
    // C, after F's bookmarks, goes last in G, then last in F.
    b.setFolder(4, 5);
    try expectFile(&b, "https://x.org/\tX\n\tF\n\t\thttps://a.org/\tA\n\t\thttps://b.org/\tB\n\tG\n\t\thttps://c.org/\tC\n");
    b.setFolder(5, 1);
    try expectFile(&b, "https://x.org/\tX\n\tF\n\t\thttps://a.org/\tA\n\t\thttps://b.org/\tB\n\t\thttps://c.org/\tC\n\tG\n");
    // A, out of F, goes on the bar after it; X, before F, into it.
    b.setFolder(2, null);
    try expectFile(&b, "https://x.org/\tX\n\tF\n\t\thttps://b.org/\tB\n\t\thttps://c.org/\tC\nhttps://a.org/\tA\n\tG\n");
    b.setFolder(0, 1);
    try expectFile(&b, "\tF\n\t\thttps://b.org/\tB\n\t\thttps://c.org/\tC\n\t\thttps://x.org/\tX\nhttps://a.org/\tA\n\tG\n");
    // F moves with its bookmarks, past A and to the end.
    b.moveTo(0, 5, 0);
    try expectFile(&b, "https://a.org/\tA\n\tF\n\t\thttps://b.org/\tB\n\t\thttps://c.org/\tC\n\t\thttps://x.org/\tX\n\tG\n");
    b.moveTo(1, 6, 0);
    try expectFile(&b, "https://a.org/\tA\n\tG\n\tF\n\t\thttps://b.org/\tB\n\t\thttps://c.org/\tC\n\t\thttps://x.org/\tX\n");
    // Refused: a folder inside itself, a bookmark on the bar between a
    // folder's bookmarks, into what is not a folder, or into nothing.
    b.moveTo(2, 4, 0);
    b.moveTo(0, 4, 0);
    b.moveTo(4, 1, 1);
    b.moveTo(0, 0, 1);
    b.setFolder(2, 2);
    try expectFile(&b, "https://a.org/\tA\n\tG\n\tF\n\t\thttps://b.org/\tB\n\t\thttps://c.org/\tC\n\t\thttps://x.org/\tX\n");
    // Deleting F leaves its bookmarks on the bar.
    b.remove(2);
    try expectFile(&b, "https://a.org/\tA\n\tG\nhttps://b.org/\tB\nhttps://c.org/\tC\nhttps://x.org/\tX\n");
}

test "folders go into folders, with all they hold, and out again" {
    const gpa = std.testing.allocator;
    var b: Bookmarks = .{ .gpa = gpa };
    defer b.deinit();
    // Too deep a line is kept as deep as the folder above allows.
    b.parse("\tF\n\t\thttps://a.org/\tA\n\tG\n\t\t\tH\n\t\t\t\t\t\thttps://h.org/\tH1\n\t\thttps://g.org/\tG1\n");
    try expectFile(&b, "\tF\n\t\thttps://a.org/\tA\n\tG\n\t\t\tH\n\t\t\t\thttps://h.org/\tH1\n\t\thttps://g.org/\tG1\n");
    try std.testing.expectEqual(@as(usize, 6), b.end(2));
    try std.testing.expectEqual(@as(usize, 5), b.end(3));
    try std.testing.expectEqual(@as(?usize, 3), b.folderOf(4));
    try std.testing.expectEqual(@as(?usize, 2), b.folderOf(5));
    // G, holding H, goes last in F, everything a level deeper.
    b.setFolder(2, 0);
    try expectFile(&b, "\tF\n\t\thttps://a.org/\tA\n\t\t\tG\n\t\t\t\t\tH\n\t\t\t\t\t\thttps://h.org/\tH1\n\t\t\t\thttps://g.org/\tG1\n");
    // Not into itself or what it holds.
    b.setFolder(2, 3);
    b.setFolder(0, 2);
    // H1 goes straight to the bar, after F.
    b.setFolder(4, null);
    try expectFile(&b, "\tF\n\t\thttps://a.org/\tA\n\t\t\tG\n\t\t\t\t\tH\n\t\t\t\thttps://g.org/\tG1\nhttps://h.org/\tH1\n");
    // Deleting G lifts H and G1 into F.
    b.remove(2);
    try expectFile(&b, "\tF\n\t\thttps://a.org/\tA\n\t\t\tH\n\t\thttps://g.org/\tG1\nhttps://h.org/\tH1\n");
}
