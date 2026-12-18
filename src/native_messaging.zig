//! Native messaging, as MDN's "Native messaging" page describes it for
//! Linux: an add-on talks to a program, its host, found by a manifest
//! `<name>.json` in ~/.mozilla/native-messaging-hosts/, then
//! /usr/lib/mozilla/... and /usr/lib64/mozilla/..., which names the
//! program and the add-ons allowed to start it. The browser starts it
//! with the manifest's path and the add-on's id, and each message either
//! way is a 32-bit length in native byte order and that much UTF-8 JSON.
//! The pipes are read and written from the GLib main loop.

const std = @import("std");
const c = @import("c");
const Allocator = std.mem.Allocator;
const history = @import("history.zig");

const gpa = std.heap.c_allocator;

/// The largest message taken from a host, as Firefox allows.
const max_from_host = 1024 * 1024;

pub const Found = struct {
    /// The program, and the manifest that named it; both owned.
    program: [:0]u8,
    manifest: [:0]u8,

    pub fn deinit(f: Found, a: Allocator) void {
        a.free(f.program);
        a.free(f.manifest);
    }
};

/// Whether `name` is a valid host name: letters, digits, `_` and `.`,
/// not starting or ending with a dot nor with two together.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name[0] == '.' or name[name.len - 1] == '.') return false;
    if (std.mem.indexOf(u8, name, "..") != null) return false;
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '.') return false;
    return true;
}

/// The host `name` that add-on `addon_id` may start, looked for in
/// `dirs` in order.
pub fn findIn(a: Allocator, dirs: []const []const u8, name: []const u8, addon_id: []const u8) !Found {
    if (!validName(name)) return error.InvalidName;
    for (dirs) |dir| {
        const path = try std.fmt.allocPrintSentinel(a, "{s}/{s}.json", .{ dir, name }, 0);
        const data = history.readFile(a, path) orelse {
            a.free(path);
            continue;
        };
        defer a.free(data);
        errdefer a.free(path);
        const program = try check(a, data, name, addon_id, dir);
        return .{ .program = program, .manifest = path };
    }
    return error.NotFound;
}

/// The host's program from its manifest `data`, found in `dir`, when it
/// is a stdio host named `name` that lets `addon_id` start it.
fn check(a: Allocator, data: []const u8, name: []const u8, addon_id: []const u8, dir: []const u8) ![:0]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), data, .{}) catch return error.BadManifest;
    if (root != .object) return error.BadManifest;
    const o = root.object;
    const n = o.get("name") orelse return error.BadManifest;
    if (n != .string or !std.mem.eql(u8, n.string, name)) return error.BadManifest;
    const ty = o.get("type") orelse return error.BadManifest;
    if (ty != .string or !std.mem.eql(u8, ty.string, "stdio")) return error.BadManifest;
    const p = o.get("path") orelse return error.BadManifest;
    if (p != .string or p.string.len == 0) return error.BadManifest;
    const allowed = o.get("allowed_extensions") orelse return error.NotAllowed;
    if (allowed != .array) return error.NotAllowed;
    for (allowed.array.items) |x| {
        if (x == .string and std.mem.eql(u8, x.string, addon_id)) {
            // A relative path is from the manifest's directory.
            if (p.string[0] == '/') return a.dupeSentinel(u8, p.string, 0);
            return std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dir, p.string }, 0);
        }
    }
    return error.NotAllowed;
}

/// Finds host `name` in the user's and the system's directories.
pub fn find(a: Allocator, home: ?[]const u8, name: []const u8, addon_id: []const u8) !Found {
    var user_buf: [std.fs.max_path_bytes]u8 = undefined;
    const user = if (home) |h| std.fmt.bufPrint(&user_buf, "{s}/.mozilla/native-messaging-hosts", .{h}) catch null else null;
    var dirs: [3][]const u8 = undefined;
    var n: usize = 0;
    if (user) |u| {
        dirs[n] = u;
        n += 1;
    }
    dirs[n] = "/usr/lib/mozilla/native-messaging-hosts";
    dirs[n + 1] = "/usr/lib64/mozilla/native-messaging-hosts";
    return findIn(a, dirs[0 .. n + 2], name, addon_id);
}

