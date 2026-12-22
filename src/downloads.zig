//! Downloads: files go to the XDG download directory (~/Downloads when
//! it is unset), named as the server suggests, numbered when a file of
//! that name exists. A bar along the foot of the window lists them with
//! their progress; a click opens one that finished, and its close box
//! cancels one still going, else takes it off the bar. Each download is
//! also kept in a list in the data directory, which the downloads page
//! shows (see `Downloads.page`).

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const desktop = @import("desktop.zig");
const ui = toolkit.ui;
const Id = ui.Id;
const Rect = ui.Rect;
const client = toolkit.client;
const history = @import("history.zig");
const hostOf = @import("script_dialog.zig").hostOf;

const gpa = std.heap.c_allocator;

/// The widest an entry on the bar grows.
const entry_max_w = 240;

pub const State = enum { running, done, failed, cancelled };

/// A download as the downloads page lists it, kept between runs.
pub const Record = struct {
    path: [:0]u8,
    /// The address it came from.
    source: []u8,
    state: State,
    /// Its size once done, in bytes.
    size: u64 = 0,
    /// When it began, in Unix seconds.
    time: i64,
    /// While it is on the bar.
    download: ?*Download = null,
    /// Its id for add-ons, for this run.
    id: u32 = 0,

    fn destroy(r: *Record) void {
        if (r.download) |d| d.record = null;
        gpa.free(r.path);
        gpa.free(r.source);
        gpa.destroy(r);
    }
};

pub const Download = struct {
    list: *Downloads,
    dl: *c.WebKitDownload,
    /// Where it goes, once decided.
    path: ?[:0]u8 = null,
    state: State = .running,
    /// Its entry on the downloads page, once it has a file.
    record: ?*Record = null,
    /// Its id for add-ons, which its record takes.
    id: u32 = 0,

    /// The file's name, as the bar shows it.
    fn name(d: *const Download) []const u8 {
        const p = d.path orelse return "Starting…";
        return std.fs.path.basename(p);
    }

    /// It is saved as `path`, which it takes over, and gets its record.
    fn goesTo(d: *Download, path: [:0]u8) void {
        d.path = path;
        c.webkit_download_set_destination(d.dl, path.ptr);
        const req = c.webkit_download_get_request(d.dl);
        const src = if (req != null) std.mem.span(c.webkit_uri_request_get_uri(req)) else "";
        if (d.list.newRecord(path, src, c.time(null))) |r| {
            r.download = d;
            r.id = d.id;
            d.record = r;
            d.list.save();
        } else |_| {}
        d.list.tell(d, true);
        d.list.win.redraw();
    }

    /// Asks the user for the file to save it as, at first `path`, in
    /// `dir`, which it takes over unless it fails.
    fn askWhere(d: *Download, dir: []const u8, path: [:0]u8) !void {
        const dz = try gpa.dupeSentinel(u8, dir, 0);
        defer gpa.free(dz);
        const a = try gpa.create(Downloads.Asked);
        a.* = .{ .list = d.list, .dl = @ptrCast(@alignCast(c.g_object_ref(d.dl))), .path = path };
        desktop.chooseFiles(.{ .title = "Save As", .parent = d.list.win.handle orelse "", .save = .{ .name = path[path.len - std.fs.path.basename(path).len ..], .folder = dz } }, a, Downloads.onAsked);
    }

    /// It ended: its record says how.
    fn settle(d: *Download) void {
        if (d.record) |r| {
            r.state = d.state;
            r.size = c.webkit_download_get_received_data_length(d.dl);
            d.list.save();
        }
        d.list.tell(d, false);
        d.list.win.redraw();
    }

    fn deinit(d: *Download) void {
        if (d.record) |r| r.download = null;
        _ = c.g_signal_handlers_disconnect_matched(d.dl, c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, d);
        c.g_object_unref(d.dl);
        if (d.path) |p| gpa.free(p);
        gpa.destroy(d);
    }
};

