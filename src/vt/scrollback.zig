//! The scrollback limits a Vt gives libghostty, so that a flood reuses
//! history pages instead of faulting in fresh memory per row, and history
//! holds at least the configured number of lines.
//!
//! libghostty keeps history in pages and enforces two limits in different
//! ways. Past the line limit it erases the oldest page, and the next page
//! comes from fresh or decommitted memory, which the kernel maps in again
//! row by row as it is first written. When a new page would pass the byte
//! limit, it instead clears the oldest page and reuses it as the newest
//! one, with no trip through the OS.
//!
//! So the byte limit does the trimming: enough whole pages that, right
//! after the oldest one is reused, the rest still hold the configured
//! lines, assuming every page holds at least `fill_percent` of a plain
//! page's rows. Pages of plain text hold all of them; the many styles of
//! colourful output cost a few percent. The line limit libghostty sees is
//! the configured one plus `tag`, far above anything the pages can hold,
//! so it never trims first; it still carries the configured value through
//! snapshots and resizes. Page geometry is not part of libghostty's API,
//! so it is measured once per width on a scratch terminal and cached for
//! the process. This file sets the limits; libghostty enforces them.
const std = @import("std");
const c = @import("ghostty_c");
const core = @import("core.zig");
const check = core.check;
const Error = core.Error;

/// The rows a standard page holds at some width, and the bytes it counts
/// against the byte limit.
pub const PageGeometry = struct { rows: usize, bytes: usize };

/// The share of a plain page's rows the byte limit counts on per page.
/// libghostty gives a page fewer rows when its styles, graphemes or links
/// need more room (as few as about two thirds); history then holds that
/// much less than promised.
pub const fill_percent = 90;

/// Added to the configured line limit before libghostty sees it.
const tag: usize = 1 << 48;

/// Sets the scrollback limits of a new `terminal` for `lines` of history.
/// Zero keeps libghostty's own minimum of up to one page, trimmed by the
/// line limit. A limit too large to tag means no limit.
pub fn configure(terminal: c.GhosttyTerminal, lines: usize) Error!void {
    const unlimited: usize = std.math.maxInt(usize);
    try check(c.ghostty_terminal_set(
        terminal,
        c.GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES,
        if (lines < tag) &lines else &unlimited,
    ));
    try apply(terminal);
}

/// Sets the limits again for the terminal's current size, from the
/// configured line count it carries. Call after every resize and restore:
/// page rows depend on the width.
pub fn apply(terminal: c.GhosttyTerminal) Error!void {
    var bytes: usize = std.math.maxInt(usize);
    if (configured(terminal)) |lines| {
        var line_limit = lines;
        const cols = core.getData(u16, terminal, c.GHOSTTY_TERMINAL_DATA_COLS);
        const rows = core.getData(u16, terminal, c.GHOSTTY_TERMINAL_DATA_ROWS);
        if (lines > 0) if (try geometry(cols)) |page| if (byteLimit(lines, rows, page)) |limit| {
            bytes = limit;
            line_limit = lines + tag;
        };
        try check(c.ghostty_terminal_set(
            terminal,
            c.GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES,
            &line_limit,
        ));
    }
    try check(c.ghostty_terminal_set(
        terminal,
        c.GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES,
        &bytes,
    ));
}

/// Removes the byte limit until the next `apply`, so that a resize or a
/// hydration cannot trim history the limits for the final state keep.
pub fn lift(terminal: c.GhosttyTerminal) Error!void {
    const unlimited: usize = std.math.maxInt(usize);
    try check(c.ghostty_terminal_set(
        terminal,
        c.GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES,
        &unlimited,
    ));
}

/// The configured line count `terminal` carries, or null for no limit.
/// Read the line limit back only through this: libghostty holds it tagged.
pub fn configured(terminal: c.GhosttyTerminal) ?usize {
    var value: usize = 0;
    const key = c.GHOSTTY_TERMINAL_DATA_SCROLLBACK_MAX_LINES;
    if (c.ghostty_terminal_get(terminal, key, &value) != c.GHOSTTY_SUCCESS) return null;
    return if (value >= tag) value - tag else value;
}