/// `json` framed for a host: its length, then itself.
pub fn frame(a: Allocator, json: []const u8) ![]u8 {
    const out = try a.alloc(u8, 4 + json.len);
    std.mem.writeInt(u32, out[0..4], @intCast(json.len), @import("builtin").cpu.arch.endian());
    @memcpy(out[4..], json);
    return out;
}

/// The next whole message at the start of `buf`, and how many bytes it
/// took, or null when more must be read first.
pub fn nextMessage(buf: []const u8) error{TooLong}!?struct { msg: []const u8, used: usize } {
    if (buf.len < 4) return null;
    const len = std.mem.readInt(u32, buf[0..4], @import("builtin").cpu.arch.endian());
    if (len > max_from_host) return error.TooLong;
    if (buf.len < 4 + len) return null;
    return .{ .msg = buf[4 .. 4 + len], .used = 4 + len };
}

/// A running host.
pub const Host = struct {
    proc: *c.GSubprocess,
    stdin: *c.GOutputStream,
    stdout: *c.GInputStream,
    cancel: *c.GCancellable,
    incoming: std.ArrayList(u8) = .empty,
    /// Frames waiting to be written, the first being written.
    outgoing: std.ArrayList([]u8) = .empty,
    writing: bool = false,
    /// The async operations under way, and the owner's: freed at none.
    refs: u32 = 1,
    done: bool = false,
    ctx: *anyopaque,
    on_message: *const fn (ctx: *anyopaque, json: []const u8) void,
    /// The host ended, or broke the protocol; told once.
    on_exit: *const fn (ctx: *anyopaque, why: ?[]const u8) void,

    /// Starts `found.program` for add-on `addon_id`, in its directory.
    pub fn start(found: Found, addon_id: []const u8, ctx: *anyopaque, on_message: *const fn (*anyopaque, []const u8) void, on_exit: *const fn (*anyopaque, ?[]const u8) void) !*Host {
        const id = try gpa.dupeSentinel(u8, addon_id, 0);
        defer gpa.free(id);
        var argv = [_:null]?[*:0]const u8{ found.program.ptr, found.manifest.ptr, id.ptr };
        const launcher = c.g_subprocess_launcher_new(c.G_SUBPROCESS_FLAGS_STDIN_PIPE | c.G_SUBPROCESS_FLAGS_STDOUT_PIPE) orelse return error.NoLauncher;
        defer c.g_object_unref(launcher);
        if (std.fs.path.dirname(found.program)) |d| {
            const dz = try gpa.dupeSentinel(u8, d, 0);
            defer gpa.free(dz);
            c.g_subprocess_launcher_set_cwd(launcher, dz.ptr);
        }
        var err: ?*c.GError = null;
        const proc = c.g_subprocess_launcher_spawnv(launcher, @ptrCast(&argv), &err) orelse {
            if (err) |e| {
                std.log.warn("starting native messaging host {s}: {s}", .{ found.program, std.mem.span(e.message) });
                c.g_error_free(e);
            }
            return error.SpawnFailed;
        };
        const h = try gpa.create(Host);
        h.* = .{
            .proc = proc,
            .stdin = c.g_subprocess_get_stdin_pipe(proc).?,
            .stdout = c.g_subprocess_get_stdout_pipe(proc).?,
            .cancel = c.g_cancellable_new().?,
            .ctx = ctx,
            .on_message = on_message,
            .on_exit = on_exit,
        };
        h.read();
        return h;
    }

    /// Sends `json` to the host.
    pub fn send(h: *Host, json: []const u8) !void {
        if (h.done) return error.Closed;
        try h.outgoing.append(gpa, try frame(gpa, json));
        h.flush();
    }

    /// Stops the host, without telling the owner, and lets it go.
    pub fn stop(h: *Host) void {
        h.done = true;
        c.g_cancellable_cancel(h.cancel);
        _ = c.g_output_stream_close(h.stdin, null, null);
        c.g_subprocess_send_signal(h.proc, c.SIGTERM);
        h.unref();
    }

    fn unref(h: *Host) void {
        h.refs -= 1;
        if (h.refs > 0) return;
        h.incoming.deinit(gpa);
        for (h.outgoing.items) |b| gpa.free(b);
        h.outgoing.deinit(gpa);
        c.g_object_unref(h.cancel);
        c.g_object_unref(h.proc);
        gpa.destroy(h);
    }

    fn finish(h: *Host, why: ?[]const u8) void {
        if (h.done) return;
        h.done = true;
        h.on_exit(h.ctx, why);
    }

    fn read(h: *Host) void {
        h.refs += 1;
        c.g_input_stream_read_bytes_async(h.stdout, 65536, c.G_PRIORITY_DEFAULT, h.cancel, &onRead, h);
    }

    fn onRead(src: ?*c.GObject, res: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
        const h: *Host = @ptrCast(@alignCast(data));
        defer h.unref();
        const bytes = c.g_input_stream_read_bytes_finish(@ptrCast(src), res, null) orelse return h.finish(null);
        defer c.g_bytes_unref(bytes);
        if (h.done) return;
        var len: usize = 0;
        const p: ?[*]const u8 = @ptrCast(c.g_bytes_get_data(bytes, &len));
        if (len == 0) return h.finish(null);
        h.incoming.appendSlice(gpa, p.?[0..len]) catch return h.finish("out of memory");
        while (true) {
            const m = (nextMessage(h.incoming.items) catch return h.finish("the native host sent a message that is too long")) orelse break;
            h.on_message(h.ctx, m.msg);
            if (h.done) return;
            h.incoming.replaceRangeAssumeCapacity(0, m.used, &.{});
        }
        h.read();
    }

    fn flush(h: *Host) void {
        if (h.writing or h.outgoing.items.len == 0 or h.done) return;
        h.writing = true;
        h.refs += 1;
        const b = h.outgoing.items[0];
        c.g_output_stream_write_all_async(h.stdin, b.ptr, b.len, c.G_PRIORITY_DEFAULT, h.cancel, &onWritten, h);
    }

    fn onWritten(src: ?*c.GObject, res: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
        const h: *Host = @ptrCast(@alignCast(data));
        defer h.unref();
        h.writing = false;
        const ok = c.g_output_stream_write_all_finish(@ptrCast(src), res, null, null) != 0;
        gpa.free(h.outgoing.orderedRemove(0));
        if (!ok) return h.finish(null);
        h.flush();
    }
};

