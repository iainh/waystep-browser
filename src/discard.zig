//! When the browser unloads tabs the user is not looking at, to give
//! their memory back: once a tab has been hidden as long as the
//! settings say, or, while the system is about to run out of memory, the
//! one hidden longest. An unloaded tab is asleep, as a tab from last time
//! is, and loads again where it was when it is shown (src/main.zig).

const std = @import("std");
const c = @import("c");

/// How long a tab must be hidden before it is unloaded, as the settings
/// offer: never, then from half an hour to eight hours.
pub const minutes = [_]u32{ 0, 30, 60, 120, 240, 480 };
/// Each as the settings file keeps it.
pub const keys = [_][]const u8{ "never", "30", "60", "120", "240", "480" };
pub const names = [_][]const u8{ "Never", "After 30 minutes", "After 1 hour", "After 2 hours", "After 4 hours", "After 8 hours" };
/// Two hours.
pub const default_choice = 3;

/// A page's title and icon may still change this long after it loads,
/// which says nothing of what it does later.
pub const settle_us: i64 = 10 * std.time.us_per_s;

/// How often the tabs are looked over.
pub const check_seconds = 5;

/// While memory is short, a tab seen this lately is likely one the user
/// comes back to soon, so it stays.
pub const pressure_hidden_us: i64 = 10 * std.time.us_per_min;

/// A tab that played sound this lately may play on, as a playlist does
/// between songs.
pub const quiet_us: i64 = std.time.us_per_min;

/// Whether the system is about to run out of memory, from the text of
/// /proc/meminfo: little is left of what Linux could hand out without
/// swapping, a twentieth of all memory, but at least 200 MiB, and on a
/// machine with much memory no more than 1 GiB. False when it cannot
/// tell.
pub fn memoryShort(meminfo: []const u8) bool {
    var total: ?u64 = null;
    var available: ?u64 = null;
    var lines = std.mem.splitScalar(u8, meminfo, '\n');
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        var words = std.mem.tokenizeScalar(u8, line[colon + 1 ..], ' ');
        const kib = std.fmt.parseInt(u64, words.next() orelse continue, 10) catch continue;
        const name = line[0..colon];
        if (std.mem.eql(u8, name, "MemTotal")) total = kib;
        if (std.mem.eql(u8, name, "MemAvailable")) available = kib;
    }
    const t = total orelse return false;
    const a = available orelse return false;
    if (t == 0) return false;
    return a <= std.math.clamp(t / 100 * 5, 200 * 1024, 1024 * 1024);
}

/// Whether the system is about to run out of memory now.
pub fn systemMemoryShort() bool {
    // Its first lines, which name both, fit.
    var buf: [4096]u8 = undefined;
    const fd = c.open("/proc/meminfo", c.O_RDONLY | c.O_CLOEXEC);
    if (fd < 0) return false;
    defer _ = c.close(fd);
    const n = c.read(fd, &buf, buf.len);
    if (n <= 0) return false;
    return memoryShort(buf[0..@intCast(n)]);
}

test "memory is short once what is available falls to a twentieth, kept between 200 MiB and 1 GiB" {
    // 8 GiB: a twentieth, 409.6 MiB (419428 KiB).
    try std.testing.expect(!memoryShort("MemTotal:        8388608 kB\nMemFree: 1 kB\nMemAvailable:     419500 kB\n"));
    try std.testing.expect(memoryShort("MemTotal:        8388608 kB\nMemFree: 1 kB\nMemAvailable:     419400 kB\n"));
    // 2 GiB: a twentieth is under 200 MiB, which counts instead.
    try std.testing.expect(memoryShort("MemTotal: 2097152 kB\nMemAvailable: 204000 kB\n"));
    try std.testing.expect(!memoryShort("MemTotal: 2097152 kB\nMemAvailable: 205000 kB\n"));
    // 64 GiB: a twentieth is over 1 GiB, which counts instead.
    try std.testing.expect(!memoryShort("MemTotal: 67108864 kB\nMemAvailable: 1100000 kB\n"));
    try std.testing.expect(memoryShort("MemTotal: 67108864 kB\nMemAvailable: 1048000 kB\n"));
    // A kernel that does not say what is available is never short.
    try std.testing.expect(!memoryShort("MemTotal: 2097152 kB\nMemFree: 10 kB\n"));
    try std.testing.expect(!memoryShort(""));
}
