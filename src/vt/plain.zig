//! Plain text in and out of a Vt: `exportPlain` and `exportRows` read cell
//! text without styles, and `fromPlainReport` hydrates a fresh Vt from such
//! text. Export reads rows through the ghostty formatter (`PlainReader`),
//! which is far cheaper than a cell-by-cell walk.
const std = @import("std");
const c = @import("ghostty_c");
const core = @import("core.zig");
const hooks = @import("hooks.zig");
const scrollback = @import("scrollback.zig");
const Vt = @import("root.zig").Vt;
const Impl = core.Impl;
const Error = core.Error;
const check = core.check;
const getData = core.getData;
const point = core.point;

/// Literal plain terminal text: one string per physical
/// row, without styles, controls, CR/LF or width-zero continuation
/// cells. Strings are borrowed from whoever built the value.
pub const PlainText = struct {
    cols: u16,
    rows: u16,
    /// Rows above the screen, oldest first.
    history: []const []const u8,
    /// Exactly `rows` rows, top first.
    screen: []const []const u8,
};
/// Budget of `exportPlain`. Rows and bytes count screen and history
/// together; bytes count row text only. Zero disables export.
pub const PlainLimits = struct { max_rows: usize, max_bytes: usize };
/// Owns the rows of an exported `PlainText`.
pub const PlainExport = struct {
    text: PlainText,
    bytes: []u8,
    lines: [][]const u8,
    pub fn deinit(self: PlainExport, allocator: std.mem.Allocator) void {
        allocator.free(self.lines);
        allocator.free(self.bytes);
    }
};
/// Hard reader bounds for durable session restore (text rows and bytes per pane).
pub const plain_max_rows: usize = 100_000;
pub const plain_max_bytes: usize = 16 * 1024 * 1024;
pub const PlainOptions = struct {
    scrollback_lines: usize = 10_000,
    continuation_bytes: usize = 1024 * 1024,
    /// Installed only after hydration; nothing fires while hydrating.
    callbacks: Vt.Callbacks = .{},
    max_rows: usize = plain_max_rows,
    max_bytes: usize = plain_max_bytes,
};

/// What `fromPlainReport` made.
pub const PlainHydrated = struct {
    vt: Vt,
    /// Rows (history and screen) that were kept cut at the last column
    /// because no single layout rebuilt them: the text is not exactly the
    /// pane's. Zero for text from a pane that never switched mode 2027
    /// midway row.
    cut_rows: usize,
};

/// Exports the primary screen (exactly `rows` rows) and its history as
/// plain text, as `pane.capture` renders cells. While the alternate
/// screen is active it is skipped: the primary screen underneath is
/// exported, and the live Vt is not changed. History is clipped to
/// the budget by dropping the oldest rows first. Returns null when the
/// budget is zero or the screen alone does not fit (text omitted).
pub fn exportPlain(
    vt: Vt,
    allocator: std.mem.Allocator,
    limits: PlainLimits,
) Error!?PlainExport {
    const p = Impl.of(vt.impl);
    const sz = vt.size();
    if (limits.max_rows < sz.rows or limits.max_bytes == 0) return null;
    // With the alternate screen active, read the primary screen from a
    // scratch copy switched back to it (as vtSnapshot does): restore
    // hydrates the primary screen, and only it has history.
    var terminal = p.terminal;
    var scratch: c.GhosttyTerminal = null;
    defer if (scratch != null) c.ghostty_terminal_free(scratch);
    if (p.get(c.GhosttyTerminalScreen, c.GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN) ==
        c.GHOSTTY_TERMINAL_SCREEN_ALTERNATE)
    {
        const snap = try p.encode(allocator);
        defer allocator.free(snap);
        scratch = try p.primaryCopy(snap);
        terminal = scratch;
    }
    const total = getData(usize, terminal, c.GHOSTTY_TERMINAL_DATA_TOTAL_ROWS);
    const above = total - sz.rows;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    // Row end offsets: screen rows top first, then history newest first.
    var ends: std.ArrayList(usize) = .empty;
    defer ends.deinit(allocator);
    try ends.ensureTotalCapacity(allocator, @min(limits.max_rows, total));
    var reader = try PlainReader.init(&p.ca, terminal, sz.cols);
    defer reader.deinit();
    for (0..sz.rows) |i| {
        const y = above + i;
        if (!reader.has(y)) try reader.load(y, @min(plain_chunk_rows, total - y));
        try reader.append(allocator, &buf, y);
        if (buf.items.len > limits.max_bytes) return null;
        ends.appendAssumeCapacity(buf.items.len);
    }
    var kept: usize = 0;
    while (kept < above and sz.rows + kept < limits.max_rows) : (kept += 1) {
        const mark = buf.items.len;
        const y = above - 1 - kept;
        if (!reader.has(y)) {
            const count = @min(plain_chunk_rows, y + 1, limits.max_rows - sz.rows - kept);
            try reader.load(y + 1 - count, count);
        }
        try reader.append(allocator, &buf, y);
        if (buf.items.len > limits.max_bytes) {
            buf.shrinkRetainingCapacity(mark);
            break;
        }
        ends.appendAssumeCapacity(buf.items.len);
    }
    const lines = try allocator.alloc([]const u8, sz.rows + kept);
    errdefer allocator.free(lines);
    const bytes = try buf.toOwnedSlice(allocator);
    const slice = struct {
        fn at(b: []const u8, e: []const usize, i: usize) []const u8 {
            return b[if (i == 0) 0 else e[i - 1]..e[i]];
        }
    }.at;
    for (0..kept) |k| lines[k] = slice(bytes, ends.items, sz.rows + kept - 1 - k);
    for (0..sz.rows) |i| lines[kept + i] = slice(bytes, ends.items, i);
    return .{
        .bytes = bytes,
        .lines = lines,
        .text = .{
            .cols = sz.cols,
            .rows = sz.rows,
            .history = lines[0..kept],
            .screen = lines[kept..],
        },
    };
}

