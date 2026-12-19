//! An add-on's manifest.json, as Firefox reads Manifest V2, with the V3
//! spellings that map directly, and its localised messages from
//! `_locales/<locale>/messages.json` for i18n.getMessage and the
//! `__MSG_name__` strings in the manifest.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const match_pattern = @import("match_pattern.zig");

pub const Icon = struct { size: u32, path: []const u8 };

pub const ContentScript = struct {
    matches: []const []const u8 = &.{},
    exclude_matches: []const []const u8 = &.{},
    js: []const []const u8 = &.{},
    css: []const []const u8 = &.{},
    run_at: RunAt = .document_idle,
    all_frames: bool = false,
    /// `world: "MAIN"`: runs in the page's own world, without the API.
    main_world: bool = false,
};

pub const RunAt = enum { document_start, document_end, document_idle };

/// A declarativeNetRequest ruleset it ships, and whether it starts on.
pub const Ruleset = struct { id: []const u8, path: []const u8, enabled: bool };

pub const Action = struct {
    title: []const u8 = "",
    icons: []const Icon = &.{},
    popup: []const u8 = "",
};

pub const Command = struct {
    name: []const u8,
    key: []const u8 = "",
    description: []const u8 = "",
};

pub const Manifest = struct {
    manifest_version: u8 = 2,
    name: []const u8 = "",
    short_name: []const u8 = "",
    version: []const u8 = "",
    description: []const u8 = "",
    default_locale: []const u8 = "",
    gecko_id: ?[]const u8 = null,
    /// Where it says its updates are listed, when not on addons.mozilla.org.
    update_url: ?[]const u8 = null,
    icons: []const Icon = &.{},
    /// API permissions, such as "tabs" and "storage".
    permissions: []const []const u8 = &.{},
    optional_permissions: []const []const u8 = &.{},
    /// Host permissions, as match patterns that parse.
    hosts: []const match_pattern.Pattern = &.{},
    /// The same, as written.
    host_strings: []const []const u8 = &.{},
    background_page: ?[]const u8 = null,
    background_scripts: []const []const u8 = &.{},
    /// Whether its background scripts are ES modules ("type": "module").
    background_module: bool = false,
    content_scripts: []const ContentScript = &.{},
    /// declarative_net_request.rule_resources.
    rulesets: []const Ruleset = &.{},
    web_accessible: []const []const u8 = &.{},
    browser_action: ?Action = null,
    page_action: ?Action = null,
    options_page: ?[]const u8 = null,
    commands: []const Command = &.{},
    csp: ?[]const u8 = null,

    /// Reads `text`, allocating in `a` (an arena: nothing is freed one
    /// by one). Unknown and malformed members are skipped, as Firefox
    /// warns and goes on; only a manifest that is not an object fails.
    pub fn parse(a: Allocator, text: []const u8) !Manifest {
        const root = std.json.parseFromSliceLeaky(Value, a, text, .{}) catch return error.BadManifest;
        if (root != .object) return error.BadManifest;
        const o = root.object;
        var m: Manifest = .{};
        if (o.get("manifest_version")) |v| if (v == .integer and v.integer >= 2 and v.integer <= 3) {
            m.manifest_version = @intCast(v.integer);
        };
        m.name = str(o, "name") orelse "";
        m.short_name = str(o, "short_name") orelse "";
        m.version = str(o, "version") orelse "";
        m.description = str(o, "description") orelse "";
        m.default_locale = str(o, "default_locale") orelse "";
        for ([_][]const u8{ "browser_specific_settings", "applications" }) |k| {
            if (m.gecko_id != null) break;
            const bss = obj(o, k) orelse continue;
            const g = obj(bss, "gecko") orelse continue;
            m.gecko_id = str(g, "id");
            m.update_url = str(g, "update_url");
        }
        m.icons = try icons(a, o.get("icons"));
        var perms: std.ArrayList([]const u8) = .empty;
        var hosts: std.ArrayList(match_pattern.Pattern) = .empty;
        var host_strings: std.ArrayList([]const u8) = .empty;
        for ([_][]const u8{ "permissions", "host_permissions" }) |k| {
            for (try arrayOf(a, o, k)) |p| {
                if (match_pattern.Pattern.parse(p)) |pat| {
                    try hosts.append(a, pat);
                    try host_strings.append(a, p);
                } else |_| if (std.mem.indexOf(u8, p, "://") == null) try perms.append(a, p);
            }
        }
        m.permissions = perms.items;
        m.hosts = hosts.items;
        m.host_strings = host_strings.items;
        m.optional_permissions = try arrayOf(a, o, "optional_permissions");
        if (obj(o, "background")) |bg| {
            m.background_page = str(bg, "page");
            m.background_scripts = try arrayOf(a, bg, "scripts");
            // V3's service worker runs as a page's only script.
            if (str(bg, "service_worker")) |sw| if (m.background_scripts.len == 0) {
                m.background_scripts = try a.dupe([]const u8, &.{sw});
            };
            if (str(bg, "type")) |ty| m.background_module = std.mem.eql(u8, ty, "module");
        }
        if (o.get("content_scripts")) |cs| if (cs == .array) {
            var list: std.ArrayList(ContentScript) = .empty;
            for (cs.array.items) |e| {
                if (e != .object) continue;
                const eo = e.object;
                var s: ContentScript = .{
                    .matches = try arrayOf(a, eo, "matches"),
                    .exclude_matches = try arrayOf(a, eo, "exclude_matches"),
                    .js = try arrayOf(a, eo, "js"),
                    .css = try arrayOf(a, eo, "css"),
                };
                if (str(eo, "run_at")) |r| s.run_at = std.meta.stringToEnum(RunAt, r) orelse .document_idle;
                if (eo.get("all_frames")) |v| if (v == .bool) {
                    s.all_frames = v.bool;
                };
                if (str(eo, "world")) |w| s.main_world = std.mem.eql(u8, w, "MAIN");
                try list.append(a, s);
            }
            m.content_scripts = list.items;
        };
        if (o.get("web_accessible_resources")) |war| if (war == .array) {
            var list: std.ArrayList([]const u8) = .empty;
            for (war.array.items) |e| switch (e) {
                .string => |s| try list.append(a, s),
                // V3: { resources: [...], matches: [...] }.
                .object => |eo| for (try arrayOf(a, eo, "resources")) |s| try list.append(a, s),
                else => {},
            };
            m.web_accessible = list.items;
        };
        m.browser_action = try action(a, obj(o, "browser_action") orelse obj(o, "action"));
        m.page_action = try action(a, obj(o, "page_action"));
        if (obj(o, "options_ui")) |ou| m.options_page = str(ou, "page");
        if (m.options_page == null) m.options_page = str(o, "options_page");
        if (obj(o, "commands")) |cmds| {
            var list: std.ArrayList(Command) = .empty;
            var it = cmds.iterator();
            while (it.next()) |e| {
                if (e.value_ptr.* != .object) continue;
                const co = e.value_ptr.object;
                var cmd: Command = .{ .name = e.key_ptr.*, .description = str(co, "description") orelse "" };
                if (obj(co, "suggested_key")) |sk| cmd.key = str(sk, "linux") orelse str(sk, "default") orelse "";
                try list.append(a, cmd);
            }
            m.commands = list.items;
        }
        if (obj(o, "declarative_net_request")) |d| if (d.get("rule_resources")) |rr| if (rr == .array) {
            var list: std.ArrayList(Ruleset) = .empty;
            for (rr.array.items) |e| {
                if (e != .object) continue;
                const id = str(e.object, "id") orelse continue;
                const path = str(e.object, "path") orelse continue;
                const on = if (e.object.get("enabled")) |v| v == .bool and v.bool else false;
                try list.append(a, .{ .id = id, .path = path, .enabled = on });
            }
            m.rulesets = list.items;
        };
        if (o.get("content_security_policy")) |v| switch (v) {
            .string => |s| m.csp = s,
            .object => |co| m.csp = str(co, "extension_pages"),
            else => {},
        };
        return m;
    }

    pub fn hasPermission(m: *const Manifest, name: []const u8) bool {
        for (m.permissions) |p| if (std.mem.eql(u8, p, name)) return true;
        return false;
    }

    /// Whether the host permissions cover the URL `u`.
    pub fn hostAllowed(m: *const Manifest, u: []const u8) bool {
        for (m.hosts) |p| if (p.matches(u)) return true;
        return false;
    }

    /// The icon closest to `px` pixels, preferring larger ones.
    pub fn iconFor(list: []const Icon, px: u32) ?[]const u8 {
        var best: ?Icon = null;
        for (list) |i| {
            const b = best orelse {
                best = i;
                continue;
            };
            const better = if (b.size < px) i.size > b.size else (i.size >= px and i.size < b.size);
            if (better) best = i;
        }
        return if (best) |b| b.path else null;
    }
};

