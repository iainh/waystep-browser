//! Adblock-style filter lists, as EasyList and uBlock Origin's lists are
//! written, as WebKit content rule lists. Network filters become rules
//! that block or let through requests, and element hiding filters rules
//! that hide what their selectors match, so a page is filtered without
//! any script of ours running in it.
//!
//! A rule list runs its rules in order, each adding its action, and
//! `ignore-previous-rules` drops what came before. Rules go out in this
//! order:
//! 1. Blocking filters.
//! 2. Exception filters (`@@`), which undo the blocks before them.
//! 3. `$important` blocking filters, which exceptions do not undo.
//! 4. Generic element hiding (`##sel`), then `$generichide` exceptions,
//!    then site-specific hiding (`site##sel`), then `$elemhide`
//!    exceptions, all matching only pages' and frames' own loads. An
//!    exception that matches the page undoes the hiding before it, so
//!    hiding comes after the network exceptions.
//! 5. `$document` exceptions, which undo everything on their pages.
//!
//! A list holds at most `max_rules`. More blocking filters go on in
//! another list, which repeats the exceptions (2 and 5), since an
//! exception undoes only what its own list did.
//!
//! What a rule list cannot do is left out and counted: scriptlets
//! (`##+js`), procedural and style filters (`#?#`, `:has-text`, `:style`
//! and the like), HTML filters, redirects that are not also blocks,
//! `$removeparam`, `$csp` and other options that rewrite rather than
//! block, regular expressions WebKit's engine does not take, entity
//! domains (`example.*`) and `$specifichide`; and generic hiding that
//! ends in a bare tag (`tagKeyed`), which costs every page too much.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dnr = @import("dnr.zig");

pub const max_rules = dnr.max_rules;

/// Changes when the translation does, so lists compiled by an older one
/// are compiled again.
pub const version: u64 = 2;

pub const Stats = struct {
    /// Filters read, and those left out as unsupported.
    read: usize = 0,
    skipped: usize = 0,
    /// Rule list rules written.
    written: usize = 0,
    /// The rule lists, each a JSON array.
    lists: []const []const u8 = &.{},
};

/// WebKit's resource types; a filter with none named gets all but the
/// page itself and pop-ups, as Adblock Plus does.
const wk_types = [_][]const u8{ "top-document", "child-document", "style-sheet", "script", "image", "font", "media", "fetch", "websocket", "ping", "other", "popup", "svg-document", "csp-report" };
const Types = std.bit_set.IntegerBitSet(wk_types.len);
const top_document = 0;
const popup = 11;
/// Pages and frames. Hiding rules match only their loads: a hiding rule
/// any load matches is added again by each of a page's requests, which
/// an exception for the page cannot undo.
const documents: Types = .{ .mask = 0b11 };

/// The filter options that name resource types, and WebKit's types for
/// each.
const type_options = std.StaticStringMap([]const u8).initComptime(.{
    .{ "script", "script" },
    .{ "image", "image" },
    .{ "stylesheet", "style-sheet" },
    .{ "css", "style-sheet" },
    .{ "subdocument", "child-document" },
    .{ "frame", "child-document" },
    .{ "xmlhttprequest", "fetch" },
    .{ "xhr", "fetch" },
    .{ "font", "font" },
    .{ "media", "media" },
    .{ "websocket", "websocket" },
    .{ "ping", "ping" },
    .{ "beacon", "ping" },
    .{ "other", "other" },
    .{ "object", "other" },
    .{ "object-subrequest", "other" },
    .{ "webrtc", "other" },
    .{ "popup", "popup" },
    .{ "document", "top-document" },
    .{ "doc", "top-document" },
});

/// Selector parts only uBlock Origin's or AdGuard's scripts understand.
const procedural = [_][]const u8{
    ":has-text(",   ":upward(",          ":xpath(",          ":matches-css",   ":matches-attr(",
    ":matches-path(", ":matches-prop(",  ":matches-media(",  ":min-text-length(", ":watch-attr(",
    ":remove(",     ":remove-attr(",     ":remove-class(",   ":style(",        ":others(",
    ":-abp-",       ":contains(",        ":nth-ancestor(",   ":if(",           ":if-not(",
    "[-ext-",       ":spath(",           ":shadow",
};

/// A network filter as a rule list trigger.
const Net = struct {
    url: []const u8,
    case_sensitive: bool = false,
    types: Types,
    third_party: ?bool = null,
    method: ?[]const u8 = null,
    /// Sites it applies on, or does not; WebKit domains, `*` before.
    domains: []const []const u8 = &.{},
    not_domains: []const []const u8 = &.{},
};

