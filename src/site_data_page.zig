//! The Website Data section of the Settings window: each site that keeps
//! cookies, storage or cached files in the browser, what it keeps, and
//! Remove, which forgets them and so signs you out of it. A field
//! narrows the list to the sites whose names have what is typed, and
//! Remove All forgets every site listed. The list is fetched from WebKit
//! each time the section shows.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const client = toolkit.client;
const Id = ui.Id;
const Rect = ui.Rect;

const gpa = std.heap.c_allocator;

pub const filter_id = Id.of("site-data-filter", 0);

/// What is listed and removed: what a site keeps for itself. WebKit's
/// tracking prevention records, HSTS and memory caches are left alone.
const kept = c.WEBKIT_WEBSITE_DATA_COOKIES | storage | c.WEBKIT_WEBSITE_DATA_DISK_CACHE;
const storage = c.WEBKIT_WEBSITE_DATA_LOCAL_STORAGE | c.WEBKIT_WEBSITE_DATA_INDEXEDDB_DATABASES |
    c.WEBKIT_WEBSITE_DATA_OFFLINE_APPLICATION_CACHE | c.WEBKIT_WEBSITE_DATA_SERVICE_WORKER_REGISTRATIONS |
    c.WEBKIT_WEBSITE_DATA_DOM_CACHE;