/// Creates a fresh reset Vt at `text`'s size holding its rows as
/// literal cells: history in scrollback, default styles, primary
/// screen, cursor home, new row epoch. Every row is validated before
/// anything is allocated: UTF-8 without C0, DEL or C1 characters, and
/// within the row/byte/scrollback bounds. Only the decoded printable
/// characters reach the emulator (plus line moves the wrapper adds), so
/// saved text can never form an escape sequence, query or OSC. A row
/// that does not read back identically (too wide, or a leading
/// combining mark) is rejected, with one exception: a row that
/// a pane laid out with mode 2027 switched midway is kept, cut at the
/// last column, under the exact rule documented at `hydrateRow`
/// (`cut_rows` says how many rows that happened to). Everything
/// `exportPlain` returns hydrates. Errors leave nothing allocated.
pub fn fromPlainReport(
    allocator: std.mem.Allocator,
    text: PlainText,
    options: PlainOptions,
) Error!PlainHydrated {
    try validatePlain(text, options);
    var vt = try Vt.init(allocator, .{
        .cols = text.cols,
        .rows = text.rows,
        .scrollback_lines = options.scrollback_lines,
        .continuation_bytes = options.continuation_bytes,
    });
    errdefer vt.deinit();
    const p = Impl.of(vt.impl);
    // Pages of dense text hold fewer rows than the byte limit counts on:
    // keep every row until all are written and counted.
    try scrollback.lift(p.terminal);
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(allocator);
    var probes: HydrateProbes = .{ .allocator = allocator, .cols = text.cols };
    defer probes.deinit();
    var cut_rows: usize = 0;
    for (0..text.history.len + text.rows) |i| {
        const row = if (i < text.history.len) text.history[i] else text.screen[i - text.history.len];
        if (i > 0) c.ghostty_terminal_vt_write(p.terminal, "\r\n", 2);
        if (try hydrateRow(p, &probes, &scratch, row, text.cols, text.rows)) cut_rows += 1;
    }
    // Back to the defaults a reset Vt has.
    c.ghostty_terminal_vt_write(
        p.terminal,
        if (Vt.grapheme_clustering_default) "\x1b[?2027h" else "\x1b[?2027l",
        8,
    );
    c.ghostty_terminal_vt_write(p.terminal, "\x1b[?7h\x1b[H", 8);
    if (p.get(usize, c.GHOSTTY_TERMINAL_DATA_TOTAL_ROWS) != text.history.len + text.rows)
        return error.InvalidValue;
    try scrollback.apply(p.terminal);
    p.epoch = 1;
    p.oldest = 0;
    p.reset_seen = false;
    p.since_ground = 0;
    try p.reanchor();
    p.callbacks = options.callbacks;
    try hooks.installClipboard(p);
    return .{ .vt = vt, .cut_rows = cut_rows };
}

