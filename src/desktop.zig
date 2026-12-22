//! What the browser asks of the desktop over the session bus: the file
//! chooser of its portal, for pages that take files and for saving
//! downloads where the user says; the notification service; and the
//! browser already running, which opens the addresses a second one is
//! started with.

const std = @import("std");
const c = @import("c");

const gpa = std.heap.c_allocator;

var bus_tried = false;
var the_bus: ?*c.GDBusConnection = null;

/// The session bus, or null when there is none.
pub fn bus() ?*c.GDBusConnection {
    if (!bus_tried) {
        bus_tried = true;
        the_bus = c.g_bus_get_sync(c.G_BUS_TYPE_SESSION, null, null);
        // The browser outlives its bus.
        if (the_bus) |b| c.g_dbus_connection_set_exit_on_close(b, 0);
    }
    return the_bus;
}

fn vtype(comptime s: [:0]const u8) *const c.GVariantType {
    return @ptrCast(s.ptr);
}

fn tuple(children: []const ?*c.GVariant) ?*c.GVariant {
    return c.g_variant_new_tuple(@ptrCast(children.ptr), children.len);
}

// ---- the file chooser ----

pub const ChooserOptions = struct {
    title: [:0]const u8,
    /// The window it is for, as xdg-foreign names it; empty for none.
    parent: []const u8 = "",
    /// Several files may be chosen.
    multiple: bool = false,
    /// The types the page takes; all when empty.
    mimes: []const [:0]const u8 = &.{},
    /// Saves a file, named and put here at first, instead.
    save: ?struct { name: [:0]const u8, folder: [:0]const u8 } = null,
};

pub const Chosen = union(enum) {
    /// Their full paths, good during the call.
    files: []const [:0]const u8,
    cancelled,
    /// The desktop has no file chooser.
    unavailable,
};

pub const ChosenFn = *const fn (ctx: *anyopaque, what: Chosen) void;

const portal_name = "org.freedesktop.portal.Desktop";
const portal_path = "/org/freedesktop/portal/desktop";

const Chooser = struct {
    ctx: *anyopaque,
    done: ChosenFn,
    subscription: c_uint = 0,
    /// The request whose answer it listens for.
    path: ?[*:0]u8 = null,

    fn listen(k: *Chooser, path: [*:0]const u8) void {
        const b = the_bus.?;
        // An answer on its way would be lost by listening anew.
        if (k.path) |p| if (std.mem.orderZ(u8, p, path) == .eq) return;
        c.g_free(k.path);
        k.path = c.g_strdup(path);
        if (k.subscription != 0) c.g_dbus_connection_signal_unsubscribe(b, k.subscription);
        k.subscription = c.g_dbus_connection_signal_subscribe(b, portal_name, "org.freedesktop.portal.Request", "Response", path, null, c.G_DBUS_SIGNAL_FLAGS_NONE, &onResponse, k, null);
    }

    fn finish(k: *Chooser, what: Chosen) void {
        c.g_dbus_connection_signal_unsubscribe(the_bus.?, k.subscription);
        k.done(k.ctx, what);
        c.g_free(k.path);
        gpa.destroy(k);
    }

    /// The portal took the request, perhaps under a path of its own, as
    /// older ones do; or there is no portal.
    fn onCalled(src: ?*c.GObject, res: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
        const k: *Chooser = @ptrCast(@alignCast(data));
        var err: ?*c.GError = null;
        const reply = c.g_dbus_connection_call_finish(@ptrCast(src), res, &err) orelse {
            if (err) |e| {
                std.log.warn("the desktop's file chooser: {s}", .{std.mem.span(e.message)});
                c.g_error_free(e);
            }
            return k.finish(.unavailable);
        };
        defer c.g_variant_unref(reply);
        const h = c.g_variant_get_child_value(reply, 0);
        defer c.g_variant_unref(h);
        k.listen(c.g_variant_get_string(h, null));
    }

    /// Response(u response, a{sv} results): 0 with the "uris" chosen.
    fn onResponse(_: ?*c.GDBusConnection, _: [*c]const u8, _: [*c]const u8, _: [*c]const u8, _: [*c]const u8, params: ?*c.GVariant, data: ?*anyopaque) callconv(.c) void {
        const k: *Chooser = @ptrCast(@alignCast(data));
        var files: std.ArrayList([:0]const u8) = .empty;
        defer {
            for (files.items) |f| c.g_free(@ptrCast(@constCast(f.ptr)));
            files.deinit(gpa);
        }
        readUris(params, &files);
        k.finish(if (files.items.len > 0) .{ .files = files.items } else .cancelled);
    }

    fn readUris(params: ?*c.GVariant, files: *std.ArrayList([:0]const u8)) void {
        if (c.g_variant_is_of_type(params, vtype("(ua{sv})")) == 0) return;
        const code = c.g_variant_get_child_value(params, 0);
        defer c.g_variant_unref(code);
        if (c.g_variant_get_uint32(code) != 0) return;
        const results = c.g_variant_get_child_value(params, 1);
        defer c.g_variant_unref(results);
        const uris = c.g_variant_lookup_value(results, "uris", vtype("as")) orelse return;
        defer c.g_variant_unref(uris);
        for (0..c.g_variant_n_children(uris)) |i| {
            const u = c.g_variant_get_child_value(uris, i);
            defer c.g_variant_unref(u);
            const path = c.g_filename_from_uri(c.g_variant_get_string(u, null), null, null) orelse continue;
            files.append(gpa, std.mem.span(path)) catch c.g_free(path);
        }
    }
};

