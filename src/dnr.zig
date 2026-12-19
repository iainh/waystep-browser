//! declarativeNetRequest rules as a WebKit content rule list, the JSON
//! WebKit compiles once into an automaton that every request is checked
//! against in the web process.
//!
//! A rule list runs its rules in order: each matching rule adds its
//! action, and `ignore-previous-rules` drops those added before it. So
//! the rules go out in order of priority, lowest first, and within a
//! priority in DNR's order of precedence, weakest first: upgradeScheme,
//! block, allowAllRequests, allow. An allow then undoes the blocks it
//! outranks, and a block that outranks an allow comes after it.
//!
//! A rule list has no "or" and one URL regex per rule, so a rule's
//! request domains become a rule each, and its initiator domains a list
//! of frame URL patterns. What a rule list cannot say, a rule leaves out:
//! - An exclusion a trigger cannot carry, of request domains, or of
//!   initiator domains beside initiator domains: the rule goes first in
//!   its priority, followed by an `ignore-previous-rules` rule for what
//!   it excludes. That can also undo a lower-priority block of a request
//!   it excludes.
//! - redirect and modifyHeaders, which WebKit acts on only for Apple's
//!   own web extensions, and tabIds and response header conditions: the
//!   rule is skipped and counted.
//! - A regexFilter WebKit's regular expressions do not cover, such as
//!   one with `|` or `{n}`: skipped and counted.
//!
//! A list holds at most `max_rules`; more go on in another list, where
//! an allow cannot undo a block of the list before it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// The most rules one list may hold, as WebKit 2.54 takes.
pub const max_rules = 150000;

/// Changes when the translation does, so lists compiled by an older one
/// are compiled again.
pub const version: u64 = 2;

pub const Stats = struct {
    /// DNR rules read, and those left out as unsupported.
    read: usize = 0,
    skipped: usize = 0,
    /// Rule list rules written.
    written: usize = 0,
    /// The rule lists, each a JSON array.
    lists: []const []const u8 = &.{},
};

const Action = enum { upgrade, block, allow_all, allow };

/// DNR's resource types, in order, and WebKit's name for each.
const dnr_types = [_][]const u8{ "main_frame", "sub_frame", "stylesheet", "script", "image", "font", "object", "xmlhttprequest", "ping", "csp_report", "media", "websocket", "webtransport", "webbundle", "other" };
const webkit_types = [_][]const u8{ "top-document", "child-document", "style-sheet", "script", "image", "font", "other", "fetch", "ping", "csp-report", "media", "websocket", "other", "other", "other" };
const Types = std.bit_set.IntegerBitSet(dnr_types.len);

const dnr_methods = [_][]const u8{ "connect", "delete", "get", "head", "options", "patch", "post", "put" };
const Methods = std.bit_set.IntegerBitSet(dnr_methods.len);

/// One DNR rule as a rule list can carry it.
const Rule = struct {
    priority: i64,
    action: Action,
    /// What urlFilter or regexFilter says, as a WebKit regex; null for
    /// any URL.
    url: ?[]const u8,
    /// Whether `url` is anchored to the start of the URL, so a request
    /// domain cannot go before it.
    anchored: bool,
    case_sensitive: bool,
    request_domains: []const []const u8,
    excluded_request_domains: []const []const u8,
    initiator_domains: []const []const u8,
    excluded_initiator_domains: []const []const u8,
    types: Types,
    methods: Methods,
    third_party: ?bool,
    /// The order it was read in, to keep rules of a rank in order.
    index: usize,

    /// Whether it excludes something its own trigger cannot say.
    fn hasException(r: *const Rule) bool {
        return r.excluded_request_domains.len > 0 or (r.excluded_initiator_domains.len > 0 and r.initiator_domains.len > 0);
    }

    /// Where it goes among rules of its priority.
    fn rank(r: *const Rule) u8 {
        if (r.hasException()) return 0;
        return @as(u8, @intFromEnum(r.action)) + 1;
    }

    fn lessThan(_: void, a: Rule, b: Rule) bool {
        if (a.priority != b.priority) return a.priority < b.priority;
        if (a.rank() != b.rank()) return a.rank() < b.rank();
        return a.index < b.index;
    }
};

