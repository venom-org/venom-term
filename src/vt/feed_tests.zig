//! Tests for `Vt.feed` writing large slices: absolute rows across one feed
//! that scrolls past the screen and the whole history, on both screens,
//! and escape sequences and query replies split across feeds. Each compares
//! with a line's own number or with the same bytes fed one at a time.
const std = @import("std");
const Vt = @import("root.zig").Vt;
const Replies = @import("testing.zig").Replies;
const a = std.testing.allocator;

/// `count` numbered lines, `L<n>` padded to `width` columns, each ending in
/// `eol`. With `width` a multiple of the screen width, line n fills rows
/// n * width / cols onward.
fn numberedLines(count: usize, width: usize, eol: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (0..count) |n| {
        var buf: [16]u8 = undefined;
        const label = try std.fmt.bufPrint(&buf, "L{d}", .{n});
        try out.appendSlice(a, label);
        try out.appendNTimes(a, '.', width - label.len);
        try out.appendSlice(a, eol);
    }
    return out.toOwnedSlice(a);
}

/// Every retained row above the cursor's holds the line
/// its absolute number says: row r starts line r / per_line, or continues it.
fn expectRowsNameLines(vt: Vt, per_line: u64) !void {
    const r = vt.rows();
    var row = r.oldest;
    while (row + 1 < r.end) : (row += 1) {
        const text = try vt.exportRows(a, r.epoch, row, row + 1);
        defer a.free(text);
        if (row % per_line != 0) {
            try std.testing.expect(std.mem.startsWith(u8, text, "."));
            continue;
        }
        var buf: [16]u8 = undefined;
        const label = try std.fmt.bufPrint(&buf, "L{d}.", .{row / per_line});
        try std.testing.expect(std.mem.startsWith(u8, text, label));
    }
}

test "one feed scrolling past the screen and the whole history keeps row numbers" {
    const cases = [_]struct { cols: u16, rows: u16, history: usize, lines: usize, eol: []const u8 }{
        .{ .cols = 80, .rows = 24, .history = 0, .lines = 2000, .eol = "\r\n" },
        .{ .cols = 80, .rows = 24, .history = 7, .lines = 2000, .eol = "\n\r" },
        .{ .cols = 80, .rows = 3, .history = 100, .lines = 3000, .eol = "\r\n" },
        .{ .cols = 200, .rows = 50, .history = 1000, .lines = 4000, .eol = "\r\n" },
        .{ .cols = 200, .rows = 50, .history = 10_000, .lines = 12_000, .eol = "\r\n" },
        .{ .cols = 8, .rows = 2, .history = 50, .lines = 20_000, .eol = "\r\n" },
    };
    for (cases) |case| {
        for ([_]usize{ 1, 2 }) |per_line| {
            var vt = try Vt.init(a, .{
                .cols = case.cols,
                .rows = case.rows,
                .scrollback_lines = case.history,
            });
            defer vt.deinit();
            // Lines exactly as wide as the screen leave the cursor on the
            // last column: CR LF never adds a row of its own.
            const data = try numberedLines(case.lines, case.cols * per_line, case.eol);
            defer a.free(data);
            const epoch = vt.rows().epoch;
            try vt.feed(data);
            const r = vt.rows();
            try std.testing.expectEqual(epoch, r.epoch);
            try std.testing.expectEqual(case.lines * per_line + 1 - case.rows, r.active);
            try std.testing.expect(r.oldest > 0);
            try expectRowsNameLines(vt, per_line);
        }
    }
}

fn repeat(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    comptime {
        var out: [s.len * n]u8 = undefined;
        for (0..n) |i| @memcpy(out[i * s.len ..][0..s.len], s);
        const final = out;
        return &final;
    }
}