/// The byte limit that keeps at least `lines` of history under `rows`
/// active rows on pages holding `fill_percent` of `page.rows` or more.
/// Right after the oldest page is reused as the newest (one row), the
/// other pages must hold `lines + rows - 1` rows. Never under libghostty's
/// floor of one page past those the active area needs. Null when the
/// bytes overflow.
pub fn byteLimit(lines: usize, rows: usize, page: PageGeometry) ?usize {
    const fill = @max(1, page.rows * fill_percent / 100);
    const kept = std.math.divCeil(usize, (lines +| rows) -| 1, fill) catch unreachable;
    const floor = std.math.divCeil(usize, rows, page.rows) catch unreachable;
    const pages = @max(kept +| 1, floor + 1);
    return std.math.mul(usize, pages, page.bytes) catch null;
}

/// Page geometry depends only on the width and the libghostty build, so
/// every Vt shares it. Most widths have pool pages of one size, but a width
/// too wide for a pool page gets heap pages sized for it, so a slot keeps
/// both: `cols << 48 | rows << 32 | bytes`, one width at a time. Rows of
/// `too_tall` mark a width whose page holds the tallest terminal; a page
/// over 4 GiB is not cached. Racing writers store the same value.
var page_cache: [64]std.atomic.Value(u64) = @splat(.init(0));
const too_tall = std.math.maxInt(u16);

/// The page geometry at `cols` columns, measured on first use.
pub fn geometry(cols: u16) Error!?PageGeometry {
    const slot = &page_cache[cols % page_cache.len];
    const entry = slot.load(.monotonic);
    if (entry != 0 and entry >> 48 == cols) {
        const rows: u16 = @truncate(entry >> 32);
        const bytes: u32 = @truncate(entry);
        return if (rows == too_tall) null else .{ .rows = rows, .bytes = bytes };
    }
    const page = try measure(cols);
    const rows: u16 = if (page) |g| @intCast(g.rows) else too_tall;
    const bytes = if (page) |g| g.bytes else 0;
    if (bytes <= std.math.maxInt(u32))
        slot.store(@as(u64, cols) << 48 | @as(u64, rows) << 32 | bytes, .monotonic);
    return page;
}

/// Measures a standard page at `cols` columns. A new terminal lays its
/// active area out on full standard pages, so the row number within its
/// page of a later row tells how many rows the earlier pages hold. Null
/// when one page holds the tallest terminal libghostty allows. The scratch
/// terminal uses libghostty's default allocator: it is freed before this
/// returns, and the caller's allocator sees the same calls whether or not
/// the width was cached.
fn measure(cols: u16) Error!?PageGeometry {
    var height: u16 = 64;
    while (true) {
        var scratch: c.GhosttyTerminal = null;
        try check(c.ghostty_terminal_new(null, &scratch, cols, height));
        defer c.ghostty_terminal_free(scratch);
        const memory = usage(scratch);
        if (memory.primary_pages >= 2) {
            var last: c.GhosttyGridRef = undefined;
            try check(c.ghostty_terminal_grid_ref(scratch, core.point(0, height - 1), &last));
            const full_pages: usize = @intCast(memory.primary_pages - 1);
            return .{
                .rows = (height - 1 - @as(usize, last.y)) / full_pages,
                .bytes = @intCast(memory.primary_resident_bytes / memory.primary_pages),
            };
        }
        if (height == std.math.maxInt(u16)) return null;
        height = std.math.mul(u16, height, 2) catch std.math.maxInt(u16);
    }
}

pub fn usage(terminal: c.GhosttyTerminal) c.GhosttyTerminalMemoryUsage {
    var out = std.mem.zeroes(c.GhosttyTerminalMemoryUsage);
    out.size = @sizeOf(c.GhosttyTerminalMemoryUsage);
    check(c.ghostty_terminal_get(terminal, c.GHOSTTY_TERMINAL_DATA_MEMORY_USAGE, &out)) catch
        unreachable;
    return out;
}

test byteLimit {
    // 90 of the 100 rows count, so 2049 rows need 23 pages and the reused
    // one makes 24.
    const page: PageGeometry = .{ .rows = 100, .bytes = 1000 };
    const cases = [_]struct { lines: usize, rows: usize, want: ?usize }{
        .{ .lines = 2000, .rows = 50, .want = 24_000 },
        .{ .lines = 2021, .rows = 50, .want = 24_000 },
        .{ .lines = 2022, .rows = 50, .want = 25_000 },
        .{ .lines = 200, .rows = 150, .want = 5_000 },
        // A line or two still gets two pages: libghostty's floor.
        .{ .lines = 1, .rows = 1, .want = 2_000 },
        .{ .lines = 1, .rows = 50, .want = 2_000 },
        // A screen taller than two pages needs one more past it.
        .{ .lines = 1, .rows = 250, .want = 4_000 },
        // Too many bytes to count: no byte limit.
        .{ .lines = std.math.maxInt(usize), .rows = 24, .want = null },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.want, byteLimit(case.lines, case.rows, page));
    }
}