/// `rules`, DNR rules as JSON values, as content rule lists, made in `ar`.
pub fn translate(ar: Allocator, rules: []const Value) !Stats {
    var st: Stats = .{};
    var list: std.ArrayList(Rule) = .empty;
    for (rules, 0..) |v, i| {
        st.read += 1;
        const r = (try read(ar, v, i)) orelse {
            st.skipped += 1;
            continue;
        };
        try list.append(ar, r);
    }
    std.mem.sort(Rule, list.items, {}, Rule.lessThan);
    var e: Emitter = .{ .out = .init(ar), .ar = ar };
    for (list.items) |*r| try e.rule(r);
    try e.close();
    st.written = e.total;
    st.lists = e.lists.items;
    return st;
}

/// Whether WebKit's content rule lists take `re` as a URL regex: no
/// alternation, counted repetition or escapes of letters, `^` only at
/// the start and `$` only at the end.
pub fn regexSupported(re: []const u8) bool {
    if (re.len == 0) return false;
    var class = false;
    var i: usize = 0;
    while (i < re.len) : (i += 1) {
        const ch = re[i];
        if (ch >= 0x80) return false;
        if (ch == '\\') {
            i += 1;
            if (i >= re.len or std.ascii.isAlphanumeric(re[i])) return false;
            continue;
        }
        if (class) {
            if (ch == ']') class = false;
            continue;
        }
        switch (ch) {
            '[' => class = true,
            '|', '{', '}' => return false,
            '^' => if (i != 0) return false,
            '$' => if (i != re.len - 1) return false,
            '(' => if (i + 1 < re.len and re[i + 1] == '?' and !(i + 2 < re.len and re[i + 2] == ':')) return false,
            else => {},
        }
    }
    return !class;
}

/// `r` as a Rule, or null when a rule list cannot carry it.
fn read(ar: Allocator, v: Value, index: usize) !?Rule {
    if (v != .object) return null;
    const action = obj(v.object, "action") orelse return null;
    const c = obj(v.object, "condition") orelse std.json.ObjectMap{};
    const kind = str(action, "type") orelse return null;
    const act: Action = if (eql(kind, "block"))
        .block
    else if (eql(kind, "allow"))
        .allow
    else if (eql(kind, "allowAllRequests"))
        .allow_all
    else if (eql(kind, "upgradeScheme"))
        .upgrade
    else
        return null;
    for (c.keys()) |k| if (!known_conditions.has(k)) return null;
    var r: Rule = .{
        .priority = if (v.object.get("priority")) |p| (if (p == .integer) p.integer else return null) else 1,
        .action = act,
        .url = null,
        .anchored = false,
        .case_sensitive = if (c.get("isUrlFilterCaseSensitive")) |b| b == .bool and b.bool else false,
        .request_domains = try domains(ar, c, "requestDomains"),
        .excluded_request_domains = try domains(ar, c, "excludedRequestDomains"),
        .initiator_domains = try domains(ar, c, if (c.contains("initiatorDomains")) "initiatorDomains" else "domains"),
        .excluded_initiator_domains = try domains(ar, c, if (c.contains("excludedInitiatorDomains")) "excludedInitiatorDomains" else "excludedDomains"),
        .types = undefined,
        .methods = undefined,
        .third_party = if (str(c, "domainType")) |d| eql(d, "thirdParty") else null,
        .index = index,
    };
    // An empty list where one is required matches nothing.
    if (c.contains("requestDomains") and r.request_domains.len == 0) return null;
    if (c.contains("initiatorDomains") and r.initiator_domains.len == 0) return null;
    if (str(c, "urlFilter")) |f| {
        r.url = try urlFilterRegex(ar, f) orelse return null;
        r.anchored = std.mem.startsWith(u8, f, "|");
    } else if (str(c, "regexFilter")) |re| {
        if (!regexSupported(re)) return null;
        r.url = re;
        r.anchored = re[0] == '^';
    }
    r.types = readSet(Types, &dnr_types, c, "resourceTypes", "excludedResourceTypes") orelse return null;
    // Neither list given: every type but the top document.
    if (!c.contains("resourceTypes") and !c.contains("excludedResourceTypes")) r.types.unset(0);
    if (act == .allow_all) {
        // Only frames start what it allows.
        var frames = Types.empty;
        frames.set(0);
        frames.set(1);
        if (!c.contains("resourceTypes") or r.types.differenceWith(frames).count() > 0) return null;
    }
    if (r.types.count() == 0) return null;
    r.methods = readSet(Methods, &dnr_methods, c, "requestMethods", "excludedRequestMethods") orelse return null;
    if (r.methods.count() == 0) return null;
    // A request domain goes before the filter, which cannot then be
    // anchored to the URL's start too.
    if (r.request_domains.len > 0 and r.anchored) return null;
    return r;
}

