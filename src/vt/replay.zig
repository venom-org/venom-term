//! The pane-stream `vt` snapshot: VT bytes that rebuild a terminal on a
//! freshly reset one (`vtSnapshot`). It reads the ghostty snapshot for what
//! the formatter does not write, and puts back the OSC 133 marks the
//! formatter drops.
const std = @import("std");
const c = @import("ghostty_c");
const core = @import("core.zig");
const format = @import("snapshot_format.zig");
const Vt = @import("root.zig").Vt;
const Impl = core.Impl;
const Error = core.Error;
const check = core.check;
const getData = core.getData;
const point = core.point;

/// Pane-stream `vt` snapshot: VT bytes for a freshly reset terminal of the
/// pane's size. Owns `bytes`.
pub const VtReplay = struct {
    bytes: []u8,
    /// Bytes of an unfinished escape sequence or UTF-8 character at the
    /// end of the fed input. The replay is as of the ground state before
    /// them: label it with offset `current - unfinished`.
    unfinished: usize,
    /// History rows placed before the screen dump, oldest first.
    history_rows: u64,
    /// Bytes of the snapshot this was made from, with the images and history
    /// that `bytes` leaves out: they decide what making it cost.
    encoded: usize,
    pub fn deinit(self: VtReplay, allocator: std.mem.Allocator) void {
        allocator.free(self.bytes);
    }
};
pub const VtReplayOptions = struct {
    /// Maximum primary-screen history rows to put before the screen.
    history: u64 = 0,
};