/// Opens the desktop's file chooser; `done(ctx, ...)` is told what came
/// of it, once, later or before this returns.
pub fn chooseFiles(o: ChooserOptions, ctx: *anyopaque, done: ChosenFn) void {
    const b = bus() orelse return done(ctx, .unavailable);
    const S = struct {
        var serial: u32 = 0;
    };
    S.serial += 1;
    // The request's path, known in advance from the browser's name on the
    // bus and a token, so its answer cannot be missed.
    var tb: [64]u8 = undefined;
    const token = std.fmt.bufPrintSentinel(&tb, "waystep_browser_{d}", .{S.serial}, 0) catch unreachable;
    var pb: [256]u8 = undefined;
    const sender = std.mem.span(c.g_dbus_connection_get_unique_name(b))[1..];
    const path = std.fmt.bufPrintSentinel(&pb, portal_path ++ "/request/{s}/{s}", .{ sender, token }, 0) catch return done(ctx, .unavailable);
    std.mem.replaceScalar(u8, path[portal_path.len + "/request/".len ..][0..sender.len], '.', '_');
    const k = gpa.create(Chooser) catch return done(ctx, .unavailable);
    k.* = .{ .ctx = ctx, .done = done };
    k.listen(path.ptr);

    const opts = c.g_variant_builder_new(vtype("a{sv}"));
    defer c.g_variant_builder_unref(opts);
    option(opts, "handle_token", c.g_variant_new_string(token.ptr));
    option(opts, "modal", c.g_variant_new_boolean(1));
    if (o.save) |s| {
        option(opts, "current_name", c.g_variant_new_string(s.name.ptr));
        option(opts, "current_folder", c.g_variant_new_bytestring(s.folder.ptr));
    } else {
        option(opts, "multiple", c.g_variant_new_boolean(@intFromBool(o.multiple)));
        if (o.mimes.len > 0) filters(opts, o.mimes);
    }
    var wb: [256]u8 = undefined;
    const parent = if (o.parent.len > 0) std.fmt.bufPrintSentinel(&wb, "wayland:{s}", .{o.parent}, 0) catch "" else "";
    const params = tuple(&.{ c.g_variant_new_string(parent.ptr), c.g_variant_new_string(o.title.ptr), c.g_variant_builder_end(opts) });
    c.g_dbus_connection_call(b, portal_name, portal_path, "org.freedesktop.portal.FileChooser", if (o.save != null) "SaveFile" else "OpenFile", params, vtype("(o)"), c.G_DBUS_CALL_FLAGS_NONE, -1, null, &Chooser.onCalled, k);
}

fn option(opts: ?*c.GVariantBuilder, key: [*:0]const u8, value: ?*c.GVariant) void {
    c.g_variant_builder_add_value(opts, c.g_variant_new_dict_entry(c.g_variant_new_string(key), c.g_variant_new_variant(value)));
}