const known_conditions = std.StaticStringMap(void).initComptime(.{
    .{"urlFilter"},                .{"regexFilter"},             .{"isUrlFilterCaseSensitive"},
    .{"requestDomains"},           .{"excludedRequestDomains"},  .{"initiatorDomains"},
    .{"excludedInitiatorDomains"}, .{"domains"},                 .{"excludedDomains"},
    .{"resourceTypes"},            .{"excludedResourceTypes"},   .{"requestMethods"},
    .{"excludedRequestMethods"},   .{"domainType"},
});

/// The set `names` says: those in list `include`, else all but those
/// in `exclude`; null when a name is not one of `all`.
fn readSet(comptime Set: type, all: []const []const u8, c: std.json.ObjectMap, include: []const u8, exclude: []const u8) ?Set {
    const inc = c.get(include);
    var set = if (inc != null) Set.empty else Set.full;
    const list = inc orelse c.get(exclude) orelse return set;
    if (list != .array) return null;
    for (list.array.items) |n| {
        if (n != .string) return null;
        for (all, 0..) |a, i| {
            if (eql(a, n.string)) {
                set.setValue(i, inc != null);
                break;
            }
        } else if (!eql(n.string, "other")) return null; // "other" request methods: none we know.
    }
    return set;
}

/// A DNR urlFilter as a WebKit regex: `||` anchors to the start of a
/// host or a label of it, `|` to the start or end of the URL, `^`
/// matches a separator or the end, `*` anything. Null for a filter with
/// characters a URL cannot hold.
pub fn urlFilterRegex(ar: Allocator, f: []const u8) !?[]const u8 {
    // A host and the end of its name: what follows a host in an address
    // is a port or a path, and this form compiles far faster than the
    // general one.
    if (f.len > 3 and std.mem.startsWith(u8, f, "||") and f[f.len - 1] == '^') {
        const host = f[2 .. f.len - 1];
        for (host) |ch| {
            if (!(std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '-' or ch == '_')) break;
        } else return try domainRegex(ar, host);
    }
    var out: std.ArrayList(u8) = .empty;
    var s = f;
    if (std.mem.startsWith(u8, s, "||")) {
        try out.appendSlice(ar, host_start);
        s = s[2..];
    } else if (std.mem.startsWith(u8, s, "|")) {
        try out.append(ar, '^');
        s = s[1..];
    }
    var end_anchor = false;
    if (std.mem.endsWith(u8, s, "|")) {
        end_anchor = true;
        s = s[0 .. s.len - 1];
    }
    for (s, 0..) |ch, i| {
        if (ch >= 0x80 or ch < 0x20) return null;
        switch (ch) {
            '*' => try out.appendSlice(ar, ".*"),
            // A separator, or the end when it is last.
            '^' => try out.appendSlice(ar, if (i == s.len - 1 and !end_anchor) "([^a-zA-Z0-9_.%-].*)?$" else separator),
            '.', '+', '?', '(', ')', '[', ']', '{', '}', '\\', '$', '|' => {
                try out.append(ar, '\\');
                try out.append(ar, ch);
            },
            else => try out.append(ar, ch),
        }
    }
    if (end_anchor) try out.append(ar, '$');
    if (out.items.len == 0) return ".*";
    return out.items;
}

pub const host_start = "^[^:]+://+([^:/]+\\.)?";
pub const separator = "[^a-zA-Z0-9_.%-]";

/// The regex for host `d` or a name under it.
pub fn domainRegex(ar: Allocator, d: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(ar, host_start);
    for (d) |ch| {
        if (ch == '.') try out.append(ar, '\\');
        try out.append(ar, ch);
    }
    try out.appendSlice(ar, "[:/]");
    return out.items;
}

fn domains(ar: Allocator, c: std.json.ObjectMap, key: []const u8) ![]const []const u8 {
    const v = c.get(key) orelse return &.{};
    if (v != .array) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    next: for (v.array.items) |d| {
        if (d != .string or d.string.len == 0) continue;
        // Only names a URL can hold, ASCII as DNR asks.
        for (d.string) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '-' or ch == '_')) continue :next;
        try out.append(ar, d.string);
    }
    return out.items;
}

