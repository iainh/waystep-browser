//! Pages' icons (favicons), from WebKit's favicon database: a tab's
//! comes with its page, a bookmark's is asked of the database by its
//! address and kept. WebKit gives them as premultiplied BGRA pixels,
//! made here into the toolkit's straight RGBA images.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const raster = toolkit.raster;

const gpa = std.heap.c_allocator;

pub const Favicons = struct {
    db: *c.WebKitFaviconDatabase,
    /// The size icons are drawn at, in device pixels; the icon nearest
    /// it, but not smaller, is chosen.
    px: u32,
    /// Each page's icon by address; null while asked for, or when it has
    /// none.
    map: std.StringHashMapUnmanaged(?*raster.Image) = .empty,
    /// Icons another took the place of, which an open menu may still draw.
    replaced: std.ArrayList(*raster.Image) = .empty,
    /// Called when an icon arrives, to draw it.
    changed: *const fn (ctx: *anyopaque) void,
    ctx: *anyopaque,

    /// The icon of the page at `uri`, asked of the database the first
    /// time; null until it comes, or when the page has none.
    pub fn get(f: *Favicons, uri: []const u8) ?*raster.Image {
        if (f.map.get(uri)) |v| return v;
        const k = gpa.dupeSentinel(u8, uri, 0) catch return null;
        f.map.put(gpa, k, null) catch {
            gpa.free(k);
            return null;
        };
        const req = gpa.create(Request) catch return null;
        req.* = .{ .f = f, .uri = k };
        c.webkit_favicon_database_get_page_icons(f.db, k.ptr, null, &onPageIcons, req);
        return null;
    }

    /// The page at `uri` shows `list` now.
    pub fn set(f: *Favicons, uri: []const u8, list: ?*c.WebKitImageList) void {
        const img = if (list) |l| best(l, f.px) else null;
        const gop = f.map.getOrPut(gpa, uri) catch {
            if (img) |i| i.release();
            return;
        };
        if (gop.found_existing) {
            if (gop.value_ptr.*) |old| f.replaced.append(gpa, old) catch {};
        } else {
            gop.key_ptr.* = gpa.dupeSentinel(u8, uri, 0) catch {
                f.map.removeByPtr(gop.key_ptr);
                if (img) |i| i.release();
                return;
            };
        }
        gop.value_ptr.* = img;
        f.changed(f.ctx);
    }

    /// Lets the icons replaced go, once no menu shows them.
    pub fn sweep(f: *Favicons) void {
        for (f.replaced.items) |img| img.release();
        f.replaced.clearRetainingCapacity();
    }

    const Request = struct { f: *Favicons, uri: [:0]const u8 };

    fn onPageIcons(src: ?*c.GObject, res: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
        const req: *Request = @ptrCast(@alignCast(data));
        defer gpa.destroy(req);
        var err: ?*c.GError = null;
        const list = c.webkit_favicon_database_get_page_icons_finish(@ptrCast(src), res, &err);
        if (err) |e| c.g_error_free(e);
        const l = list orelse return;
        defer c.webkit_image_list_unref(l);
        // Only while the page has none yet: a tab may have given it one.
        if (req.f.map.get(req.uri)) |v| if (v == null) req.f.set(req.uri, l);
    }
};

/// The image of `list` nearest `px` pixels wide but not narrower, else
/// the widest, as straight RGBA.
pub fn best(list: *c.WebKitImageList, px: u32) ?*raster.Image {
    var pick: ?*c.WebKitImage = null;
    var pick_w: c_int = 0;
    for (0..c.webkit_image_list_get_length(list)) |i| {
        const im = c.webkit_image_list_get(list, i) orelse continue;
        const w = c.webkit_image_get_width(im);
        const better = if (pick == null) true else if (pick_w < px) w > pick_w else w >= px and w < pick_w;
        if (better) {
            pick = im;
            pick_w = w;
        }
    }
    const im = pick orelse return null;
    const bytes = c.webkit_image_as_bytes(im) orelse return null;
    var n: usize = 0;
    const data: [*]const u8 = @ptrCast(c.g_bytes_get_data(bytes, &n) orelse return null);
    const w: u32 = @intCast(@max(0, c.webkit_image_get_width(im)));
    const h: u32 = @intCast(@max(0, c.webkit_image_get_height(im)));
    const stride = c.webkit_image_get_stride(im);
    if (w == 0 or h == 0 or @as(usize, stride) * h > n) return null;
    return fromBgra(data[0..n], w, h, stride);
}

/// Premultiplied BGRA pixels, `stride` bytes a row, as a straight RGBA
/// image.
fn fromBgra(src: []const u8, w: u32, h: u32, stride: usize) ?*raster.Image {
    const img = raster.Image.create(gpa, w, h, true) catch return null;
    const dst = img.pixels();
    for (0..h) |y| for (0..w) |x| {
        const s = src[y * stride + x * 4 ..][0..4];
        const d = dst[(y * w + x) * 4 ..][0..4];
        const a: u32 = s[3];
        d[3] = s[3];
        if (a == 0) continue;
        // Back to straight alpha, rounded.
        inline for (.{ 2, 1, 0 }, 0..) |si, di| d[di] = @intCast(@min(255, (@as(u32, s[si]) * 255 + a / 2) / a));
    };
    return img;
}

test fromBgra {
    // Two pixels and a padded row: opaque blue-ish, then half-transparent
    // red premultiplied to 0x40.
    const src = [_]u8{ 0xff, 0x20, 0x10, 0xff, 0, 0, 0x40, 0x80, 9, 9 };
    const img = fromBgra(&src, 2, 1, 10).?;
    defer img.release();
    try std.testing.expectEqualSlices(u8, &.{ 0x10, 0x20, 0xff, 0xff, 0x80, 0, 0, 0x80 }, img.pixels());
}
