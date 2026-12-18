//! Headless terminal API. This module has no renderer dependency.
//!
//! `Vt` is the whole public API. Its larger parts live in their own files
//! and `Vt` re-exports them: streamed snapshots (`streamed.zig`), the `vt`
//! replay (`replay.zig`), plain text (`plain.zig`) and input encoding
//! (`input_encode.zig`). The state behind a Vt is `core.zig`.
const std = @import("std");
const c = @import("ghostty_c");
const types = @import("types");
const build_options = @import("build_options");
const core = @import("core.zig");
const format = @import("snapshot_format.zig");
const hooks = @import("hooks.zig");
const input_encode = @import("input_encode.zig");
const plain = @import("plain.zig");
const replay = @import("replay.zig");
const scrollback = @import("scrollback.zig");
const streamed = @import("streamed.zig");
const Impl = core.Impl;
const check = core.check;
pub const Cell = types.Cell;
pub const Style = types.Style;
pub const Color = types.Color;
pub const Error = core.Error;
const pin: []const u8 = build_options.ghostty_commit[0..12];
comptime {
    // The header must be the libghostty-vt release pinned in build.zig.zon.
    if (!std.mem.eql(u8, c.GHOSTTY_VT_VERSION, build_options.ghostty_version))
        @compileError(
            "ghostty/vt.h is libghostty-vt " ++ c.GHOSTTY_VT_VERSION ++ ", expected " ++
                build_options.ghostty_version,
        );
}

