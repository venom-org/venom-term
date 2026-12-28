//! `Vt.feed`: program output into libghostty-vt in large slices, with the
//! absolute row numbering of `Vt.rows` kept exact. It holds the write loop,
//! the bound on how far a run of text can scroll, and the byte scan behind
//! that bound. The public API is in `root.zig`, the state in `core.zig`.
//!
//! Row numbers. libghostty keeps no count of the rows it trimmed, so a Vt
//! numbers rows itself: `oldest` is the number of the oldest retained row.
//! It tracks one row, the anchor (the top of the active area when it was
//! last set), whose number it knows. After a write, the anchor's distance
//! from the oldest retained row gives `oldest` again.
//!
//! The invariant: between two reads of the anchor, the bytes written can
//! scroll it at most `Impl.anchor_room` rows into history, a depth libghostty
//! never trims (`Impl.anchorRoom` says why). So text goes to libghostty in
//! one write per run, and a run ends early only where an upper bound on the
//! rows it can scroll would pass the room. The bound needs no parse:
//!
//! - LF, VT and FF move down at most one row each.
//! - Printing wraps at most once at its start (the cursor may sit at the
//!   last column), then once per `cols - 1` columns it advances. Only
//!   printed cells advance it, at most one per byte (no character is wider
//!   than its UTF-8 encoding is long), and TAB, which stops at the last
//!   column: it counts as a whole row. With left and right margins a row
//!   may be two columns wide, so every column counts as a row then.
//! - SGR moves nothing, so a complete one stays in the run. Its bytes count
//!   as columns, which only loosens the bound.
//!
//! Any other escape sequence ends the run and is written on its own: one
//! byte, then libghostty's own parser runs it to ground. It counts two rows
//! (one it may scroll, one for a new first wrap, since it may move the
//! cursor). A sequence that scrolls by a parameter (CSI S, the CSI b repeat,
//! CSI J), or by the height of an image (a string other than an OSC that ST
//! ends, when images are on), reads the anchor at once, and screen switches, RIS and history
//! erasure start a new epoch as before. Should the anchor be trimmed anyway,
//! the Vt starts a new epoch too: row numbers are never wrong, at worst
//! renumbered.
const std = @import("std");
const c = @import("ghostty_c");
const core = @import("core.zig");
const images = @import("images.zig");
const Vt = @import("root.zig").Vt;
const Impl = core.Impl;
const Error = core.Error;
const check = core.check;

pub fn feed(p: *Impl, bytes: []const u8) Error!void {
    // A callback may feed another Vt, so the outer one comes back.
    const outer = core.feeding;
    core.feeding = p;
    defer core.feeding = outer;
    var f: Feed = .{
        .p = p,
        .bytes = bytes,
        .host_colors = !std.meta.eql(p.query_colors, Vt.QueryColors{}),
    };
    // Host colours answer OSC colour queries: they are lent to libghostty
    // from an OSC start to the end of the call, then the render defaults
    // come back before any caller reads cells or encodes a snapshot.
    defer if (f.lent) |saved| p.restoreDefaults(saved);
    f.start();
    while (f.at < bytes.len) {
        if (p.since_ground == 0) {
            const end = f.scanText();
            const text = end > f.at;
            if (text) c.ghostty_terminal_vt_write(p.terminal, bytes[f.at..].ptr, end - f.at);
            f.at = end;
            const full = f.full;
            if (full) try f.settle(false);
            if (text or full) continue;
        }
        try f.sequence();
    }
    if (f.used) try f.settle(false);
    if (p.since_ground == 0) p.maybe_osc = false;
    // Text may end inside a UTF-8 character: the parser is not at ground.
    if (p.since_ground == 0 and bytes.len > 0 and bytes[bytes.len - 1] >= 0x80 and
        !p.get(bool, c.GHOSTTY_TERMINAL_DATA_VT_GROUND)) p.since_ground = utf8Tail(bytes);
}