const Emitter = struct {
    out: std.Io.Writer.Allocating,
    ar: Allocator,
    /// Rules in the list being written, and in all.
    count: usize = 0,
    total: usize = 0,
    lists: std.ArrayList([]const u8) = .empty,

    /// Ends the list being written, if it has rules.
    fn close(e: *Emitter) !void {
        if (e.count == 0) return;
        try e.out.writer.writeByte(']');
        try e.lists.append(e.ar, try e.out.toOwnedSlice());
        e.count = 0;
    }

    fn rule(e: *Emitter, r: *const Rule) !void {
        const url = r.url orelse ".*";
        if (r.action == .allow_all) return e.allowAll(r, url);
        const frames: Frames = if (r.initiator_domains.len > 0)
            .{ .only = r.initiator_domains }
        else if (r.excluded_initiator_domains.len > 0)
            .{ .except = r.excluded_initiator_domains }
        else
            .any;
        const action: []const u8 = switch (r.action) {
            .block => "block",
            .upgrade => "make-https",
            .allow, .allow_all => "ignore-previous-rules",
        };
        if (r.request_domains.len == 0) {
            try e.one(r, url, frames, action);
        } else for (r.request_domains) |d| {
            const dr = try domainRegex(e.ar, d);
            try e.one(r, if (r.url == null) dr else try std.mem.concat(e.ar, u8, &.{ dr, ".*", url }), frames, action);
        }
        // What it excludes that its trigger could not say, undone at once.
        if (!r.hasException()) return;
        if (r.excluded_initiator_domains.len > 0 and r.initiator_domains.len > 0)
            try e.one(r, url, .{ .only = r.excluded_initiator_domains }, "ignore-previous-rules");
        for (r.excluded_request_domains) |d| try e.one(r, try domainRegex(e.ar, d), frames, "ignore-previous-rules");
    }

    /// allowAllRequests: everything in a frame whose document it matches.
    fn allowAll(e: *Emitter, r: *const Rule, url: []const u8) !void {
        const pats: []const []const u8 = if (r.request_domains.len > 0) blk: {
            const list = try e.ar.alloc([]const u8, r.request_domains.len);
            for (r.request_domains, list) |d, *p| p.* = if (r.url == null) try domainRegex(e.ar, d) else try std.mem.concat(e.ar, u8, &.{ try domainRegex(e.ar, d), ".*", url });
            break :blk list;
        } else &.{url};
        // A top document matched allows the whole page; a child one, its frame.
        if (r.types.isSet(0)) try e.write(".*", false, null, null, Methods.full, .{ .top = pats }, "ignore-previous-rules");
        if (r.types.isSet(1)) try e.write(".*", false, null, null, Methods.full, .{ .frame = pats }, "ignore-previous-rules");
    }

    const Frames = union(enum) {
        any,
        only: []const []const u8,
        except: []const []const u8,
    };

    fn one(e: *Emitter, r: *const Rule, url: []const u8, frames: Frames, action: []const u8) !void {
        const cond: Cond = switch (frames) {
            .any => .none,
            .only => |ds| .{ .frame = try e.domainList(ds) },
            .except => |ds| .{ .not_frame = try e.domainList(ds) },
        };
        try e.write(url, r.case_sensitive, r.types, r.third_party, r.methods, cond, action);
    }

    fn domainList(e: *Emitter, ds: []const []const u8) ![]const []const u8 {
        const out = try e.ar.alloc([]const u8, ds.len);
        for (ds, out) |d, *o| o.* = try domainRegex(e.ar, d);
        return out;
    }

    const Cond = union(enum) {
        none,
        frame: []const []const u8,
        not_frame: []const []const u8,
        top: []const []const u8,
    };

    /// Writes one rule list rule for each request method it needs: a
    /// trigger takes one method or all.
    fn write(e: *Emitter, url: []const u8, case_sensitive: bool, types: ?Types, third_party: ?bool, methods: Methods, cond: Cond, action: []const u8) !void {
        if (methods.count() == dnr_methods.len) return e.writeOne(url, case_sensitive, types, third_party, null, cond, action);
        var it = methods.iterator(.{});
        while (it.next()) |m| try e.writeOne(url, case_sensitive, types, third_party, dnr_methods[m], cond, action);
    }

    fn writeOne(e: *Emitter, url: []const u8, case_sensitive: bool, types: ?Types, third_party: ?bool, method: ?[]const u8, cond: Cond, action: []const u8) !void {
        if (e.count == max_rules) try e.close();
        const w = &e.out.writer;
        try w.writeByte(if (e.count == 0) '[' else ',');
        e.count += 1;
        e.total += 1;
        try w.writeAll("{\"trigger\":{\"url-filter\":");
        try std.json.Stringify.encodeJsonString(url, .{}, w);
        if (case_sensitive) try w.writeAll(",\"url-filter-is-case-sensitive\":true");
        if (types) |ts| if (ts.count() < dnr_types.len) {
            try w.writeAll(",\"resource-type\":[");
            var it = ts.iterator(.{});
            var first = true;
            var seen_other = false;
            while (it.next()) |i| {
                const name = webkit_types[i];
                if (eql(name, "other")) {
                    if (seen_other) continue;
                    seen_other = true;
                }
                if (!first) try w.writeByte(',');
                first = false;
                try w.print("\"{s}\"", .{name});
            }
            try w.writeByte(']');
        };
        if (third_party) |tp| try w.print(",\"load-type\":[\"{s}\"]", .{if (tp) "third-party" else "first-party"});
        if (method) |m| try w.print(",\"request-method\":\"{s}\"", .{m});
        switch (cond) {
            .none => {},
            inline .frame, .not_frame, .top => |pats, tag| {
                try w.writeAll(switch (tag) {
                    .frame => ",\"if-frame-url\":[",
                    .not_frame => ",\"unless-frame-url\":[",
                    else => ",\"if-top-url\":[",
                });
                for (pats, 0..) |p, i| {
                    if (i > 0) try w.writeByte(',');
                    try std.json.Stringify.encodeJsonString(p, .{}, w);
                }
                try w.writeByte(']');
            },
        }
        try w.print("}},\"action\":{{\"type\":\"{s}\"}}}}", .{action});
    }
};