const Parsed = union(enum) {
    skip,
    block: Net,
    important: Net,
    allow: Net,
    /// Exceptions for pages: by the regex of their address.
    document: []const u8,
    elemhide: []const u8,
    generichide: []const u8,
    hide: Cosmetic,
};

const Cosmetic = struct {
    selector: []const u8,
    exception: bool,
    domains: []const []const u8,
    not_domains: []const []const u8,
};

/// `raw`, one domain of a filter, as WebKit's `if-domain` takes it: it
/// and the names under it. Null for one WebKit cannot match, as an
/// entity (`example.*`), a regex or a name not in ASCII.
fn siteDomain(ar: Allocator, raw: []const u8) !?[]const u8 {
    if (raw.len == 0) return null;
    const out = try ar.alloc(u8, raw.len + 1);
    out[0] = '*';
    for (raw, out[1..]) |ch, *o| {
        const l = std.ascii.toLower(ch);
        if (!(std.ascii.isAlphanumeric(l) or l == '.' or l == '-' or l == '_')) return null;
        o.* = l;
    }
    if (raw[raw.len - 1] == '.' or raw[0] == '.') return null;
    return out;
}

/// The domains of `list`, split by `sep`, sorted into those it applies
/// on and those it does not; null when it applied only on domains
/// WebKit cannot match, so it would wrongly apply everywhere.
fn domainLists(ar: Allocator, list: []const u8, sep: u8) !?struct { on: []const []const u8, off: []const []const u8 } {
    var on: std.ArrayList([]const u8) = .empty;
    var off: std.ArrayList([]const u8) = .empty;
    var dropped_on = false;
    var it = std.mem.splitScalar(u8, list, sep);
    while (it.next()) |part| {
        const d = std.mem.trim(u8, part, " ");
        if (d.len == 0) continue;
        const neg = d[0] == '~';
        const site = try siteDomain(ar, if (neg) d[1..] else d) orelse {
            if (!neg) dropped_on = true;
            continue;
        };
        try (if (neg) &off else &on).append(ar, site);
    }
    if (dropped_on and on.items.len == 0) return null;
    return .{ .on = on.items, .off = off.items };
}

/// One line of a list, trimmed, not a comment.
fn parseLine(ar: Allocator, line: []const u8) !Parsed {
    // A hosts file's line: the host is blocked.
    for ([_][]const u8{ "0.0.0.0 ", "127.0.0.1 ", "::1 " }) |p| if (std.mem.startsWith(u8, line, p)) {
        const host = std.mem.trim(u8, line[p.len..], " \t");
        const end = std.mem.indexOfAny(u8, host, " \t#") orelse host.len;
        const h = host[0..end];
        if (h.len == 0 or std.mem.eql(u8, h, "localhost") or std.mem.eql(u8, h, "0.0.0.0")) return .skip;
        return parseNet(ar, try std.mem.concat(ar, u8, &.{ "||", h, "^" }));
    };
    if (cosmeticSplit(line)) |cs| return parseCosmetic(ar, cs);
    return parseNet(ar, line);
}

const Split = struct { domains: []const u8, sep: []const u8, body: []const u8 };

const separators = [_][]const u8{ "#@?#", "#@$#", "#@%#", "#@#", "#?#", "#$#", "#%#", "##" };

/// An element hiding filter's (or another cosmetic filter's) domains,
/// separator and selector, when `line` is one.
fn cosmeticSplit(line: []const u8) ?Split {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, line, i, '#')) |at| : (i = at + 1) {
        for (separators) |sep| if (std.mem.startsWith(u8, line[at..], sep)) {
            const d = line[0..at];
            // Before it, only domains: else it is a network filter with
            // a `#` in its address.
            for (d) |ch| if (ch == '/' or ch == '|' or ch == '^' or ch == '$' or ch == '?' or ch == '=' or ch == '&') return null;
            return .{ .domains = d, .sep = sep, .body = line[at + sep.len ..] };
        };
    }
    return null;
}

fn parseCosmetic(ar: Allocator, s: Split) !Parsed {
    const exception = std.mem.eql(u8, s.sep, "#@#");
    if (!exception and !std.mem.eql(u8, s.sep, "##")) return .skip;
    const sel = std.mem.trim(u8, s.body, " ");
    if (sel.len == 0 or sel[0] == '+' or sel[0] == '^') return .skip;
    for (procedural) |p| if (std.mem.indexOf(u8, sel, p) != null) return .skip;
    const ds = try domainLists(ar, s.domains, ',') orelse return .skip;
    if (!exception and ds.on.len == 0 and tagKeyed(sel)) return .skip;
    return .{ .hide = .{ .selector = sel, .exception = exception, .domains = ds.on, .not_domains = ds.off } };
}