/// Builds the pane-stream `vt` snapshot: VT bytes that reproduce this
/// terminal on a freshly reset terminal of the same size.
/// It restores both screens' text with styles, wide characters,
/// graphemes and hyperlinks; cursor position, visibility, shape and
/// pending wrap; the saved cursor (primary screen); modes, mouse and
/// keyboard protocols, scrolling region, title and cwd; and the tab stops,
/// palette entries and OSC 10/11/12 colours the program changed. A raw
/// client forwards these bytes to the user's terminal, so state still at
/// its default is left out: that terminal keeps its own. Kitty
/// graphics are omitted. OSC 133 marks are replayed per row, not per
/// cell: `rowPrompt` agrees with the source; a prompt row reads
/// as prompt cells in full.
pub fn vtSnapshot(
    vt: Vt,
    allocator: std.mem.Allocator,
    options: VtReplayOptions,
) Error!VtReplay {
    const p = Impl.of(vt.impl);
    const snap = try p.encode(allocator);
    defer allocator.free(snap);
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    // The writer allocates, so the only way a write fails is out of memory.
    const history_rows = writeReplay(p, snap, options, &out.writer) catch |err|
        return switch (err) {
            error.WriteFailed => error.OutOfMemory,
            else => |e| e,
        };
    return .{
        .bytes = try out.toOwnedSlice(),
        .unfinished = p.since_ground,
        .history_rows = history_rows,
        .encoded = snap.len,
    };
}
/// Errors of the functions that write the replay: `vtSnapshot` maps a
/// failed write to `OutOfMemory`.
const WriteError = Error || std.Io.Writer.Error;
/// Writes the replay of `p`, whose snapshot is `snap`, and returns the
/// history rows it holds.
fn writeReplay(
    p: *Impl,
    snap: []const u8,
    options: VtReplayOptions,
    w: *std.Io.Writer,
) WriteError!u64 {
    const lay = try format.layout(snap);
    const alternate = lay.active_key == c.GHOSTTY_TERMINAL_SCREEN_ALTERNATE;
    var history_rows: u64 = 0;
    if (alternate) {
        // Dump the primary screen first from a scratch copy switched back
        // to it; entering the alternate screen below saves its cursor.
        const scratch = try p.primaryCopy(snap);
        defer c.ghostty_terminal_free(scratch);
        history_rows = try formatScreen(
            p,
            scratch,
            w,
            null,
            options.history,
            c.GHOSTTY_FORMATTER_EXTRA_CURSOR,
            false,
        );
        try w.writeAll("\x1b[0m\x1b]8;;\x1b\\");
    } else if (savedCursor(snap, lay)) |saved| {
        try w.print("\x1b[{d};{d}H\x1b7", .{ saved.y + 1, saved.x + 1 });
    }
    const tables = try format.terminalTables(snap, lay.terminal);
    try writeTerminalState(p, snap, lay, tables, w);
    const extras = c.GHOSTTY_FORMATTER_EXTRAS_ALL & ~@as(
        c.GhosttyFormatterExtras,
        c.GHOSTTY_FORMATTER_EXTRA_PALETTE,
    );
    var marked = false;
    history_rows += try formatScreen(
        p,
        p.terminal,
        w,
        &marked,
        if (alternate) 0 else options.history,
        extras,
        tables.defaultTabstops(),
    );
    if (!alternate) try writeCursorSemantic(p, snap, lay, marked, w);
    return history_rows;
}
const SavedCursor = struct { x: u16, y: u16 };
/// Saved cursor (DECSC) of the active screen, from its SCREEN record.
fn savedCursor(snap: []const u8, lay: format.Layout) ?SavedCursor {
    const h = lay.active_screen;
    const at = h.payloadStart();
    if (h.len < 57 or snap[at + 52] != 1) return null;
    return .{
        .x = std.mem.readInt(u16, snap[at + 53 ..][0..2], .little),
        .y = std.mem.readInt(u16, snap[at + 55 ..][0..2], .little),
    };
}
/// State the ghostty formatter does not restore: cursor shape, title and
/// dynamic colours. Also palette overrides, because the formatter can only
/// write the whole palette. Written before the formatter's output, whose modes
/// (including cursor blinking) then take precedence.
fn writeTerminalState(
    p: *Impl,
    snap: []const u8,
    lay: format.Layout,
    tables: format.TerminalTables,
    w: *std.Io.Writer,
) WriteError!void {
    const screen = lay.active_screen;
    if (screen.len < 17 or lay.terminal.len < 30) return error.InvalidSnapshot;
    const is_default = snap[lay.terminal.payloadStart() + 29] != 0;
    if (!is_default) {
        var mode: c.GhosttyTerminalModeConfig = .{
            .mode = c.GHOSTTY_MODE_CURSOR_BLINKING,
            .value = false,
        };
        try check(c.ghostty_terminal_get(p.terminal, c.GHOSTTY_TERMINAL_DATA_MODE, &mode));
        const shape: u8 = switch (snap[screen.payloadStart() + 16]) {
            0 => 5, // bar
            2 => 3, // underline
            else => 1, // block, hollow block
        };
        try w.print("\x1b[{d} q", .{shape + @intFromBool(!mode.value)});
    }
    var title: c.GhosttyString = undefined;
    try check(c.ghostty_terminal_get(p.terminal, c.GHOSTTY_TERMINAL_DATA_TITLE, &title));
    if (title.len > 0) try w.print("\x1b]2;{s}\x1b\\", .{title.ptr[0..title.len]});
    const pairs = [_]struct { u8, c.GhosttyTerminalData, c.GhosttyTerminalData }{
        .{
            10,
            c.GHOSTTY_TERMINAL_DATA_COLOR_FOREGROUND,
            c.GHOSTTY_TERMINAL_DATA_COLOR_FOREGROUND_DEFAULT,
        },
        .{
            11,
            c.GHOSTTY_TERMINAL_DATA_COLOR_BACKGROUND,
            c.GHOSTTY_TERMINAL_DATA_COLOR_BACKGROUND_DEFAULT,
        },
        .{ 12, c.GHOSTTY_TERMINAL_DATA_COLOR_CURSOR, c.GHOSTTY_TERMINAL_DATA_COLOR_CURSOR_DEFAULT },
    };
    for (pairs) |pair| {
        var current: c.GhosttyColorRgb = undefined;
        var default: c.GhosttyColorRgb = undefined;
        if (c.ghostty_terminal_get(p.terminal, pair[1], &current) != c.GHOSTTY_SUCCESS) continue;
        const has_default = c.ghostty_terminal_get(p.terminal, pair[2], &default) == c.GHOSTTY_SUCCESS;
        if (has_default and std.meta.eql(current, default)) continue;
        try w.print("\x1b]{d};rgb:{x:0>2}/{x:0>2}/{x:0>2}\x1b\\", .{
            pair[0],
            current.r,
            current.g,
            current.b,
        });
    }
    var rgb = tables.overrides;
    for (0..256) |index| {
        if (!tables.overridden(@intCast(index))) continue;
        try w.print("\x1b]4;{d};rgb:{x:0>2}/{x:0>2}/{x:0>2}\x1b\\", .{
            index,
            rgb[0],
            rgb[1],
            rgb[2],
        });
        rgb = rgb[3..];
    }
}
/// Appends the VT dump of `terminal`'s active screen: up to `history` rows of
/// scrollback (oldest first) then every screen row, with the given extras.
/// Returns the history rows included. With `drop_tabstops`, `extras` must
/// include the tab stops; they are cut from the output.
fn formatScreen(
    p: *Impl,
    terminal: c.GhosttyTerminal,
    w: *std.Io.Writer,
    marked: ?*bool,
    history: u64,
    extras: c.GhosttyFormatterExtras,
    drop_tabstops: bool,
) WriteError!u64 {
    const total = getData(usize, terminal, c.GHOSTTY_TERMINAL_DATA_TOTAL_ROWS);
    const height = getData(u16, terminal, c.GHOSTTY_TERMINAL_DATA_ROWS);
    const cols = getData(u16, terminal, c.GHOSTTY_TERMINAL_DATA_COLS);
    const rows: u64 = @min(history, total - height);
    var formatter: c.GhosttyFormatter = null;
    try check(c.ghostty_formatter_terminal_new(&p.ca, &formatter, terminal));
    defer c.ghostty_formatter_free(formatter);
    const emit: c.GhosttyFormatterFormat = c.GHOSTTY_FORMATTER_FORMAT_VT;
    const no = false;
    try check(c.ghostty_formatter_set(formatter, c.GHOSTTY_FORMATTER_OPT_EMIT, &emit));
    try check(c.ghostty_formatter_set(formatter, c.GHOSTTY_FORMATTER_OPT_TRIM, &no));
    try check(c.ghostty_formatter_set(formatter, c.GHOSTTY_FORMATTER_OPT_UNWRAP, &no));
    try check(c.ghostty_formatter_set(formatter, c.GHOSTTY_FORMATTER_OPT_EXTRAS, &extras));
    var selection: c.GhosttySelection = std.mem.zeroes(c.GhosttySelection);
    try check(c.ghostty_terminal_grid_ref(
        terminal,
        point(0, @intCast(total - height - rows)),
        &selection.start,
    ));
    try check(c.ghostty_terminal_grid_ref(
        terminal,
        point(cols - 1, @intCast(total - 1)),
        &selection.end,
    ));
    try check(c.ghostty_formatter_set(formatter, c.GHOSTTY_FORMATTER_OPT_SELECTION, &selection));
    var bytes: [*c]u8 = null;
    var len: usize = 0;
    try check(c.ghostty_formatter_format_alloc(formatter, &p.ca, &bytes, &len));
    defer c.ghostty_free(&p.ca, bytes, len);
    var out: []const u8 = if (len > 0) bytes[0..len] else "";
    if (drop_tabstops) {
        // `CSI 3 g`, the stops, then the `CSI H` that the screen dump needs.
        // That home must stay after the formatter's modes: writing our own
        // before them would move the cursor that `?1049h` saves.
        const start = std.mem.indexOf(u8, out, "\x1b[3g") orelse return error.Backend;
        const home = std.mem.indexOfPos(u8, out, start, "\x1b[H") orelse return error.Backend;
        try w.writeAll(out[0..start]);
        out = out[home..];
    }
    const any = try writeWithPrompts(
        p,
        terminal,
        w,
        out,
        extras != c.GHOSTTY_FORMATTER_EXTRA_CURSOR,
        total - height - rows,
        rows + height,
    );
    if (marked) |m| m.* = any;
    return rows;
}
/// Writes the formatter's VT `out` for `count` screen rows from screen row
/// `first`, with the OSC 133 flags the formatter drops put back: A at
/// the start of each prompt row (`k=c` for a continuation), and C at the end
/// of a prompt row that no continuation follows, so the rows after it are not
/// taken for continuation lines. Rows are separated by CRLF; the content
/// follows the `CSI H` that ends the modes when `has_modes`. Output that does
/// not have the expected shape is written unchanged. The last row keeps the
/// state a prompt leaves, as the source terminal has it at a prompt.
fn writeWithPrompts(
    p: *Impl,
    terminal: c.GhosttyTerminal,
    w: *std.Io.Writer,
    out: []const u8,
    has_modes: bool,
    first: usize,
    count: usize,
) WriteError!bool {
    const flags = try p.allocator.alloc(Vt.RowPrompt, count);
    defer p.allocator.free(flags);
    var any = false;
    for (flags, 0..) |*f, k| {
        var ref: c.GhosttyGridRef = std.mem.zeroes(c.GhosttyGridRef);
        try check(c.ghostty_terminal_grid_ref(terminal, point(0, @intCast(first + k)), &ref));
        f.* = try core.refPrompt(&ref);
        any = any or f.* != .none;
    }
    const start: ?usize = if (!has_modes) 0 else if (std.mem.indexOf(u8, out, "\x1b[H")) |i| i + 3 else null;
    if (!any or start == null or std.mem.count(u8, out[start.?..], "\r\n") != count - 1) {
        try w.writeAll(out);
        return false;
    }
    try w.writeAll(out[0..start.?]);
    var pos = start.?;
    for (flags, 0..) |f, k| {
        switch (f) {
            .none => {},
            .start => try w.writeAll("\x1b]133;A\x07"),
            .continuation => try w.writeAll("\x1b]133;A;k=c\x07"),
        }
        const end = std.mem.indexOfPos(u8, out, pos, "\r\n") orelse out.len;
        if (k + 1 == count) {
            try w.writeAll(out[pos..]);
            break;
        }
        try w.writeAll(out[pos..end]);
        if (f != .none and flags[k + 1] != .continuation) try w.writeAll("\x1b]133;D\x07");
        try w.writeAll("\r\n");
        pos = end + 2;
    }
    return true;
}
/// Restores the source cursor's OSC 133 state after the rows and the final
/// CUP: the cursor flags of the active SCREEN record say whether it sits in
/// prompt, input or output content. The replay's own marks leave it in
/// output state, so output needs a D only when `marked`.
fn writeCursorSemantic(
    p: *Impl,
    snap: []const u8,
    lay: format.Layout,
    marked: bool,
    w: *std.Io.Writer,
) WriteError!void {
    const h = lay.active_screen;
    if (h.len < 18) return;
    const flags = snap[h.payloadStart() + 17];
    const prompt = flags & 0x08 != 0;
    const input = flags & 0x04 != 0;
    if (input) {
        try w.writeAll(if (flags & 0x10 != 0) "\x1b]133;I\x07" else "\x1b]133;B\x07");
    } else if (prompt) {
        const y = getData(u16, p.terminal, c.GHOSTTY_TERMINAL_DATA_CURSOR_Y);
        var ref: c.GhosttyGridRef = std.mem.zeroes(c.GhosttyGridRef);
        const pt: c.GhosttyPoint = .{
            .tag = c.GHOSTTY_POINT_TAG_ACTIVE,
            .value = .{ .coordinate = .{ .x = 0, .y = y } },
        };
        try check(c.ghostty_terminal_grid_ref(p.terminal, pt, &ref));
        try w.writeAll(
            if (try core.refPrompt(&ref) == .continuation) "\x1b]133;P;k=c\x07" else "\x1b]133;P\x07",
        );
    } else if (marked) {
        try w.writeAll("\x1b]133;D\x07");
    }
}
test "writeWithPrompts passes output through when its shape is not the expected one" {
    var vt = try Vt.init(std.testing.allocator, .{ .cols = 10, .rows = 3 });
    defer vt.deinit();
    try vt.feed("\x1b]133;A\x07$ \x1b]133;C\x07\r\nb\r\nc");
    const p = Impl.of(vt.impl);
    const cases = [_]struct { out: []const u8, modes: bool }{
        .{ .out = "$ \r\nb\r\nc\r\nextra", .modes = false }, // one CRLF too many
        .{ .out = "$ b c", .modes = false }, // too few
        .{ .out = "$ \r\nb\r\nc", .modes = true }, // modes, but no CSI H
    };
    for (cases) |tc| {
        var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer buf.deinit();
        try std.testing.expect(
            !try writeWithPrompts(p, p.terminal, &buf.writer, tc.out, tc.modes, 0, 3),
        );
        try std.testing.expectEqualStrings(tc.out, buf.written());
    }
    // The expected shape is rewritten.
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    try std.testing.expect(try writeWithPrompts(
        p,
        p.terminal,
        &buf.writer,
        "$ \r\nb\r\nc",
        false,
        0,
        3,
    ));
    try std.testing.expectEqualStrings("\x1b]133;A\x07$ \x1b]133;D\x07\r\nb\r\nc", buf.written());
}
