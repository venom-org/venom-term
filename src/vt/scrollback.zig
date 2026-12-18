//! The byte limit a Vt sets next to its scrollback line limit, so that a
//! flood reuses history pages instead of faulting in fresh memory per row.
//!
//! libghostty keeps history in pages and enforces the two limits in
//! different ways. Past the line limit it erases the oldest page, and the
//! next page comes from fresh or decommitted memory, which the kernel maps
//! in again row by row as it is first written. When a new page would pass
//! the byte limit, it instead clears the oldest page and reuses it as the
//! newest one, with no trip through the OS.
//!
//! So the byte limit here is the largest whole number of pages whose rows
//! hold no more history than the line limit: on plain output it trims
//! first, and the line limit stays the bound when pages hold fewer rows
//! (many styles or hyperlinks per page). Page geometry is not part of
//! libghostty's API, so it is measured once per width on a scratch terminal
//! and cached for the process. This file sets the limit; libghostty
//! enforces both.
const std = @import("std");
const c = @import("ghostty_c");
const core = @import("core.zig");
const check = core.check;
const Error = core.Error;

/// The rows a standard page holds at some width, and the bytes it counts
/// against the byte limit.
pub const PageGeometry = struct { rows: usize, bytes: usize };

/// Sets the byte limit of `terminal` (primary screen) for its current size
/// and line limit, or removes it when it could never trim before the line
/// limit does. Call again after every resize: page rows depend on the width.
pub fn apply(terminal: c.GhosttyTerminal) Error!void {
    var bytes: usize = std.math.maxInt(usize);
    var lines: usize = 0;
    if (c.ghostty_terminal_get(
        terminal,
        c.GHOSTTY_TERMINAL_DATA_SCROLLBACK_MAX_LINES,
        &lines,
    ) == c.GHOSTTY_SUCCESS) {
        const cols = core.getData(u16, terminal, c.GHOSTTY_TERMINAL_DATA_COLS);
        const rows = core.getData(u16, terminal, c.GHOSTTY_TERMINAL_DATA_ROWS);
        if (try geometry(cols)) |page| {
            if (byteLimit(lines, rows, page)) |limit| bytes = limit;
        }
    }
    try check(c.ghostty_terminal_set(
        terminal,
        c.GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES,
        &bytes,
    ));
}

/// The byte limit for `lines` of history under `rows` active rows: as many
/// whole pages as fit in `lines + rows` rows, so full pages never hold more
/// than `lines` of history. Null when that is fewer pages than libghostty's
/// floor (one page past those the active area needs), where the line limit
/// would always trim first.
pub fn byteLimit(lines: usize, rows: usize, page: PageGeometry) ?usize {
    const pages = (lines +| rows) / page.rows;
    const floor = std.math.divCeil(usize, rows, page.rows) catch unreachable;
    if (pages <= floor) return null;
    return std.math.mul(usize, pages, page.bytes) catch null;
}

/// Page geometry depends only on the width and the libghostty build, so
/// every Vt shares it. A slot packs `cols << 16 | rows` and holds one width
/// at a time; `too_tall` marks a width whose page holds the tallest
/// terminal. Racing writers store the same value.
var page_rows: [64]std.atomic.Value(u32) = @splat(.init(0));
var page_bytes: std.atomic.Value(usize) = .init(0);
const too_tall = std.math.maxInt(u16);

/// The page geometry at `cols` columns, measured on first use.
fn geometry(cols: u16) Error!?PageGeometry {
    const slot = &page_rows[cols % page_rows.len];
    const entry = slot.load(.monotonic);
    const bytes = page_bytes.load(.monotonic);
    if (entry >> 16 == cols and bytes != 0) {
        const rows: u16 = @truncate(entry);
        return if (rows == too_tall) null else .{ .rows = rows, .bytes = bytes };
    }
    const page = try measure(cols);
    const rows: u16 = if (page) |g| @intCast(g.rows) else too_tall;
    if (page) |g| page_bytes.store(g.bytes, .monotonic);
    if (page != null or bytes != 0) slot.store(@as(u32, cols) << 16 | rows, .monotonic);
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

fn usage(terminal: c.GhosttyTerminal) c.GhosttyTerminalMemoryUsage {
    var out = std.mem.zeroes(c.GhosttyTerminalMemoryUsage);
    out.size = @sizeOf(c.GhosttyTerminalMemoryUsage);
    check(c.ghostty_terminal_get(terminal, c.GHOSTTY_TERMINAL_DATA_MEMORY_USAGE, &out)) catch
        unreachable;
    return out;
}

test byteLimit {
    const page: PageGeometry = .{ .rows = 100, .bytes = 1000 };
    const cases = [_]struct { lines: usize, rows: usize, want: ?usize }{
        // 20 pages hold 2000 rows: 1851 to 1950 of them history.
        .{ .lines = 2000, .rows = 50, .want = 20_000 },
        .{ .lines = 2050, .rows = 50, .want = 21_000 },
        .{ .lines = 2049, .rows = 50, .want = 20_000 },
        // The active area needs 2 pages, so the floor is 3.
        .{ .lines = 200, .rows = 150, .want = 3_000 },
        .{ .lines = 149, .rows = 150, .want = null },
        .{ .lines = 0, .rows = 24, .want = null },
        .{ .lines = 99, .rows = 1, .want = null },
        .{ .lines = 199, .rows = 1, .want = 2_000 },
        // Too many bytes to count: no byte limit.
        .{ .lines = std.math.maxInt(usize), .rows = 24, .want = null },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.want, byteLimit(case.lines, case.rows, page));
    }
}

test "a flood keeps history within the line limit, trimmed by bytes" {
    const Vt = @import("root.zig").Vt;
    const a = std.testing.allocator;
    var vt = try Vt.init(a, .{ .cols = 200, .rows = 50, .scrollback_lines = 2000 });
    defer vt.deinit();
    const p = core.Impl.of(vt.impl);
    const page = (try geometry(200)).?;
    try std.testing.expectEqual(page, (try measure(200)).?);
    const limit = byteLimit(2000, 50, page).?;
    try std.testing.expectEqual(limit, maxBytes(p.terminal));

    // Full pages hold at most `pages * page.rows` rows, and trimming one
    // drops a page of history.
    const pages = limit / page.bytes;
    const most = pages * page.rows - 50;
    var lines: [500 * 6]u8 = undefined;
    for (0..500) |i| @memcpy(lines[i * 6 ..][0..6], "line\r\n");
    var history: usize = 0;
    for (0..20) |_| {
        try vt.feed(&lines);
        const rows = vt.rows();
        history = rows.active - rows.oldest;
        try std.testing.expect(history <= most);
        try std.testing.expect(usage(p.terminal).primary_pages <= pages);
    }
    try std.testing.expect(history > most - page.rows);

    // A resize measures again for the new width. A line limit under a page
    // sets no byte limit.
    try vt.resize(100, 50);
    const wider = (try geometry(100)).?;
    try std.testing.expectEqual(byteLimit(2000, 50, wider).?, maxBytes(p.terminal));
    var unlimited = try Vt.init(a, .{ .cols = 200, .rows = 50, .scrollback_lines = 0 });
    defer unlimited.deinit();
    try std.testing.expectEqual(null, maxBytes(core.Impl.of(unlimited.impl).terminal));
}
fn maxBytes(terminal: c.GhosttyTerminal) ?usize {
    var value: usize = 0;
    const key = c.GHOSTTY_TERMINAL_DATA_SCROLLBACK_MAX_BYTES;
    return if (c.ghostty_terminal_get(terminal, key, &value) == c.GHOSTTY_SUCCESS) value else null;
}