fn str(o: std.json.ObjectMap, k: []const u8) ?[]const u8 {
    const v = o.get(k) orelse return null;
    return if (v == .string) v.string else null;
}

fn obj(o: std.json.ObjectMap, k: []const u8) ?std.json.ObjectMap {
    const v = o.get(k) orelse return null;
    return if (v == .object) v.object else null;
}

fn arrayOf(a: Allocator, o: std.json.ObjectMap, k: []const u8) ![]const []const u8 {
    const v = o.get(k) orelse return &.{};
    if (v != .array) return &.{};
    var list: std.ArrayList([]const u8) = .empty;
    for (v.array.items) |e| if (e == .string) try list.append(a, e.string);
    return list.items;
}

fn icons(a: Allocator, v: ?Value) ![]const Icon {
    const val = v orelse return &.{};
    switch (val) {
        .string => |s| return a.dupe(Icon, &.{.{ .size = 0, .path = s }}),
        .object => |o| {
            var list: std.ArrayList(Icon) = .empty;
            var it = o.iterator();
            while (it.next()) |e| {
                if (e.value_ptr.* != .string) continue;
                const size = std.fmt.parseInt(u32, e.key_ptr.*, 10) catch continue;
                try list.append(a, .{ .size = size, .path = e.value_ptr.string });
            }
            return list.items;
        },
        else => return &.{},
    }
}