pub const Vt = struct {
    // The implementation is private, stable in memory, and owns all callbacks.
    impl: *anyopaque,
    pub const Input = types.Input;
    pub const InputModes = input_encode.Modes;
    pub const MouseGeometry = input_encode.MouseGeometry;

    pub const Options = struct {
        cols: u16 = 80,
        rows: u16 = 24,
        /// Rows of history to keep at least, once output has filled them.
        /// History is trimmed a page at a time (a few hundred rows), so it
        /// holds this many and up to about a tenth and two pages more. The
        /// floor holds while pages keep at least 90% of a plain page's
        /// rows (plain text does; many styles cost a few percent); pages
        /// crowded with graphemes or hyperlinks hold proportionally less.
        /// Zero keeps up to one page.
        scrollback_lines: usize = 10_000,
        continuation_bytes: usize = 1024 * 1024,
        callbacks: Callbacks = .{},
        replies: Replies = .{},
        /// One cell's size in pixels, for XTWINOPS size reports and the
        /// terminal's pixel size. Zero when unknown.
        cell: CellSize = .{},
    };
    pub const CellSize = struct { width: u32 = 0, height: u32 = 0 };
    /// What the terminal says about itself when a program asks. Local to
    /// this Vt like `QueryColors`: never serialized, so set it again after
    /// `restore` or `Decoder.ready`.
    pub const Replies = struct {
        /// XTVERSION (`CSI > q`) answer, e.g. "venomx 0.1.0". At most 64
        /// bytes. Empty answers libghostty's default.
        xtversion: []const u8 = "",
        /// XTGETTCAP `TN` answer: the terminfo name programs run under, the
        /// `TERM` the embedder sets. At most 128 bytes. Empty: no answer.
        terminfo_name: []const u8 = "",
        /// `CSI ? 996 n` answer. Null ignores the query.
        color_scheme: ?ColorScheme = null,
    };
    pub const ColorScheme = enum { light, dark };
    /// Grapheme clustering (DEC mode 2027) is on in a new Vt and after RIS,
    /// as in the ghostty app: without it, conjuncts in Brahmic scripts
    /// advance the cursor by each codepoint's width instead of the cluster's.
    pub const grapheme_clustering_default = true;
    pub const ProgramStatus = struct {
        state: enum { idle, working, done, blocked, failed, clear },
        kind: enum { none, permission, question, auth },
        progress: ?u8,
        id: []const u8,
        app: []const u8,
        title: []const u8,
        message: []const u8,
    };
    pub const SemanticPrompt = struct {
        kind: enum { prompt_start, input_start, output_start, command_end },
        prompt: enum { primary, right, continuation, secondary },
        exit_code: ?i32,
        command: []const u8,
        message: []const u8,
    };
    /// The clipboard an OSC 52 request names, by its selection letter:
    /// `c` (and anything else) the clipboard, `p` the primary selection,
    /// `s` the selection.
    pub const ClipboardSelection = enum(u8) { clipboard = 'c', primary = 'p', selection = 's' };
    pub const ClipboardWrite = struct {
        selection: ClipboardSelection,
        /// The decoded bytes, borrowed for the callback. Empty clears the
        /// selection, as an OSC 52 write with an empty payload asks.
        data: []const u8,
    };
    pub const ClipboardRead = struct { selection: ClipboardSelection };
    /// Host theme used only while answering OSC 10/11/12 and OSC 4
    /// queries. Null components use the terminal's configured defaults.
    /// `palette` answers OSC 4 and OSC 21 for ANSI 0 to 15; without it
    /// those queries go unanswered, unless the program set the entry itself. Application
    /// OSC overrides take precedence. These values are local, never
    /// serialized. The shape matches `pane_stream.Colors`.
    pub const QueryColors = struct {
        fg: ?[3]u8 = null,
        bg: ?[3]u8 = null,
        cursor: ?[3]u8 = null,
        palette: ?[16][3]u8 = null,
    };

    pub const Callbacks = struct {
        context: ?*anyopaque = null,
        write_pty: ?*const fn (?*anyopaque, []const u8) void = null,
        program_status: ?*const fn (?*anyopaque, ProgramStatus) void = null,
        semantic_prompt: ?*const fn (?*anyopaque, SemanticPrompt) void = null,
        /// A BEL (0x07) in program output. A BEL that terminates an OSC or
        /// DCS string is not a bell, and hydration never rings it.
        bell: ?*const fn (?*anyopaque) void = null,
        /// An OSC 9 or OSC 777 desktop notification in program output.
        /// OSC 9;4 is a progress report, not a notification. Restoring a
        /// snapshot or hydrating never fires it.
        notification: ?*const fn (?*anyopaque, Notification) void = null,
        /// A clipboard write: OSC 52, OSC 1337 Copy, or the text of an OSC
        /// 5522 write. Setting it adds OSC 52 to the DA1 reply; without it
        /// writes are dropped and DA1 does not claim clipboard support.
        clipboard_write: ?*const fn (?*anyopaque, ClipboardWrite) void = null,
        /// An OSC 52 read request (`?` payload). The Vt never answers it
        /// (an OSC 5522 read is refused, and reported here too):
        /// the embedder may answer later by writing `ESC ] 52 ; <letter> ;
        /// <base64> ESC \` to the PTY. Without it reads are ignored.
        clipboard_read: ?*const fn (?*anyopaque, ClipboardRead) void = null,
    };
    /// Strings are borrowed only during the callback.
    pub const Notification = struct {
        /// Empty when the sequence carries none (OSC 9).
        title: []const u8,
        body: []const u8,
    };
    pub const Rows = struct { epoch: u64, oldest: u64, end: u64, active: u64 };
    pub const Size = struct { cols: u16, rows: u16 };
    pub const Cursor = struct { x: u16, y: u16, visible: bool };
    /// Owns bytes allocated with the allocator passed to snapshot().
    pub const Snapshot = struct {
        bytes: []u8,
        continuation_bytes: usize,
        epoch: u64,
        oldest: u64,
        pub fn deinit(self: Snapshot, allocator: std.mem.Allocator) void {
            allocator.free(self.bytes);
        }
    };

    /// First 12 hex digits of the ghostty commit of the pinned libghostty-vt release.
    pub const ghostty_pin: []const u8 = pin;
    /// Pane-stream format name of `streamSnapshot()` bytes, e.g. `ghostty/1@0fa3d577a561`.
    pub const ghostty_format: []const u8 = std.fmt.comptimePrint(
        "ghostty/{d}@{s}",
        .{ format.version, pin },
    );
    /// Pane-stream name of the format produced by `vtSnapshot()`.
    pub const vt_format: []const u8 = "vt";

    pub const CursorShape = types.CursorShape;
    pub const Screen = enum { primary, alternate };
    /// Text storage for readCellBuf.
    pub const CellBuffer = [64]u8;
    /// Text storage for readLink. A longer URI reads as no link.
    pub const LinkBuffer = [4096]u8;
    /// OSC 133 state of a row (libghostty's per-row semantic prompt flag).
    pub const RowPrompt = enum {
        /// No prompt cells.
        none,
        /// A prompt start: the row OSC 133 A marked (a primary prompt line).
        start,
        /// A prompt continuation line (OSC 133 A with `k=c`/`k=s`).
        continuation,
    };
    /// Active-area rows changed since a view last drew them.
    pub const Changes = struct {
        /// The generation of this answer. A row changed after a draw that
        /// recorded generation g when its entry is greater than g.
        generation: u64,
        /// One entry per active row: the generation it last changed in.
        /// Borrowed until the next call.
        rows: []const u64,
    };

    // Streamed `ghostty_format` snapshots (streamed.zig).
    pub const Ready = streamed.Ready;
    pub const HistoryChunk = streamed.HistoryChunk;
    pub const SnapshotStream = streamed.SnapshotStream;
    pub const DecoderOptions = streamed.DecoderOptions;
    pub const Decoder = streamed.Decoder;
    pub const streamSnapshot = streamed.streamSnapshot;
    pub const feedHistory = streamed.feedHistory;

    // The pane-stream `vt` snapshot (replay.zig).
    pub const VtReplay = replay.VtReplay;
    pub const VtReplayOptions = replay.VtReplayOptions;
    pub const vtSnapshot = replay.vtSnapshot;

    // Plain text export and hydration (plain.zig).
    pub const PlainText = plain.PlainText;
    pub const PlainLimits = plain.PlainLimits;
    pub const PlainExport = plain.PlainExport;
    pub const plain_max_rows = plain.plain_max_rows;
    pub const plain_max_bytes = plain.plain_max_bytes;
    pub const PlainOptions = plain.PlainOptions;
    pub const PlainHydrated = plain.PlainHydrated;
    pub const exportPlain = plain.exportPlain;
    pub const fromPlainReport = plain.fromPlainReport;
    pub const exportRows = plain.exportRows;

    // ---- Methods ----

    pub fn init(allocator: std.mem.Allocator, options: Options) Error!Vt {
        if (options.cols == 0 or options.rows == 0 or options.continuation_bytes == 0)
            return error.InvalidValue;
        const p = try Impl.create(allocator, options.callbacks);
        errdefer allocator.destroy(p);
        try check(c.ghostty_terminal_new(&p.ca, &p.terminal, options.cols, options.rows));
        errdefer c.ghostty_terminal_free(p.terminal);
        try scrollback.configure(p.terminal, options.scrollback_lines);
        try check(c.ghostty_terminal_set(
            p.terminal,
            c.GHOSTTY_TERMINAL_OPT_CONTINUATION_MAX_BYTES,
            &options.continuation_bytes,
        ));
        try core.disableKittyImages(p.terminal);
        // DECSCUSR cannot ask for a hollow block, so as the default shape it
        // marks a cursor the program never shaped (see `cursorShape`).
        const unshaped: c.GhosttyCursorStyle = c.GHOSTTY_CURSOR_STYLE_BLOCK_HOLLOW;
        try check(c.ghostty_terminal_set(
            p.terminal,
            c.GHOSTTY_TERMINAL_OPT_DEFAULT_CURSOR_STYLE,
            &unshaped,
        ));
        const graphemes: c.GhosttyTerminalModeConfig = .{
            .mode = c.GHOSTTY_MODE_GRAPHEME_CLUSTER,
            .value = grapheme_clustering_default,
        };
        try check(c.ghostty_terminal_set(
            p.terminal,
            c.GHOSTTY_TERMINAL_OPT_MODE_DEFAULT,
            &graphemes,
        ));
        try p.setReplies(options.replies);
        if (options.cell.width != 0 or options.cell.height != 0) {
            p.cell = options.cell;
            try check(c.ghostty_terminal_resize(
                p.terminal,
                options.cols,
                options.rows,
                options.cell.width,
                options.cell.height,
            ));
        }
        try hooks.install(p);
        try p.reanchor();
        return .{ .impl = p };
    }
    pub fn deinit(self: *Vt) void {
        const p = self.state();
        p.endHistory();
        c.ghostty_render_state_row_iterator_free(p.render_rows);
        c.ghostty_render_state_free(p.render);
        p.allocator.free(p.row_gen);
        p.allocator.free(p.row_ids);
        c.ghostty_tracked_grid_ref_free(p.anchor);
        c.ghostty_terminal_free(p.terminal);
        const allocator = p.allocator;
        allocator.destroy(p);
        self.* = undefined;
    }
    fn state(self: Vt) *Impl {
        return Impl.of(self.impl);
    }
    /// Current emulator state, including modes restored from snapshots.
    pub fn inputModes(self: Vt) Error!InputModes {
        return input_encode.modes(self.state().terminal, &self.state().ca);
    }
    /// Owns the returned bytes, including an empty slice for suppressed events.
    pub fn encodeKey(self: Vt, allocator: std.mem.Allocator, key: Input.Key) Error![]u8 {
        return input_encode.keyBytes(
            self.state().terminal,
            &self.state().ca,
            allocator,
            key,
        );
    }
    /// Mouse coordinates are zero-based pane cells. Pixel mode requires geometry.
    /// No client-local motion deduplication or button state is retained by Vt.
    pub fn encodeMouse(
        self: Vt,
        allocator: std.mem.Allocator,
        mouse: Input.Mouse,
        geometry: MouseGeometry,
    ) Error![]u8 {
        return input_encode.mouseBytes(
            self.state().terminal,
            &self.state().ca,
            allocator,
            mouse,
            geometry,
        );
    }

    /// Current OSC 0/2 title, borrowed until the next mutation of this Vt.
    /// Reading metadata never encodes a snapshot or walks terminal cells.
    pub fn title(self: Vt) Error![]const u8 {
        var value: c.GhosttyString = undefined;
        try check(c.ghostty_terminal_get(
            self.state().terminal,
            c.GHOSTTY_TERMINAL_DATA_TITLE,
            &value,
        ));
        return if (value.len == 0) "" else value.ptr[0..value.len];
    }

    /// Last working directory reported by OSC 7 (a raw file://host/path URI,
    /// percent-encoding kept), OSC 9;9 or OSC 1337 CurrentDir (usually a bare
    /// path), stored as the program sent it and not decoded. Callers must
    /// handle both forms. Borrowed until the next mutation of this Vt (feed,
    /// resize, reset), so copy it to keep it. Null when unset or cleared by an
    /// empty OSC 7.
    pub fn pwd(self: Vt) Error!?[]const u8 {
        var value: c.GhosttyString = undefined;
        try check(c.ghostty_terminal_get(
            self.state().terminal,
            c.GHOSTTY_TERMINAL_DATA_PWD,
            &value,
        ));
        return if (value.len == 0) null else value.ptr[0..value.len];
    }

    pub fn setQueryColors(self: Vt, colors: QueryColors) void {
        self.state().query_colors = colors;
    }
    pub fn setReplies(self: Vt, replies: Replies) Error!void {
        try self.state().setReplies(replies);
    }
    /// Sets one cell's pixel size without changing the grid. Programs see it
    /// in XTWINOPS size reports and mode 2048 reports.
    pub fn setCellSize(self: Vt, cell: CellSize) Error!void {
        const p = self.state();
        if (std.meta.eql(p.cell, cell)) return;
        p.cell = cell;
        const sz = self.size();
        try check(c.ghostty_terminal_resize(p.terminal, sz.cols, sz.rows, cell.width, cell.height));
    }
    pub fn cellSize(self: Vt) CellSize {
        return self.state().cell;
    }
    pub fn size(self: Vt) Size {
        return .{
            .cols = self.state().get(u16, c.GHOSTTY_TERMINAL_DATA_COLS),
            .rows = self.state().get(u16, c.GHOSTTY_TERMINAL_DATA_ROWS),
        };
    }
    /// The program's cursor shape. Folds row damage like `changes`, which
    /// it shares the terminal's dirty state with.
    pub fn cursorShape(self: Vt) Error!CursorShape {
        const p = self.state();
        try p.syncChanges();
        var style: c.GhosttyCursorStyle = c.GHOSTTY_CURSOR_STYLE_BLOCK_HOLLOW;
        try check(c.ghostty_render_state_get(
            p.render,
            c.GHOSTTY_RENDER_STATE_DATA_CURSOR_VISUAL_STYLE,
            &style,
        ));
        var blink = false;
        try check(c.ghostty_render_state_get(
            p.render,
            c.GHOSTTY_RENDER_STATE_DATA_CURSOR_BLINKING,
            &blink,
        ));
        return switch (style) {
            c.GHOSTTY_CURSOR_STYLE_BAR => .{ .kind = .bar, .blink = blink },
            c.GHOSTTY_CURSOR_STYLE_BLOCK => .{ .kind = .block, .blink = blink },
            c.GHOSTTY_CURSOR_STYLE_UNDERLINE => .{ .kind = .underline, .blink = blink },
            else => .{},
        };
    }
    /// Whether the program has synchronized output on (DEC mode 2026): it is
    /// partway through a frame, so a renderer should hold the pane's last
    /// drawn picture until the mode turns off.
    pub fn syncOutput(self: Vt) Error!bool {
        return self.modeOn(c.GHOSTTY_MODE_SYNCHRONIZED_OUTPUT);
    }
    /// Whether the program asked for focus reports (DEC mode 1004): the host
    /// should send it CSI I when the pane gains focus and CSI O when it
    /// loses it. A snapshot keeps the mode, so a restored pane still has it.
    pub fn focusReports(self: Vt) Error!bool {
        return self.modeOn(c.GHOSTTY_MODE_FOCUS_EVENT);
    }
    /// Whether the program asked for colour scheme reports (DEC mode 2031):
    /// the host should send it CSI ? 997 ; 1 n (dark) or CSI ? 997 ; 2 n
    /// (light) unasked when the scheme changes. A snapshot keeps the mode, so
    /// a restored pane still has it.
    pub fn colorSchemeReports(self: Vt) Error!bool {
        return self.modeOn(c.GHOSTTY_MODE_REPORT_COLOR_SCHEME);
    }
    fn modeOn(self: Vt, mode: c.GhosttyMode) Error!bool {
        var config: c.GhosttyTerminalModeConfig = .{ .mode = mode, .value = false };
        try check(c.ghostty_terminal_get(
            self.state().terminal,
            c.GHOSTTY_TERMINAL_DATA_MODE,
            &config,
        ));
        return config.value;
    }
    pub fn cursor(self: Vt) Cursor {
        const p = self.state();
        return .{
            .x = p.get(u16, c.GHOSTTY_TERMINAL_DATA_CURSOR_X),
            .y = p.get(u16, c.GHOSTTY_TERMINAL_DATA_CURSOR_Y),
            .visible = p.get(bool, c.GHOSTTY_TERMINAL_DATA_CURSOR_VISIBLE),
        };
    }
    pub fn rows(self: Vt) Rows {
        const p = self.state();
        const total = p.get(usize, c.GHOSTTY_TERMINAL_DATA_TOTAL_ROWS);
        return .{
            .epoch = p.epoch,
            .oldest = p.oldest,
            .end = p.oldest + total,
            .active = p.oldest + total - self.size().rows,
        };
    }
    /// Synchronous. Callback strings are borrowed only during the callback.
    /// No callback may reenter this Vt. All access to a Vt must be serialized.
    pub fn feed(self: Vt, bytes: []const u8) Error!void {
        const p = self.state();
        // Ghostty separates embedder defaults from program OSC overrides.
        // Install host defaults only during feed, then restore the render
        // defaults before any caller can read cells or encode a snapshot.
        const host_colors = !std.meta.eql(p.query_colors, Vt.QueryColors{});
        const original = if (host_colors) p.queryDefaults() else undefined;
        defer if (host_colors) p.restoreDefaults(original);
        if (host_colors) try p.applyQueryDefaults(original);
        // Printable ASCII and complete SGR sequences at ground cannot erase
        // history or switch screens. Bound each run to one row's width of
        // printable bytes (SGR moves no cursor): even a huge write cannot
        // scroll the tracked active-row anchor away before we observe it.
        // Controls, UTF-8 and other or unfinished escape sequences retain
        // bytewise observation.
        const cols = self.size().cols;
        var at: usize = 0;
        var line_start = false;
        var margin_mode: ?bool = null;
        while (at < bytes.len) {
            var end = at + 1;
            const byte = bytes[at];
            const text = p.since_ground == 0 and (isPrintable(byte) or sgrLen(bytes[at..]) != 0);
            var printed: usize = 0;
            if (text) {
                end = at;
                while (end < bytes.len) {
                    if (isPrintable(bytes[end])) {
                        if (printed == cols) break;
                        printed += 1;
                        end += 1;
                    } else {
                        const n = sgrLen(bytes[end..]);
                        if (n == 0) break;
                        end += n;
                    }
                }
            }
            var whole_line = false;
            if (text and end + 1 < bytes.len and bytes[end] == '\r' and bytes[end + 1] == '\n') {
                if (margin_mode == null) {
                    var mode: c.GhosttyTerminalModeConfig = .{
                        .mode = c.GHOSTTY_MODE_ENABLE_LEFT_AND_RIGHT_MARGIN,
                        .value = false,
                    };
                    try check(c.ghostty_terminal_get(
                        p.terminal,
                        c.GHOSTTY_TERMINAL_DATA_MODE,
                        &mode,
                    ));
                    margin_mode = mode.value;
                }
                // A line that cannot wrap, followed by CRLF, advances at
                // most one row. CR clears a pending wrap at the last column.
                // Horizontal margins use the conservative path instead.
                if (!margin_mode.? and (line_start or
                    (@as(usize, p.get(u16, c.GHOSTTY_TERMINAL_DATA_CURSOR_X)) + printed <= cols and
                        !p.get(bool, c.GHOSTTY_TERMINAL_DATA_CURSOR_PENDING_WRAP))))
                {
                    end += 2;
                    whole_line = true;
                }
            }
            // CRLF at ground advances at most one row, just like a bounded
            // printable run. Neither case can erase history or change screens.
            const line_break = p.since_ground == 0 and byte == '\r' and end < bytes.len and
                bytes[end] == '\n';
            if (line_break) end += 1;
            line_start = whole_line;
            const safe = text or line_break or
                (p.since_ground == 0 and (byte == '\r' or byte == '\n'));
            const chunk = bytes[at..end];
            at = end;
            const before = if (!safe) p.get(usize, c.GHOSTTY_TERMINAL_DATA_TOTAL_ROWS) else undefined;
            const active_screen = if (!safe)
                p.get(c.GhosttyTerminalScreen, c.GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN)
            else
                undefined;
            c.ghostty_terminal_vt_write(p.terminal, chunk.ptr, chunk.len);
            // Count raw bytes since the parser was last at ground, so a `vt`
            // replay can be labelled at a ground offset. Printable ASCII
            // from ground stays at ground without asking.
            if (safe) {} else if (p.get(bool, c.GHOSTTY_TERMINAL_DATA_VT_GROUND)) {
                p.since_ground = 0;
            } else p.since_ground += 1;
            var invalidated = false;
            if (!safe) {
                margin_mode = null;
                const after = p.get(usize, c.GHOSTTY_TERMINAL_DATA_TOTAL_ROWS);
                invalidated = p.reset_seen or
                    active_screen != p.get(c.GhosttyTerminalScreen, c.GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN) or
                    (after < before and byte == 'J');
            }
            var coord: c.GhosttyPointCoordinate = undefined;
            if (invalidated or
                c.ghostty_tracked_grid_ref_point(p.anchor, c.GHOSTTY_POINT_TAG_SCREEN, &coord) != c.GHOSTTY_SUCCESS or
                coord.y > p.anchor_abs - p.oldest)
            {
                p.newEpoch();
            } else {
                p.oldest = p.anchor_abs - coord.y;
            }
            try p.reanchor();
        }
    }
    fn isPrintable(byte: u8) bool {
        return byte >= 0x20 and byte < 0x7f;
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
    pub fn resize(self: Vt, cols: u16, height: u16) Error!void {
        if (cols == 0 or height == 0) return error.InvalidValue;
        const old = self.size();
        if (old.cols == cols and old.rows == height) return;
        const p = self.state();
        // The byte limit fits the old size: lift it so a reflow or a taller
        // active area cannot trim history the new limit keeps.
        try scrollback.lift(p.terminal);
        try check(c.ghostty_terminal_resize(
            p.terminal,
            cols,
            height,
            p.cell.width,
            p.cell.height,
        ));
        p.newEpoch();
        try scrollback.apply(p.terminal);
        try p.reanchor();
    }
    pub fn snapshot(self: Vt, allocator: std.mem.Allocator) Error!Snapshot {
        const p = self.state();
        return .{
            .bytes = try p.encode(allocator),
            .epoch = p.epoch,
            .oldest = p.oldest,
            .continuation_bytes = p.get(usize, c.GHOSTTY_TERMINAL_DATA_CONTINUATION_MAX_BYTES),
        };
    }
    /// Creates an independent terminal. Callback configuration is local, never restored.
    pub fn restore(allocator: std.mem.Allocator, snap: Snapshot, callbacks: Callbacks) Error!Vt {
        const p = try Impl.create(allocator, callbacks);
        errdefer allocator.destroy(p);
        p.epoch = snap.epoch;
        p.oldest = snap.oldest;
        var decoder: c.GhosttySnapshotDecoder = null;
        try check(c.ghostty_snapshot_decoder_new_buf(
            &p.ca,
            &decoder,
            snap.bytes.ptr,
            snap.bytes.len,
        ));
        defer c.ghostty_snapshot_decoder_free(decoder);
        if (snap.continuation_bytes == 0) return error.InvalidSnapshot;
        try core.setDecoderOptions(decoder, &snap.continuation_bytes);
        try check(c.ghostty_snapshot_decoder_decode(decoder, &p.terminal));
        errdefer c.ghostty_terminal_free(p.terminal);
        const total = p.get(usize, c.GHOSTTY_TERMINAL_DATA_TOTAL_ROWS);
        if (snap.epoch == 0 or snap.oldest > std.math.maxInt(u64) - total)
            return error.InvalidSnapshot;
        p.since_ground = if (p.get(bool, c.GHOSTTY_TERMINAL_DATA_VT_GROUND))
            0
        else
            core.continuationLen(p.terminal);
        try core.disableKittyImages(p.terminal);
        try p.restoreModeDefaults();
        // A snapshot from an older Vt may carry only the line limit.
        try scrollback.apply(p.terminal);
        try hooks.install(p);
        try p.reanchor();
        return .{ .impl = p };
    }
    /// True while a streamed snapshot's history is still being received.
    pub fn historyPending(self: Vt) bool {
        return self.state().history != null;
    }
    /// Stops receiving history (for example on `SCROLLBACK` with ABORTED,
    /// or a LAST chunk that ended early). Rows already applied stay.
    pub fn abandonHistory(self: Vt) void {
        self.state().endHistory();
    }
    /// The screen currently active: `alternate` while a full-screen program
    /// holds it (`?1049h`, `?1047h` or `?47h`). Its rows have no history.
    pub fn screen(self: Vt) Screen {
        return if (self.state().get(
            c.GhosttyTerminalScreen,
            c.GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN,
        ) == c.GHOSTTY_TERMINAL_SCREEN_ALTERNATE) .alternate else .primary;
    }
    /// Returns one cell with owned text. Free cell.text with allocator. The
    /// text is as `plainCodepoint` renders it: never a control character.
    pub fn readCell(
        self: Vt,
        allocator: std.mem.Allocator,
        epoch: u64,
        row: u64,
        col: u16,
    ) Error!Cell {
        var buf: CellBuffer = undefined;
        if (try self.readCellBuf(&buf, epoch, row, col)) |cell| {
            return .{
                .text = try allocator.dupe(u8, cell.text),
                .width = cell.width,
                .style = cell.style,
            };
        }
        // A grapheme too long for the buffer: size it exactly.
        const ref = try self.gridRef(epoch, row, col);
        var count: usize = 0;
        const result = c.ghostty_grid_ref_graphemes(&ref, null, 0, &count);
        if (result != c.GHOSTTY_OUT_OF_SPACE) try check(result);
        const cps = try allocator.alloc(u32, count);
        defer allocator.free(cps);
        try check(c.ghostty_grid_ref_graphemes(&ref, cps.ptr, count, &count));
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        for (cps) |cp| {
            var utf8: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(plain.plainCodepoint(cp), &utf8) catch unreachable;
            out.writer.writeAll(utf8[0..n]) catch return error.OutOfMemory;
        }
        const meta = try cellMeta(&ref);
        return .{
            .text = out.toOwnedSlice() catch return error.OutOfMemory,
            .width = meta.width,
            .style = meta.style,
        };
    }
    /// readCell without allocating: the text borrows `buf`. Null when the
    /// cell's grapheme does not fit `buf` (use readCell for that cell).
    pub fn readCellBuf(self: Vt, buf: *CellBuffer, epoch: u64, row: u64, col: u16) Error!?Cell {
        const ref = try self.gridRef(epoch, row, col);
        var cps: [16]u32 = undefined;
        var count: usize = 0;
        const result = c.ghostty_grid_ref_graphemes(&ref, &cps, cps.len, &count);
        if (result == c.GHOSTTY_OUT_OF_SPACE) return null;
        try check(result);
        const meta = try cellMeta(&ref);
        var len: usize = 0;
        for (cps[0..count]) |cp| {
            if (len + 4 > buf.len) return null;
            len += std.unicode.utf8Encode(plain.plainCodepoint(cp), buf[len..][0..4]) catch unreachable;
        }
        if (count == 0 and meta.width != 0) {
            buf[0] = ' ';
            len = 1;
        }
        return .{ .text = buf[0..len], .width = meta.width, .style = meta.style };
    }
    /// The OSC 8 hyperlink URI of a cell, borrowing `buf`. Empty when the
    /// cell has no link, the URI does not fit `buf`, or it holds a control
    /// character (it is written to the host inside an escape sequence).
    pub fn readLink(self: Vt, buf: *LinkBuffer, epoch: u64, row: u64, col: u16) Error![]const u8 {
        const ref = try self.gridRef(epoch, row, col);
        var len: usize = 0;
        const result = c.ghostty_grid_ref_hyperlink_uri(&ref, buf, buf.len, &len);
        if (result == c.GHOSTTY_OUT_OF_SPACE) return "";
        try check(result);
        const uri = buf[0..len];
        for (uri) |b| if (b < 0x20 or b == 0x7f) return "";
        return uri;
    }
    /// Whether absolute row `row` may hold OSC 8 links: libghostty's per-row
    /// flag, which can be set for a row with none. A row without it needs
    /// no `readLink`.
    pub fn rowHasLinks(self: Vt, epoch: u64, row: u64) Error!bool {
        const ref = try self.gridRef(epoch, row, 0);
        var raw: c.GhosttyRow = undefined;
        try check(c.ghostty_grid_ref_row(&ref, &raw));
        var value = false;
        try check(c.ghostty_row_get(raw, c.GHOSTTY_ROW_DATA_HYPERLINK, &value));
        return value;
    }
    /// The OSC 133 flag of absolute row `row`, scrollback included.
    /// `StaleRows` for another epoch or a row outside `rows()`.
    pub fn rowPrompt(self: Vt, epoch: u64, row: u64) Error!RowPrompt {
        const ref = try self.gridRef(epoch, row, 0);
        return core.refPrompt(&ref);
    }
    /// The nearest prompt start (`.start` row) strictly above `row`, or null.
    /// `row` may be any absolute row in `rows()`, or `rows().end` to search
    /// from the bottom.
    pub fn prevPromptRow(self: Vt, epoch: u64, row: u64) Error!?u64 {
        const b = self.rows();
        if (epoch != b.epoch or row < b.oldest or row > b.end) return error.StaleRows;
        var r = row;
        while (r > b.oldest) {
            r -= 1;
            if (try self.rowPrompt(epoch, r) == .start) return r;
        }
        return null;
    }
    /// The nearest prompt start strictly below `row`, or null. `row` may be
    /// any absolute row in `rows()`.
    pub fn nextPromptRow(self: Vt, epoch: u64, row: u64) Error!?u64 {
        const b = self.rows();
        if (epoch != b.epoch or row < b.oldest or row > b.end) return error.StaleRows;
        var r = row + 1;
        while (r < b.end) : (r += 1) {
            if (try self.rowPrompt(epoch, r) == .start) return r;
        }
        return null;
    }
    fn gridRef(self: Vt, epoch: u64, row: u64, col: u16) Error!c.GhosttyGridRef {
        const bounds = self.rows();
        if (epoch != bounds.epoch or row < bounds.oldest or row >= bounds.end) return error.StaleRows;
        if (col >= self.size().cols) return error.InvalidValue;
        var ref: c.GhosttyGridRef = std.mem.zeroes(c.GhosttyGridRef);
        // An ACTIVE point is found from the active area; a SCREEN point
        // walks retained history from its oldest page.
        const pt: c.GhosttyPoint = if (row >= bounds.active)
            .{
                .tag = c.GHOSTTY_POINT_TAG_ACTIVE,
                .value = .{ .coordinate = .{ .x = col, .y = @intCast(row - bounds.active) } },
            }
        else
            core.point(col, @intCast(row - bounds.oldest));
        try check(c.ghostty_terminal_grid_ref(self.state().terminal, pt, &ref));
        return ref;
    }
    /// Folds libghostty-vt's row damage into per-row generations, so any
    /// number of views can ask. Rows that moved (scrolling) count as
    /// changed. The first call creates the render state and reports every
    /// row. It consumes the terminal's dirty state: nothing else may, and
    /// VtView.draw, drawChanged and cursorShape always call it. On error the next call
    /// reports every row changed.
    pub fn changes(self: Vt) Error!Changes {
        const p = self.state();
        try p.syncChanges();
        return .{ .generation = p.generation, .rows = p.row_gen };
    }
};
fn cellMeta(ref: *const c.GhosttyGridRef) Error!struct { width: u8, style: Style } {
    var raw: c.GhosttyCell = undefined;
    try check(c.ghostty_grid_ref_cell(ref, &raw));
    var wide: c.GhosttyCellWide = 0;
    try check(c.ghostty_cell_get(raw, c.GHOSTTY_CELL_DATA_WIDE, &wide));
    var style: c.GhosttyStyle = undefined;
    try check(c.ghostty_grid_ref_style(ref, &style));
    const tail = wide == c.GHOSTTY_CELL_WIDE_SPACER_TAIL;
    return .{ .width = if (tail) 0 else if (wide == c.GHOSTTY_CELL_WIDE_WIDE) 2 else 1, .style = .{
        .fg = color(style.fg_color),
        .bg = try cellBg(raw) orelse color(style.bg_color),
        .ul = color(style.underline_color),
        .underline = @fromBackingInt(@intCast(@min(5, (style.flags >> 8) & 7))),
        .bold = style.flags & 1 != 0,
        .italic = style.flags & 2 != 0,
        .dim = style.flags & 4 != 0,
        .blink = style.flags & 8 != 0,
        .reverse = style.flags & 16 != 0,
        .invisible = style.flags & 32 != 0,
        .strikethrough = style.flags & 64 != 0,
    } };
}
/// A cell erased (EL, ECH, ED, ...) under a background-only SGR
/// holds no text and no style: libghostty-vt keeps the colour on the cell
/// itself, tagged by its content, and the style reads as default.
fn cellBg(raw: c.GhosttyCell) Error!?Color {
    var tag: c.GhosttyCellContentTag = c.GHOSTTY_CELL_CONTENT_CODEPOINT;
    try check(c.ghostty_cell_get(raw, c.GHOSTTY_CELL_DATA_CONTENT_TAG, &tag));
    switch (tag) {
        c.GHOSTTY_CELL_CONTENT_BG_COLOR_PALETTE => {
            var index: c.GhosttyColorPaletteIndex = 0;
            try check(c.ghostty_cell_get(raw, c.GHOSTTY_CELL_DATA_COLOR_PALETTE, &index));
            return .{ .index = index };
        },
        c.GHOSTTY_CELL_CONTENT_BG_COLOR_RGB => {
            var rgb: c.GhosttyColorRgb = undefined;
            try check(c.ghostty_cell_get(raw, c.GHOSTTY_CELL_DATA_COLOR_RGB, &rgb));
            return .{ .rgb = .{ rgb.r, rgb.g, rgb.b } };
        },
        else => return null,
    }
}
fn color(value: c.GhosttyStyleColor) Color {
    return switch (value.tag) {
        c.GHOSTTY_STYLE_COLOR_PALETTE => .{ .index = value.value.palette },
        c.GHOSTTY_STYLE_COLOR_RGB => .{
            .rgb = .{ value.value.rgb.r, value.value.rgb.g, value.value.rgb.b },
        },
        else => .default,
    };
}

test {
    _ = core;
    _ = hooks;
    _ = plain;
    _ = replay;
    _ = scrollback;
    _ = streamed;
    _ = format;
    _ = @import("tests.zig");
    _ = @import("streamed_tests.zig");
    _ = @import("plain_tests.zig");
    _ = @import("input_encode_tests.zig");
}