pub const Downloads = struct {
    win: *client.Surface,
    items: std.ArrayList(*Download) = .empty,
    /// Every download, oldest first, for the downloads page.
    records: std.ArrayList(*Record) = .empty,
    /// The file the records are kept in, or null to keep them in memory.
    path: ?[:0]const u8 = null,
    /// The page's scroll position, in rows.
    top: usize = 0,
    /// The folder the settings choose, empty for the XDG one; owned by
    /// the settings.
    folder: []const u8 = "",
    /// Whether the user says where each file goes, starting from there.
    ask: bool = false,
    next_id: u32 = 1,
    /// Told when a download gets its file (`created`) and when it ends.
    hook: ?struct { ctx: *anyopaque, f: *const fn (ctx: *anyopaque, d: *Download, created: bool) void } = null,

    fn tell(list: *const Downloads, d: *Download, created: bool) void {
        if (list.hook) |h| h.f(h.ctx, d, created);
    }

    /// Reads the records kept in `list.path`: one a line, its start time,
    /// state, size, source and file separated by tabs. One that was
    /// going when the browser quit failed.
    pub fn load(list: *Downloads) void {
        const p = list.path orelse return;
        const data = history.readFile(gpa, p) orelse return;
        defer gpa.free(data);
        list.parse(data);
    }

    fn parse(list: *Downloads, data: []const u8) void {
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            var f = std.mem.splitScalar(u8, line, '\t');
            const time = std.fmt.parseInt(i64, f.next() orelse continue, 10) catch continue;
            var state = std.meta.stringToEnum(State, f.next() orelse continue) orelse continue;
            if (state == .running) state = .failed;
            const size_ = std.fmt.parseInt(u64, f.next() orelse continue, 10) catch continue;
            const source = f.next() orelse continue;
            const path = f.rest();
            if (path.len == 0) continue;
            const r = list.newRecord(path, source, time) catch return;
            r.state = state;
            r.size = size_;
        }
    }

    fn newRecord(list: *Downloads, path: []const u8, source: []const u8, time: i64) !*Record {
        const r = try gpa.create(Record);
        errdefer gpa.destroy(r);
        const p = try gpa.dupeSentinel(u8, path, 0);
        errdefer gpa.free(p);
        const s = try gpa.dupe(u8, source);
        errdefer gpa.free(s);
        // Tabs and line breaks would break the file's lines.
        for (s) |*ch| if (ch.* == '\t' or ch.* == '\n') {
            ch.* = ' ';
        };
        r.* = .{ .path = p, .source = s, .state = .running, .time = time, .id = list.next_id };
        list.next_id += 1;
        try list.records.append(gpa, r);
        return r;
    }

    fn save(list: *const Downloads) void {
        const p = list.path orelse return;
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        for (list.records.items) |r| buf.print(gpa, "{d}\t{t}\t{d}\t{s}\t{s}\n", .{ r.time, r.state, r.size, r.source, r.path }) catch return;
        history.writeFile(gpa, p, buf.items);
    }

    fn removeRecord(list: *Downloads, r: *Record) void {
        for (list.records.items, 0..) |e, k| if (e == r) {
            _ = list.records.orderedRemove(k);
            break;
        };
        r.destroy();
    }

    /// Starts listing `dl`, which WebKit began.
    pub fn add(list: *Downloads, dl: *c.WebKitDownload) void {
        // An add-on's download is listed when it starts, before WebKit
        // tells the session.
        for (list.items.items) |x| if (x.dl == dl) return;
        const d = gpa.create(Download) catch return;
        d.* = .{ .list = list, .dl = @ptrCast(@alignCast(c.g_object_ref(dl))), .id = list.next_id };
        list.next_id += 1;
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

    /// Takes `d` off the bar.
    fn drop(list: *Downloads, d: *Download) void {
        for (list.items.items, 0..) |e, k| if (e == d) {
            _ = list.items.orderedRemove(k);
            break;
        };
        d.deinit();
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
            .open => |d| if (d.path) |p| launch(p),
            .close => |d| if (d.state == .running) {
                c.webkit_download_cancel(d.dl);
            } else {
                list.drop(d);
                u.changed = true;
            },
        }
    }

    /// The downloads page in `r`: every download, newest first, each
    /// with Open, Show in Folder and Remove (Cancel while it runs), and
    /// Clear List and Close at the top. Returns true when it is closed.
    pub fn page(list: *Downloads, u: *ui.Context, r: Rect) bool {
        const pal = &u.theme.palette;
        const f = u.theme.fonts.normal;
        const m = u.theme.metrics;
        const bh = m.button_height;
        u.cursor = .default;
        u.fill(r, pal.gray);
        var closed = false;
        // The heading, Clear List and Close.
        u.text(u.theme.fonts.bold, r.x + 12, r.y + 12 + @divTrunc(bh - m.line_height, 2), pal.black, "Downloads");
        var right = r.x + r.w - 12;
        const close_w = u.buttonWidth("Close", 70);
        if (u.button(Id.of("dlp-close", 0), .{ .x = right - close_w, .y = r.y + 12, .w = close_w, .h = bh }, "Close", .{})) closed = true;
        right -= close_w + 8;
        const clear_w = u.buttonWidth("Clear List", 70);
        var any_ended = false;
        for (list.records.items) |rec| any_ended = any_ended or rec.state != .running;
        const clear = u.button(Id.of("dlp-clear", 0), .{ .x = right - clear_w, .y = r.y + 12, .w = clear_w, .h = bh }, "Clear List", .{ .enabled = any_ended });
        const top = r.y + 12 + bh + 12;
        u.fill(.{ .x = r.x, .y = top - 1, .w = r.w, .h = 1 }, pal.outline);
        const area: Rect = .{ .x = r.x, .y = top, .w = r.w, .h = r.y + r.h - top };
        const n = list.records.items.len;
        if (n == 0) {
            const s = "No downloads";
            u.text(f, area.x + @divTrunc(area.w - ui.textWidth(f, s), 2), area.y + 24, pal.dark_gray, s);
        }
        const row_h = 2 * m.line_height + 16;
        var action: union(enum) { none, open: *Record, folder: *Record, remove: *Record } = .none;
        const sv = u.beginScroll(Id.of("dlp", 0), area, @as(i32, @intCast(n)) * row_h, &list.top);
        for (0..n) |k| {
            // Newest first.
            const i = n - 1 - k;
            const rec = list.records.items[i];
            const row: Rect = .{ .x = sv.content.x, .y = sv.content.y + @as(i32, @intCast(k)) * row_h, .w = sv.content.w, .h = row_h };
            if (row.y + row.h < area.y or row.y > area.y + area.h) continue;
            if (k > 0) u.fill(.{ .x = row.x + 12, .y = row.y, .w = row.w - 24, .h = 1 }, pal.outline);
            // The buttons at the right, end first.
            var bx = row.x + row.w - 12;
            const by = row.y + @divTrunc(row.h - bh, 2);
            const running = rec.state == .running;
            const rm_label = if (running) "Cancel" else "Remove";
            const rw = u.buttonWidth(rm_label, 70);
            bx -= rw;
            if (u.button(Id.of("dlp-remove", i), .{ .x = bx, .y = by, .w = rw, .h = bh }, rm_label, .{})) action = .{ .remove = rec };
            const fw = u.buttonWidth("Show in Folder", 70);
            bx -= fw + 6;
            if (u.button(Id.of("dlp-folder", i), .{ .x = bx, .y = by, .w = fw, .h = bh }, "Show in Folder", .{})) action = .{ .folder = rec };
            const ow = u.buttonWidth("Open", 70);
            bx -= ow + 6;
            if (u.button(Id.of("dlp-open", i), .{ .x = bx, .y = by, .w = ow, .h = bh }, "Open", .{ .enabled = rec.state == .done })) action = .{ .open = rec };
            // The file's name, then how it went and where it came from.
            const tw = bx - 12 - (row.x + 12);
            var buf: [256]u8 = undefined;
            u.text(f, row.x + 12, row.y + 8, pal.black, ui.fit(f, std.fs.path.basename(rec.path), tw, &buf));
            var sbuf: [64]u8 = undefined;
            var lbuf: [512]u8 = undefined;
            // The bar's wording only while it runs: the page has its own Open.
            const st = if (rec.download) |d| (if (running) status(d, &sbuf) else recordStatus(rec, &sbuf)) else recordStatus(rec, &sbuf);
            const host = hostOf(rec.source);
            const line = (if (host.len > 0) std.fmt.bufPrint(&lbuf, "{s} \u{2014} {s}", .{ st, host }) else std.fmt.bufPrint(&lbuf, "{s}", .{st})) catch st;
            u.text(f, row.x + 12, row.y + 8 + m.line_height, pal.dark_gray, ui.fit(f, line, tw, &buf));
            if (running and u.painting()) if (rec.download) |d| {
                const p = c.webkit_download_get_estimated_progress(d.dl);
                const pw: i32 = @intFromFloat(@as(f64, @floatFromInt(tw)) * std.math.clamp(p, 0, 1));
                u.fill(.{ .x = row.x + 12, .y = row.y + row.h - 6, .w = pw, .h = 3 }, pal.menu_highlight);
            };
        }
        u.endScroll(sv);
        if (u.event == .key and u.event.key.key == .escape) closed = true;
        // Nothing under the page sees its input.
        if (u.event != .motion) u.event = .none;
        switch (action) {
            .none => {},
            .open => |rec| launch(rec.path),
            .folder => |rec| launch(std.fs.path.dirname(rec.path) orelse "/"),
            .remove => |rec| if (rec.download) |d| {
                if (d.state == .running) c.webkit_download_cancel(d.dl) else list.forget(rec);
            } else list.forget(rec),
        }
        if (clear) {
            var i: usize = 0;
            while (i < list.records.items.len) {
                const rec = list.records.items[i];
                if (rec.state == .running) {
                    i += 1;
                    continue;
                }
                _ = list.records.orderedRemove(i);
                rec.destroy();
            }
            list.save();
            u.changed = true;
        }
        return closed;
    }

    /// Takes `rec` off the page, and its download off the bar.
    pub fn forget(list: *Downloads, rec: *Record) void {
        if (rec.download) |d| {
            for (list.items.items, 0..) |e, k| if (e == d) {
                _ = list.items.orderedRemove(k);
                break;
            };
            d.deinit();
        }
        list.removeRecord(rec);
        list.save();
        list.win.redraw();
    }

    // ---- the download's signals ----

    /// Names the file: the suggested name in the download directory,
    /// numbered past files that exist and those on the bar.
    fn onDecideDestination(_: *c.WebKitDownload, suggested: [*:0]const u8, d: *Download) callconv(.c) c.gboolean {
        const dir = downloadDir(d.list.folder) orelse return 0;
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
            if (d.list.ask) {
                d.askWhere(dir, path) catch {
                    gpa.free(path);
                    return 0;
                };
                return 1;
            }
            d.goesTo(path);
            return 1;
        }
        return 0;
    }

    /// `path` is where it goes when there is no one to ask.
    const Asked = struct { list: *Downloads, dl: *c.WebKitDownload, path: [:0]u8 };

    fn onAsked(ctx: *anyopaque, what: desktop.Chosen) void {
        const a: *Asked = @ptrCast(@alignCast(ctx));
        defer {
            c.g_object_unref(a.dl);
            gpa.free(a.path);
            gpa.destroy(a);
        }
        // It may have failed and been cleared away meanwhile.
        const d = for (a.list.items.items) |x| {
            if (x.dl == a.dl) break x;
        } else return;
        const path = switch (what) {
            .files => |f| f[0],
            // Nothing was saved, so the bar has nothing to show.
            .cancelled => {
                d.state = .cancelled;
                d.settle();
                a.list.drop(d);
                return c.webkit_download_cancel(a.dl);
            },
            .unavailable => a.path,
        };
        // The chooser asked before giving a file that exists.
        if (what == .files) c.webkit_download_set_allow_overwrite(a.dl, 1);
        d.goesTo(gpa.dupeSentinel(u8, path, 0) catch return c.webkit_download_cancel(a.dl));
    }

    fn onReceivedData(_: *c.WebKitDownload, _: u64, d: *Download) callconv(.c) void {
        d.list.win.redraw();
    }

    fn onFailed(_: *c.WebKitDownload, err: *c.GError, d: *Download) callconv(.c) void {
        d.state = if (err.code == c.WEBKIT_DOWNLOAD_ERROR_CANCELLED_BY_USER) .cancelled else .failed;
        d.settle();
    }

    /// After `failed` too.
    fn onFinished(_: *c.WebKitDownload, d: *Download) callconv(.c) void {
        if (d.state == .running) d.state = .done;
        d.settle();
    }

    fn taken(list: *const Downloads, path: []const u8) bool {
        for (list.items.items) |d| if (d.path) |p| if (std.mem.eql(u8, p, path)) return true;
        return false;
    }
};