const Feed = struct {
    p: *Impl,
    bytes: []const u8,
    at: usize = 0,
    host_colors: bool,
    lent: ?Impl.Defaults = null,

    // The row bound since the anchor was last read, in columns: a row is
    // `wrap` units, a column one, and the bound in rows is `units / wrap`.
    // It fits the anchor's room while `units <= cap`. It starts at one row,
    // the wrap the first byte may cause.
    units: u64 = 0,
    cap: u64 = 0,
    used: bool = false,
    full: bool = false,
    cols: u16 = 0,
    wrap: u64 = 1,

    /// Reads the row width the bound counts in, and starts the bound.
    fn start(f: *Feed) void {
        _ = f.measure();
        f.units = f.wrap;
        f.used = false;
        f.full = false;
    }
    /// Reads the row width again; true when it changed.
    fn measure(f: *Feed) bool {
        const old = .{ f.cols, f.wrap };
        f.cols = f.p.get(u16, c.GHOSTTY_TERMINAL_DATA_COLS);
        var mode: c.GhosttyTerminalModeConfig = .{
            .mode = c.GHOSTTY_MODE_ENABLE_LEFT_AND_RIGHT_MARGIN,
            .value = true,
        };
        _ = c.ghostty_terminal_get(f.p.terminal, c.GHOSTTY_TERMINAL_DATA_MODE, &mode);
        f.wrap = if (mode.value or f.cols < 2) 1 else f.cols - 1;
        f.cap = ((f.p.anchor_room +| 1) *| f.wrap) - 1;
        return old[0] != f.cols or old[1] != f.wrap;
    }
    fn add(f: *Feed, units: u64) void {
        f.units +|= units;
        f.used = true;
    }

    /// The text run from `at` at ground: bytes other than ESC, and complete
    /// SGR sequences, while the bound fits. Sets `full` when the bound ends
    /// it.
    fn scanText(f: *Feed) usize {
        const bytes = f.bytes;
        var end = f.at;
        while (true) {
            end = nextEsc(bytes, end);
            if (end == bytes.len) break;
            const n = sgrLen(bytes[end..]);
            if (n == 0) break;
            end += n;
        }
        return f.take(f.at, end);
    }

    /// Adds `bytes[from..end]` to the bound until it is full, and returns
    /// where it stopped. The first byte after a read of the anchor always
    /// fits: one byte scrolls at most one row.
    fn take(f: *Feed, from: usize, end: usize) usize {
        f.full = f.used and f.units > f.cap;
        if (f.full) return from;
        // A byte counts at most one row: skip counting when all fit.
        if (end - from <= (f.cap - @min(f.cap, f.units)) / f.wrap) {
            f.add((end - from) * f.wrap);
            return end;
        }
        var i = from;
        const block = 32;
        while (i + block <= end) : (i += block) {
            const n = cost(block, f.bytes[i..][0..block], f.wrap);
            if (f.units + n > f.cap) break;
            f.add(n);
        }
        while (i < end) : (i += 1) {
            const n = cost(1, f.bytes[i..][0..1], f.wrap);
            if (f.used and f.units + n > f.cap) break;
            f.add(n);
        }
        f.full = i < end;
        return i;
    }

    /// Writes one escape sequence, or the bytes that finish one an earlier
    /// call began, to the byte that returns the parser to ground or to the
    /// end of the slice. libghostty's parser finds the end, so `since_ground`
    /// stays exact.
    fn sequence(f: *Feed) Error!void {
        const p = f.p;
        const from = f.at;
        const before = p.get(usize, c.GHOSTTY_TERMINAL_DATA_TOTAL_ROWS);
        const screen = p.get(c.GhosttyTerminalScreen, c.GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN);
        if (p.since_ground == 0) {
            c.ghostty_terminal_vt_write(p.terminal, f.bytes[f.at..].ptr, 1);
            f.at += 1;
            p.since_ground = if (p.get(bool, c.GHOSTTY_TERMINAL_DATA_VT_GROUND)) 0 else 1;
        } else if (p.maybe_osc) try f.lend();
        while (p.since_ground != 0 and f.at < f.bytes.len) {
            var stop: c.GhosttyTerminalWriteStop = std.mem.zeroes(c.GhosttyTerminalWriteStop);
            stop.size = @sizeOf(c.GhosttyTerminalWriteStop);
            // In steps, so that `boundCount` runs between them.
            const left = f.bytes[f.at..];
            const rest = left[0..@min(left.len, images.count_interval)];
            const alternate = p.onAlternate();
            const result = c.ghostty_terminal_vt_write_until(
                p.terminal,
                rest.ptr,
                rest.len,
                c.GHOSTTY_TERMINAL_BOUNDARY_GROUND | c.GHOSTTY_TERMINAL_BOUNDARY_OSC_START,
                &stop,
            );
            if (result != c.GHOSTTY_NO_VALUE) try check(result);
            f.at += stop.consumed;
            p.since_ground += stop.consumed;
            try images.boundCount(p, alternate, stop.consumed);
            if (stop.reached & c.GHOSTTY_TERMINAL_BOUNDARY_OSC_START != 0) {
                p.maybe_osc = true;
                try f.lend();
            }
            if (stop.reached & c.GHOSTTY_TERMINAL_BOUNDARY_GROUND != 0) p.since_ground = 0;
        }
        const osc = p.maybe_osc;
        if (p.since_ground == 0) p.maybe_osc = false;
        if (p.alloc_refused and p.since_ground == 0) {
            images.abandonLoad(p);
            p.alloc_refused = false;
        }

        const last = f.bytes[f.at - 1];
        const after = p.get(usize, c.GHOSTTY_TERMINAL_DATA_TOTAL_ROWS);
        const switched = screen != p.get(
            c.GhosttyTerminalScreen,
            c.GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN,
        );
        if (p.reset_seen or switched or (after < before and last == 'J'))
            return f.settle(true);
        f.add((2 + lineCount(f.bytes[from..f.at])) *| f.wrap);
        // Mode changes (and DECSTR) may turn margins on or resize.
        const remeasured = (last == 'h' or last == 'l' or last == 'p') and f.measure();
        if (remeasured or after < before or f.units > f.cap or
            last == 'S' or last == 'b' or last == 'J' or
            (p.image_bytes != 0 and !osc and (last == '\\' or last == 0x9c))) try f.settle(false);
    }

    /// Reads the anchor: the rows it moved give `oldest`. A lost anchor, or
    /// output that renumbered every row (`renumbered`), starts a new epoch.
    /// Then it anchors again at the top of the active area.
    fn settle(f: *Feed, renumbered: bool) Error!void {
        const p = f.p;
        var coord: c.GhosttyPointCoordinate = undefined;
        if (renumbered or
            c.ghostty_tracked_grid_ref_point(p.anchor, c.GHOSTTY_POINT_TAG_SCREEN, &coord) != c.GHOSTTY_SUCCESS or
            coord.y > p.anchor_abs - p.oldest)
        {
            p.newEpoch();
        } else {
            p.oldest = p.anchor_abs - coord.y;
        }
        try p.reanchor();
        f.start();
    }

    /// Lends the host colours to libghostty until the end of the call.
    fn lend(f: *Feed) Error!void {
        if (!f.host_colors or f.lent != null) return;
        f.lent = f.p.queryDefaults();
        try f.p.applyQueryDefaults(f.lent.?);
    }
};