/// Returns owned UTF-8 for [start,end), including newline after each physical row.
pub fn exportRows(
    vt: Vt,
    allocator: std.mem.Allocator,
    epoch: u64,
    start: u64,
    end: u64,
) Error![]u8 {
    const bounds = vt.rows();
    if (epoch != bounds.epoch or start < bounds.oldest or end > bounds.end)
        return error.StaleRows;
    if (end < start) return error.InvalidValue;
    // Allocation-free per cell (the `exportPlain` path), so bulk range
    // reads stay cheap.
    const terminal = Impl.of(vt.impl).terminal;
    const cols = vt.size().cols;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, @intCast((end - start) * (@as(u64, cols) + 1)));
    for (start..end) |row| {
        try appendRow(terminal, allocator, &out, cols, @intCast(row - bounds.oldest));
        try out.append(allocator, '\n');
    }
    return out.toOwnedSlice(allocator);
}
fn isControl(cp: u21) bool {
    return cp < 0x20 or (cp >= 0x7f and cp <= 0x9f);
}
fn validatePlain(text: PlainText, options: PlainOptions) Error!void {
    if (text.cols == 0 or text.rows == 0 or options.continuation_bytes == 0) return error.InvalidValue;
    if (text.screen.len != text.rows or text.history.len > options.scrollback_lines) return error.InvalidValue;
    const max_rows = @min(options.max_rows, plain_max_rows);
    const max_bytes = @min(options.max_bytes, plain_max_bytes);
    if (text.history.len > max_rows or max_rows - text.history.len < text.rows) return error.InvalidValue;
    var bytes: usize = 0;
    for ([_][]const []const u8{ text.history, text.screen }) |part| for (part) |row| {
        bytes += row.len;
        if (bytes > max_bytes) return error.InvalidValue;
        var it = (std.unicode.Utf8View.init(row) catch return error.InvalidValue).iterator();
        while (it.nextCodepoint()) |cp| if (isControl(cp)) return error.InvalidValue;
    };
}
/// Scratch terminals `hydrateRow` needs for rows that do not hydrate on the
/// first try, made on first use and reused for every later row.
const HydrateProbes = struct {
    allocator: std.mem.Allocator,
    cols: u16,
    /// `cols` wide, two rows: a row that wraps with autowrap on moves the
    /// cursor off row 0.
    wrap: ?Vt = null,
    /// `cols + 3` wide: where the cursor ends says how wide a row is, up to
    /// a little past `cols`.
    wide: ?Vt = null,

    fn deinit(self: *HydrateProbes) void {
        if (self.wrap) |*v| v.deinit();
        if (self.wide) |*v| v.deinit();
    }
    fn wrapProbe(self: *HydrateProbes) Error!*Impl {
        if (self.wrap == null) self.wrap = try Vt.init(self.allocator, .{
            .cols = self.cols,
            .rows = 2,
            .scrollback_lines = 0,
        });
        return Impl.of(self.wrap.?.impl);
    }
    fn wideProbe(self: *HydrateProbes) Error!*Impl {
        if (self.wide == null) self.wide = try Vt.init(self.allocator, .{
            .cols = @intCast(@min(@as(u32, self.cols) + 3, std.math.maxInt(u16))),
            .rows = 1,
            .scrollback_lines = 0,
        });
        return Impl.of(self.wide.?.impl);
    }
};
const RowMode = struct { wrap: bool, graphemes: bool };
/// Modes a row is laid out under, in the order they are tried: 2027 on (the
/// default, `Vt.grapheme_clustering_default`) with autowrap off and on, then
/// 2027 off the same way. The first that reads back wins, so a pane that never
/// turned 2027 off comes back as it was (a mark after the last column attaches
/// to the right cell only with autowrap on). Autowrap off runs in place; it
/// cannot spill into the next row.
const row_modes = [_]RowMode{
    .{ .wrap = false, .graphemes = true },
    .{ .wrap = true, .graphemes = true },
    .{ .wrap = false, .graphemes = false },
    .{ .wrap = true, .graphemes = false },
};