/// Whether `sel` ends in a bare tag after a combinator, as `a[href^=x]
/// > img`: WebKit checks it on every such element and its ancestors, so
/// a few of them on every page cost more than all the rest.
fn tagKeyed(sel: []const u8) bool {
    var depth: i32 = 0;
    var i = sel.len;
    while (i > 0) {
        i -= 1;
        switch (sel[i]) {
            ']', ')' => depth += 1,
            '[', '(' => depth -= 1,
            ' ', '>', '+', '~' => if (depth == 0) {
                const key = std.mem.trim(u8, sel[i + 1 ..], " ");
                for (key) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '*')) return false;
                return true;
            },
            else => {},
        }
    }
    return false;
}

/// The `$` that starts a network filter's options, if it has some.
fn optionsAt(f: []const u8) ?usize {
    // A regex filter's own `$` is inside its slashes.
    if (f.len > 1 and f[0] == '/') {
        if (std.mem.lastIndexOf(u8, f, "/$")) |close| if (close > 0) return close + 1;
        if (f[f.len - 1] == '/') return null;
    }
    return std.mem.lastIndexOfScalar(u8, f, '$');
}

fn parseNet(ar: Allocator, line: []const u8) !Parsed {
    var f = line;
    const exception = std.mem.startsWith(u8, f, "@@");
    if (exception) f = f[2..];
    var pattern = f;
    var opts: []const u8 = "";
    if (optionsAt(f)) |at| {
        pattern = f[0..at];
        opts = f[at + 1 ..];
    }
    var n: Net = .{ .url = "", .types = Types.empty };
    var negated = Types.empty;
    var important = false;
    var page: enum { none, document, elemhide, generichide } = .none;
    var it = std.mem.splitScalar(u8, opts, ',');
    while (opts.len > 0) {
        const raw = it.next() orelse break;
        const o = std.mem.trim(u8, raw, " ");
        const eq = std.mem.indexOfScalar(u8, o, '=');
        const name = o[0 .. eq orelse o.len];
        const value = if (eq) |e| o[e + 1 ..] else "";
        const neg = name.len > 0 and name[0] == '~';
        const bare = if (neg) name[1..] else name;
        if (type_options.get(bare)) |wk| {
            // An exception for pages is about the page, not its loading.
            if (exception and !neg and std.mem.eql(u8, wk, "top-document")) {
                page = .document;
                continue;
            }
            const i = typeIndex(wk);
            if (neg) negated.set(i) else n.types.set(i);
        } else if (std.mem.eql(u8, bare, "third-party") or std.mem.eql(u8, bare, "3p") or std.mem.eql(u8, bare, "strict3p")) {
            n.third_party = !neg;
        } else if (std.mem.eql(u8, bare, "first-party") or std.mem.eql(u8, bare, "1p") or std.mem.eql(u8, bare, "strict1p")) {
            n.third_party = neg;
        } else if (std.mem.eql(u8, name, "domain") or std.mem.eql(u8, name, "from")) {
            const ds = try domainLists(ar, value, '|') orelse return .skip;
            n.domains = ds.on;
            n.not_domains = ds.off;
        } else if (std.mem.eql(u8, name, "important")) {
            important = true;
        } else if (std.mem.eql(u8, name, "match-case")) {
            n.case_sensitive = true;
        } else if (std.mem.eql(u8, name, "all")) {
            n.types = Types.full;
        } else if (std.mem.eql(u8, name, "method")) {
            if (std.mem.indexOfAny(u8, value, "|~") != null or value.len == 0) return .skip;
            n.method = try std.ascii.allocLowerString(ar, value);
        } else if (exception and (std.mem.eql(u8, name, "elemhide") or std.mem.eql(u8, name, "ehide"))) {
            page = .elemhide;
        } else if (exception and (std.mem.eql(u8, name, "generichide") or std.mem.eql(u8, name, "ghide"))) {
            page = .generichide;
        } else if (!exception and (std.mem.eql(u8, name, "redirect") or std.mem.eql(u8, name, "empty") or std.mem.eql(u8, name, "mp4"))) {
            // Blocked, if not answered with something else.
        } else if (std.mem.eql(u8, name, "badfilter") or std.mem.eql(u8, name, "reason")) {
            // Handled before, or only words.
        } else {
            // Rewriting, redirecting only, and options not known.
            return .skip;
        }
    }
    n.url = try patternRegex(ar, pattern) orelse return .skip;
    switch (page) {
        .document => return .{ .document = n.url },
        .elemhide => return .{ .elemhide = n.url },
        .generichide => return .{ .generichide = n.url },
        .none => {},
    }
    if (n.types.count() == 0) {
        n.types = Types.full;
        n.types.unset(top_document);
        n.types.unset(popup);
    }
    n.types.setIntersection(negated.complement());
    if (n.types.count() == 0) return .skip;
    if (exception) return .{ .allow = n };
    return if (important) .{ .important = n } else .{ .block = n };
}

