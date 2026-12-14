//! A page's alert(), confirm(), prompt() and "leave this page?" dialogs,
//! drawn over the page as the toolkit's programs draw their dialogs. Each
//! belongs to its tab: the page waits for the answer, takes no input
//! meanwhile, and the dialog shows whenever its tab does.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Id = ui.Id;
const Rect = ui.Rect;

const gpa = std.heap.c_allocator;

pub const field_id = Id.of("script-dialog-field", 0);

pub const ScriptDialog = struct {
    dialog: *c.WebKitScriptDialog,
    kind: c.WebKitScriptDialogType,
    /// What prompt() is answered with.
    field: ui.TextField,
    /// "example.org says", or a page without a host's.
    title: []u8,

    /// Takes `d` to answer later.
    pub fn create(d: *c.WebKitScriptDialog, page_uri: []const u8, u: *const ui.Context) !*ScriptDialog {
        const s = try gpa.create(ScriptDialog);
        errdefer gpa.destroy(s);
        const host = hostOf(page_uri);
        s.* = .{
            .dialog = c.webkit_script_dialog_ref(d) orelse return error.NoDialog,
            .kind = c.webkit_script_dialog_get_dialog_type(d),
            .field = ui.TextField.init(u.theme.fonts.normal, .{ .h = u.theme.metrics.field_height }),
            .title = if (host.len > 0) try std.fmt.allocPrint(gpa, "{s} says", .{host}) else try gpa.dupe(u8, "This page says"),
        };
        if (s.kind == c.WEBKIT_SCRIPT_DIALOG_PROMPT) {
            if (c.webkit_script_dialog_prompt_get_default_text(d)) |t| try s.field.setText(gpa, std.mem.span(t));
            // All of it, typed over. The cursor goes at the start: the
            // field is not laid out yet, so one at the end would scroll
            // the text out of sight.
            s.field.select(s.field.text.items.len, 0);
        }
        return s;
    }

    /// Answers the page, OK or not, and frees the dialog.
    pub fn finish(s: *ScriptDialog, ok: bool) void {
        switch (s.kind) {
            c.WEBKIT_SCRIPT_DIALOG_CONFIRM, c.WEBKIT_SCRIPT_DIALOG_BEFORE_UNLOAD_CONFIRM => c.webkit_script_dialog_confirm_set_confirmed(s.dialog, @intFromBool(ok)),
            // A prompt cancelled answers null, which is not setting it.
            c.WEBKIT_SCRIPT_DIALOG_PROMPT => if (ok) {
                const z = gpa.dupeSentinel(u8, s.field.text.items, 0) catch "";
                defer if (z.len > 0) gpa.free(z);
                c.webkit_script_dialog_prompt_set_text(s.dialog, z.ptr);
            },
            else => {},
        }
        c.webkit_script_dialog_close(s.dialog);
        c.webkit_script_dialog_unref(s.dialog);
        s.field.deinit(gpa);
        gpa.free(s.title);
        gpa.destroy(s);
    }

    pub const Outcome = enum { none, ok, cancel };

    fn message(s: *const ScriptDialog) []const u8 {
        if (s.kind == c.WEBKIT_SCRIPT_DIALOG_BEFORE_UNLOAD_CONFIRM)
            return "This page is asking you to confirm that you want to leave. Information you entered may not be saved.";
        return std.mem.span(c.webkit_script_dialog_get_message(s.dialog) orelse return "");
    }

    /// Where the dialog goes over `page`, centred.
    pub fn bounds(s: *const ScriptDialog, u: *const ui.Context, page: Rect) Rect {
        const m = u.theme.metrics;
        // 440 wide at the 20-pixel row dialogs were drawn for.
        const w: i32 = @max(120, @min(page.w - 24, @divTrunc(440 * m.row_height, 20)));
        const field_h = if (s.kind == c.WEBKIT_SCRIPT_DIALOG_PROMPT) m.field_height + 12 else 0;
        const fixed = 16 + m.line_height + 8 + 12 + field_h + m.button_height + 16;
        const text_h = @min(u.wrapHeight(null, w - 24, s.message()), @max(m.line_height, page.h - 24 - fixed));
        const h = fixed + text_h;
        return .{ .x = page.x + @divTrunc(page.w - w, 2), .y = page.y + @max(12, @divTrunc(page.h - h, 3)), .w = w, .h = h };
    }

    /// Draws and handles the dialog at `r`, taking the pass's event.
    pub fn pass(s: *ScriptDialog, u: *ui.Context, r: Rect) !Outcome {
        const m = u.theme.metrics;
        const pal = &u.theme.palette;
        u.cursor = .default;
        if (u.painting()) {
            u.fill(r, pal.gray);
            u.canvas().outline(r, pal.black);
            u.relief(r.inset(1), .raised);
        }
        var y = r.y + 16;
        u.text(u.theme.fonts.bold, r.x + 16, y, pal.black, s.title);
        y += m.line_height + 8;
        const bh = m.button_height;
        const prompt = s.kind == c.WEBKIT_SCRIPT_DIALOG_PROMPT;
        const field_h = if (prompt) m.field_height + 12 else 0;
        const text_h = r.h - (16 + m.line_height + 8 + 12 + field_h + bh + 16);
        u.label(.{ .x = r.x + 12, .y = y, .w = r.w - 24, .h = text_h }, s.message(), .{ .wrap = true });
        y += text_h + 12;
        var out: Outcome = .none;
        if (prompt) {
            if (u.focus == null) u.focus = field_id;
            if (try u.textField(field_id, &s.field, .{ .x = r.x + 16, .y = y, .w = r.w - 32, .h = m.field_height }, .{}) == .submitted) out = .ok;
        }
        const labels: [2][]const u8 = switch (s.kind) {
            c.WEBKIT_SCRIPT_DIALOG_ALERT => .{ "", "OK" },
            c.WEBKIT_SCRIPT_DIALOG_BEFORE_UNLOAD_CONFIRM => .{ "Stay on Page", "Leave Page" },
            else => .{ "Cancel", "OK" },
        };
        const by = r.y + r.h - 16 - bh;
        var right = r.x + r.w - 16;
        const ok_w = u.buttonWidth(labels[1], 84);
        if (u.button(Id.of("script-dialog-ok", 0), .{ .x = right - ok_w, .y = by, .w = ok_w, .h = bh }, labels[1], .{})) out = .ok;
        right -= ok_w + 8;
        if (labels[0].len > 0) {
            const cw = u.buttonWidth(labels[0], 84);
            if (u.button(Id.of("script-dialog-cancel", 0), .{ .x = right - cw, .y = by, .w = cw, .h = bh }, labels[0], .{})) out = .cancel;
        }
        if (u.event == .key) switch (u.event.key.key) {
            .escape => out = if (s.kind == c.WEBKIT_SCRIPT_DIALOG_ALERT) .ok else .cancel,
            .enter => out = .ok,
            else => {},
        };
        // Nothing under the dialog sees its input.
        if (u.event != .motion) u.event = .none;
        return out;
    }
};

/// The host in `uri`, or "" for one without, such as a file.
pub fn hostOf(uri: []const u8) []const u8 {
    const start = (std.mem.indexOf(u8, uri, "://") orelse return "") + 3;
    const rest = uri[start..];
    var host = rest[0 .. std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len];
    if (std.mem.lastIndexOfScalar(u8, host, '@')) |at| host = host[at + 1 ..];
    return host;
}

test hostOf {
    try std.testing.expectEqualStrings("example.org", hostOf("https://example.org/a?b"));
    try std.testing.expectEqualStrings("example.org:8080", hostOf("http://user:pw@example.org:8080"));
    try std.testing.expectEqualStrings("", hostOf("file:///tmp/x.html"));
    try std.testing.expectEqualStrings("", hostOf("about:blank"));
}
