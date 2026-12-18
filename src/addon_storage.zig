//! One storage area of an add-on, storage.local or storage.sync: keys
//! and their values as JSON text, kept in a JSON file written after
//! each change.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const history = @import("history.zig");

pub const Area = struct {
    gpa: Allocator,
    /// Key to value, both owned, the value as JSON.
    map: std.StringArrayHashMapUnmanaged([]u8) = .empty,
    path: ?[:0]const u8 = null,

    pub fn load(gpa: Allocator, path: ?[:0]const u8) Area {
        var s: Area = .{ .gpa = gpa, .path = path };
        const p = path orelse return s;
        const data = history.readFile(gpa, p) orelse return s;
        defer gpa.free(data);
        s.read(data) catch {};
        return s;
    }

    fn read(s: *Area, data: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(s.gpa);
        defer arena.deinit();
        const root = try std.json.parseFromSliceLeaky(Value, arena.allocator(), data, .{});
        if (root != .object) return;
        var it = root.object.iterator();
        while (it.next()) |e| try s.put(e.key_ptr.*, e.value_ptr.*);
    }

    pub fn deinit(s: *Area) void {
        var it = s.map.iterator();
        while (it.next()) |e| {
            s.gpa.free(e.key_ptr.*);
            s.gpa.free(e.value_ptr.*);
        }
        s.map.deinit(s.gpa);
        if (s.path) |p| s.gpa.free(p);
    }

    fn put(s: *Area, key: []const u8, v: Value) !void {
        const text = try std.json.Stringify.valueAlloc(s.gpa, v, .{});
        errdefer s.gpa.free(text);
        const gop = try s.map.getOrPut(s.gpa, key);
        if (gop.found_existing) {
            s.gpa.free(gop.value_ptr.*);
        } else {
            gop.key_ptr.* = s.gpa.dupe(u8, key) catch |e| {
                s.map.orderedRemoveAt(gop.index);
                return e;
            };
        }
        gop.value_ptr.* = text;
    }

    /// storage.get's answer for `keys`: null for everything, a key, a
    /// list of keys, or an object of keys and the values to give when
    /// they are not stored. Writes a JSON object to `w`.
    pub fn get(s: *const Area, keys: Value, w: *std.Io.Writer) !void {
        try w.writeByte('{');
        var first = true;
        switch (keys) {
            .null => {
                var it = s.map.iterator();
                while (it.next()) |e| try field(w, &first, e.key_ptr.*, e.value_ptr.*);
            },
            .string => |k| if (s.map.get(k)) |v| try field(w, &first, k, v),
            .array => |list| for (list.items) |k| {
                if (k != .string) return error.BadArgument;
                if (s.map.get(k.string)) |v| try field(w, &first, k.string, v);
            },
            .object => |defaults| {
                var it = defaults.iterator();
                while (it.next()) |e| {
                    if (s.map.get(e.key_ptr.*)) |v| {
                        try field(w, &first, e.key_ptr.*, v);
                    } else {
                        if (!first) try w.writeByte(',');
                        first = false;
                        try std.json.Stringify.encodeJsonString(e.key_ptr.*, .{}, w);
                        try w.writeByte(':');
                        try std.json.Stringify.value(e.value_ptr.*, .{}, w);
                    }
                }
            },
            else => return error.BadArgument,
        }
        try w.writeByte('}');
    }

    /// Stores each member of `items`, an object, writing storage.onChanged's
    /// changes to `changes` as a JSON object.
    pub fn set(s: *Area, items: Value, changes: *std.Io.Writer) !void {
        if (items != .object) return error.BadArgument;
        try changes.writeByte('{');
        var first = true;
        var it = items.object.iterator();
        while (it.next()) |e| {
            const old = if (s.map.get(e.key_ptr.*)) |o| try s.gpa.dupe(u8, o) else null;
            defer if (old) |o| s.gpa.free(o);
            try s.put(e.key_ptr.*, e.value_ptr.*);
            if (!first) try changes.writeByte(',');
            first = false;
            try std.json.Stringify.encodeJsonString(e.key_ptr.*, .{}, changes);
            try changes.writeAll(":{");
            if (old) |o| try changes.print("\"oldValue\":{s},", .{o});
            try changes.print("\"newValue\":{s}}}", .{s.map.get(e.key_ptr.*).?});
        }
        try changes.writeByte('}');
        s.save();
    }

    /// Removes `keys`, a key or a list of them, or every key when null.
    pub fn remove(s: *Area, keys: Value, changes: *std.Io.Writer) !void {
        try changes.writeByte('{');
        var first = true;
        switch (keys) {
            .null => while (s.map.count() > 0) try s.drop(s.map.keys()[0], &first, changes),
            .string => |k| try s.drop(k, &first, changes),
            .array => |list| for (list.items) |k| {
                if (k == .string) try s.drop(k.string, &first, changes);
            },
            else => return error.BadArgument,
        }
        try changes.writeByte('}');
        s.save();
    }

    fn drop(s: *Area, key: []const u8, first: *bool, changes: *std.Io.Writer) !void {
        const i = s.map.getIndex(key) orelse return;
        const k = s.map.keys()[i];
        const v = s.map.values()[i];
        defer {
            s.map.orderedRemoveAt(i);
            s.gpa.free(k);
            s.gpa.free(v);
        }
        if (!first.*) try changes.writeByte(',');
        first.* = false;
        try std.json.Stringify.encodeJsonString(k, .{}, changes);
        try changes.print(":{{\"oldValue\":{s}}}", .{v});
    }

    /// The bytes `keys` (as for `get`) take: their names and JSON.
    pub fn bytesInUse(s: *const Area, keys: Value) usize {
        var n: usize = 0;
        var it = s.map.iterator();
        while (it.next()) |e| {
            const counted = switch (keys) {
                .null => true,
                .string => |k| std.mem.eql(u8, k, e.key_ptr.*),
                .array => |list| for (list.items) |k| {
                    if (k == .string and std.mem.eql(u8, k.string, e.key_ptr.*)) break true;
                } else false,
                else => false,
            };
            if (counted) n += e.key_ptr.len + e.value_ptr.len;
        }
        return n;
    }

    fn save(s: *const Area) void {
        const p = s.path orelse return;
        var out: std.Io.Writer.Allocating = .init(s.gpa);
        defer out.deinit();
        const w = &out.writer;
        var first = true;
        w.writeByte('{') catch return;
        var it = s.map.iterator();
        while (it.next()) |e| field(w, &first, e.key_ptr.*, e.value_ptr.*) catch return;
        w.writeByte('}') catch return;
        history.writeFile(s.gpa, p, out.written());
    }
};