fn action(a: Allocator, o: ?std.json.ObjectMap) !?Action {
    const ao = o orelse return null;
    return .{
        .title = str(ao, "default_title") orelse "",
        .icons = try icons(a, ao.get("default_icon")),
        .popup = str(ao, "default_popup") orelse "",
    };
}

// ---- i18n ----

pub const Message = struct {
    message: []const u8,
    /// Named placeholders, their names lowercased, and their content.
    placeholders: []const struct { name: []const u8, content: []const u8 } = &.{},
};

/// An add-on's messages for one language, by lowercased name.
pub const Messages = struct {
    map: std.StringArrayHashMapUnmanaged(Message) = .empty,

    /// Adds the messages in `text`, a messages.json, over those there.
    pub fn add(ms: *Messages, a: Allocator, text: []const u8) !void {
        const root = std.json.parseFromSliceLeaky(Value, a, text, .{}) catch return error.BadMessages;
        if (root != .object) return error.BadMessages;
        var it = root.object.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.* != .object) continue;
            const mo = e.value_ptr.object;
            const text_ = str(mo, "message") orelse continue;
            var msg: Message = .{ .message = text_ };
            if (obj(mo, "placeholders")) |ph| {
                const list = try a.alloc(@typeInfo(@TypeOf(msg.placeholders)).pointer.child, ph.count());
                var n: usize = 0;
                var pit = ph.iterator();
                while (pit.next()) |p| {
                    if (p.value_ptr.* != .object) continue;
                    list[n] = .{ .name = try std.ascii.allocLowerString(a, p.key_ptr.*), .content = str(p.value_ptr.object, "content") orelse "" };
                    n += 1;
                }
                msg.placeholders = list[0..n];
            }
            try ms.map.put(a, try std.ascii.allocLowerString(a, e.key_ptr.*), msg);
        }
    }

    /// Message `name` with `subs` for $1 to $9, or null when there is
    /// no such message.
    pub fn get(ms: *const Messages, a: Allocator, name: []const u8, subs: []const []const u8) !?[]u8 {
        var buf: [256]u8 = undefined;
        if (name.len > buf.len) return null;
        const msg = ms.map.get(std.ascii.lowerString(&buf, name)) orelse return null;
        var out: std.ArrayList(u8) = .empty;
        try expand(a, &out, msg.message, msg.placeholders, subs, true);
        return try out.toOwnedSlice(a);
    }

    /// Resolves a manifest string: `__MSG_name__` becomes the message,
    /// and anything else stays.
    pub fn resolve(ms: *const Messages, a: Allocator, s: []const u8) ![]const u8 {
        if (!std.mem.startsWith(u8, s, "__MSG_") or !std.mem.endsWith(u8, s, "__") or s.len <= 8) return s;
        return (try ms.get(a, s[6 .. s.len - 2], &.{})) orelse s;
    }
};