fn typeIndex(name: []const u8) usize {
    for (wk_types, 0..) |t, i| if (std.mem.eql(u8, t, name)) return i;
    unreachable;
}

/// A filter's address pattern as a WebKit regex, or null when WebKit
/// cannot match it.
fn patternRegex(ar: Allocator, p: []const u8) !?[]const u8 {
    if (p.len > 2 and p[0] == '/' and p[p.len - 1] == '/') {
        const re = p[1 .. p.len - 1];
        return if (dnr.regexSupported(re)) re else null;
    }
    return dnr.urlFilterRegex(ar, p);
}

/// `texts`, filter lists, as content rule lists, made in `ar`.
pub fn compile(ar: Allocator, texts: []const []const u8) !Stats {
    var st: Stats = .{};
    // The filters `$badfilter` filters turn off, as they are written.
    var bad: std.StringHashMapUnmanaged(void) = .empty;
    for (texts) |text| {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (std.mem.indexOf(u8, line, "badfilter") == null) continue;
            if (try withoutBadfilter(ar, line)) |f| try bad.put(ar, f, {});
        }
    }
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var e: Emitter = .{ .ar = ar };
    for (texts) |text| {
        var cond: Conditions = .{};
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '[') continue;
            if (line[0] == '!') {
                cond.directive(line);
                continue;
            }
            if (!cond.active() or bad.contains(line)) continue;
            if ((try seen.getOrPut(ar, line)).found_existing) continue;
            if (std.mem.indexOf(u8, line, "badfilter") != null and try withoutBadfilter(ar, line) != null) continue;
            st.read += 1;
            switch (try parseLine(ar, line)) {
                .skip => st.skipped += 1,
                else => |p| try e.add(p),
            }
        }
    }
    try e.finish();
    st.written = e.total;
    st.lists = e.lists.items;
    return st;
}

/// `line` without its `badfilter` option, if it has one.
fn withoutBadfilter(ar: Allocator, line: []const u8) !?[]const u8 {
    const at = optionsAt(if (std.mem.startsWith(u8, line, "@@")) line[2..] else line) orelse return null;
    const start = at + 1 + @as(usize, if (std.mem.startsWith(u8, line, "@@")) 2 else 0);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(ar, line[0 .. start - 1]);
    var found = false;
    var first = true;
    var it = std.mem.splitScalar(u8, line[start..], ',');
    while (it.next()) |o| {
        if (std.mem.eql(u8, o, "badfilter")) {
            found = true;
            continue;
        }
        try out.append(ar, if (first) '$' else ',');
        first = false;
        try out.appendSlice(ar, o);
    }
    return if (found) out.items else null;
}

/// uBlock Origin's `!#if`, `!#else` and `!#endif`: what lies under a
/// condition is read only when it holds. Every condition names another
/// browser or an ability this one lacks, so each is false.
const Conditions = struct {
    /// For each `!#if` open, whether its lines are read.
    stack: [16]bool = undefined,
    depth: usize = 0,

    fn active(c: *const Conditions) bool {
        for (c.stack[0..c.depth]) |on| if (!on) return false;
        return true;
    }

    fn directive(c: *Conditions, line: []const u8) void {
        if (std.mem.startsWith(u8, line, "!#if ")) {
            if (c.depth == c.stack.len) return;
            var p: Expr = .{ .s = line[5..] };
            c.stack[c.depth] = p.orExpr();
            c.depth += 1;
        } else if (std.mem.startsWith(u8, line, "!#else")) {
            if (c.depth > 0) c.stack[c.depth - 1] = !c.stack[c.depth - 1];
        } else if (std.mem.startsWith(u8, line, "!#endif")) {
            if (c.depth > 0) c.depth -= 1;
        }
    }
};