/// Feeds `input` to `vt` whole and to a fresh twin one byte at a time, and
/// expects the same rows, text and replay.
fn expectSameAsBytewise(vt: *Vt, twin: *Vt, input: []const u8) !void {
    try vt.feed(input);
    for (input) |byte| try twin.feed(&.{byte});
    const r = vt.rows();
    try std.testing.expectEqual(twin.rows(), r);
    const got = try vt.exportRows(a, r.epoch, r.oldest, r.end);
    defer a.free(got);
    const want = try twin.exportRows(a, r.epoch, r.oldest, r.end);
    defer a.free(want);
    try std.testing.expectEqualStrings(want, got);
    const replay = try vt.vtSnapshot(a, .{});
    defer replay.deinit(a);
    const want_replay = try twin.vtSnapshot(a, .{});
    defer want_replay.deinit(a);
    try std.testing.expectEqual(want_replay.unfinished, replay.unfinished);
    try std.testing.expectEqualStrings(want_replay.bytes, replay.bytes);
}

test "UTF-8, TAB, styles and scrolling sequences in one feed match bytewise" {
    const text = "\x1b[1;31m界\tcafe\xcc\x81 \xf0\x9f\x98\x80\x1b[0m\ttab\x1b[38;5;2mx\r\n";
    const mixed = comptime repeat(text, 40) ++ "\x1b[5S" ++ repeat(text, 10) ++ "\x1b[3b\x1b[2J" ++
        repeat(text, 20) ++ "\x1bD\x1bE\x1b[10;1H" ++ repeat("x", 300) ++ "\x1b[999S";
    for ([_]u16{ 2, 7, 40 }) |cols| {
        for ([_]usize{ 0, 3, 50 }) |history| {
            const options: Vt.Options = .{ .cols = cols, .rows = 3, .scrollback_lines = history };
            var vt = try Vt.init(a, options);
            defer vt.deinit();
            var twin = try Vt.init(a, options);
            defer twin.deinit();
            try expectSameAsBytewise(&vt, &twin, mixed);
            // Ends inside a UTF-8 character, an SGR, then an OSC.
            try expectSameAsBytewise(&vt, &twin, "ab\xe7\x95");
            try expectSameAsBytewise(&vt, &twin, "\x8cc\x1b[3");
            try expectSameAsBytewise(&vt, &twin, "1mred\x1b]2;ti");
            try expectSameAsBytewise(&vt, &twin, "tle\x07done\r\n");
        }
    }
}

test "the alternate screen scrolls a whole feed in place without a new epoch" {
    for ([_]u16{ 1, 3 }) |rows| {
        const options: Vt.Options = .{ .cols = 10, .rows = rows, .scrollback_lines = 5 };
        var vt = try Vt.init(a, options);
        defer vt.deinit();
        var twin = try Vt.init(a, options);
        defer twin.deinit();
        try expectSameAsBytewise(&vt, &twin, "\x1b[?1049h");
        const epoch = vt.rows().epoch;
        const data = try numberedLines(500, 10, "\r\n");
        defer a.free(data);
        try expectSameAsBytewise(&vt, &twin, data);
        try std.testing.expectEqual(epoch, vt.rows().epoch);
        try expectSameAsBytewise(&vt, &twin, "\x1b[?1049l");
        try std.testing.expect(vt.rows().epoch > epoch);
    }
}