fn obj(o: std.json.ObjectMap, k: []const u8) ?std.json.ObjectMap {
    const v = o.get(k) orelse return null;
    return if (v == .object) v.object else null;
}

fn str(o: std.json.ObjectMap, k: []const u8) ?[]const u8 {
    const v = o.get(k) orelse return null;
    return if (v == .string) v.string else null;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

const t = std.testing;

fn run(json: []const u8) ![]const u8 {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const v = try std.json.parseFromSliceLeaky(Value, arena.allocator(), json, .{});
    const st = try translate(arena.allocator(), v.array.items);
    try t.expectEqual(@as(usize, 1), st.lists.len);
    return t.allocator.dupe(u8, st.lists[0]);
}

fn expectRules(json: []const u8, want: []const u8) !void {
    const got = try run(json);
    defer t.allocator.free(got);
    try t.expectEqualStrings(want, got);
}

test "urlFilter syntax becomes WebKit regexes" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("^[^:]+://+([^:/]+\\.)?ads\\.example\\.com[:/]", (try urlFilterRegex(a, "||ads.example.com^")).?);
    try t.expectEqualStrings("^https://a\\.org/x\\?y=1$", (try urlFilterRegex(a, "|https://a.org/x?y=1|")).?);
    try t.expectEqualStrings("/ad[^a-zA-Z0-9_.%-]banner.*\\.gif", (try urlFilterRegex(a, "/ad^banner*.gif")).?);
    try t.expectEqualStrings(".*", (try urlFilterRegex(a, "")).?);
    try t.expect(try urlFilterRegex(a, "caf\xc3\xa9") == null);
}

test regexSupported {
    try t.expect(regexSupported("^https?://[^/]+/ads/.*\\.js$"));
    try t.expect(regexSupported("a(?:b)?c"));
    try t.expect(regexSupported("a[|{]b"));
    try t.expect(!regexSupported("a|b"));
    try t.expect(!regexSupported("a{2}"));
    try t.expect(!regexSupported("a\\d"));
    try t.expect(!regexSupported("a(?=b)"));
    try t.expect(!regexSupported("a^b"));
    try t.expect(!regexSupported("[ab"));
}

test "an allow outranking a block comes after it, a block outranking an allow after that" {
    try expectRules(
        \\[{"id":1,"priority":5,"action":{"type":"block"},"condition":{"urlFilter":"b"}},
        \\ {"id":2,"priority":2,"action":{"type":"allow"},"condition":{"urlFilter":"a"}},
        \\ {"id":3,"priority":2,"action":{"type":"block"},"condition":{"urlFilter":"c"}}]
    ,
        \\[{"trigger":{"url-filter":"c","resource-type":["child-document","style-sheet","script","image","font","other","fetch","ping","csp-report","media","websocket"]},"action":{"type":"block"}},{"trigger":{"url-filter":"a","resource-type":["child-document","style-sheet","script","image","font","other","fetch","ping","csp-report","media","websocket"]},"action":{"type":"ignore-previous-rules"}},{"trigger":{"url-filter":"b","resource-type":["child-document","style-sheet","script","image","font","other","fetch","ping","csp-report","media","websocket"]},"action":{"type":"block"}}]
    );
}

