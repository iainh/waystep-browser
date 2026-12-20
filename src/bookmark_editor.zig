//! The dialog that edits a bookmark's name, address and folder, or a
//! folder's name and the folder it is in, drawn over the page as the
//! script dialogs are
//! (src/script_dialog.zig). The page takes no input while it shows.

const std = @import("std");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Id = ui.Id;
const Rect = ui.Rect;
const Bookmarks = @import("bookmarks.zig").Bookmarks;

pub const name_id = Id.of("bookmark-name", 0);
pub const address_id = Id.of("bookmark-address", 0);
const folder_id = Id.of("bookmark-folder", 0);

/// What the folder pop-up offers before the folders.
const on_bar = "Bookmarks Bar";
/// The most folders the pop-up lists.
const max_folders = 63;

/// The folders the pop-up lists: their names, indented by how deep they
/// are, after the bar's, and where they are.
const Folders = struct {
    names: [1 + max_folders][]const u8 = undefined,
    at: [max_folders]usize = undefined,
    n: usize = 0,
    text: [4096]u8 = undefined,

    /// `b`'s folders but `skip` and what it holds, in `fs`.
    fn list(fs: *Folders, b: *const Bookmarks, skip: ?usize) void {
        fs.names[0] = on_bar;
        var used: usize = 0;
        for (b.items.items, 0..) |entry, i| {
            if (!entry.folder or fs.n == max_folders) continue;
            if (skip) |s| if (i >= s and i < b.end(s)) continue;
            const pad = @min(3 * entry.depth, 60);
            const name = std.fmt.bufPrint(fs.text[used..], "{[s]s:>[w]}{[t]s}", .{ .s = "", .w = pad, .t = if (entry.title.len > 0) entry.title else " " }) catch break;
            used += name.len;
            fs.names[1 + fs.n] = name;
            fs.at[fs.n] = i;
            fs.n += 1;
        }
    }
};

pub const Editor = struct {
    /// The bookmark or folder edited, or null for a folder to add.
    index: ?usize,
    /// A folder is named; it has no address.
    folder: bool,
    name: ui.TextField,
    address: ui.TextField,
    /// The folder pop-up's choice: 0 the bar, 1 + k the k-th folder.
    choice: usize = 0,
    /// Why the last Save was refused, shown until the next.
    problem: ?[]const u8 = null,

    /// The dialog for entry `index` of `b`, or, when null, a new folder.
    pub fn init(gpa: std.mem.Allocator, u: *const ui.Context, b: *const Bookmarks, index: ?usize) !Editor {
        const fh = u.theme.metrics.field_height;
        var e: Editor = .{
            .index = index,
            .folder = if (index) |i| b.items.items[i].folder else true,
            .name = ui.TextField.init(u.theme.fonts.normal, .{ .h = fh }),
            .address = ui.TextField.init(u.theme.fonts.normal, .{ .h = fh }),
        };
        errdefer e.deinit(gpa);
        if (index) |i| {
            const entry = b.items.items[i];
            try e.name.setText(gpa, entry.title);
            try e.address.setText(gpa, entry.uri);
            if (b.folderOf(i)) |f| {
                var fs: Folders = .{};
                fs.list(b, e.skipped());
                for (fs.at[0..fs.n], 0..) |fi, k| if (fi == f) {
                    e.choice = 1 + k;
                };
            }
        } else try e.name.setText(gpa, "New Folder");
        // The name chosen, to type over; the cursor at its start, as the
        // field is not laid out yet.
        e.name.select(e.name.text.items.len, 0);
        return e;
    }

    pub fn deinit(e: *Editor, gpa: std.mem.Allocator) void {
        e.name.deinit(gpa);
        e.address.deinit(gpa);
    }

    /// The folder the pop-up leaves out, with what it holds: the one
    /// edited, which cannot go into itself.
    fn skipped(e: *const Editor) ?usize {
        return if (e.folder) e.index else null;
    }

    /// The folder chosen, null for the bar.
    pub fn chosenFolder(e: *const Editor, b: *const Bookmarks) ?usize {
        var fs: Folders = .{};
        fs.list(b, e.skipped());
        return if (e.choice > 0 and e.choice <= fs.n) fs.at[e.choice - 1] else null;
    }

    pub const Outcome = enum { none, save, cancel };

    fn labelWidth(u: *const ui.Context) i32 {
        const f = u.theme.fonts.normal;
        return @max(ui.textWidth(f, "Name"), ui.textWidth(f, "Address"), ui.textWidth(f, "Folder")) + 12;
    }

    fn rows(e: *const Editor) i32 {
        return if (e.folder) 2 else 3;
    }

    /// Where the dialog goes over `page`.
    pub fn bounds(e: *const Editor, u: *const ui.Context, page: Rect) Rect {
        const m = u.theme.metrics;
        const w: i32 = @max(160, @min(page.w - 24, @divTrunc(480 * m.row_height, 20)));
        const h = 16 + m.line_height + 12 + e.rows() * (m.field_height + 8) + m.line_height + 8 + m.button_height + 16;
        return .{ .x = page.x + @divTrunc(page.w - w, 2), .y = page.y + @max(12, @divTrunc(page.h - h, 3)), .w = w, .h = h };
    }

    /// Draws and handles the dialog at `r`, taking the pass's event;
    /// `b` gives the folders to choose from.
    pub fn pass(e: *Editor, u: *ui.Context, r: Rect, b: *const Bookmarks) !Outcome {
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
        if (e.folder and u.focus == address_id) u.focus = name_id;
        // Tab goes between the fields, before they see it.
        if (u.event == .key and u.event.key.key == .tab) {
            u.focus = if (u.focus == name_id and !e.folder) address_id else name_id;
            u.event = .none;
            u.changed = true;
        }
        var y = r.y + 16;
        const title = if (!e.folder) "Edit Bookmark" else if (e.index == null) "New Folder" else "Edit Folder";
        u.text(u.theme.fonts.bold, r.x + 16, y, pal.black, title);
        y += m.line_height + 12;
        const lw = labelWidth(u);
        const fr_x = r.x + 16 + lw;
        const fr_w = r.w - 32 - lw;
        const label_dy = @divTrunc(m.field_height - @as(i32, @intCast(f.height)), 2);
        var out: Outcome = .none;
        inline for (.{ .{ "Name", name_id, &e.name }, .{ "Address", address_id, &e.address } }) |row| {
            if (row[1] != address_id or !e.folder) {
                u.text(f, r.x + 16, y + label_dy, pal.black, row[0]);
                if (try u.textField(row[1], row[2], .{ .x = fr_x, .y = y, .w = fr_w, .h = m.field_height }, .{}) == .submitted) out = .save;
                y += m.field_height + 8;
            }
        }
        {
            var fs: Folders = .{};
            fs.list(b, e.skipped());
            u.text(f, r.x + 16, y + label_dy, pal.black, "Folder");
            const ph = m.button_height;
            _ = try u.popUp(folder_id, .{ .x = fr_x, .y = y + @divTrunc(m.field_height - ph, 2), .w = fr_w, .h = ph }, &e.choice, .{ .items = fs.names[0 .. 1 + fs.n], .enabled = fs.n > 0 });
            y += m.field_height + 8;
        }
        if (e.problem) |p| u.text(f, fr_x, y, pal.black, p);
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