test "colour query replies are the same whole, split and bytewise" {
    const queries = "text\x1b]10;?\x07more\x1b]11;?\x1b\\\x1b]4;1;?\x07\x1b]12;?\x07end";
    var palette: [16][3]u8 = undefined;
    for (&palette, 0..) |*rgb, i| rgb.* = .{ @intCast(i), 0x10, 0x20 };
    const colors: Vt.QueryColors = .{
        .fg = .{ 0x11, 0x22, 0x33 },
        .bg = .{ 0x44, 0x55, 0x66 },
        .cursor = .{ 0x77, 0x88, 0x99 },
        .palette = palette,
    };
    var whole: Replies = .{};
    defer whole.deinit();
    var vt = try Vt.init(a, .{ .callbacks = .{ .context = &whole, .write_pty = Replies.cb } });
    defer vt.deinit();
    vt.setQueryColors(colors);
    const want = try a.dupe(u8, try whole.take(vt, queries));
    defer a.free(want);
    try std.testing.expect(std.mem.indexOf(u8, want, "1111/2222/3333") != null);
    try std.testing.expect(std.mem.indexOf(u8, want, "4444/5555/6666") != null);
    try std.testing.expect(std.mem.indexOf(u8, want, "7777/8888/9999") != null);
    try std.testing.expect(std.mem.indexOf(u8, want, "0101/1010/2020") != null);
    // Every split point, and one byte at a time.
    for (0..queries.len + 1) |cut| {
        var r: Replies = .{};
        defer r.deinit();
        var split = try Vt.init(a, .{ .callbacks = .{ .context = &r, .write_pty = Replies.cb } });
        defer split.deinit();
        split.setQueryColors(colors);
        try split.feed(queries[0..cut]);
        try split.feed(queries[cut..]);
        try std.testing.expectEqualStrings(want, r.buf.items);
    }
    var r: Replies = .{};
    defer r.deinit();
    var bytewise = try Vt.init(a, .{ .callbacks = .{ .context = &r, .write_pty = Replies.cb } });
    defer bytewise.deinit();
    bytewise.setQueryColors(colors);
    for (queries) |byte| try bytewise.feed(&.{byte});
    try std.testing.expectEqualStrings(want, r.buf.items);
    // The render defaults are back after every feed.
    var plain = try Vt.init(a, .{});
    defer plain.deinit();
    try plain.feed(queries);
    const snap = try vt.snapshot(a);
    defer snap.deinit(a);
    const plain_snap = try plain.snapshot(a);
    defer plain_snap.deinit(a);
    try std.testing.expectEqualSlices(u8, plain_snap.bytes, snap.bytes);
}

/// `count` rows of short lines; `styled` gives each line its own colour,
/// so pages fill with styles and hold fewer rows.
fn shortLines(count: usize, styled: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (0..count) |n| {
        var buf: [64]u8 = undefined;
        const line = if (styled)
            try std.fmt.bufPrint(&buf, "\x1b[38;2;{d};{d};9mL{d}\x1b[0m\r\n", .{ n % 251, n / 251 % 251, n })
        else
            try std.fmt.bufPrint(&buf, "L{d}\r\n", .{n});
        try out.appendSlice(a, line);
    }
    return out.toOwnedSlice(a);
}

test "floods past several page reuses keep row numbers and the epoch" {
    const scrollback = @import("scrollback.zig");
    for ([_]u16{ 200, 40 }) |cols| {
        const page = (try scrollback.geometry(cols)).?;
        // History of six pages: the byte limit trims a page at a time.
        const options: Vt.Options = .{ .cols = cols, .rows = 50, .scrollback_lines = 6 * page.rows };
        const count = 16 * page.rows;
        for ([_]bool{ false, true }) |styled| {
            const data = try shortLines(count, styled);
            defer a.free(data);
            // Whole, in venomx-sized slices, and one byte at a time.
            var whole = try Vt.init(a, options);
            defer whole.deinit();
            var sliced = try Vt.init(a, options);
            defer sliced.deinit();
            var twin = try Vt.init(a, options);
            defer twin.deinit();
            var limit: usize = 0;
            try @import("core.zig").check(@import("ghostty_c").ghostty_terminal_get(
                @import("core.zig").Impl.of(whole.impl).terminal,
                @import("ghostty_c").GHOSTTY_TERMINAL_DATA_SCROLLBACK_MAX_BYTES,
                &limit,
            ));
            const epoch = whole.rows().epoch;
            try whole.feed(data);
            var at: usize = 0;
            var n: usize = 64;
            while (at < data.len) : (n = @min(n * 2, 16384)) {
                const end = @min(at + n, data.len);
                try sliced.feed(data[at..end]);
                at = end;
            }
            for (data) |byte| try twin.feed(&.{byte});
            const r = twin.rows();
            try std.testing.expectEqual(epoch, r.epoch);
            try std.testing.expect(r.oldest > options.scrollback_lines);
            const want = try twin.exportRows(a, r.epoch, r.oldest, r.end);
            defer a.free(want);
            for ([_]*Vt{ &whole, &sliced }) |vt| {
                try std.testing.expectEqual(r, vt.rows());
                const got = try vt.exportRows(a, r.epoch, r.oldest, r.end);
                defer a.free(got);
                try std.testing.expectEqualStrings(want, got);
            }
        }
    }
}