/// The types the page takes, chosen at first, and all files: filters are
/// a(sa(us)), 1 before a MIME type and 0 before a pattern.
fn filters(opts: ?*c.GVariantBuilder, mimes: []const [:0]const u8) void {
    const list = c.g_variant_builder_new(vtype("a(sa(us))"));
    defer c.g_variant_builder_unref(list);
    const rules = c.g_variant_builder_new(vtype("a(us)"));
    defer c.g_variant_builder_unref(rules);
    for (mimes) |m| c.g_variant_builder_add_value(rules, tuple(&.{ c.g_variant_new_uint32(1), c.g_variant_new_string(m.ptr) }));
    c.g_variant_builder_add_value(list, tuple(&.{ c.g_variant_new_string("Files the page takes"), c.g_variant_builder_end(rules) }));
    const all = c.g_variant_builder_new(vtype("a(us)"));
    defer c.g_variant_builder_unref(all);
    c.g_variant_builder_add_value(all, tuple(&.{ c.g_variant_new_uint32(0), c.g_variant_new_string("*") }));
    c.g_variant_builder_add_value(list, tuple(&.{ c.g_variant_new_string("All files"), c.g_variant_builder_end(all) }));
    option(opts, "filters", c.g_variant_builder_end(list));
}

// ---- notifications ----

const notify_name = "org.freedesktop.Notifications";
const notify_path = "/org/freedesktop/Notifications";

/// Shows a notification, whose id `notificationId` finds in what `ready`
/// is given. False when there is no bus to ask on.
pub fn notify(title: [:0]const u8, body: [:0]const u8, ready: c.GAsyncReadyCallback, data: ?*anyopaque) bool {
    const b = bus() orelse return false;
    const actions = [_:null]?[*:0]const u8{ "default", "Open" };
    const params = tuple(&.{
        c.g_variant_new_string("WayStep Browser"),
        c.g_variant_new_uint32(0),
        c.g_variant_new_string("waystep-browser"),
        c.g_variant_new_string(title.ptr),
        c.g_variant_new_string(body.ptr),
        c.g_variant_new_strv(@ptrCast(&actions), 2),
        c.g_variant_new_array(vtype("{sv}"), null, 0),
        c.g_variant_new_int32(-1),
    });
    c.g_dbus_connection_call(b, notify_name, notify_path, notify_name, "Notify", params, null, c.G_DBUS_CALL_FLAGS_NONE, 5000, null, ready, data);
    return true;
}

/// The id of the notification a `notify` call showed, or null when no
/// service did.
pub fn notificationId(src: ?*c.GObject, res: ?*c.GAsyncResult) ?u32 {
    const reply = c.g_dbus_connection_call_finish(@ptrCast(src), res, null) orelse return null;
    defer c.g_variant_unref(reply);
    if (c.g_variant_is_of_type(reply, vtype("(u)")) == 0) return null;
    const id = c.g_variant_get_child_value(reply, 0);
    defer c.g_variant_unref(id);
    return c.g_variant_get_uint32(id);
}

/// Takes notification `id` away again.
pub fn closeNotification(id: u32) void {
    if (id == 0) return;
    const b = bus() orelse return;
    c.g_dbus_connection_call(b, notify_name, notify_path, notify_name, "CloseNotification", tuple(&.{c.g_variant_new_uint32(id)}), null, c.G_DBUS_CALL_FLAGS_NONE, -1, null, null, null);
}

pub const NoteEvent = union(enum) {
    clicked,
    /// Whether the user did it.
    closed: bool,
    /// What lets the browser come forward for the click that follows.
    token: [:0]const u8,
};

const Watcher = struct { ctx: *anyopaque, f: *const fn (ctx: *anyopaque, id: u32, ev: NoteEvent) void };

/// Tells `f` what happens to every notification, anyone's: it looks for
/// its own by their ids.
pub fn watchNotifications(ctx: *anyopaque, f: @FieldType(Watcher, "f")) void {
    const b = bus() orelse return;
    const w = gpa.create(Watcher) catch return;
    w.* = .{ .ctx = ctx, .f = f };
    _ = c.g_dbus_connection_signal_subscribe(b, null, notify_name, null, notify_path, null, c.G_DBUS_SIGNAL_FLAGS_NONE, &onNotifySignal, w, null);
}

fn onNotifySignal(_: ?*c.GDBusConnection, _: [*c]const u8, _: [*c]const u8, _: [*c]const u8, signal: [*c]const u8, params: ?*c.GVariant, data: ?*anyopaque) callconv(.c) void {
    const w: *Watcher = @ptrCast(@alignCast(data));
    const is_text = c.g_variant_is_of_type(params, vtype("(us)")) != 0;
    if (!is_text and c.g_variant_is_of_type(params, vtype("(uu)")) == 0) return;
    const first = c.g_variant_get_child_value(params, 0);
    defer c.g_variant_unref(first);
    const second = c.g_variant_get_child_value(params, 1);
    defer c.g_variant_unref(second);
    const id = c.g_variant_get_uint32(first);
    if (id == 0) return;
    const name = std.mem.span(signal);
    if (std.mem.eql(u8, name, "ActionInvoked") and is_text) {
        w.f(w.ctx, id, .clicked);
    } else if (std.mem.eql(u8, name, "NotificationClosed") and !is_text) {
        w.f(w.ctx, id, .{ .closed = c.g_variant_get_uint32(second) == 2 });
    } else if (std.mem.eql(u8, name, "ActivationToken") and is_text) {
        w.f(w.ctx, id, .{ .token = std.mem.span(c.g_variant_get_string(second, null)) });
    }
}