fn connect(instance: anytype, signal: [:0]const u8, handler: anytype, data: ?*anyopaque) void {
    _ = c.g_signal_connect_data(instance, signal.ptr, @ptrCast(handler), data, null, 0);
}

/// Opens the file or folder at `path` in the program that shows it.
fn launch(path: []const u8) void {
    const z = gpa.dupeSentinel(u8, path, 0) catch return;
    defer gpa.free(z);
    const uri = c.g_filename_to_uri(z.ptr, null, null);
    defer c.g_free(uri);
    if (uri != null) _ = c.g_app_info_launch_default_for_uri(uri, null, null);
}

/// How a download that is not on the bar went, in `buf`.
fn recordStatus(r: *const Record, buf: []u8) []const u8 {
    return switch (r.state) {
        .done => blk: {
            var a: [16]u8 = undefined;
            break :blk std.fmt.bufPrint(buf, "{s}", .{size(r.size, &a)}) catch "";
        },
        .failed, .running => "Failed",
        .cancelled => "Cancelled",
    };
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

/// The XDG download directory: GLib's reading of user-dirs.dirs, else
/// ~/Downloads.
pub fn defaultDir() ?[]u8 {
    const xdg = c.g_get_user_special_dir(c.G_USER_DIRECTORY_DOWNLOAD);
    if (xdg != null) return gpa.dupe(u8, std.mem.span(xdg)) catch null;
    return std.fmt.allocPrint(gpa, "{s}/Downloads", .{std.mem.span(c.g_get_home_dir())}) catch null;
}

/// `folder`, else the XDG download directory, made if missing.
fn downloadDir(folder: []const u8) ?[]u8 {
    const dir = if (folder.len > 0) gpa.dupe(u8, folder) catch return null else defaultDir() orelse return null;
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

test "records are read back, one that was going as failed" {
    var list: Downloads = .{ .win = undefined };
    defer {
        for (list.records.items) |r| r.destroy();
        list.records.deinit(gpa);
    }
    list.parse("100\tdone\t2048\thttps://a.org/x.zip\t/tmp/x.zip\n" ++
        "200\trunning\t0\thttps://a.org/y.iso\t/tmp/y.iso\n" ++
        "bad line\n300\tcancelled\t0\t\t/tmp/a\tb.txt\n");
    const r = list.records.items;
    try std.testing.expectEqual(@as(usize, 3), r.len);
    try std.testing.expectEqual(State.done, r[0].state);
    try std.testing.expectEqual(@as(u64, 2048), r[0].size);
    try std.testing.expectEqual(State.failed, r[1].state);
    // A tab in the file's name stays in it: the name is the rest.
    try std.testing.expectEqualStrings("/tmp/a\tb.txt", r[2].path);
    try std.testing.expectEqualStrings("", r[2].source);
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
