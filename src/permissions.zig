//! What sites may do that needs the user's word: find where they are,
//! send notifications, use the camera, the microphone or the screen, and
//! read the clipboard. The answers the user had remembered are kept in a
//! file in the data directory, a line each: what for, "allow" or "block",
//! and the site's origin.

const std = @import("std");
const Allocator = std.mem.Allocator;
const history = @import("history.zig");

pub const Kind = enum {
    location,
    notifications,
    camera,
    microphone,
    screen,
    clipboard,

    /// As the site's menu lists it.
    pub fn title(k: Kind) []const u8 {
        return switch (k) {
            .location => "Location",
            .notifications => "Notifications",
            .camera => "Camera",
            .microphone => "Microphone",
            .screen => "Screen Sharing",
            .clipboard => "Clipboard",
        };
    }

    /// After "example.org wants to".
    pub fn wish(k: Kind) []const u8 {
        return switch (k) {
            .location => "know your location",
            .notifications => "send you notifications",
            .camera => "use your camera",
            .microphone => "use your microphone",
            .screen => "see your screen",
            .clipboard => "read the clipboard",
        };
    }

    /// The Permissions API's name for it.
    pub fn named(name: []const u8) ?Kind {
        const names = [_]struct { []const u8, Kind }{
            .{ "geolocation", .location },
            .{ "notifications", .notifications },
            .{ "push", .notifications },
            .{ "camera", .camera },
            .{ "microphone", .microphone },
            .{ "display-capture", .screen },
            .{ "clipboard-read", .clipboard },
        };
        for (names) |n| if (std.mem.eql(u8, n[0], name)) return n[1];
        return null;
    }
};

pub const Answer = enum { allow, block };

pub const Entry = struct { origin: []u8, kind: Kind, answer: Answer };

pub const Permissions = struct {
    gpa: Allocator,
    entries: std.ArrayList(Entry) = .empty,
    /// The file they are kept in, or null to keep them in memory only.
    path: ?[:0]const u8 = null,

    pub fn load(gpa: Allocator, path: ?[:0]const u8) Permissions {
        var p: Permissions = .{ .gpa = gpa, .path = path };
        const data = history.readFile(gpa, path orelse return p) orelse return p;
        defer gpa.free(data);
        p.parse(data);
        return p;
    }

    pub fn deinit(p: *Permissions) void {
        for (p.entries.items) |e| p.gpa.free(e.origin);
        p.entries.deinit(p.gpa);
    }

    fn parse(p: *Permissions, data: []const u8) void {
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            var f = std.mem.splitScalar(u8, line, '\t');
            const kind = std.meta.stringToEnum(Kind, f.next().?) orelse continue;
            const answer = std.meta.stringToEnum(Answer, f.next() orelse continue) orelse continue;
            const origin = f.rest();
            if (origin.len > 0) p.put(origin, kind, answer);
        }
    }

    fn find(p: *const Permissions, origin: []const u8, kind: Kind) ?usize {
        for (p.entries.items, 0..) |e, i| if (e.kind == kind and std.mem.eql(u8, e.origin, origin)) return i;
        return null;
    }

    /// What the user had remembered, or null to ask.
    pub fn get(p: *const Permissions, origin: []const u8, kind: Kind) ?Answer {
        return p.entries.items[p.find(origin, kind) orelse return null].answer;
    }

    /// Remembers `answer`, or with null forgets it, so the site asks again.
    pub fn set(p: *Permissions, origin: []const u8, kind: Kind, answer: ?Answer) void {
        if (answer) |a| p.put(origin, kind, a) else if (p.find(origin, kind)) |i| p.gpa.free(p.entries.orderedRemove(i).origin);
        p.save();
    }

    fn put(p: *Permissions, origin: []const u8, kind: Kind, answer: Answer) void {
        if (p.find(origin, kind)) |i| {
            p.entries.items[i].answer = answer;
            return;
        }
        const o = p.gpa.dupe(u8, origin) catch return;
        p.entries.append(p.gpa, .{ .origin = o, .kind = kind, .answer = answer }) catch p.gpa.free(o);
    }

    pub fn clear(p: *Permissions) void {
        for (p.entries.items) |e| p.gpa.free(e.origin);
        p.entries.clearRetainingCapacity();
        p.save();
    }

    fn save(p: *const Permissions) void {
        const path = p.path orelse return;
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(p.gpa);
        for (p.entries.items) |e| buf.print(p.gpa, "{t}\t{t}\t{s}\n", .{ e.kind, e.answer, e.origin }) catch return;
        history.writeFile(p.gpa, path, buf.items);
    }
};

test "answers are kept for one site and one use, and forgotten" {
    var p: Permissions = .{ .gpa = std.testing.allocator };
    defer p.deinit();
    p.parse("location\tallow\thttps://a.org\nlocation\tblock\thttps://a.org:8443\nnonsense\tallow\thttps://a.org\ncamera\tmaybe\thttps://a.org\nlocation\n\n");
    try std.testing.expectEqual(@as(usize, 2), p.entries.items.len);
    try std.testing.expectEqual(Answer.allow, p.get("https://a.org", .location).?);
    try std.testing.expectEqual(Answer.block, p.get("https://a.org:8443", .location).?);
    try std.testing.expect(p.get("http://a.org", .location) == null);
    try std.testing.expect(p.get("https://a.org", .camera) == null);
    p.set("https://a.org", .location, .block);
    try std.testing.expectEqual(Answer.block, p.get("https://a.org", .location).?);
    p.set("https://a.org", .location, null);
    try std.testing.expect(p.get("https://a.org", .location) == null);
    try std.testing.expectEqual(@as(usize, 1), p.entries.items.len);
}
