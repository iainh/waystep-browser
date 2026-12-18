//! The dialog that edits a bookmark's name and address, drawn over the
//! page as the script dialogs are (src/script_dialog.zig). The page takes
//! no input while it shows.

const std = @import("std");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Id = ui.Id;
const Rect = ui.Rect;

pub const name_id = Id.of("bookmark-name", 0);
pub const address_id = Id.of("bookmark-address", 0);

pub const Editor = struct {
    /// The bookmark edited.
    index: usize,
    name: ui.TextField,
    address: ui.TextField,
    /// Why the last Save was refused, shown until the next.
    problem: ?[]const u8 = null,

    pub fn init(gpa: std.mem.Allocator, u: *const ui.Context, index: usize, title: []const u8, uri: []const u8) !Editor {
        const fh = u.theme.metrics.field_height;
        var e: Editor = .{
            .index = index,
            .name = ui.TextField.init(u.theme.fonts.normal, .{ .h = fh }),
            .address = ui.TextField.init(u.theme.fonts.normal, .{ .h = fh }),
        };
        errdefer e.deinit(gpa);
        try e.name.setText(gpa, title);
        try e.address.setText(gpa, uri);
        // The name chosen, to type over; the cursor at its start, as the
        // field is not laid out yet.
        e.name.select(e.name.text.items.len, 0);
        return e;
    }

    pub fn deinit(e: *Editor, gpa: std.mem.Allocator) void {
        e.name.deinit(gpa);
        e.address.deinit(gpa);
    }

    pub const Outcome = enum { none, save, cancel };

    fn labelWidth(u: *const ui.Context) i32 {
        return @max(ui.textWidth(u.theme.fonts.normal, "Name"), ui.textWidth(u.theme.fonts.normal, "Address")) + 12;
    }

    /// Where the dialog goes over `page`.
    pub fn bounds(_: *const Editor, u: *const ui.Context, page: Rect) Rect {
        const m = u.theme.metrics;
        const w: i32 = @max(160, @min(page.w - 24, @divTrunc(480 * m.row_height, 20)));
        const h = 16 + m.line_height + 12 + 2 * (m.field_height + 8) + m.line_height + 8 + m.button_height + 16;
        return .{ .x = page.x + @divTrunc(page.w - w, 2), .y = page.y + @max(12, @divTrunc(page.h - h, 3)), .w = w, .h = h };
    }

    /// Draws and handles the dialog at `r`, taking the pass's event.
    pub fn pass(e: *Editor, u: *ui.Context, r: Rect) !Outcome {
        const m = u.theme.metrics;
        const pal = &u.theme.palette;
        const f = u.theme.fonts.normal;
        u.cursor = .default;
        if (u.painting()) {
            u.fill(r, pal.gray);
            u.canvas().outline(r, pal.black);
            u.relief(r.inset(1), .raised);
        }
        if (u.focus != name_id and u.focus != address_id) u.focus = name_id;
        // Tab goes between the fields, before they see it.
        if (u.event == .key and u.event.key.key == .tab) {
            u.focus = if (u.focus == name_id) address_id else name_id;
            u.event = .none;
            u.changed = true;
        }
        var y = r.y + 16;
        u.text(u.theme.fonts.bold, r.x + 16, y, pal.black, "Edit Bookmark");
        y += m.line_height + 12;
        const lw = labelWidth(u);
        var out: Outcome = .none;
        inline for (.{ .{ "Name", name_id, &e.name }, .{ "Address", address_id, &e.address } }) |row| {
            u.text(f, r.x + 16, y + @divTrunc(m.field_height - @as(i32, @intCast(f.height)), 2), pal.black, row[0]);
            const fr: Rect = .{ .x = r.x + 16 + lw, .y = y, .w = r.w - 32 - lw, .h = m.field_height };
            if (try u.textField(row[1], row[2], fr, .{}) == .submitted) out = .save;
            y += m.field_height + 8;
        }
        if (e.problem) |p| u.text(f, r.x + 16 + lw, y, pal.black, p);
        const bh = m.button_height;
        const by = r.y + r.h - 16 - bh;
        var right = r.x + r.w - 16;
        const sw = u.buttonWidth("Save", 84);
        if (u.button(Id.of("bookmark-save", 0), .{ .x = right - sw, .y = by, .w = sw, .h = bh }, "Save", .{})) out = .save;
        right -= sw + 8;
        const cw = u.buttonWidth("Cancel", 84);
        if (u.button(Id.of("bookmark-cancel", 0), .{ .x = right - cw, .y = by, .w = cw, .h = bh }, "Cancel", .{})) out = .cancel;
        if (u.event == .key) switch (u.event.key.key) {
            .escape => out = .cancel,
            .enter => out = .save,
            else => {},
        };
        // Nothing under the dialog sees its input.
        if (u.event != .motion) u.event = .none;
        return out;
    }
};