const t = std.testing;

test "framing" {
    const f = try frame(t.allocator, "{\"a\":1}");
    defer t.allocator.free(f);
    try t.expectEqual(@as(usize, 11), f.len);
    var two: [22]u8 = undefined;
    @memcpy(two[0..11], f);
    @memcpy(two[11..], f);
    const m1 = (try nextMessage(&two)).?;
    try t.expectEqualStrings("{\"a\":1}", m1.msg);
    try t.expectEqual(@as(usize, 11), m1.used);
    try t.expect((try nextMessage(two[11..20])) == null);
    try t.expect((try nextMessage(two[0..3])) == null);
    var big: [4]u8 = undefined;
    std.mem.writeInt(u32, &big, max_from_host + 1, @import("builtin").cpu.arch.endian());
    try t.expectError(error.TooLong, nextMessage(&big));
}

test "host manifests" {
    try t.expect(validName("com.1password.1password") and validName("ping_pong"));
    try t.expect(!validName("../x") and !validName("a/b") and !validName(".a") and !validName(""));
    const m =
        \\{"name":"ping_pong","description":"x","path":"/opt/pp.py","type":"stdio","allowed_extensions":["ping_pong@example.org"]}
    ;
    const p = try check(t.allocator, m, "ping_pong", "ping_pong@example.org", "/d");
    defer t.allocator.free(p);
    try t.expectEqualStrings("/opt/pp.py", p);
    try t.expectError(error.NotAllowed, check(t.allocator, m, "ping_pong", "other@example.org", "/d"));
    try t.expectError(error.BadManifest, check(t.allocator, m, "other", "ping_pong@example.org", "/d"));
    const rel = try check(t.allocator, "{\"name\":\"n\",\"path\":\"h.py\",\"type\":\"stdio\",\"allowed_extensions\":[\"a\"]}", "n", "a", "/d");
    defer t.allocator.free(rel);
    try t.expectEqualStrings("/d/h.py", rel);
    try t.expectError(error.BadManifest, check(t.allocator, "{\"name\":\"n\",\"path\":\"h\",\"type\":\"pipe\",\"allowed_extensions\":[\"a\"]}", "n", "a", "/d"));
    try t.expectError(error.InvalidName, findIn(t.allocator, &.{"/nonexistent"}, "../etc/passwd", "a"));
    try t.expectError(error.NotFound, findIn(t.allocator, &.{"/nonexistent"}, "n", "a"));
}