/// A condition: names, all false, with `!`, `&&`, `||` and brackets.
const Expr = struct {
    s: []const u8,
    i: usize = 0,

    fn skip(p: *Expr) void {
        while (p.i < p.s.len and p.s[p.i] == ' ') p.i += 1;
    }

    fn eat(p: *Expr, tok: []const u8) bool {
        p.skip();
        if (!std.mem.startsWith(u8, p.s[p.i..], tok)) return false;
        p.i += tok.len;
        return true;
    }

    fn orExpr(p: *Expr) bool {
        var v = p.andExpr();
        while (p.eat("||")) v = p.andExpr() or v;
        return v;
    }

    fn andExpr(p: *Expr) bool {
        var v = p.unary();
        while (p.eat("&&")) v = p.unary() and v;
        return v;
    }

    fn unary(p: *Expr) bool {
        if (p.eat("!")) return !p.unary();
        if (p.eat("(")) {
            const v = p.orExpr();
            _ = p.eat(")");
            return v;
        }
        p.skip();
        while (p.i < p.s.len and (std.ascii.isAlphanumeric(p.s[p.i]) or p.s[p.i] == '_')) p.i += 1;
        return false;
    }
};

/// A blocking filter's rules: one, or two when it excludes sites
/// within those it is for.
const Unit = struct { json: []const u8, n: usize };

