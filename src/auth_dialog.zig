//! The name and password a server or a proxy asks for (HTTP
//! authentication), drawn over the page as its script dialogs are. The
//! page waits for the answer; what is typed is kept until the browser
//! quits, or, with Remember checked, in the keyring, when WebKit was
//! built to keep logins there and the window is not private.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Id = ui.Id;
const Rect = ui.Rect;

const gpa = std.heap.c_allocator;

pub const user_id = Id.of("auth-user", 0);
pub const password_id = Id.of("auth-password", 0);
const remember_id = Id.of("auth-remember", 0);
const remember_label = "Remember this username and password";

fn text(s: [*c]const u8) []const u8 {
    return if (s == null) "" else std.mem.span(s);
}

pub const AuthDialog = struct {
    request: *c.WebKitAuthenticationRequest,
    user: ui.TextField,
    password: ui.TextField,
    message: []u8,
    /// Remember can be checked, and is.
    can_remember: bool,
    remember: bool,

    /// Takes `r` to answer later. `secure`: the page came over TLS;
    /// `name`: the one typed last time, empty when none was.
    pub fn create(r: *c.WebKitAuthenticationRequest, u: *const ui.Context, secure: bool, name: []const u8) !*AuthDialog {
        const a = try gpa.create(AuthDialog);
        errdefer gpa.destroy(a);
        const host = text(c.webkit_authentication_request_get_host(r));
        const realm = text(c.webkit_authentication_request_get_realm(r));
        const proxy = c.webkit_authentication_request_is_for_proxy(r) != 0;
        const field = ui.TextField.init(u.theme.fonts.normal, .{ .h = u.theme.metrics.field_height });
        // The login kept for the site, which the server turned down
        // when this is a retry: its name is given again, and what is
        // typed is kept in its place.
        const kept = c.webkit_authentication_request_get_proposed_credential(r);
        defer if (kept) |k| c.webkit_credential_free(k);
        const kept_name = if (kept) |k| text(c.webkit_credential_get_username(k)) else "";
        a.* = .{
            .can_remember = c.webkit_authentication_request_can_save_credentials(r) != 0,
            .remember = kept != null,
            .request = @ptrCast(@alignCast(c.g_object_ref(r))),
            .user = field,
            .password = field,
            .message = std.fmt.allocPrint(gpa, "{s}{s}{s} asks for a username and password{s}{s}{s}.{s}", .{
                if (c.webkit_authentication_request_is_retry(r) != 0) "That username and password were not accepted. " else "",
                if (proxy) "The proxy " else "",
                host,
                if (realm.len > 0) " for \u{201c}" else "",
                realm,
                if (realm.len > 0) "\u{201d}" else "",
                if (secure or proxy) "" else " They will be sent without encryption.",
            }) catch |e| {
                c.g_object_unref(r);
                return e;
            },
        };
        a.password.secure = true;
        // After a mistake in the password, only that is typed again.
        if (c.webkit_authentication_request_is_retry(r) != 0) a.user.setText(gpa, if (kept_name.len > 0) kept_name else name) catch {};
        return a;
    }

    /// The field to begin typing in.
    pub fn firstField(a: *const AuthDialog) Id {
        return if (a.user.text.items.len > 0) password_id else user_id;
    }

    /// Answers the server with what was typed.
    pub fn accept(a: *AuthDialog) void {
        const name = gpa.dupeSentinel(u8, a.user.text.items, 0) catch return a.cancel();
        defer gpa.free(name);
        const pass_z = gpa.dupeSentinel(u8, a.password.text.items, 0) catch return a.cancel();
        defer {
            std.crypto.secureZero(u8, pass_z);
            gpa.free(pass_z);
        }
        // WebKit keeps a permanent one in the keyring once the server
        // accepts it.
        const k = c.webkit_credential_new(name.ptr, pass_z.ptr, if (a.can_remember and a.remember) c.WEBKIT_CREDENTIAL_PERSISTENCE_PERMANENT else c.WEBKIT_CREDENTIAL_PERSISTENCE_FOR_SESSION);
        defer c.webkit_credential_free(k);
        c.webkit_authentication_request_authenticate(a.request, k);
    }

    /// Goes without: the server's own page for that shows.
    pub fn cancel(a: *AuthDialog) void {
        c.webkit_authentication_request_authenticate(a.request, null);
    }

    /// Frees it, once the request was answered or given up.
    pub fn destroy(a: *AuthDialog) void {
        std.crypto.secureZero(u8, a.password.text.items);
        a.user.deinit(gpa);
        a.password.deinit(gpa);
        gpa.free(a.message);
        c.g_object_unref(a.request);
        gpa.destroy(a);
    }

    pub fn bounds(a: *const AuthDialog, u: *const ui.Context, page: Rect) Rect {
        const m = u.theme.metrics;
        const w = @divTrunc(440 * m.row_height, 20);
        const text_h = u.wrapHeight(null, @min(w, page.w - 24) - 24, a.message);
        const margin = ui.Context.dialog_margin;
        const check_h = if (a.can_remember) m.button_height + 8 else 0;
        return ui.Context.dialogRect(page, w, margin + m.line_height + 8 + text_h + 12 + 2 * (m.field_height + 8) + check_h + 4 + m.button_height + margin);
    }

    /// Draws and handles it at `r`, taking the pass's event.
    pub fn pass(a: *AuthDialog, u: *ui.Context, r: Rect) !ui.Context.DialogAnswer {
        const m = u.theme.metrics;
        const f = u.theme.fonts.normal;
        if (u.focus != user_id and u.focus != password_id and u.event != .press) u.focus = a.firstField();
        // Tab goes between the fields, before they see it.
        if (u.event == .key and u.event.key.key == .tab) {
            u.focus = if (u.focus == user_id) password_id else user_id;
            u.event = .none;
            u.changed = true;
        }
        var y = u.dialogFrame(r, "Sign In") + 8;
        const text_h = u.wrapHeight(null, r.w - 24, a.message);
        u.label(.{ .x = r.x + 12, .y = y, .w = r.w - 24, .h = text_h }, a.message, .{ .wrap = true });
        y += text_h + 12;
        const x = r.x + ui.Context.dialog_margin;
        const lw = @max(ui.textWidth(f, "Username"), ui.textWidth(f, "Password")) + 12;
        var submitted = false;
        inline for (.{ .{ "Username", user_id, "user" }, .{ "Password", password_id, "password" } }) |row| {
            if (u.painting()) u.text(f, x, y + @divTrunc(m.field_height - @as(i32, @intCast(f.height)), 2), u.theme.palette.black, row[0]);
            if (try u.textField(row[1], &@field(a, row[2]), .{ .x = x + lw, .y = y, .w = r.w - 2 * ui.Context.dialog_margin - lw, .h = m.field_height }, .{}) == .submitted) {
                // Return in the name goes on to the password.
                if (comptime std.mem.eql(u8, row[2], "user")) {
                    u.focus = password_id;
                    u.changed = true;
                } else submitted = true;
            }
            y += m.field_height + 8;
        }
        if (a.can_remember) _ = u.checkBox(remember_id, .{ .x = x + lw, .y = y, .w = u.checkWidth(remember_label), .h = m.button_height }, remember_label, &a.remember);
        const answer = u.dialogButtons(.of("auth", 0), r, "Sign In", "Cancel", .{});
        return if (submitted) .ok else answer;
    }
};