// ---- the browser already running ----

const own_name = "org.waystep.Browser";
const own_path = "/org/waystep/Browser";
const own_xml = "<node><interface name='" ++ own_name ++ "'><method name='Open'>" ++
    "<arg type='as' name='uris' direction='in'/><arg type='s' name='activation_token' direction='in'/></method></interface></node>";

/// Has the browser already running open `uris`, or a blank tab for none,
/// and come forward with `token`. False when none is running.
pub fn handOver(uris: []const [:0]const u8, token: [:0]const u8) bool {
    const b = bus() orelse return false;
    const list = c.g_variant_builder_new(vtype("as"));
    defer c.g_variant_builder_unref(list);
    for (uris) |u| c.g_variant_builder_add_value(list, c.g_variant_new_string(u.ptr));
    const reply = c.g_dbus_connection_call_sync(b, own_name, own_path, own_name, "Open", tuple(&.{ c.g_variant_builder_end(list), c.g_variant_new_string(token.ptr) }), null, c.G_DBUS_CALL_FLAGS_NO_AUTO_START, 5000, null, null) orelse return false;
    c.g_variant_unref(reply);
    return true;
}

const Opener = struct { ctx: *anyopaque, f: *const fn (ctx: *anyopaque, uris: []const [:0]const u8, token: [:0]const u8) void };

/// Becomes the browser that opens what later ones are started with, by
/// `f`. False when another is it already.
pub fn serve(ctx: *anyopaque, f: @FieldType(Opener, "f")) bool {
    // Without a bus, no other browser can be asked: each is its own.
    const b = bus() orelse return true;
    const reply = c.g_dbus_connection_call_sync(b, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "RequestName", tuple(&.{ c.g_variant_new_string(own_name), c.g_variant_new_uint32(4) }), vtype("(u)"), c.G_DBUS_CALL_FLAGS_NONE, 5000, null, null) orelse return true;
    defer c.g_variant_unref(reply);
    const got = c.g_variant_get_child_value(reply, 0);
    defer c.g_variant_unref(got);
    // 1: the name is this browser's.
    if (c.g_variant_get_uint32(got) != 1) return false;
    const node = c.g_dbus_node_info_new_for_xml(own_xml, null) orelse return true;
    const o = gpa.create(Opener) catch return true;
    o.* = .{ .ctx = ctx, .f = f };
    const S = struct {
        const vtable: c.GDBusInterfaceVTable = .{ .method_call = &onOpen };
    };
    _ = c.g_dbus_connection_register_object(b, own_path, node.*.interfaces[0], &S.vtable, o, null, null);
    return true;
}

fn onOpen(_: ?*c.GDBusConnection, _: [*c]const u8, _: [*c]const u8, _: [*c]const u8, _: [*c]const u8, params: ?*c.GVariant, call: ?*c.GDBusMethodInvocation, data: ?*anyopaque) callconv(.c) void {
    const o: *Opener = @ptrCast(@alignCast(data));
    // GDBus checked the arguments against the XML.
    const list = c.g_variant_get_child_value(params, 0);
    defer c.g_variant_unref(list);
    const token = c.g_variant_get_child_value(params, 1);
    defer c.g_variant_unref(token);
    var uris: std.ArrayList([:0]const u8) = .empty;
    defer uris.deinit(gpa);
    var held: std.ArrayList(?*c.GVariant) = .empty;
    defer {
        for (held.items) |v| c.g_variant_unref(v);
        held.deinit(gpa);
    }
    for (0..c.g_variant_n_children(list)) |i| {
        const v = c.g_variant_get_child_value(list, i);
        held.append(gpa, v) catch {
            c.g_variant_unref(v);
            break;
        };
        uris.append(gpa, std.mem.span(c.g_variant_get_string(v, null))) catch break;
    }
    // Answered first: what opens may take a while.
    c.g_dbus_method_invocation_return_value(call, null);
    o.f(o.ctx, uris.items, std.mem.span(c.g_variant_get_string(token, null)));
}