test "the page cache keeps each width's geometry" {
    // 80 and 144 share a slot; 200 has its own.
    for ([_]u16{ 80, 200, 144, 80, 200 }) |cols| {
        try std.testing.expectEqual(try measure(cols), try geometry(cols));
    }
    const narrow = (try geometry(80)).?;
    const wide = (try geometry(200)).?;
    try std.testing.expect(narrow.rows > wide.rows);
}

test "a flood keeps at least the configured history, trimmed by bytes" {
    const Vt = @import("root.zig").Vt;
    const a = std.testing.allocator;
    const lines = 2000;
    const rows = 50;
    for ([_]bool{ false, true }) |styled| {
        var vt = try Vt.init(a, .{ .cols = 200, .rows = rows, .scrollback_lines = lines });
        defer vt.deinit();
        const p = core.Impl.of(vt.impl);
        for ([_]u16{ 200, 40 }) |cols| {
            try vt.resize(cols, rows);
            const page = (try geometry(cols)).?;
            const limit = byteLimit(lines, rows, page).?;
            try std.testing.expectEqual(limit, maxBytes(p.terminal));
            try std.testing.expectEqual(lines + tag, lineLimit(p.terminal));
            const pages = limit / page.bytes;

            // Past the first fill, history never drops under the limit
            // and never passes what full pages hold.
            const total = 3 * pages * page.rows;
            var low: usize = std.math.maxInt(usize);
            var buf: [2048]u8 = undefined;
            for (0..total) |i| {
                try vt.feed(try floodLine(&buf, i, cols, styled));
                if (i < total / 2) continue;
                const r = vt.rows();
                const history = r.active - r.oldest;
                low = @min(low, history);
                try std.testing.expect(history <= pages * page.rows - rows);
                try std.testing.expect(usage(p.terminal).primary_pages <= pages);
            }
            try std.testing.expect(low >= lines);
        }
    }

    // A snapshot carries the configured count; zero keeps libghostty's own
    // line limit and no byte limit.
    var vt = try Vt.init(a, .{ .cols = 80, .rows = 24, .scrollback_lines = 300 });
    defer vt.deinit();
    const snap = try vt.snapshot(a);
    defer snap.deinit(a);
    var restored = try Vt.restore(a, snap, .{});
    defer restored.deinit();
    try std.testing.expectEqual(300, configured(core.Impl.of(restored.impl).terminal));
    var none = try Vt.init(a, .{ .cols = 200, .rows = 50, .scrollback_lines = 0 });
    defer none.deinit();
    try std.testing.expectEqual(null, maxBytes(core.Impl.of(none.impl).terminal));
    try std.testing.expectEqual(0, lineLimit(core.Impl.of(none.impl).terminal));
}
/// One line of flood output, as the throughput benchmark writes it: plain
/// text, or a word per style from 432 colour and weight pairs.
fn floodLine(buf: []u8, i: usize, cols: u16, styled: bool) ![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    const width = @max(20, cols - 8);
    try w.print("{d:0>8} ", .{i});
    if (styled) {
        for (0..width / 6) |k| try w.print(
            "\x1b[38;5;{d}m\x1b[{d}mw{d:0>3}\x1b[0m ",
            .{ (i + k) % 216 + 16, 1 + k % 2, k },
        );
    } else {
        for (0..width) |k| try w.writeByte("lorem ipsum dolor sit amet "[k % 27]);
    }
    try w.writeAll("\r\n");
    return w.buffered();
}
fn maxBytes(terminal: c.GhosttyTerminal) ?usize {
    var value: usize = 0;
    const key = c.GHOSTTY_TERMINAL_DATA_SCROLLBACK_MAX_BYTES;
    return if (c.ghostty_terminal_get(terminal, key, &value) == c.GHOSTTY_SUCCESS) value else null;
}
fn lineLimit(terminal: c.GhosttyTerminal) ?usize {
    var value: usize = 0;
    const key = c.GHOSTTY_TERMINAL_DATA_SCROLLBACK_MAX_LINES;
    return if (c.ghostty_terminal_get(terminal, key, &value) == c.GHOSTTY_SUCCESS) value else null;
}
