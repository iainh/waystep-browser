//! The Add-ons section of the Settings window: whether add-ons update
//! by themselves; each installed add-on with its icon, name, version and description,
//! a switch that turns it on or off, Options when it has an options
//! page, Remove, and Update when a newer version was found; a field
//! that installs one from a path or address; Check for Updates and
//! Update All; and, over them, the question whether to install an add-on
//! downloaded or read, with what it asks for.

const std = @import("std");
const Allocator = std.mem.Allocator;
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Id = ui.Id;
const Rect = ui.Rect;
const addons = @import("addons.zig");
const addon_updates = @import("addon_updates.zig");

pub const path_id = Id.of("addons-path", 0);

pub const Page = struct {
    path: ui.TextField,
    /// What the last install or removal came to.
    note: [512]u8 = undefined,
    note_len: usize = 0,
    /// The rows' scroll position.
    top: usize = 0,
    /// Check for Updates was pressed: the note says what it found.
    checked: bool = false,

    pub fn init(gpa: Allocator, u: *const ui.Context) !Page {
        _ = gpa;
        return .{ .path = ui.TextField.init(u.theme.fonts.normal, .{ .h = u.theme.metrics.field_height }) };
    }

    pub fn deinit(p: *Page, gpa: Allocator) void {
        p.path.deinit(gpa);
    }

    pub fn setNote(p: *Page, s: []const u8) void {
        const n = @min(s.len, p.note.len);
        @memcpy(p.note[0..n], s[0..n]);
        p.note_len = n;
    }

    pub fn setNoteFmt(p: *Page, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(&p.note, fmt, args) catch p.note[0..];
        p.note_len = s.len;
    }

    /// An add-on was installed from the field: says so, with what it
    /// asks for.
    pub fn installed(p: *Page, a: *const addons.AddOn, e: *const addons.Engine) void {
        var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer arena.deinit();
        const perms = e.permissionSummary(arena.allocator(), a) catch "";
        p.setNoteFmt("Installed {s} {s}. It may use: {s}", .{ a.name, a.manifest.version, if (perms.len > 0) perms else "nothing beyond its own pages" });
        p.path.setText(std.heap.c_allocator, "") catch {};
    }

    pub const Outcome = union(enum) { none, close, install, confirm, cancel, check, update_all, auto_update, toggle: usize, options: usize, remove: usize, update: usize };

    /// Draws and handles the page in `r`, taking the pass's event.
    /// `auto` is the setting that updates add-ons daily; `auto_update`
    /// says it was changed.
    pub fn pass(p: *Page, u: *ui.Context, r: Rect, e: *addons.Engine, updates: ?*addon_updates.Updates, pending: ?*addons.Staged, auto: *bool) !Outcome {
        const pal = &u.theme.palette;
        const f = u.theme.fonts.normal;
        const m = u.theme.metrics;
        const bh = m.button_height;
        u.cursor = .default;
        u.fill(r, pal.gray);
        var out: Outcome = .none;
        u.text(u.theme.fonts.bold, r.x + 12, r.y + 12 + @divTrunc(bh - m.line_height, 2), pal.black, "Add-ons");
        var hx = r.x + r.w - 4;
        if (updates) |up| {
            const busy = up.checking();
            const check = if (busy) "Checking…" else "Check for Updates";
            const cw = u.buttonWidth(check, 70);
            hx -= cw + 8;
            if (u.button(Id.of("addons-check", 0), .{ .x = hx, .y = r.y + 12, .w = cw, .h = bh }, check, .{ .enabled = !busy and e.addons.items.len > 0 })) out = .check;
            const n = up.available();
            if (n > 1) {
                const aw = u.buttonWidth("Update All", 70);
                hx -= aw + 8;
                if (u.button(Id.of("addons-update-all", 0), .{ .x = hx, .y = r.y + 12, .w = aw, .h = bh }, "Update All", .{})) out = .update_all;
            }
        }
        var y = r.y + 12 + bh + 12;
        u.fill(.{ .x = r.x, .y = y - 1, .w = r.w, .h = 1 }, pal.outline);
        y += 12;
        const x = r.x + 24;
        const inner = @min(r.w - 48, 760);
        if (pending) |st| {
            // What it is and asks for, and whether to install it.
            var qbuf: [400]u8 = undefined;
            const q = if (st.replaces) |old|
                std.fmt.bufPrint(&qbuf, "Update {s} from {s} to {s}?", .{ clip(st.name, 160), clip(old, 40), clip(st.manifest.version, 40) }) catch ""
            else
                std.fmt.bufPrint(&qbuf, "Add {s} {s}?", .{ clip(st.name, 200), clip(st.manifest.version, 40) }) catch "";
            var dbuf: [1200]u8 = undefined;
            const d = if (st.replaces != null)
                (if (st.new_permissions.len > 0) std.fmt.bufPrint(&dbuf, "It now also asks for: {s}", .{clip(st.new_permissions, 1100)}) catch "" else "It asks for nothing new.")
            else
                std.fmt.bufPrint(&dbuf, "It may use: {s}", .{if (st.permissions.len > 0) clip(st.permissions, 1100) else "nothing beyond its own pages"}) catch "";
            const dh = u.wrapHeight(f, inner - 16, d);
            const box: Rect = .{ .x = x - 8, .y = y, .w = inner + 16, .h = 8 + m.line_height + 4 + dh + 8 + bh + 10 };
            u.fill(box, pal.white);
            if (u.painting()) u.canvas().outline(box, pal.outline);
            u.text(u.theme.fonts.bold, x, y + 8, pal.black, q);
            u.label(.{ .x = x - 4, .y = y + 8 + m.line_height + 4, .w = inner - 8, .h = dh }, d, .{ .wrap = true });
            const by = box.y + box.h - bh - 10;
            const ok = if (st.replaces != null) "Update" else "Add";
            const ow = u.buttonWidth(ok, 70);
            if (u.button(Id.of("addons-confirm", 0), .{ .x = x, .y = by, .w = ow, .h = bh }, ok, .{})) out = .confirm;
            const cw = u.buttonWidth("Cancel", 70);
            if (u.button(Id.of("addons-cancel", 0), .{ .x = x + ow + 8, .y = by, .w = cw, .h = bh }, "Cancel", .{})) out = .cancel;
            y += box.h + 12;
        }
        // Install from a path or address.
        const ty = @divTrunc(bh - @as(i32, @intCast(f.height)), 2);
        const lbl = "Install from file or address";
        u.text(f, x, y + ty, pal.black, lbl);
        const lw = ui.textWidth(f, lbl) + 12;
        const iw = u.buttonWidth("Install", 70);
        const fw = @max(80, inner - lw - iw - 8);
        if (try u.textField(path_id, &p.path, .{ .x = x + lw, .y = y + @divTrunc(bh - m.field_height, 2), .w = fw, .h = m.field_height }, .{ .placeholder = "/path/to/add-on.xpi or https://…" }) == .submitted) out = .install;
        if (u.button(Id.of("addons-install", 0), .{ .x = x + lw + fw + 8, .y = y, .w = iw, .h = bh }, "Install", .{})) out = .install;
        y += bh + 8;
        const al = "Update add-ons automatically";
        if (u.checkBox(Id.of("addons-auto", 0), .{ .x = x, .y = y, .w = u.checkWidth(al), .h = bh }, al, auto)) out = .auto_update;
        y += bh + 8;
        if (p.note_len > 0) {
            const nh = u.wrapHeight(f, inner, p.note[0..p.note_len]);
            u.label(.{ .x = x - 4, .y = y, .w = inner, .h = nh }, p.note[0..p.note_len], .{ .wrap = true });
            y += nh + 4;
        }
        y += 8;
        const list = e.addons.items;
        if (list.len == 0) u.text(f, x, y, pal.dark_gray, "No add-ons are installed.");
        // One row each: icon, name and version, description, buttons.
        const icon_px: i32 = 32;
        const row_h = 2 * @as(i32, @intCast(f.height)) + bh + 24;
        const visible: usize = @intCast(@max(1, @divTrunc(r.y + r.h - y, row_h)));
        if (u.event == .scroll and r.contains(u.pointer)) {
            const s = u.event.scroll;
            if (s > 0 and p.top + visible < list.len) p.top += 1;
            if (s < 0 and p.top > 0) p.top -= 1;
        }
        if (p.top >= list.len) p.top = list.len -| 1;
        for (list[p.top..], p.top..) |a, i| {
            if (y + row_h > r.y + r.h) break;
            const row: Rect = .{ .x = x - 8, .y = y, .w = inner + 16, .h = row_h - 8 };
            u.fill(row, pal.white);
            u.fill(.{ .x = row.x, .y = row.y + row.h - 1, .w = row.w, .h = 1 }, pal.outline);
            if (a.icon) |img| u.image(img, .{ .x = x, .y = y + 8, .w = icon_px, .h = icon_px });
            const tx = x + icon_px + 12;
            var buf: [256]u8 = undefined;
            var name_buf: [256]u8 = undefined;
            const name = std.fmt.bufPrint(&name_buf, "{s}  {s}{s}", .{ a.name[0..@min(a.name.len, 180)], a.manifest.version[0..@min(a.manifest.version.len, 40)], if (a.enabled) "" else "  (off)" }) catch a.name;
            u.text(u.theme.fonts.bold, tx, y + 6, if (a.enabled) pal.black else pal.dark_gray, ui.fit(u.theme.fonts.bold, name, inner - icon_px - 12, &buf));
            u.text(f, tx, y + 8 + @as(i32, @intCast(f.height)), pal.dark_gray, ui.fit(f, a.description, inner - icon_px - 12, &buf));
            var bx = tx;
            const by = y + 12 + 2 * @as(i32, @intCast(f.height));
            const sw_label = if (a.enabled) "Turn Off" else "Turn On";
            const sw = u.buttonWidth(sw_label, 80);
            if (u.button(Id.of("addon-toggle", i), .{ .x = bx, .y = by, .w = sw, .h = bh }, sw_label, .{})) out = .{ .toggle = i };
            bx += sw + 6;
            if (a.manifest.options_page != null) {
                const ow = u.buttonWidth("Options", 70);
                if (u.button(Id.of("addon-options", i), .{ .x = bx, .y = by, .w = ow, .h = bh }, "Options", .{ .enabled = a.enabled })) out = .{ .options = i };
                bx += ow + 6;
            }
            const rw = u.buttonWidth("Remove", 70);
            if (u.button(Id.of("addon-remove", i), .{ .x = bx, .y = by, .w = rw, .h = bh }, "Remove", .{})) out = .{ .remove = i };
            bx += rw + 12;
            // What the last check for updates found.
            if (updates) |up| if (up.status(a.id)) |st| {
                var sbuf: [200]u8 = undefined;
                switch (st) {
                    .available => |o| {
                        const l = std.fmt.bufPrint(&sbuf, "Update to {s}", .{clip(o.version, 40)}) catch "Update";
                        const uw = u.buttonWidth(l, 70);
                        if (u.button(Id.of("addon-update", i), .{ .x = bx, .y = by, .w = uw, .h = bh }, l, .{})) out = .{ .update = i };
                    },
                    else => {
                        const l = switch (st) {
                            .checking => "Checking for updates…",
                            .downloading => "Downloading the update…",
                            .current => "Up to date",
                            .failed => |why| std.fmt.bufPrint(&sbuf, "Not checked: {s}", .{clip(why, 160)}) catch "Not checked",
                            .available => unreachable,
                        };
                        u.text(f, bx, by + ty, pal.dark_gray, ui.fit(f, l, @max(0, x + inner - bx), &buf));
                    },
                }
            };
            y += row_h;
        }
        if (u.event == .key and u.event.key.key == .escape) out = if (pending != null) .cancel else .close;
        // Nothing under the page sees its input.
        if (u.event != .motion) u.event = .none;
        return out;
    }
};

/// `s`, cut to at most `n` bytes.
fn clip(s: []const u8, n: usize) []const u8 {
    return s[0..@min(s.len, n)];
}