fn expand(a: Allocator, out: *std.ArrayList(u8), s: []const u8, placeholders: anytype, subs: []const []const u8, named: bool) !void {
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] != '$' or i + 1 >= s.len) {
            try out.append(a, s[i]);
            i += 1;
            continue;
        }
        const n = s[i + 1];
        if (n == '$') {
            try out.append(a, '$');
            i += 2;
        } else if (n >= '1' and n <= '9') {
            const k = n - '1';
            if (k < subs.len) try out.appendSlice(a, subs[k]);
            i += 2;
        } else if (named) {
            // $name$, a placeholder.
            const end = std.mem.indexOfScalarPos(u8, s, i + 1, '$') orelse {
                try out.append(a, '$');
                i += 1;
                continue;
            };
            const pname = s[i + 1 .. end];
            var found = false;
            for (placeholders) |p| if (std.ascii.eqlIgnoreCase(p.name, pname)) {
                try expand(a, out, p.content, placeholders, subs, false);
                found = true;
                break;
            };
            if (!found) try out.appendSlice(a, s[i .. end + 1]);
            i = end + 1;
        } else {
            try out.append(a, '$');
            i += 1;
        }
    }
}

/// The locales to read, best last so its messages win: the default
/// locale, then the UI language's base, then the UI language itself,
/// such as "fr", "pt", "pt_BR" for a default of fr and a UI of pt-BR.
pub fn localeChain(buf: *[3][]const u8, default_locale: []const u8, ui_lang: []const u8) []const []const u8 {
    var n: usize = 0;
    if (default_locale.len > 0) {
        buf[n] = default_locale;
        n += 1;
    }
    const base = ui_lang[0 .. std.mem.indexOfAny(u8, ui_lang, "_-") orelse ui_lang.len];
    for ([_][]const u8{ base, ui_lang }) |l| {
        if (l.len == 0) continue;
        var dup = false;
        for (buf[0..n]) |x| dup = dup or std.mem.eql(u8, x, l);
        if (dup) continue;
        buf[n] = l;
        n += 1;
    }
    return buf[0..n];
}

/// The UI language from the environment's LC_ALL, LC_MESSAGES or LANG,
/// as a locale directory names it, such as "en_CA"; "en" when unset.
pub fn uiLanguage(lang_env: ?[]const u8) []const u8 {
    const l = lang_env orelse return "en";
    const end = std.mem.indexOfAny(u8, l, ".@") orelse l.len;
    const s = l[0..end];
    if (s.len < 2 or std.mem.eql(u8, s, "C") or std.mem.eql(u8, s, "POSIX")) return "en";
    return s;
}

const t = std.testing;

test "a V2 manifest" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const m = try Manifest.parse(arena.allocator(),
        \\{ "manifest_version": 2, "name": "__MSG_extName__", "version": "1.2",
        \\  "applications": { "gecko": { "id": "old@example.org" } },
        \\  "icons": { "48": "i48.png", "96": "i96.png", "x": "bad.png" },
        \\  "permissions": ["tabs", "<all_urls>", "*://*.a.org/*", "storage", "not a pattern://"],
        \\  "background": { "scripts": ["a.js", "b.js"], "persistent": false },
        \\  "content_scripts": [{ "matches": ["*://*/*"], "js": ["c.js"], "run_at": "document_start", "all_frames": true },
        \\                      { "matches": ["https://x.org/*"], "css": ["s.css"], "world": "MAIN" }, 5],
        \\  "web_accessible_resources": ["img/*.png"],
        \\  "browser_action": { "default_title": "T", "default_popup": "p.html", "default_icon": "b.png" },
        \\  "options_ui": { "page": "opt.html" },
        \\  "commands": { "_execute_browser_action": { "suggested_key": { "default": "Ctrl+Period", "linux": "Alt+P" } } },
        \\  "unknown": 1 }
    );
    try t.expectEqualStrings("__MSG_extName__", m.name);
    try t.expectEqualStrings("old@example.org", m.gecko_id.?);
    try t.expectEqual(@as(usize, 2), m.icons.len);
    try t.expectEqualStrings("i96.png", Manifest.iconFor(m.icons, 64).?);
    try t.expectEqualStrings("i48.png", Manifest.iconFor(m.icons, 32).?);
    try t.expectEqual(@as(usize, 2), m.permissions.len);
    try t.expect(m.hasPermission("storage") and !m.hasPermission("cookies"));
    try t.expectEqual(@as(usize, 2), m.hosts.len);
    try t.expect(m.hostAllowed("https://b.a.org/x"));
    try t.expectEqual(@as(usize, 2), m.background_scripts.len);
    try t.expectEqual(@as(usize, 2), m.content_scripts.len);
    try t.expectEqual(RunAt.document_start, m.content_scripts[0].run_at);
    try t.expect(m.content_scripts[0].all_frames and !m.content_scripts[0].main_world);
    try t.expectEqual(RunAt.document_idle, m.content_scripts[1].run_at);
    try t.expect(m.content_scripts[1].main_world);
    try t.expectEqualStrings("p.html", m.browser_action.?.popup);
    try t.expectEqualStrings("b.png", Manifest.iconFor(m.browser_action.?.icons, 16).?);
    try t.expectEqualStrings("opt.html", m.options_page.?);
    try t.expectEqualStrings("Alt+P", m.commands[0].key);
    try t.expectEqualStrings("img/*.png", m.web_accessible[0]);
}

