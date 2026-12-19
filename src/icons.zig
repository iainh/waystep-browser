//! The toolbar's and the Settings window's icons, from the user's icon theme (the toolkit's
//! icon_theme finds them: the theme, the themes it inherits, Adwaita,
//! then hicolor), loaded once each and kept. An SVG is drawn at twice
//! the size asked for, so it stays sharp on outputs that scale; the
//! window scales it down where they do not.

const std = @import("std");
const toolkit = @import("toolkit");
const raster = toolkit.raster;
const icon_theme = toolkit.icon_theme;

const gpa = std.heap.c_allocator;

/// The icons the browser draws, by theme name.
pub const Name = enum {
    @"go-previous",
    @"go-next",
    @"view-refresh",
    @"process-stop",
    starred,
    @"non-starred",
    @"go-home",
    @"open-menu",
    // The blocker's switch: on and off for the site.
    @"security-high",
    @"security-low",
    // The Settings window's sections.
    @"preferences-system",
    @"system-search",
    @"preferences-system-privacy",
    @"package-x-generic",
    // The address field's list: a page without an icon of its own.
    @"text-html",
    // The address field's padlock, shut and open.
    @"channel-secure-symbolic",
    @"channel-insecure-symbolic",
};

pub const Icons = struct {
    lookup: icon_theme.Lookup,
    px: u32,
    /// Each icon and a faded copy for a disabled button; null for one no
    /// theme has, or not loaded yet.
    loaded: [count]?[2]*raster.Image = @splat(null),
    tried: [count]bool = @splat(false),

    const count = @typeInfo(Name).@"enum".field_names.len;

    /// Icons `px` logical pixels square.
    pub fn init(io: std.Io, env: *const std.process.Environ.Map, home: []const u8, px: u32) Icons {
        const theme = icon_theme.userTheme(gpa, io, env, home) catch null;
        defer if (theme) |t| gpa.free(t);
        return .{ .lookup = .init(gpa, io, env, home, theme orelse "Adwaita", &.{"Adwaita"}), .px = px };
    }

    /// Icon `n`, faded when not `enabled`; null when no theme draws it.
    pub fn get(ic: *Icons, n: Name, enabled: bool) ?*raster.Image {
        const i = @intFromEnum(n);
        if (!ic.tried[i]) {
            ic.tried[i] = true;
            ic.loaded[i] = ic.load(@tagName(n));
        }
        const pair = ic.loaded[i] orelse return null;
        return pair[@intFromBool(!enabled)];
    }

    fn load(ic: *Icons, name: []const u8) ?[2]*raster.Image {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = ic.lookup.find(name, ic.px, &buf) orelse return null;
        const img = raster.loadImage(gpa, path, .{ .svg_size = 2 * ic.px }) catch return null;
        const faded = fade(img) orelse {
            img.release();
            return null;
        };
        return .{ img, faded };
    }
};

/// A copy of `img` at 40% opacity.
fn fade(img: *raster.Image) ?*raster.Image {
    const out = raster.Image.create(gpa, img.width, img.height, true) catch return null;
    const src = img.pixels();
    const dst = out.pixels();
    const ch = img.channels();
    var i: usize = 0;
    var o: usize = 0;
    while (i < src.len) : ({
        i += ch;
        o += 4;
    }) {
        @memcpy(dst[o..][0..3], src[i..][0..3]);
        const a: u32 = if (ch == 4) src[i + 3] else 255;
        dst[o + 3] = @intCast(a * 2 / 5);
    }
    return out;
}
