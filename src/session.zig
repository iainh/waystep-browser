//! The tabs open when the browser quit, kept in a file in the data
//! directory so the next start without addresses opens them again: the
//! index of the tab shown on the first line, then one address a line.

const std = @import("std");
const Allocator = std.mem.Allocator;
const history = @import("history.zig");

pub const Session = struct {
    /// Owned by the caller, with each of its addresses.
    uris: [][:0]u8,
    current: usize,

    pub fn deinit(s: Session, gpa: Allocator) void {
        for (s.uris) |u| gpa.free(u);
        gpa.free(s.uris);
    }
};

/// The session kept in `path`, or null when there is none.
pub fn load(gpa: Allocator, path: [:0]const u8) ?Session {
    const data = history.readFile(gpa, path) orelse return null;
    defer gpa.free(data);
    return parse(gpa, data) catch null;
}

fn parse(gpa: Allocator, data: []const u8) Allocator.Error!?Session {
    var lines = std.mem.splitScalar(u8, data, '\n');
    const current = std.fmt.parseInt(usize, lines.next() orelse return null, 10) catch return null;
    var uris: std.ArrayList([:0]u8) = .empty;
    errdefer {
        for (uris.items) |u| gpa.free(u);
        uris.deinit(gpa);
    }
    while (lines.next()) |l| if (l.len > 0) try uris.append(gpa, try gpa.dupeSentinel(u8, l, 0));
    if (uris.items.len == 0) {
        uris.deinit(gpa);
        return null;
    }
    return .{ .current = @min(current, uris.items.len - 1), .uris = try uris.toOwnedSlice(gpa) };
}

/// Keeps `uris`, tab `current` shown, in `path`; none clears it.
pub fn save(gpa: Allocator, path: [:0]const u8, uris: []const []const u8, current: usize) void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    buf.print(gpa, "{d}\n", .{current}) catch return;
    for (uris) |u| buf.print(gpa, "{s}\n", .{u}) catch return;
    history.writeFile(gpa, path, buf.items);
}

test parse {
    const gpa = std.testing.allocator;
    const s = (try parse(gpa, "1\nhttps://a.org/\n\nhttps://b.org/\n")).?;
    defer s.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), s.uris.len);
    try std.testing.expectEqualStrings("https://b.org/", s.uris[1]);
    try std.testing.expectEqual(@as(usize, 1), s.current);
    // A shown tab past the end is the last; no tabs is no session.
    const t = (try parse(gpa, "7\nhttps://a.org/\n")).?;
    defer t.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), t.current);
    try std.testing.expectEqual(@as(?Session, null), try parse(gpa, "0\n"));
    try std.testing.expectEqual(@as(?Session, null), try parse(gpa, "x\nhttps://a.org/\n"));
}