/// Writes one validated row on the cursor's row and checks that it reads
/// back as `row`. The text came from a pane whose modes are unknown,
/// and two of them decide where cells land: mode 2027 (grapheme clusters, so
/// flags, ZWJ sequences and VS16 widths) and autowrap (a mark after the last
/// column only attaches to that cell while a wrap is pending). So each of
/// `row_modes` is tried once. Autowrap on is tried on a probe terminal first,
/// because an overlong row would wrap into the next one; only a row that
/// stays on its line is written for real.
///
/// A pane can also switch 2027 in the middle of a row, which no single mode
/// rebuilds, so such a row may read back in none of them (plain text is
/// lossy by design: it keeps cell text, not the modes that laid it out).
/// The acceptance rule for that case, exactly:
/// the row is kept, and counted as cut (the return value), when
///   1. mode 2027 changes how it lays out (the two autowrap-off layouts
///      differ), and
///   2. its layout with 2027 on, the one that is kept, is at most `cols`
///      cells wide (measured on a `cols + 3` wide terminal: cursor column
///      <= `cols`).
/// The kept row is that 2027-on layout, cut at the last column. Anything else
/// is invalid: too wide (even by one cell), or a row 2027 does not affect
/// that does not read back (a leading combining mark).
///
/// Text alone cannot tell a mixed-mode row from a malformed one that has the
/// same layouts, so this is a bound, not a proof: a malformed row of
/// 2027-sensitive text that fits `cols` with 2027 on but does not read back is
/// still kept. The fuzz evidence for the bound is in
/// docs/plain-hydrate-cut-rows.md.
fn hydrateRow(
    p: *Impl,
    probes: *HydrateProbes,
    scratch: *std.ArrayList(u8),
    row: []const u8,
    cols: u16,
    rows: u16,
) Error!bool {
    const allocator = probes.allocator;
    const total = p.get(usize, c.GHOSTTY_TERMINAL_DATA_TOTAL_ROWS);
    const y: u32 = @intCast(total - rows + p.get(u16, c.GHOSTTY_TERMINAL_DATA_CURSOR_Y));
    var off_hash: u64 = 0;
    var on_hash: u64 = 0;
    for (row_modes) |m| {
        if (!m.wrap) {
            try layoutRow(p.terminal, allocator, scratch, row, cols, y, m);
            if (readsBack(scratch.items, row)) return false;
            const h = std.hash.Wyhash.hash(0, scratch.items);
            if (m.graphemes) on_hash = h else off_hash = h;
            continue;
        }
        const pp = try probes.wrapProbe();
        c.ghostty_terminal_vt_write(pp.terminal, "\x1b[H", 3);
        try layoutRow(pp.terminal, allocator, scratch, row, cols, 0, m);
        if (pp.get(u16, c.GHOSTTY_TERMINAL_DATA_CURSOR_Y) == 0 and readsBack(scratch.items, row)) {
            try layoutRow(p.terminal, allocator, scratch, row, cols, y, m);
            return false;
        }
    }
    if (off_hash == on_hash) return error.InvalidValue;
    const wp = try probes.wideProbe();
    try layoutRow(wp.terminal, allocator, scratch, row, cols, 0, .{
        .wrap = false,
        .graphemes = true,
    });
    if (wp.get(u16, c.GHOSTTY_TERMINAL_DATA_CURSOR_X) > cols) return error.InvalidValue;
    // The cut keeps the 2027-on, autowrap-off layout.
    try layoutRow(p.terminal, allocator, scratch, row, cols, y, .{
        .wrap = false,
        .graphemes = true,
    });
    return true;
}
/// Clears row `y` (the cursor's row), writes `row` into it under the given
/// modes and leaves its cells' text in `out`.
fn layoutRow(
    terminal: c.GhosttyTerminal,
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    row: []const u8,
    cols: u16,
    y: u32,
    m: RowMode,
) Error!void {
    c.ghostty_terminal_vt_write(terminal, if (m.wrap) "\x1b[?7h" else "\x1b[?7l", 5);
    c.ghostty_terminal_vt_write(terminal, if (m.graphemes) "\x1b[?2027h" else "\x1b[?2027l", 8);
    c.ghostty_terminal_vt_write(terminal, "\r\x1b[2K", 5);
    writeLiteral(terminal, row);
    out.clearRetainingCapacity();
    try appendRow(terminal, allocator, out, cols, y);
}
fn readsBack(got: []const u8, row: []const u8) bool {
    return std.mem.startsWith(u8, got, row) and
        std.mem.indexOfNone(u8, got[row.len..], " ") == null;
}
/// Writes a validated row by re-encoding its printable characters.
fn writeLiteral(terminal: c.GhosttyTerminal, row: []const u8) void {
    var buf: [256]u8 = undefined;
    var len: usize = 0;
    var it = std.unicode.Utf8View.initUnchecked(row).iterator();
    while (it.nextCodepoint()) |cp| {
        std.debug.assert(!isControl(cp));
        if (len + 4 > buf.len) {
            c.ghostty_terminal_vt_write(terminal, &buf, len);
            len = 0;
        }
        len += std.unicode.utf8Encode(cp, buf[len..]) catch unreachable;
    }
    if (len > 0) c.ghostty_terminal_vt_write(terminal, &buf, len);
}
/// What a cell's codepoint reads and exports as. Cell contents come from
/// untrusted pane output and reading them must never fail. The emulator stores
/// a DEL from the PTY in a cell, where it takes a column but shows nothing, so
/// a control character renders as a space: the row keeps its columns and stays
/// free of controls, as `fromPlainReport` requires, and a reader never hands
/// a control to a host terminal or a clipboard. A value UTF-8 cannot
/// encode (no PTY byte produces one) is U+FFFD, like invalid UTF-8 on input.
pub fn plainCodepoint(cp: u32) u21 {
    if (cp > 0x10ffff or (cp >= 0xd800 and cp <= 0xdfff)) return 0xfffd;
    const scalar: u21 = @intCast(cp);
    return if (isControl(scalar)) ' ' else scalar;
}
/// Rows `exportPlain` asks the formatter for at a time. Bounds how far the
/// byte budget can be overshot in memory before the export stops.
const plain_chunk_rows = 1024;
/// Bulk row text for `exportPlain`. A cell-by-cell walk costs ~200 ns a cell
/// (`ghostty_terminal_grid_ref` finds the page again each time); the formatter
/// walks pages directly.
///
/// The formatter's text is not quite a row: it drops blank cells at the end
/// and skips spacer cells. So a row is its line plus one space per cell after
/// the last text. In a line of printable ASCII every cell is one column. Any
/// other line needs `contentEnd` to find where the text stops, which it does in
/// about 2 us a row. A control character takes a cell like any other
/// text, so a line holding one (a DEL) also costs that, with the character
/// rewritten to the space it renders as. Only a line that does not
/// decode goes through `appendRow`.
///
/// Most of a probe's cost is the page list: every formatter call with a
/// selection walks it from the top about six times, and a grid ref once. So a
/// run of rows with the same guess is checked by one call (`runBlankFrom`).
const PlainReader = struct {
    ca: *const c.GhosttyAllocator,
    terminal: c.GhosttyTerminal,
    formatter: c.GhosttyFormatter,
    cols: u16,
    first: usize = 0,
    count: usize = 0,
    /// The formatter's text for rows [first, first + count).
    text: []const u8 = &.{},
    /// Start of each line in `text`, then `text.len + 1`. Rows past the last
    /// line are blank: the formatter drops blank rows at the end.
    starts: [plain_chunk_rows + 1]usize = undefined,
    lines: usize = 0,
    /// What `load` knows about each of `lines`.
    plans: [plain_chunk_rows]LinePlan = undefined,
    /// Whether to guess from grapheme clusters first. It holds what worked on
    /// the last row whose two guesses differed: a pane tends to keep mode 2027
    /// one way, and a wrong guess costs about a row's whole time.
    clusters: bool = false,
    /// `clusters` when `plans` were made, so which guess each `guess` holds.
    planned_clusters: bool = false,

    fn init(
        ca: *const c.GhosttyAllocator,
        terminal: c.GhosttyTerminal,
        cols: u16,
    ) Error!PlainReader {
        var formatter: c.GhosttyFormatter = null;
        try check(c.ghostty_formatter_terminal_new(ca, &formatter, terminal));
        errdefer c.ghostty_formatter_free(formatter);
        const no = false;
        const extras: c.GhosttyFormatterExtras = c.GHOSTTY_FORMATTER_EXTRAS_NONE;
        try check(c.ghostty_formatter_set(formatter, c.GHOSTTY_FORMATTER_OPT_TRIM, &no));
        try check(c.ghostty_formatter_set(formatter, c.GHOSTTY_FORMATTER_OPT_UNWRAP, &no));
        try check(c.ghostty_formatter_set(formatter, c.GHOSTTY_FORMATTER_OPT_EXTRAS, &extras));
        return .{ .ca = ca, .terminal = terminal, .formatter = formatter, .cols = cols };
    }
    fn deinit(self: *PlainReader) void {
        self.freeText();
        c.ghostty_formatter_free(self.formatter);
    }
    fn freeText(self: *PlainReader) void {
        if (self.text.len > 0) c.ghostty_free(self.ca, @constCast(self.text.ptr), self.text.len);
        self.text = &.{};
        self.count = 0;
    }
    fn has(self: *const PlainReader, y: usize) bool {
        return y >= self.first and y - self.first < self.count;
    }
    /// Formats screen rows [first, first + count), count <= plain_chunk_rows.
    fn load(self: *PlainReader, first: usize, count: usize) Error!void {
        self.freeText();
        try self.select(0, first, first + count - 1, false);
        var bytes: [*c]u8 = null;
        var len: usize = 0;
        try check(c.ghostty_formatter_format_alloc(self.formatter, self.ca, &bytes, &len));
        if (len > 0) self.text = bytes[0..len];
        self.first = first;
        self.count = count;
        self.lines = 0;
        if (len == 0) return;
        var at: usize = 0;
        while (true) {
            if (self.lines == count) return error.Backend;
            self.starts[self.lines] = at;
            self.lines += 1;
            at = (std.mem.indexOfScalarPos(u8, self.text, at, '\n') orelse break) + 1;
        }
        self.starts[self.lines] = len + 1;
        self.planned_clusters = self.clusters;
        for (0..self.lines) |i| self.plans[i] = self.plan(self.line(i));
        self.probeRuns();
    }
    fn line(self: *const PlainReader, i: usize) []const u8 {
        return if (i < self.lines) self.text[self.starts[i] .. self.starts[i + 1] - 1] else "";
    }
    fn plan(self: *const PlainReader, text: []const u8) LinePlan {
        if (text.len == 0) return .{ .kind = .exact, .guess = 0 };
        if (text.len <= self.cols and isPrintableAscii(text)) return .{
            .kind = .exact,
            .guess = @intCast(text.len),
        };
        var scanned = scanLine(text);
        if (self.clusters and scanned.kind != .undecodable) {
            if (clusterColumns(text)) |columns| scanned.guess = @intCast(columns);
        }
        return scanned;
    }
    /// Checks each run of lines that need `contentEnd` and share a guess.
    fn probeRuns(self: *PlainReader) void {
        var i: usize = 0;
        while (i < self.lines) {
            const first = self.plans[i];
            var end = i + 1;
            if (first.needsEnd()) {
                while (end < self.lines and self.plans[end].needsEnd() and
                    self.plans[end].guess == first.guess) end += 1;
                // A lone row costs the same either way, later and only if asked.
                // Any failure just leaves the rows to `blankFrom`, which only
                // asks about rows the export keeps.
                if (end - i >= 2 and first.guess >= 1 and first.guess < self.cols and
                    (self.runBlankFrom(i, end, first.guess) catch false))
                {
                    for (self.plans[i..end]) |*p| p.blank_from = first.guess;
                }
            }
            i = end;
        }
    }
    /// Whether all of lines [from, to) are blank from column `x` on, with one
    /// formatter call on a rectangle of them. Only the all-blank answer can be
    /// used: where there is text, the lines do not line up with the rows. Past
    /// column 0 the formatter writes no newline between pages, or for a row
    /// that starts on a spacer head. So one row with text past the guess sends
    /// the whole run to `blankFrom`, row by row.
    fn runBlankFrom(self: *const PlainReader, from: usize, to: usize, x: usize) Error!bool {
        try self.select(x, self.first + from, self.first + to - 1, true);
        return self.formatsNothing();
    }
    /// Appends row `y`, which `has` must report loaded.
    fn append(
        self: *PlainReader,
        allocator: std.mem.Allocator,
        out: *std.ArrayList(u8),
        y: usize,
    ) Error!void {
        const i = y - self.first;
        const text = self.line(i);
        const planned: LinePlan = if (i < self.lines) self.plans[i] else .{
            .kind = .exact,
            .guess = 0,
        };
        const end: usize = switch (planned.kind) {
            .exact => planned.guess,
            .text, .controls => try self.contentEnd(y, text, planned),
            .undecodable => return appendRow(self.terminal, allocator, out, self.cols, @intCast(y)),
        };
        try out.ensureUnusedCapacity(allocator, text.len + self.cols - end);
        if (planned.kind == .controls) appendControlsAsSpaces(out, text) else out.appendSliceAssumeCapacity(text);
        out.appendNTimesAssumeCapacity(' ', self.cols - end);
    }
    /// The column of row `y`, which holds `text`, from which only blank cells
    /// follow. The guesses (the sum of codepoint widths and `clusterColumns`)
    /// can both be wrong, since mode 2027 can change midway through a row. The
    /// answer does not depend on them, only the cost does: at most one
    /// formatter call when the first is right, about log2(cols) when neither is.
    fn contentEnd(self: *PlainReader, y: usize, text: []const u8, planned: LinePlan) Error!usize {
        // Blank from `high` on, and not blank from `low - 1`.
        var low: usize = 1;
        var high: usize = self.cols;
        if (try self.tryGuess(y, std.math.clamp(planned.guess, low, high), &low, &high)) |end| return end;
        const second = if (self.planned_clusters) planned.columns else clusterColumns(text) orelse planned.columns;
        if (second != planned.guess and second >= low and second <= high) {
            if (try self.tryGuess(y, second, &low, &high)) |end| {
                self.clusters = !self.planned_clusters;
                return end;
            }
        }
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (try self.blankFrom(middle, y)) high = middle else low = middle + 1;
        }
        return high;
    }
    /// Returns `guess`, in [low, high], if it is the end of row `y`'s text.
    /// Otherwise narrows the range to the side the answer is on.
    fn tryGuess(
        self: *const PlainReader,
        y: usize,
        guess: usize,
        low: *usize,
        high: *usize,
    ) Error!?usize {
        if (guess == high.* or try self.blankFrom(guess, y)) {
            if (try self.usedAt(guess - 1, y)) return guess;
            high.* = @max(guess - 1, low.*);
        } else low.* = guess + 1;
        return null;
    }
    /// Whether the cell at column `x` of row `y` holds text or the tail of a
    /// wide cell: exactly when the row is not blank from `x` on, if the row is
    /// blank after `x`.
    fn usedAt(self: *const PlainReader, x: usize, y: usize) Error!bool {
        var ref: c.GhosttyGridRef = std.mem.zeroes(c.GhosttyGridRef);
        try check(c.ghostty_terminal_grid_ref(
            self.terminal,
            point(@intCast(x), @intCast(y)),
            &ref,
        ));
        var raw: c.GhosttyCell = undefined;
        try check(c.ghostty_grid_ref_cell(&ref, &raw));
        var wide: c.GhosttyCellWide = 0;
        try check(c.ghostty_cell_get(raw, c.GHOSTTY_CELL_DATA_WIDE, &wide));
        if (wide == c.GHOSTTY_CELL_WIDE_SPACER_TAIL) return true;
        var has_text = false;
        try check(c.ghostty_cell_get(raw, c.GHOSTTY_CELL_DATA_HAS_TEXT, &has_text));
        return has_text;
    }
    /// Whether row `y` has no text from column `x` on. It is monotonic in `x`:
    /// a selection starting on the tail of a wide cell includes the wide cell,
    /// and the formatter writes nothing for blank cells at the end of a row.
    fn blankFrom(self: *const PlainReader, x: usize, y: usize) Error!bool {
        if (x >= self.plans[y - self.first].blank_from) return true;
        try self.select(x, y, y, false);
        return self.formatsNothing();
    }
    /// Points the formatter at screen rows [first, last], from column `x` on
    /// in the first row (in every row with `rectangle`) to the last column.
    fn select(
        self: *const PlainReader,
        x: usize,
        first: usize,
        last: usize,
        rectangle: bool,
    ) Error!void {
        var selection: c.GhosttySelection = std.mem.zeroes(c.GhosttySelection);
        selection.rectangle = rectangle;
        try check(c.ghostty_terminal_grid_ref(
            self.terminal,
            point(@intCast(x), @intCast(first)),
            &selection.start,
        ));
        try check(c.ghostty_terminal_grid_ref(
            self.terminal,
            point(self.cols - 1, @intCast(last)),
            &selection.end,
        ));
        try check(c.ghostty_formatter_set(
            self.formatter,
            c.GHOSTTY_FORMATTER_OPT_SELECTION,
            &selection,
        ));
    }
    /// Whether the formatter writes nothing for the selection.
    fn formatsNothing(self: *const PlainReader) Error!bool {
        // Big enough that a probe rarely overflows: on overflow the formatter
        // runs a second time to count what did not fit.
        var buf: [512]u8 = undefined;
        var written: usize = 0;
        const result = c.ghostty_formatter_format_buf(self.formatter, &buf, buf.len, &written);
        if (result == c.GHOSTTY_OUT_OF_SPACE) return false;
        try check(result);
        return written == 0;
    }
};
/// How `PlainReader.append` will treat a line of the formatter's text.
const LinePlan = struct {
    kind: enum {
        /// `guess` is the row's text end, known from the line alone.
        exact,
        /// `contentEnd` finds the text end.
        text,
        /// The same, and the line needs `appendControlsAsSpaces`.
        controls,
        /// Goes through `appendRow`.
        undecodable,
    },
    /// The first guess: from clusters if `planned_clusters`, else `columns`.
    guess: u32 = 0,
    /// The sum of codepoint widths.
    columns: u32 = 0,
    /// A column the row is known to be blank from.
    blank_from: u32 = std.math.maxInt(u32),

    fn needsEnd(self: LinePlan) bool {
        return self.kind == .text or self.kind == .controls;
    }
};
/// The plan for a line that may hold anything, guessing from codepoint widths,
/// which is right for text laid out with mode 2027 off. A line that does not
/// decode can't be used: such a cell renders as U+FFFD.
fn scanLine(line: []const u8) LinePlan {
    const view = std.unicode.Utf8View.init(line) catch return .{ .kind = .undecodable };
    var it = view.iterator();
    var columns: u32 = 0;
    var controls = false;
    while (it.nextCodepoint()) |cp| {
        // The terminal gives everything it prints below U+0100 one column,
        // where the codepoint width of a control is 0.
        if (isControl(cp)) {
            controls = true;
            columns += 1;
        } else columns += if (cp < 0x80) 1 else c.ghostty_unicode_codepoint_width(cp);
    }
    return .{ .kind = if (controls) .controls else .text, .guess = columns, .columns = columns };
}
/// Most codepoints of a line `clusterColumns` measures.
const plain_cluster_cps = 1024;
/// Columns `line`, which decodes, probably takes with mode 2027 on, as a guess
/// for `contentEnd`. Null for a line too long to measure, which is just a
/// guess not made.
fn clusterColumns(line: []const u8) ?usize {
    var cps: [plain_cluster_cps]u32 = undefined;
    var len: usize = 0;
    var it = std.unicode.Utf8View.initUnchecked(line).iterator();
    while (it.nextCodepoint()) |cp| : (len += 1) {
        if (len == cps.len) return null;
        // Controls are outside what the width function defines.
        cps[len] = plainCodepoint(cp);
    }
    var columns: usize = 0;
    var i: usize = 0;
    while (i < len) {
        var width: u8 = 0;
        i += c.ghostty_unicode_grapheme_width(&cps[i], len - i, &width);
        columns += width;
    }
    return columns;
}
/// Appends `line`, which decodes, as `plainCodepoint` renders it. `out` has
/// room for `line`: this only ever shrinks it.
fn appendControlsAsSpaces(out: *std.ArrayList(u8), line: []const u8) void {
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const b = line[i];
        if (b == 0xc2 and line[i + 1] <= 0x9f) {
            // U+0080 to U+009F, encoded as 0xC2 and one more byte.
            out.appendAssumeCapacity(' ');
            i += 1;
        } else out.appendAssumeCapacity(if (b < 0x20 or b == 0x7f) ' ' else b);
    }
}
fn isPrintableAscii(text: []const u8) bool {
    var bad: u8 = 0;
    for (text) |b| bad |= @intFromBool(b < 0x20 or b >= 0x7f);
    return bad == 0;
}
/// Appends the plain text of screen-coordinate row `y` (0 = oldest), as
/// `exportRows` renders it but without a newline.
fn appendRow(
    terminal: c.GhosttyTerminal,
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    cols: u16,
    y: u32,
) Error!void {
    var small: [16]u32 = undefined;
    for (0..cols) |col| {
        var ref: c.GhosttyGridRef = std.mem.zeroes(c.GhosttyGridRef);
        try check(c.ghostty_terminal_grid_ref(terminal, point(@intCast(col), y), &ref));
        var raw: c.GhosttyCell = undefined;
        try check(c.ghostty_grid_ref_cell(&ref, &raw));
        var wide: c.GhosttyCellWide = 0;
        try check(c.ghostty_cell_get(raw, c.GHOSTTY_CELL_DATA_WIDE, &wide));
        if (wide == c.GHOSTTY_CELL_WIDE_SPACER_TAIL) continue;
        var count: usize = 0;
        var cps: []u32 = &small;
        var heap: ?[]u32 = null;
        defer if (heap) |h| allocator.free(h);
        const first = c.ghostty_grid_ref_graphemes(&ref, &small, small.len, &count);
        if (first == c.GHOSTTY_OUT_OF_SPACE) {
            heap = try allocator.alloc(u32, count);
            cps = heap.?;
            try check(c.ghostty_grid_ref_graphemes(&ref, cps.ptr, count, &count));
        } else try check(first);
        if (count == 0) {
            try out.append(allocator, ' ');
            continue;
        }
        for (cps[0..count]) |cp| {
            var enc: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(plainCodepoint(cp), &enc) catch unreachable;
            try out.appendSlice(allocator, enc[0..n]);
        }
    }
}
test "appendControlsAsSpaces renders a line as plainCodepoint does" {
    const line = "a\x7fb\x01\xc2\x80\xc2\x9f\xc2\xa0\xcc\x81\xe7\x95\x8c\xe2\x80\x8d\xf0\x9f\x91\xa9\x7f";
    var buf: [line.len]u8 = undefined;
    var out: std.ArrayList(u8) = .initBuffer(&buf);
    appendControlsAsSpaces(&out, line);
    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(std.testing.allocator);
    var it = std.unicode.Utf8View.initUnchecked(line).iterator();
    while (it.nextCodepoint()) |cp| {
        var enc: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(plainCodepoint(cp), &enc) catch unreachable;
        try want.appendSlice(std.testing.allocator, enc[0..n]);
    }
    try std.testing.expectEqualStrings(want.items, out.items);
    try std.testing.expectEqualStrings(
        "a b   \xc2\xa0\xcc\x81\xe7\x95\x8c\xe2\x80\x8d\xf0\x9f\x91\xa9 ",
        out.items,
    );
}
test "clusterColumns measures what mode 2027 lays out, and gives up on long lines" {
    try std.testing.expectEqual(
        @as(?usize, 4),
        clusterColumns(
            "\xf0\x9f\x91\xa9\xe2\x80\x8d\xf0\x9f\x92\xbb\xf0\x9f\x87\xba\xf0\x9f\x87\xb8",
        ),
    );
    try std.testing.expectEqual(@as(?usize, 3), clusterColumns("a\x7fb"));
    try std.testing.expectEqual(@as(?usize, 0), clusterColumns(""));
    const long: [plain_cluster_cps + 1]u8 = @splat('x');
    try std.testing.expectEqual(
        @as(?usize, plain_cluster_cps),
        clusterColumns(long[0..plain_cluster_cps]),
    );
    try std.testing.expectEqual(@as(?usize, null), clusterColumns(&long));
}
test "plainCodepoint covers values no PTY byte reaches" {
    try std.testing.expectEqual(@as(u21, ' '), plainCodepoint(0));
    try std.testing.expectEqual(@as(u21, ' '), plainCodepoint(0x7f));
    try std.testing.expectEqual(@as(u21, ' '), plainCodepoint(0x9f));
    try std.testing.expectEqual(@as(u21, 0xfffd), plainCodepoint(0xd800));
    try std.testing.expectEqual(@as(u21, 0xfffd), plainCodepoint(0xdfff));
    try std.testing.expectEqual(@as(u21, 0xfffd), plainCodepoint(0x110000));
    try std.testing.expectEqual(@as(u21, 0xfffd), plainCodepoint(std.math.maxInt(u32)));
    try std.testing.expectEqual(@as(u21, 0xa0), plainCodepoint(0xa0));
    try std.testing.expectEqual(@as(u21, 0xe000), plainCodepoint(0xe000));
    try std.testing.expectEqual(@as(u21, 0x10ffff), plainCodepoint(0x10ffff));
}