test "request domains become a rule each, initiators frame patterns, party a load type" {
    try expectRules(
        \\[{"id":1,"action":{"type":"block"},"condition":{"requestDomains":["a.com","b.org"],"initiatorDomains":["x.net"],"domainType":"thirdParty","resourceTypes":["script","xmlhttprequest"],"requestMethods":["post"]}}]
    ,
        \\[{"trigger":{"url-filter":"^[^:]+://+([^:/]+\\.)?a\\.com[:/]","resource-type":["script","fetch"],"load-type":["third-party"],"request-method":"post","if-frame-url":["^[^:]+://+([^:/]+\\.)?x\\.net[:/]"]},"action":{"type":"block"}},{"trigger":{"url-filter":"^[^:]+://+([^:/]+\\.)?b\\.org[:/]","resource-type":["script","fetch"],"load-type":["third-party"],"request-method":"post","if-frame-url":["^[^:]+://+([^:/]+\\.)?x\\.net[:/]"]},"action":{"type":"block"}}]
    );
}

test "an exclusion a trigger cannot carry goes first, undone at once" {
    try expectRules(
        \\[{"id":1,"priority":3,"action":{"type":"block"},"condition":{"urlFilter":"t"}},
        \\ {"id":2,"priority":3,"action":{"type":"block"},"condition":{"resourceTypes":["script"],"excludedRequestDomains":["cdn.com"]}}]
    ,
        \\[{"trigger":{"url-filter":".*","resource-type":["script"]},"action":{"type":"block"}},{"trigger":{"url-filter":"^[^:]+://+([^:/]+\\.)?cdn\\.com[:/]","resource-type":["script"]},"action":{"type":"ignore-previous-rules"}},{"trigger":{"url-filter":"t","resource-type":["child-document","style-sheet","script","image","font","other","fetch","ping","csp-report","media","websocket"]},"action":{"type":"block"}}]
    );
}

test "allowAllRequests allows what a matching page or frame loads" {
    try expectRules(
        \\[{"id":1,"action":{"type":"allowAllRequests"},"condition":{"requestDomains":["ok.com"],"resourceTypes":["main_frame"]}}]
    ,
        \\[{"trigger":{"url-filter":".*","if-top-url":["^[^:]+://+([^:/]+\\.)?ok\\.com[:/]"]},"action":{"type":"ignore-previous-rules"}}]
    );
}

test "what a rule list cannot carry is skipped and counted" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const v = try std.json.parseFromSliceLeaky(Value, arena.allocator(),
        \\[{"id":1,"action":{"type":"redirect","redirect":{"url":"https://a.org/"}},"condition":{"urlFilter":"x"}},
        \\ {"id":2,"action":{"type":"block"},"condition":{"regexFilter":"a|b"}},
        \\ {"id":3,"action":{"type":"block"},"condition":{"urlFilter":"x","tabIds":[1]}},
        \\ {"id":4,"action":{"type":"block"},"condition":{"urlFilter":"|https://x/","requestDomains":["a.com"]}},
        \\ {"id":5,"action":{"type":"block"},"condition":{"urlFilter":"ok"}}]
    , .{});
    const st = try translate(arena.allocator(), v.array.items);
    try t.expectEqual(@as(usize, 5), st.read);
    try t.expectEqual(@as(usize, 4), st.skipped);
    try t.expectEqual(@as(usize, 1), st.written);
}

test "more rules than a list holds go on in another" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var json: std.ArrayList(u8) = .empty;
    try json.appendSlice(a, "[{\"id\":1,\"action\":{\"type\":\"block\"},\"condition\":{\"requestDomains\":[");
    for (0..max_rules + 1) |i| try json.print(a, "{s}\"d{d}.com\"", .{ if (i > 0) "," else "", i });
    try json.appendSlice(a, "]}}]");
    const v = try std.json.parseFromSliceLeaky(Value, a, json.items, .{});
    const st = try translate(a, v.array.items);
    try t.expectEqual(@as(usize, 2), st.lists.len);
    try t.expectEqual(@as(usize, max_rules + 1), st.written);
    const last = try std.json.parseFromSliceLeaky(Value, a, st.lists[1], .{});
    try t.expectEqual(@as(usize, 1), last.array.items.len);
}