const Emitter = struct {
    ar: Allocator,
    blocks: std.ArrayList(Unit) = .empty,
    allows: std.ArrayList([]const u8) = .empty,
    important: std.ArrayList(Unit) = .empty,
    generichide: std.ArrayList([]const u8) = .empty,
    elemhide: std.ArrayList([]const u8) = .empty,
    documents: std.ArrayList([]const u8) = .empty,
    /// Generic hiding, by selector: the sites it is not for.
    generic: std.StringArrayHashMapUnmanaged(std.ArrayList([]const u8)) = .empty,
    /// Site-specific hiding, by selector: the sites it is for.
    specific: std.StringArrayHashMapUnmanaged(std.ArrayList([]const u8)) = .empty,
    /// Selectors no site hides, and those some sites do not.
    off_everywhere: std.StringHashMapUnmanaged(void) = .empty,
    off_on: std.StringHashMapUnmanaged(std.ArrayList([]const u8)) = .empty,
    lists: std.ArrayList([]const u8) = .empty,
    total: usize = 0,

    fn add(e: *Emitter, p: Parsed) !void {
        switch (p) {
            .skip => {},
            .block => |n| try e.blocks.append(e.ar, try e.unit(n, "block")),
            .important => |n| try e.important.append(e.ar, try e.unit(n, "block")),
            .allow => |n| {
                var x = n;
                x.not_domains = if (n.domains.len > 0) &.{} else n.not_domains;
                try e.allows.append(e.ar, (try e.unit(x, "ignore-previous-rules")).json);
            },
            .document => |re| try e.documents.append(e.ar, try e.render(".*", &.{.{ "if-top-url", &.{re} }}, null, "ignore-previous-rules", null)),
            .elemhide => |re| try e.elemhide.append(e.ar, try e.pageRule(re)),
            .generichide => |re| try e.generichide.append(e.ar, try e.pageRule(re)),
            .hide => |h| try e.hide(h),
        }
    }

    fn hide(e: *Emitter, h: Cosmetic) !void {
        if (h.exception) {
            if (h.domains.len == 0) return e.off_everywhere.put(e.ar, h.selector, {});
            const gop = try e.off_on.getOrPut(e.ar, h.selector);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            return gop.value_ptr.appendSlice(e.ar, h.domains);
        }
        const map = if (h.domains.len == 0) &e.generic else &e.specific;
        const gop = try map.getOrPut(e.ar, h.selector);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.appendSlice(e.ar, if (h.domains.len == 0) h.not_domains else h.domains);
    }

    /// An exception for pages whose address matches `re`.
    fn pageRule(e: *Emitter, re: []const u8) ![]const u8 {
        return e.render(re, &.{}, documents, "ignore-previous-rules", null);
    }

    fn unit(e: *Emitter, n: Net, action: []const u8) !Unit {
        const conds: []const Cond = if (n.domains.len > 0)
            &.{.{ "if-domain", n.domains }}
        else if (n.not_domains.len > 0)
            &.{.{ "unless-domain", n.not_domains }}
        else
            &.{};
        const first = try e.renderNet(n, conds, action);
        if (n.domains.len == 0 or n.not_domains.len == 0) return .{ .json = first, .n = 1 };
        // The sites it is not for, within those it is: undone at once.
        const second = try e.renderNet(n, &.{.{ "if-domain", n.not_domains }}, "ignore-previous-rules");
        return .{ .json = try std.mem.concat(e.ar, u8, &.{ first, ",", second }), .n = 2 };
    }

    fn renderNet(e: *Emitter, n: Net, conds: []const Cond, action: []const u8) ![]const u8 {
        var w: std.Io.Writer.Allocating = .init(e.ar);
        try w.writer.writeAll("{\"trigger\":{\"url-filter\":");
        try std.json.Stringify.encodeJsonString(n.url, .{}, &w.writer);
        if (n.case_sensitive) try w.writer.writeAll(",\"url-filter-is-case-sensitive\":true");
        try writeTypes(&w.writer, n.types);
        if (n.third_party) |tp| try w.writer.print(",\"load-type\":[\"{s}\"]", .{if (tp) "third-party" else "first-party"});
        if (n.method) |m| try w.writer.print(",\"request-method\":\"{s}\"", .{m});
        try writeConds(&w.writer, conds);
        try w.writer.print("}},\"action\":{{\"type\":\"{s}\"}}}}", .{action});
        return w.written();
    }

    const Cond = struct { []const u8, []const []const u8 };

    /// A rule for any request, or those of `types`, under `conds`.
    fn render(e: *Emitter, url: []const u8, conds: []const Cond, types: ?Types, action: []const u8, selector: ?[]const u8) ![]const u8 {
        var w: std.Io.Writer.Allocating = .init(e.ar);
        try w.writer.writeAll("{\"trigger\":{\"url-filter\":");
        try std.json.Stringify.encodeJsonString(url, .{}, &w.writer);
        if (types) |t| try writeTypes(&w.writer, t);
        try writeConds(&w.writer, conds);
        try w.writer.print("}},\"action\":{{\"type\":\"{s}\"", .{action});
        if (selector) |s| {
            try w.writer.writeAll(",\"selector\":");
            try std.json.Stringify.encodeJsonString(s, .{}, &w.writer);
        }
        try w.writer.writeAll("}}");
        return w.written();
    }

    fn writeTypes(w: *std.Io.Writer, t: Types) !void {
        if (t.count() == wk_types.len) return;
        try w.writeAll(",\"resource-type\":[");
        var it = t.iterator(.{});
        var first = true;
        while (it.next()) |i| {
            if (!first) try w.writeByte(',');
            first = false;
            try w.print("\"{s}\"", .{wk_types[i]});
        }
        try w.writeByte(']');
    }

    fn writeConds(w: *std.Io.Writer, conds: []const Cond) !void {
        for (conds) |cd| {
            try w.print(",\"{s}\":[", .{cd[0]});
            for (cd[1], 0..) |x, i| {
                if (i > 0) try w.writeByte(',');
                try std.json.Stringify.encodeJsonString(x, .{}, w);
            }
            try w.writeByte(']');
        }
    }

    /// The element hiding rules, generic ones and their exceptions
    /// first, then site-specific ones and theirs.
    fn cosmetics(e: *Emitter) !std.ArrayList([]const u8) {
        var out: std.ArrayList([]const u8) = .empty;
        for (e.generic.keys(), e.generic.values()) |sel, not| {
            if (e.off_everywhere.contains(sel)) continue;
            var unless: std.ArrayList([]const u8) = .empty;
            try unless.appendSlice(e.ar, not.items);
            if (e.off_on.get(sel)) |off| try unless.appendSlice(e.ar, off.items);
            const conds: []const Cond = if (unless.items.len > 0) &.{.{ "unless-domain", unless.items }} else &.{};
            try out.append(e.ar, try e.render(".*", conds, documents, "css-display-none", sel));
        }
        try out.appendSlice(e.ar, e.generichide.items);
        for (e.specific.keys(), e.specific.values()) |sel, on| {
            if (e.off_everywhere.contains(sel)) continue;
            const off: []const []const u8 = if (e.off_on.get(sel)) |o| o.items else &.{};
            var seen: std.StringHashMapUnmanaged(void) = .empty;
            var keep: std.ArrayList([]const u8) = .empty;
            for (on.items) |d| {
                if (covered(d, off) or (try seen.getOrPut(e.ar, d)).found_existing) continue;
                try keep.append(e.ar, d);
            }
            if (keep.items.len == 0) continue;
            try out.append(e.ar, try e.render(".*", &.{.{ "if-domain", keep.items }}, documents, "css-display-none", sel));
        }
        try out.appendSlice(e.ar, e.elemhide.items);
        return out;
    }

    /// Splits the rules into lists, each with the exceptions after its
    /// share of the blocking filters.
    fn finish(e: *Emitter) !void {
        const cos = try e.cosmetics();
        var important_n: usize = 0;
        for (e.important.items) |u| important_n += u.n;
        const shared = e.allows.items.len + e.documents.items.len;
        const first_extra = important_n + cos.items.len;
        if (shared + first_extra >= max_rules) return error.TooManyRules;
        var i: usize = 0;
        var first = true;
        while (first or i < e.blocks.items.len) {
            const room = max_rules - shared - (if (first) first_extra else 0);
            var w: std.Io.Writer.Allocating = .init(e.ar);
            var n: usize = 0;
            try w.writer.writeByte('[');
            while (i < e.blocks.items.len and n + e.blocks.items[i].n <= room) : (i += 1) {
                try e.put(&w.writer, &n, e.blocks.items[i].json, e.blocks.items[i].n);
            }
            for (e.allows.items) |r| try e.put(&w.writer, &n, r, 1);
            if (first) {
                for (e.important.items) |u| try e.put(&w.writer, &n, u.json, u.n);
                for (cos.items) |r| try e.put(&w.writer, &n, r, 1);
            }
            for (e.documents.items) |r| try e.put(&w.writer, &n, r, 1);
            try w.writer.writeByte(']');
            first = false;
            if (n == 0) break;
            try e.lists.append(e.ar, w.written());
            e.total += n;
        }
    }

    fn put(_: *Emitter, w: *std.Io.Writer, n: *usize, json: []const u8, count: usize) !void {
        if (n.* > 0) try w.writeByte(',');
        try w.writeAll(json);
        n.* += count;
    }
};