fn field(w: *std.Io.Writer, first: *bool, k: []const u8, json: []const u8) !void {
    if (!first.*) try w.writeByte(',');
    first.* = false;
    try std.json.Stringify.encodeJsonString(k, .{}, w);
    try w.writeByte(':');
    try w.writeAll(json);
}

const t = std.testing;

fn parse(a: Allocator, s: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, a, s, .{});
}

test "get forms, set, remove and changes" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Area = .{ .gpa = t.allocator };
    defer s.deinit();
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();

    try s.set(try parse(a, "{\"a\":1,\"b\":{\"x\":[true,null]},\"c\":\"s\"}"), &out.writer);
    try t.expectEqualStrings("{\"a\":{\"newValue\":1},\"b\":{\"newValue\":{\"x\":[true,null]}},\"c\":{\"newValue\":\"s\"}}", out.written());
    out.clearRetainingCapacity();
    try s.set(try parse(a, "{\"a\":2}"), &out.writer);
    try t.expectEqualStrings("{\"a\":{\"oldValue\":1,\"newValue\":2}}", out.written());

    out.clearRetainingCapacity();
    try s.get(.null, &out.writer);
    try t.expectEqualStrings("{\"a\":2,\"b\":{\"x\":[true,null]},\"c\":\"s\"}", out.written());
    out.clearRetainingCapacity();
    try s.get(try parse(a, "\"c\""), &out.writer);
    try t.expectEqualStrings("{\"c\":\"s\"}", out.written());
    out.clearRetainingCapacity();
    try s.get(try parse(a, "[\"a\",\"zz\"]"), &out.writer);
    try t.expectEqualStrings("{\"a\":2}", out.written());
    // Defaults for keys not stored; stored values win.
    out.clearRetainingCapacity();
    try s.get(try parse(a, "{\"a\":0,\"zz\":[1]}"), &out.writer);
    try t.expectEqualStrings("{\"a\":2,\"zz\":[1]}", out.written());
    try t.expectError(error.BadArgument, s.get(try parse(a, "5"), &out.writer));

    try t.expectEqual(@as(usize, 2), s.bytesInUse(try parse(a, "\"a\"")));
    out.clearRetainingCapacity();
    try s.remove(try parse(a, "[\"a\",\"nope\"]"), &out.writer);
    try t.expectEqualStrings("{\"a\":{\"oldValue\":2}}", out.written());
    out.clearRetainingCapacity();
    try s.remove(.null, &out.writer);
    try t.expectEqualStrings("{\"b\":{\"oldValue\":{\"x\":[true,null]}},\"c\":{\"oldValue\":\"s\"}}", out.written());
    try t.expectEqual(@as(usize, 0), s.map.count());
}

test "a saved area is read back" {
    var s: Area = .{ .gpa = t.allocator };
    defer s.deinit();
    try s.read("{\"k\":{\"n\":1.5},\"e\":\"\\u00e9\"}");
    try t.expectEqualStrings("{\"n\":1.5}", s.map.get("k").?);
    try t.expectEqualStrings("\"é\"", s.map.get("e").?);
}
