//! Downloads: files go to the XDG download directory (~/Downloads when
//! it is unset), named as the server suggests, numbered when a file of
//! that name exists. A bar along the foot of the window lists them with
//! their progress; a click opens one that finished, and its close box
//! cancels one still going, else takes it off the bar.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Id = ui.Id;
const Rect = ui.Rect;
const client = toolkit.client;

const gpa = std.heap.c_allocator;

/// The widest an entry on the bar grows.
const entry_max_w = 240;

pub const Download = struct {
    list: *Downloads,
    dl: *c.WebKitDownload,
    /// Where it goes, once decided.
    path: ?[:0]u8 = null,
    state: enum { running, done, failed, cancelled } = .running,

    /// The file's name, as the bar shows it.
    fn name(d: *const Download) []const u8 {
        const p = d.path orelse return "Starting…";
        return std.fs.path.basename(p);
    }

    fn deinit(d: *Download) void {
        _ = c.g_signal_handlers_disconnect_matched(d.dl, c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, d);
        c.g_object_unref(d.dl);
        if (d.path) |p| gpa.free(p);
        gpa.destroy(d);
    }
};

pub const Downloads = struct {
    win: *client.Surface,
    items: std.ArrayList(*Download) = .empty,

    /// Starts listing `dl`, which WebKit began.
    pub fn add(list: *Downloads, dl: *c.WebKitDownload) void {
        const d = gpa.create(Download) catch return;
        d.* = .{ .list = list, .dl = @ptrCast(@alignCast(c.g_object_ref(dl))) };
        list.items.insert(gpa, 0, d) catch {
            d.deinit();
            return;
        };
        connect(dl, "decide-destination", &onDecideDestination, d);
        connect(dl, "received-data", &onReceivedData, d);
        connect(dl, "failed", &onFailed, d);
        connect(dl, "finished", &onFinished, d);
        list.win.redraw();
    }

    /// The bar's height, or 0 when it lists none.
    pub fn height(list: *const Downloads, u: *const ui.Context) i32 {
        if (list.items.items.len == 0) return 0;
        return 2 * u.theme.metrics.line_height + 14;
    }

    /// Lays out and handles the bar in `r`.
    pub fn bar(list: *Downloads, u: *ui.Context, r: Rect) void {
        const pal = &u.theme.palette;
        const f = u.theme.fonts.normal;
        const lh = u.theme.metrics.line_height;
        u.fill(r, pal.gray);
        u.fill(.{ .x = r.x, .y = r.y, .w = r.w, .h = 1 }, pal.outline);
        var action: union(enum) { none, open: *Download, close: *Download } = .none;
        var x = r.x + 4;
        for (list.items.items, 0..) |d, i| {
            const er: Rect = .{ .x = x, .y = r.y + 4, .w = entry_max_w, .h = r.h - 7 };
            if (er.x >= r.x + r.w) break;
            const close_r: Rect = .{ .x = er.x + er.w - 20, .y = er.y + 4, .w = 16, .h = 16 };
            if (u.pressIn(Id.of("dl-close", i), close_r) != null) {} else _ = u.pressIn(Id.of("dl", i), er);
            if (u.released(Id.of("dl-close", i)) and close_r.contains(u.pointer)) action = .{ .close = d };
            if (u.released(Id.of("dl", i)) and er.contains(u.pointer) and d.state == .done) action = .{ .open = d };
            if (u.painting()) {
                const cv = u.canvas();
                const pushed = u.active == Id.of("dl", i) and er.contains(u.pointer) and d.state == .done;
                ui.look.face(cv, pal, er, if (pushed) .pushed else .normal, .vertical);
                cv.outline(er, pal.outline);
                var buf: [256]u8 = undefined;
                const tw = er.w - 12 - 20;
                u.text(f, er.x + 6, er.y + 4, pal.black, ui.fit(f, d.name(), tw, &buf));
                var sbuf: [64]u8 = undefined;
                u.text(f, er.x + 6, er.y + 4 + lh, pal.dark_gray, ui.fit(f, status(d, &sbuf), tw, &buf));
                const cx: f32 = @floatFromInt(close_r.x + 4);
                const cy: f32 = @floatFromInt(close_r.y + 4);
                const col = if (close_r.contains(u.pointer)) pal.black else pal.dark_gray;
                cv.line(cx, cy, cx + 8, cy + 8, 1.5, .round, col);
                cv.line(cx + 8, cy, cx, cy + 8, 1.5, .round, col);
                if (d.state == .running) {
                    // How far it has come, along the entry's foot.
                    const p = c.webkit_download_get_estimated_progress(d.dl);
                    const pw: i32 = @intFromFloat(@as(f64, @floatFromInt(er.w - 2)) * std.math.clamp(p, 0, 1));
                    cv.fill(.{ .x = er.x + 1, .y = er.y + er.h - 4, .w = pw, .h = 3 }, pal.menu_highlight);
                }
            }
            x += er.w + 4;
        }
        switch (action) {
            .none => {},
            .open => |d| if (d.path) |p| {
                const uri = c.g_filename_to_uri(p.ptr, null, null);
                defer c.g_free(uri);
                if (uri != null) _ = c.g_app_info_launch_default_for_uri(uri, null, null);
            },
            .close => |d| if (d.state == .running) {
                c.webkit_download_cancel(d.dl);
            } else {
                for (list.items.items, 0..) |e, k| if (e == d) {
                    _ = list.items.orderedRemove(k);
                    break;
                };
                d.deinit();
                u.changed = true;
            },
        }
    }

    // ---- the download's signals ----

    /// Names the file: the suggested name in the download directory,
    /// numbered past files that exist and those on the bar.
    fn onDecideDestination(dl: *c.WebKitDownload, suggested: [*:0]const u8, d: *Download) callconv(.c) c.gboolean {
        const dir = downloadDir() orelse return 0;
        defer gpa.free(dir);
        const base = safeName(gpa, std.mem.span(suggested)) catch return 0;
        defer gpa.free(base);
        var n: usize = 0;
        while (n < 1000) : (n += 1) {
            const file = numbered(gpa, base, n) catch return 0;
            defer gpa.free(file);
            const path = std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ dir, file }, 0) catch return 0;
            if (c.access(path.ptr, c.F_OK) == 0 or d.list.taken(path)) {
                gpa.free(path);
                continue;
            }
            d.path = path;
            c.webkit_download_set_destination(dl, path.ptr);
            d.list.win.redraw();
            return 1;
        }
        return 0;
    }

    fn onReceivedData(_: *c.WebKitDownload, _: u64, d: *Download) callconv(.c) void {
        d.list.win.redraw();
    }

    fn onFailed(_: *c.WebKitDownload, err: *c.GError, d: *Download) callconv(.c) void {
        d.state = if (err.code == c.WEBKIT_DOWNLOAD_ERROR_CANCELLED_BY_USER) .cancelled else .failed;
        d.list.win.redraw();
    }

    /// After `failed` too.
    fn onFinished(_: *c.WebKitDownload, d: *Download) callconv(.c) void {
        if (d.state == .running) d.state = .done;
        d.list.win.redraw();
    }

    fn taken(list: *const Downloads, path: []const u8) bool {
        for (list.items.items) |d| if (d.path) |p| if (std.mem.eql(u8, p, path)) return true;
        return false;
    }
};