/// What `bytes` add to the bound, in columns of a `wrap`-column row (see
/// the file comment): LF, VT, FF and TAB a row each, any other byte from
/// space up but DEL a column.
fn cost(comptime n: usize, bytes: *const [n]u8, wrap: u64) u64 {
    const V = @Vector(n, u8);
    const Mask = @Int(.unsigned, n);
    const v: V = bytes.*;
    const tab_or_more: Mask = @bitCast(v >= @as(V, @splat('\t')));
    const ff_or_less: Mask = @bitCast(v <= @as(V, @splat(0x0c)));
    const space_or_more: Mask = @bitCast(v >= @as(V, @splat(0x20)));
    const del: Mask = @bitCast(v == @as(V, @splat(0x7f)));
    return @as(u64, @popCount(tab_or_more & ff_or_less)) * wrap + @popCount(space_or_more & ~del);
}

/// Where the next ESC in `bytes` is at or after `from`, or `bytes.len`.
fn nextEsc(bytes: []const u8, from: usize) usize {
    const block = 32;
    const V = @Vector(block, u8);
    var i = from;
    while (i + block <= bytes.len) : (i += block) {
        const v: V = bytes[i..][0..block].*;
        const esc: u32 = @bitCast(v == @as(V, @splat(0x1b)));
        if (esc != 0) return i + @ctz(esc);
    }
    while (i < bytes.len and bytes[i] != 0x1b) i += 1;
    return i;
}

