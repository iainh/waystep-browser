//! Why a page did not load, as its tab says it: the server cannot be
//! found or does not answer, or its certificate cannot be trusted, which
//! the user may pass over for as long as the browser runs.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const notice = @import("notice.zig");
const hostOf = @import("script_dialog.zig").hostOf;

const gpa = std.heap.c_allocator;

pub const LoadError = struct {
    uri: [:0]u8,
    title: []const u8,
    message: []u8,
    /// What the network said, under the message.
    detail: []u8,
    /// The certificate not trusted, held.
    certificate: ?*c.GTlsCertificate = null,

    pub fn create(uri: []const u8, err: *const c.GError) !LoadError {
        const host = hostOf(uri);
        const t = describe(err.domain, err.code);
        const message = try std.fmt.allocPrint(gpa, "{s}{s}{s}", .{ if (t.about_host) (if (host.len > 0) host else uri) else "", if (t.about_host) " " else "", t.message });
        errdefer gpa.free(message);
        const detail = try gpa.dupe(u8, std.mem.span(err.message));
        errdefer gpa.free(detail);
        return .{ .uri = try gpa.dupeSentinel(u8, uri, 0), .title = t.title, .message = message, .detail = detail };
    }

    pub fn untrusted(uri: []const u8, cert: *c.GTlsCertificate, flags: c.GTlsCertificateFlags) !LoadError {
        const message = try std.fmt.allocPrint(gpa, "The browser cannot be sure that this is {s}: {s} Someone may be reading what you send, such as passwords, or answering in its place.", .{ hostOf(uri), whyUntrusted(flags) });
        errdefer gpa.free(message);
        const detail = try gpa.dupe(u8, "Continue only if you know why, as with a device of your own.");
        errdefer gpa.free(detail);
        return .{
            .uri = try gpa.dupeSentinel(u8, uri, 0),
            .title = "This connection is not private",
            .message = message,
            .detail = detail,
            .certificate = @ptrCast(@alignCast(c.g_object_ref(cert))),
        };
    }

    pub fn deinit(e: *const LoadError) void {
        gpa.free(e.uri);
        gpa.free(e.message);
        gpa.free(e.detail);
        if (e.certificate) |k| c.g_object_unref(k);
    }

    pub const Outcome = enum { none, retry, leave, trust };

    /// Draws and handles it over `r`, the page's place.
    pub fn pass(e: *const LoadError, u: *ui.Context, r: ui.Rect) Outcome {
        const n: notice.Notice = .{ .title = e.title, .message = e.message, .detail = e.detail, .buttons = if (e.certificate != null) &.{ "Go Back", "Continue Anyway" } else &.{"Try Again"} };
        const i = notice.pass(u, r, n) orelse return .none;
        if (e.certificate == null) return .retry;
        return if (i == 0) .leave else .trust;
    }
};

const Text = struct { title: []const u8, message: []const u8, about_host: bool = true };

fn describe(domain: c.GQuark, code: c_int) Text {
    if (domain == c.g_resolver_error_quark()) return if (code == c.G_RESOLVER_ERROR_TEMPORARY_FAILURE)
        .{ .title = "The server can't be looked up", .message = "could not be looked up just now. Check that you are connected to the network." }
    else
        .{ .title = "The server can't be found", .message = "could not be found. Check the address for mistakes, and that you are connected to the network." };
    if (domain == c.g_io_error_quark()) switch (code) {
        c.G_IO_ERROR_CONNECTION_REFUSED => return .{ .title = "The server refused the connection", .message = "is there, but does not take connections at this address. It may be down for a while." },
        c.G_IO_ERROR_TIMED_OUT => return .{ .title = "The server took too long to answer", .message = "did not answer in time. It may be busy, or out of reach." },
        c.G_IO_ERROR_NETWORK_UNREACHABLE, c.G_IO_ERROR_HOST_UNREACHABLE => return .{ .title = "The server can't be reached", .message = "cannot be reached from this network. Check that you are connected." },
        c.G_IO_ERROR_NOT_FOUND => return .{ .title = "The file can't be found", .message = "There is no such file. It may have been moved or deleted.", .about_host = false },
        c.G_IO_ERROR_PERMISSION_DENIED => return .{ .title = "The file can't be read", .message = "You are not allowed to read this file.", .about_host = false },
        c.G_IO_ERROR_PARTIAL_INPUT, c.G_IO_ERROR_CLOSED, c.G_IO_ERROR_CONNECTION_CLOSED => return .{ .title = "The connection was cut", .message = "closed the connection before the page arrived." },
        else => {},
    };
    if (domain == c.webkit_network_error_quark() and code == c.WEBKIT_NETWORK_ERROR_FILE_DOES_NOT_EXIST) return .{ .title = "The file can't be found", .message = "There is no such file. It may have been moved or deleted.", .about_host = false };
    if (domain == c.webkit_policy_error_quark() and code == c.WEBKIT_POLICY_ERROR_CANNOT_USE_RESTRICTED_PORT) return .{ .title = "This address is blocked", .message = "is asked for at a port kept for something other than web pages, so the browser does not open it." };
    if (domain == c.g_tls_error_quark()) return .{ .title = "A private connection can't be made", .message = "could not agree with the browser on how to keep the connection private." };
    return .{ .title = "This page can't be opened", .message = "Something went wrong as the page was loading.", .about_host = false };
}

fn whyUntrusted(flags: c.GTlsCertificateFlags) []const u8 {
    if (flags & c.G_TLS_CERTIFICATE_REVOKED != 0) return "its certificate was withdrawn.";
    if (flags & c.G_TLS_CERTIFICATE_BAD_IDENTITY != 0) return "its certificate is for another site.";
    if (flags & c.G_TLS_CERTIFICATE_EXPIRED != 0) return "its certificate has expired.";
    if (flags & c.G_TLS_CERTIFICATE_NOT_ACTIVATED != 0) return "its certificate is not valid yet, unless this computer's clock is wrong.";
    if (flags & c.G_TLS_CERTIFICATE_UNKNOWN_CA != 0) return "no one the browser trusts vouches for its certificate.";
    if (flags & c.G_TLS_CERTIFICATE_INSECURE != 0) return "its certificate is too weak.";
    return "its certificate is not valid.";
}

test "an error says what happened to whom" {
    const refused: c.GError = .{ .domain = c.g_io_error_quark(), .code = c.G_IO_ERROR_CONNECTION_REFUSED, .message = @constCast("Could not connect") };
    const e = try LoadError.create("http://a.org:81/x", &refused);
    defer e.deinit();
    try std.testing.expect(std.mem.startsWith(u8, e.message, "a.org:81 is there"));
    // The other site's certificate matters more than who signed it.
    try std.testing.expectEqualStrings("its certificate is for another site.", whyUntrusted(c.G_TLS_CERTIFICATE_UNKNOWN_CA | c.G_TLS_CERTIFICATE_BAD_IDENTITY));
}