fn connect(instance: anytype, signal: [:0]const u8, handler: anytype, data: ?*anyopaque) void {
    _ = c.g_signal_connect_data(instance, signal.ptr, @ptrCast(handler), data, null, 0);
}

/// "45% of 3.1 MB", "Done" and so on, in `buf`.
fn status(d: *const Download, buf: []u8) []const u8 {
    return switch (d.state) {
        .done => "Done: click to open",
        .failed => "Failed",
        .cancelled => "Cancelled",
        .running => blk: {
            const got = c.webkit_download_get_received_data_length(d.dl);
            const resp = c.webkit_download_get_response(d.dl);
            const total: u64 = if (resp != null) c.webkit_uri_response_get_content_length(resp) else 0;
            var a: [16]u8 = undefined;
            var b: [16]u8 = undefined;
            break :blk (if (total > 0)
                std.fmt.bufPrint(buf, "{s} of {s}", .{ size(got, &a), size(total, &b) })
            else
                std.fmt.bufPrint(buf, "{s}", .{size(got, &a)})) catch "";
        },
    };
}

/// A byte count as people read it: "512 bytes", "3.1 MB".
fn size(n: u64, buf: []u8) []const u8 {
    if (n < 1000) return std.fmt.bufPrint(buf, "{d} bytes", .{n}) catch "";
    const units = [_][]const u8{ "kB", "MB", "GB", "TB" };
    var v: f64 = @floatFromInt(n);
    var i: usize = 0;
    v /= 1000;
    while (v >= 1000 and i + 1 < units.len) : (i += 1) v /= 1000;
    return std.fmt.bufPrint(buf, "{d:.1} {s}", .{ v, units[i] }) catch "";
}