fn lineCount(bytes: []const u8) u64 {
    var n: u64 = 0;
    for (bytes) |b| n += @intFromBool(b >= 0x0a and b <= 0x0c);
    return n;
}

/// Length of a complete SGR sequence (`ESC [` params `m`, params only
/// digits, `;` and `:`) at the start of `bytes`, or 0. A private prefix,
/// an intermediate or a split sequence is not SGR here.
fn sgrLen(bytes: []const u8) usize {
    if (bytes.len < 3 or bytes[0] != 0x1b or bytes[1] != '[') return 0;
    var i: usize = 2;
    while (i < bytes.len) : (i += 1) switch (bytes[i]) {
        '0'...'9', ';', ':' => {},
        'm' => return i + 1,
        else => return 0,
    };
    return 0;
}

/// The bytes of the unfinished UTF-8 character `bytes` ends with: its lead
/// byte and the continuation bytes after it (at most three).
fn utf8Tail(bytes: []const u8) usize {
    var tail: usize = 0;
    while (tail < @min(3, bytes.len) and bytes[bytes.len - 1 - tail] & 0xc0 == 0x80) tail += 1;
    return @min(tail + 1, bytes.len);
}

test "sgrLen takes only a complete SGR" {
    const cases = [_]struct { []const u8, usize }{
        .{ "\x1b[m", 3 },
        .{ "\x1b[38;5;196mx", 11 },
        .{ "\x1b[38:2::1:2:3m", 14 },
        .{ "\x1b[31", 0 },
        .{ "\x1b[>4;1m", 0 },
        .{ "\x1b[1 q", 0 },
        .{ "\x1b]0;t\x07", 0 },
        .{ "ab", 0 },
    };
    for (cases) |case| try std.testing.expectEqual(case[1], sgrLen(case[0]));
}

test "utf8Tail counts the lead byte and what follows it" {
    const cases = [_]struct { []const u8, usize }{
        .{ "a\xc3", 1 },
        .{ "\xe7\x95", 2 },
        .{ "x\xf0\x9f\x98", 3 },
        .{ "\x95", 1 },
    };
    for (cases) |case| try std.testing.expectEqual(case[1], utf8Tail(case[0]));
}

test "cost counts a row per line or TAB and a column per printed byte" {
    const cases = [_]struct { []const u8, u64 }{
        .{ "abc", 3 },
        .{ "a\r\nb", 7 + 2 },
        .{ "\x0b\x0c\n", 3 * 7 },
        .{ "\t", 7 },
        .{ "\x7f\x00\x07\x08\x1b", 0 },
        .{ "\xe7\x95\x8c", 3 },
        .{ "\x1b[1m", 3 },
    };
    for (cases) |case| {
        var block: [8]u8 = @splat(0);
        @memcpy(block[0..case[0].len], case[0]);
        try std.testing.expectEqual(case[1], cost(8, &block, 7));
    }
}

test "nextEsc finds ESC in and past a block" {
    var long: [70]u8 = @splat('x');
    long[65] = 0x1b;
    try std.testing.expectEqual(@as(usize, 65), nextEsc(&long, 0));
    try std.testing.expectEqual(@as(usize, 65), nextEsc(&long, 65));
    try std.testing.expectEqual(@as(usize, 70), nextEsc(&long, 66));
    try std.testing.expectEqual(@as(usize, 1), nextEsc("a\x1b", 0));
}