/// Whether site `d` (`*name`) is one of `off` or under one.
fn covered(d: []const u8, off: []const []const u8) bool {
    for (off) |o| {
        const name = o[1..];
        if (std.mem.eql(u8, d[1..], name)) return true;
        if (d.len > name.len + 1 and std.mem.endsWith(u8, d, name) and d[d.len - name.len - 1] == '.') return true;
    }
    return false;
}

const testing = std.testing;

/// The lists `text` compiles to, one a line.
fn run(text: []const u8) ![]const u8 {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const st = try compile(arena.allocator(), &.{text});
    return std.mem.join(testing.allocator, "\n", st.lists);
}

fn expectLists(text: []const u8, want: []const u8) !void {
    const got = try run(text);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

const host_re = "^[^:]+://+([^:/]+\\\\.)?";
const no_page = "\"resource-type\":[\"child-document\",\"style-sheet\",\"script\",\"image\",\"font\",\"media\",\"fetch\",\"websocket\",\"ping\",\"other\",\"svg-document\",\"csp-report\"]";

test "exceptions follow blocks, hiding follows network exceptions, page exceptions come last" {
    try expectLists(
        \\@@||a.com^$document
        \\a.com#@#.ad
        \\##.ad
        \\b.com##.side
        \\@@||c.com^$generichide
        \\||ads.com^$important
        \\@@||ads.com/ok^
        \\||ads.com^
        \\@@||d.com^$elemhide
    ,
        "[{\"trigger\":{\"url-filter\":\"" ++ host_re ++ "ads\\\\.com[:/]\"," ++ no_page ++ "},\"action\":{\"type\":\"block\"}}," ++
            "{\"trigger\":{\"url-filter\":\"" ++ host_re ++ "ads\\\\.com/ok([^a-zA-Z0-9_.%-].*)?$\"," ++ no_page ++ "},\"action\":{\"type\":\"ignore-previous-rules\"}}," ++
            "{\"trigger\":{\"url-filter\":\"" ++ host_re ++ "ads\\\\.com[:/]\"," ++ no_page ++ "},\"action\":{\"type\":\"block\"}}," ++
            "{\"trigger\":{\"url-filter\":\".*\",\"resource-type\":[\"top-document\",\"child-document\"],\"unless-domain\":[\"*a.com\"]},\"action\":{\"type\":\"css-display-none\",\"selector\":\".ad\"}}," ++
            "{\"trigger\":{\"url-filter\":\"" ++ host_re ++ "c\\\\.com[:/]\",\"resource-type\":[\"top-document\",\"child-document\"]},\"action\":{\"type\":\"ignore-previous-rules\"}}," ++
            "{\"trigger\":{\"url-filter\":\".*\",\"resource-type\":[\"top-document\",\"child-document\"],\"if-domain\":[\"*b.com\"]},\"action\":{\"type\":\"css-display-none\",\"selector\":\".side\"}}," ++
            "{\"trigger\":{\"url-filter\":\"" ++ host_re ++ "d\\\\.com[:/]\",\"resource-type\":[\"top-document\",\"child-document\"]},\"action\":{\"type\":\"ignore-previous-rules\"}}," ++
            "{\"trigger\":{\"url-filter\":\".*\",\"if-top-url\":[\"" ++ host_re ++ "a\\\\.com[:/]\"]},\"action\":{\"type\":\"ignore-previous-rules\"}}]",
    );
}

test "options become trigger fields, and a site excluded within one included is undone" {
    try expectLists(
        \\/banner/*$script,image,third-party,domain=Example.com|~ads.example.com
        \\||x.com^$~script,1p,match-case
    ,
        "[{\"trigger\":{\"url-filter\":\"/banner/.*\",\"resource-type\":[\"script\",\"image\"],\"load-type\":[\"third-party\"],\"if-domain\":[\"*example.com\"]},\"action\":{\"type\":\"block\"}}," ++
            "{\"trigger\":{\"url-filter\":\"/banner/.*\",\"resource-type\":[\"script\",\"image\"],\"load-type\":[\"third-party\"],\"if-domain\":[\"*ads.example.com\"]},\"action\":{\"type\":\"ignore-previous-rules\"}}," ++
            "{\"trigger\":{\"url-filter\":\"" ++ host_re ++ "x\\\\.com[:/]\",\"url-filter-is-case-sensitive\":true,\"resource-type\":[\"child-document\",\"style-sheet\",\"image\",\"font\",\"media\",\"fetch\",\"websocket\",\"ping\",\"other\",\"svg-document\",\"csp-report\"],\"load-type\":[\"first-party\"]},\"action\":{\"type\":\"block\"}}]",
    );
}

test "a site's hiding exception takes it from that selector's sites" {
    try expectLists(
        \\a.com,b.com,c.b.com##.ad
        \\b.com#@#.ad
        \\x.com##.gone
        \\#@#.gone
    ,
        "[{\"trigger\":{\"url-filter\":\".*\",\"resource-type\":[\"top-document\",\"child-document\"],\"if-domain\":[\"*a.com\"]},\"action\":{\"type\":\"css-display-none\",\"selector\":\".ad\"}}]",
    );
}

test "what a rule list cannot do is skipped and counted" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const st = try compile(arena.allocator(), &.{
        \\! a comment
        \\[Adblock Plus 2.0]
        \\example.com##+js(nobab)
        \\example.com#?#.ad:has-text(Sponsored)
        \\example.*##.ad
        \\##.x:style(color: red)
        \\||a.com^$removeparam=utm
        \\||a.com^$domain=b.*
        \\/a|b/$script
        \\##a[href^="https://ad.example/"] > img
        \\||ok.com^
        ,
    });
    try testing.expectEqual(@as(usize, 9), st.read);
    try testing.expectEqual(@as(usize, 8), st.skipped);
    try testing.expectEqual(@as(usize, 1), st.written);
}

test "badfilter turns its filter off, and conditions that do not hold hide their filters" {
    try expectLists(
        \\||a.com^$script
        \\||a.com^$script,badfilter
        \\!#if env_chromium
        \\||b.com^
        \\!#else
        \\!#if !(cap_html_filtering && env_firefox)
        \\||c.com^$image
        \\!#endif
        \\!#endif
    ,
        "[{\"trigger\":{\"url-filter\":\"" ++ host_re ++ "c\\\\.com[:/]\",\"resource-type\":[\"image\"]},\"action\":{\"type\":\"block\"}}]",
    );
}

test "blocks past a list's room go on in another, which repeats the exceptions" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    try text.appendSlice(testing.allocator, "@@||ok.com^\n##.ad\n");
    for (0..max_rules) |i| try text.print(testing.allocator, "||h{d}.com^\n", .{i});
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const st = try compile(arena.allocator(), &.{text.items});
    try testing.expectEqual(@as(usize, 2), st.lists.len);
    // The first: blocks, its exception and the hiding; the second: the
    // two blocks left and the exception again.
    try testing.expectEqual(@as(usize, max_rules + 3), st.written);
    try testing.expect(std.mem.endsWith(u8, st.lists[1], "ok\\\\.com[:/]\"," ++ no_page ++ "},\"action\":{\"type\":\"ignore-previous-rules\"}}]"));
    try testing.expect(std.mem.indexOf(u8, st.lists[1], "css-display-none") == null);
}