test "V3 spellings" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const m = try Manifest.parse(arena.allocator(),
        \\{ "manifest_version": 3, "browser_specific_settings": { "gecko": { "id": "new@example.org", "update_url": "https://a.org/u.json" } },
        \\  "permissions": ["scripting"], "host_permissions": ["https://a.org/*"],
        \\  "action": { "default_title": "A" },
        \\  "background": { "service_worker": "sw.js", "type": "module" },
        \\  "web_accessible_resources": [{ "resources": ["x.html", "y/*"], "matches": ["<all_urls>"] }],
        \\  "content_security_policy": { "extension_pages": "script-src 'self'" } }
    );
    try t.expectEqual(@as(u8, 3), m.manifest_version);
    try t.expectEqualStrings("new@example.org", m.gecko_id.?);
    try t.expectEqualStrings("https://a.org/u.json", m.update_url.?);
    try t.expect(m.hostAllowed("https://a.org/q") and !m.hostAllowed("https://b.org/"));
    try t.expectEqualStrings("A", m.browser_action.?.title);
    try t.expectEqualStrings("sw.js", m.background_scripts[0]);
    try t.expect(m.background_module);
    try t.expectEqual(@as(usize, 2), m.web_accessible.len);
    try t.expectEqualStrings("script-src 'self'", m.csp.?);
    try t.expectError(error.BadManifest, Manifest.parse(arena.allocator(), "[1]"));
    try t.expectError(error.BadManifest, Manifest.parse(arena.allocator(), "{"));
}

test "messages: case, substitutions, placeholders, fallback" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ms: Messages = .{};
    try ms.add(a,
        \\{ "extName": { "message": "Default name" },
        \\  "greet": { "message": "Hello $Who$, you have $1 new $$ and $2", "placeholders": { "who": { "content": "$2 ($1)" } } },
        \\  "only": { "message": "only in default" } }
    );
    try ms.add(a,
        \\{ "EXTNAME": { "message": "Nom" } }
    );
    try t.expectEqualStrings("Nom", (try ms.get(a, "extname", &.{})).?);
    try t.expectEqualStrings("only in default", (try ms.get(a, "only", &.{})).?);
    try t.expectEqualStrings("Hello Bo (3), you have 3 new $ and Bo", (try ms.get(a, "greet", &.{ "3", "Bo" })).?);
    try t.expectEqualStrings("Hello  (), you have  new $ and ", (try ms.get(a, "greet", &.{})).?);
    try t.expect((try ms.get(a, "missing", &.{})) == null);
    try t.expectEqualStrings("Nom", try ms.resolve(a, "__MSG_extName__"));
    try t.expectEqualStrings("__MSG_nope__", try ms.resolve(a, "__MSG_nope__"));
    try t.expectEqualStrings("Plain", try ms.resolve(a, "Plain"));
}

test localeChain {
    var buf: [3][]const u8 = undefined;
    const ch = localeChain(&buf, "en", "pt_BR");
    try t.expectEqual(@as(usize, 3), ch.len);
    try t.expectEqualStrings("pt", ch[1]);
    try t.expectEqual(@as(usize, 1), localeChain(&buf, "en", "en").len);
    try t.expectEqualStrings("en_CA", uiLanguage("en_CA.UTF-8"));
    try t.expectEqualStrings("en", uiLanguage("C"));
}