pub const Page = struct {
    filter: ui.TextField,
    /// The sites, by name.
    sites: std.ArrayList(*c.WebKitWebsiteData) = .empty,
    /// Fetching the list; fetch it again when this one ends.
    loading: bool = false,
    again: bool = false,
    /// Cancelled when the page goes, so WebKit's answers then are dropped.
    life: *c.GCancellable,
    dm: *c.WebKitWebsiteDataManager,
    /// The window, drawn again when the list changes.
    win: ?*client.Surface = null,
    /// The rows' scroll position.
    top: usize = 0,

    pub fn init(u: *const ui.Context, dm: *c.WebKitWebsiteDataManager) Page {
        return .{
            .filter = ui.TextField.init(u.theme.fonts.normal, .{ .h = u.theme.metrics.field_height }),
            .life = c.g_cancellable_new().?,
            .dm = dm,
        };
    }

    pub fn deinit(p: *Page) void {
        c.g_cancellable_cancel(p.life);
        c.g_object_unref(p.life);
        p.forget();
        p.sites.deinit(gpa);
        p.filter.deinit(gpa);
    }

    fn forget(p: *Page) void {
        for (p.sites.items) |s| c.webkit_website_data_unref(s);
        p.sites.clearRetainingCapacity();
    }

    /// Fetches the list again.
    pub fn refresh(p: *Page) void {
        if (p.loading) {
            p.again = true;
            return;
        }
        p.loading = true;
        c.webkit_website_data_manager_fetch(p.dm, kept, p.life, @ptrCast(&onFetched), p);
    }

    fn onFetched(src: ?*c.GObject, res: ?*c.GAsyncResult, p: *Page) callconv(.c) void {
        var err: ?*c.GError = null;
        const list = c.webkit_website_data_manager_fetch_finish(@ptrCast(src), res, &err);
        if (err) |e| {
            // The page is gone when it was cancelled.
            const gone = c.g_error_matches(e, c.g_io_error_quark(), c.G_IO_ERROR_CANCELLED) != 0;
            c.g_error_free(e);
            if (gone) return;
        }
        defer c.g_list_free(list);
        p.loading = false;
        p.forget();
        var l = list;
        while (l) |n| : (l = n.*.next) {
            const s: *c.WebKitWebsiteData = @ptrCast(@alignCast(n.*.data));
            // Taken over from the list.
            p.sites.append(gpa, s) catch c.webkit_website_data_unref(s);
        }
        std.mem.sort(*c.WebKitWebsiteData, p.sites.items, {}, struct {
            fn lt(_: void, a: *c.WebKitWebsiteData, b: *c.WebKitWebsiteData) bool {
                return std.mem.lessThan(u8, name(a), name(b));
            }
        }.lt);
        if (p.again) {
            p.again = false;
            p.refresh();
        }
        if (p.win) |w| w.redraw();
    }

    /// Forgets what the sites at `idx` in `sites` keep, and takes them off
    /// the list at once.
    fn remove(p: *Page, idx: []const usize) void {
        var list: ?*c.GList = null;
        defer c.g_list_free_full(list, @ptrCast(&c.webkit_website_data_unref));
        // From the end, so the indexes before stay right.
        var k = idx.len;
        while (k > 0) {
            k -= 1;
            list = c.g_list_prepend(list, p.sites.orderedRemove(idx[k]));
        }
        if (list == null) return;
        c.webkit_website_data_manager_remove(p.dm, kept, list, p.life, @ptrCast(&onRemoved), p);
    }

    fn onRemoved(src: ?*c.GObject, res: ?*c.GAsyncResult, p: *Page) callconv(.c) void {
        var err: ?*c.GError = null;
        _ = c.webkit_website_data_manager_remove_finish(@ptrCast(src), res, &err);
        if (err) |e| {
            const gone = c.g_error_matches(e, c.g_io_error_quark(), c.G_IO_ERROR_CANCELLED) != 0;
            c.g_error_free(e);
            if (gone) return;
        }
        // What WebKit has now, should a site have kept something.
        p.refresh();
    }

    pub const Outcome = enum { none, close };

    /// Draws and handles the page in `r`, taking the pass's event.
    pub fn pass(p: *Page, u: *ui.Context, r: Rect) !Outcome {
        const pal = &u.theme.palette;
        const f = u.theme.fonts.normal;
        const m = u.theme.metrics;
        const bh = m.button_height;
        u.cursor = .default;
        u.fill(r, pal.gray);
        if (u.event == .key and u.event.key.key == .escape) {
            u.event = .none;
            return .close;
        }
        u.text(u.theme.fonts.bold, r.x + 12, r.y + 12 + @divTrunc(bh - m.line_height, 2), pal.black, "Website Data");
        var y = r.y + 12 + bh + 12;
        u.fill(.{ .x = r.x, .y = y - 1, .w = r.w, .h = 1 }, pal.outline);
        y += 16;
        const x = r.x + 24;
        const inner = @min(r.w - 48, 760);
        const ty = @divTrunc(bh - @as(i32, @intCast(f.height)), 2);

        // The sites whose names have what the field says.
        const want = std.mem.trim(u8, p.filter.text.items, " \t");
        var shown: std.ArrayList(usize) = .empty;
        defer shown.deinit(gpa);
        for (p.sites.items, 0..) |s, i| if (want.len == 0 or std.ascii.findIgnoreCase(name(s), want) != null) {
            try shown.append(gpa, i);
        };

        const all = if (want.len == 0) "Remove All" else "Remove All Shown";
        const aw = u.buttonWidth(all, 80);
        const fw = @max(80, inner - aw - 8);
        if (try u.textField(filter_id, &p.filter, .{ .x = x, .y = y + @divTrunc(bh - m.field_height, 2), .w = fw, .h = m.field_height }, .{ .placeholder = "Search websites" }) == .edited) p.top = 0;
        var removed = false;
        if (u.button(Id.of("site-data-remove-all", 0), .{ .x = x + fw + 8, .y = y, .w = aw, .h = bh }, all, .{ .enabled = shown.items.len > 0 })) {
            p.remove(shown.items);
            removed = true;
        }
        y += bh + 8;
        var cbuf: [96]u8 = undefined;
        const count = if (p.loading and p.sites.items.len == 0)
            "Looking for website data…"
        else if (p.sites.items.len == 0)
            "No website keeps data in the browser."
        else if (want.len > 0)
            std.fmt.bufPrint(&cbuf, "{d} of {d} websites keep data.", .{ shown.items.len, p.sites.items.len }) catch ""
        else if (p.sites.items.len == 1)
            "1 website keeps data. Removing a website's data signs you out of it."
        else
            std.fmt.bufPrint(&cbuf, "{d} websites keep data. Removing a website's data signs you out of it.", .{p.sites.items.len}) catch "";
        u.text(f, x, y + ty, pal.secondary, count);
        y += bh + 8;
        // The rows drawn next pass, from what is left.
        if (removed) shown.clearRetainingCapacity();

        // One row each: the site, what it keeps, and Remove.
        const row_h = bh + 12;
        const visible: usize = @intCast(@max(1, @divTrunc(r.y + r.h - y, row_h)));
        if (u.event == .scroll and r.contains(u.pointer)) {
            const s = u.event.scroll;
            if (s > 0 and p.top + visible < shown.items.len) p.top += 1;
            if (s < 0 and p.top > 0) p.top -= 1;
        }
        if (p.top >= shown.items.len) p.top = shown.items.len -| 1;
        const rw = u.buttonWidth("Remove", 70);
        var buf: [256]u8 = undefined;
        for (shown.items[@min(p.top, shown.items.len)..]) |i| {
            if (y + row_h > r.y + r.h) break;
            const s = p.sites.items[i];
            const row: Rect = .{ .x = x - 8, .y = y, .w = inner + 16, .h = row_h - 4 };
            u.fill(row, pal.white);
            if (u.painting()) u.canvas().outline(row, pal.outline);
            const text_w = inner - rw - 12;
            const nw = @min(ui.textWidth(u.theme.fonts.bold, name(s)), @divTrunc(text_w * 3, 5));
            const by = y + @divTrunc(row.h - bh, 2);
            u.text(u.theme.fonts.bold, x, by + ty, pal.black, ui.fit(u.theme.fonts.bold, name(s), nw, &buf));
            var kbuf: [64]u8 = undefined;
            u.text(f, x + nw + 16, by + ty, pal.secondary, ui.fit(f, kinds(s, &kbuf), @max(0, text_w - nw - 16), &buf));
            if (u.button(Id.of("site-data-remove", i), .{ .x = x + inner - rw, .y = by, .w = rw, .h = bh }, "Remove", .{})) {
                p.remove(&.{i});
                break;
            }
            y += row_h;
        }
        // Nothing under the page sees its input.
        if (u.event != .motion) u.event = .none;
        return .none;
    }
};

fn name(s: *c.WebKitWebsiteData) []const u8 {
    const n = c.webkit_website_data_get_name(s);
    return if (n == null) "" else std.mem.span(n);
}

/// What `s` keeps, in words: "Cookies, storage, cached files".
fn kinds(s: *c.WebKitWebsiteData, buf: []u8) []const u8 {
    const t = c.webkit_website_data_get_types(s);
    var w = std.Io.Writer.fixed(buf);
    var first = true;
    for ([_]struct { c_uint, []const u8 }{
        .{ c.WEBKIT_WEBSITE_DATA_COOKIES, "cookies" },
        .{ storage, "storage" },
        .{ c.WEBKIT_WEBSITE_DATA_DISK_CACHE, "cached files" },
    }) |k| if (t & k[0] != 0) {
        if (first) {
            w.writeByte(std.ascii.toUpper(k[1][0])) catch {};
            w.writeAll(k[1][1..]) catch {};
        } else w.print(", {s}", .{k[1]}) catch {};
        first = false;
    };
    return w.buffered();
}