/// The XDG download directory, made if missing: GLib's reading of
/// user-dirs.dirs, else ~/Downloads.
fn downloadDir() ?[]u8 {
    const xdg = c.g_get_user_special_dir(c.G_USER_DIRECTORY_DOWNLOAD);
    const dir = if (xdg != null)
        gpa.dupe(u8, std.mem.span(xdg)) catch return null
    else
        std.fmt.allocPrint(gpa, "{s}/Downloads", .{std.mem.span(c.g_get_home_dir())}) catch return null;
    const z = gpa.dupeSentinel(u8, dir, 0) catch return dir;
    defer gpa.free(z);
    _ = c.g_mkdir_with_parents(z.ptr, 0o755);
    return dir;
}

/// `name` fit to be a file's name: no slashes, not hidden, not empty.
fn safeName(a: std.mem.Allocator, name: []const u8) ![]u8 {
    const trimmed = std.mem.trimStart(u8, std.mem.trim(u8, name, " "), ".");
    if (trimmed.len == 0) return a.dupe(u8, "download");
    const out = try a.dupe(u8, trimmed);
    std.mem.replaceScalar(u8, out, '/', '_');
    return out;
}

/// `name`, or its `n`th alternative: "report (2).pdf".
fn numbered(a: std.mem.Allocator, name: []const u8, n: usize) ![]u8 {
    if (n == 0) return a.dupe(u8, name);
    const dot = std.mem.lastIndexOfScalar(u8, name, '.');
    const stem_end = if (dot) |i| (if (i > 0) i else name.len) else name.len;
    return std.fmt.allocPrint(a, "{s} ({d}){s}", .{ name[0..stem_end], n, name[stem_end..] });
}

test numbered {
    const a = std.testing.allocator;
    for ([_][3][]const u8{
        .{ "report.pdf", "0", "report.pdf" },
        .{ "report.pdf", "2", "report (2).pdf" },
        .{ "archive.tar.gz", "1", "archive.tar (1).gz" },
        .{ "README", "1", "README (1)" },
    }) |t| {
        const s = try numbered(a, t[0], try std.fmt.parseInt(usize, t[1], 10));
        defer a.free(s);
        try std.testing.expectEqualStrings(t[2], s);
    }
}

test safeName {
    const a = std.testing.allocator;
    for ([_][2][]const u8{
        .{ "a/b.txt", "a_b.txt" },
        .{ "..secret", "secret" },
        .{ "  ", "download" },
        .{ "../../etc/passwd", "_.._etc_passwd" },
    }) |t| {
        const s = try safeName(a, t[0]);
        defer a.free(s);
        try std.testing.expectEqualStrings(t[1], s);
    }
}

test size {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("999 bytes", size(999, &buf));
    try std.testing.expectEqualStrings("3.1 MB", size(3_100_000, &buf));
    try std.testing.expectEqualStrings("1.0 kB", size(1000, &buf));
}
