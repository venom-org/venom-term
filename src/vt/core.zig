//! The state behind a Vt (`Impl`): the libghostty-vt terminal, row
//! addressing, change tracking and the host colours lent to queries, plus
//! the small libghostty helpers every part of the module shares. It holds no
//! public API: `root.zig` does. The C callbacks are in `hooks.zig`.
const std = @import("std");
const c = @import("ghostty_c");
const Vt = @import("root.zig").Vt;
const History = @import("streamed.zig").History;
const images = @import("images.zig");
const scrollback = @import("scrollback.zig");

pub const Error = error{
    OutOfMemory,
    InvalidValue,
    Unavailable,
    StaleRows,
    InvalidSnapshot,
    Backend,
};
pub fn check(r: c.GhosttyResult) Error!void {
    switch (r) {
        c.GHOSTTY_SUCCESS => {},
        c.GHOSTTY_OUT_OF_MEMORY => return error.OutOfMemory,
        c.GHOSTTY_INVALID_VALUE => return error.InvalidValue,
        c.GHOSTTY_NO_VALUE => return error.Unavailable,
        else => return error.Backend,
    }
}
/// A SCREEN point: `y` counts from the oldest retained row.
pub fn point(x: u16, y: u32) c.GhosttyPoint {
    return .{
        .tag = c.GHOSTTY_POINT_TAG_SCREEN,
        .value = .{ .coordinate = .{ .x = x, .y = y } },
    };
}
/// The Vt this thread is feeding, for the callbacks that libghostty calls
/// without saying for which terminal.
pub threadlocal var feeding: ?*Impl = null;

/// Change generations are unique across every Vt, so a view that last
/// drew a freed Vt never mistakes a new one at the same address for it.
var next_generation = std.atomic.Value(u64).init(0);

pub const Impl = struct {
    query_colors: Vt.QueryColors = .{},
    cell: Vt.CellSize = .{},
    xtversion_buf: [64]u8 = undefined,
    xtversion_len: u8 = 0,
    color_scheme: ?Vt.ColorScheme = null,
    allocator: std.mem.Allocator,
    ca: c.GhosttyAllocator = undefined,
    terminal: c.GhosttyTerminal = null,
    anchor: c.GhosttyTrackedGridRef = null,
    epoch: u64 = 1,
    oldest: u64 = 0,
    anchor_abs: u64 = 0,
    /// How many rows output may push the anchor into history before the
    /// anchor must be read again (`feed.zig` explains the bound).
    anchor_room: u64 = 1,
    reset_seen: bool = false,
    since_ground: usize = 0,
    /// The parser may be inside an OSC string: false only once a feed saw
    /// it at ground and no OSC start since. Unknown after a restore.
    maybe_osc: bool = true,
    history: ?*History = null,
    callbacks: Vt.Callbacks,
    // Set when a clipboard read returns unanswered: libghostty then answers
    // OSC 52 with an empty clipboard, which `writePty` drops.
    drop_clipboard_reply: bool = false,
    // Images (images.zig).
    image_bytes: u64 = 0,
    image_replies: bool = true,
    /// The largest byte buffer allocated during a feed, and whether one was
    /// refused since the last `abandonLoad`.
    max_image_alloc: usize = std.math.maxInt(usize),
    alloc_refused: bool = false,
    /// Byte buffers libghostty holds. Each stored image owns one, so this
    /// bounds their number, which libghostty does not tell.
    byte_buffers: usize = 0,
    /// Bytes of escape sequences written to each screen, primary and
    /// alternate, since `boundCount` last counted it.
    uncounted_bytes: [2]usize = @splat(0),
    // Row damage for Vt.changes, created on first use.
    render: c.GhosttyRenderState = null,
    render_rows: c.GhosttyRenderStateRowIterator = null,
    row_gen: []u64 = &.{},
    row_ids: []c.GhosttyRenderStateRowId = &.{},
    generation: u64 = 0,

    /// A new state with no terminal yet: the caller makes or decodes one.
    pub fn create(allocator: std.mem.Allocator, callbacks: Vt.Callbacks) Error!*Impl {
        images.installDecoder();
        const p = try allocator.create(Impl);
        p.* = .{ .allocator = allocator, .callbacks = callbacks };
        p.ca = .{ .ctx = p, .vtable = &allocator_vtable };
        return p;
    }
    pub fn of(impl: *anyopaque) *Impl {
        return @ptrCast(@alignCast(impl));
    }
    pub fn syncChanges(self: *Impl) Error!void {
        if (self.render == null) {
            try check(c.ghostty_render_state_new(&self.ca, &self.render));
            errdefer {
                c.ghostty_render_state_free(self.render);
                self.render = null;
            }
            try check(c.ghostty_render_state_row_iterator_new(&self.ca, &self.render_rows));
        }
        // The update consumes ghostty's dirty flags, so a failure from here
        // on forgets the rows: the next call reports every row changed.
        errdefer self.forgetRows();
        try check(c.ghostty_render_state_update(self.render, self.terminal));
        var dirty: c.GhosttyRenderStateDirty = c.GHOSTTY_RENDER_STATE_DIRTY_FALSE;
        try check(c.ghostty_render_state_get(
            self.render,
            c.GHOSTTY_RENDER_STATE_DATA_DIRTY,
            &dirty,
        ));
        var rows: u16 = 0;
        try check(c.ghostty_render_state_get(self.render, c.GHOSTTY_RENDER_STATE_DATA_ROWS, &rows));
        const resized = self.row_gen.len != rows;
        if (dirty == c.GHOSTTY_RENDER_STATE_DIRTY_FALSE and !resized) return;
        if (resized) {
            self.forgetRows();
            const gen = try self.allocator.alloc(u64, rows);
            errdefer self.allocator.free(gen);
            const ids = try self.allocator.alloc(c.GhosttyRenderStateRowId, rows);
            @memset(gen, 0);
            @memset(ids, std.mem.zeroes(c.GhosttyRenderStateRowId));
            self.row_gen = gen;
            self.row_ids = ids;
        }
        // Committed to self.generation only once every row is folded.
        const generation = next_generation.fetchAdd(1, .monotonic) + 1;
        const full = resized or dirty == c.GHOSTTY_RENDER_STATE_DIRTY_FULL;
        try check(c.ghostty_render_state_get(
            self.render,
            c.GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR,
            @ptrCast(&self.render_rows),
        ));
        var y: usize = 0;
        while (y < rows and c.ghostty_render_state_row_iterator_next(self.render_rows)) : (y += 1) {
            var row_dirty = false;
            try check(c.ghostty_render_state_row_get(
                self.render_rows,
                c.GHOSTTY_RENDER_STATE_ROW_DATA_DIRTY,
                &row_dirty,
            ));
            var id: c.GhosttyRenderStateRowId = undefined;
            try check(c.ghostty_render_state_row_get(
                self.render_rows,
                c.GHOSTTY_RENDER_STATE_ROW_DATA_ID,
                &id,
            ));
            // A row id seen at another position means the row moved.
            if (full or row_dirty or !std.meta.eql(id.bits, self.row_ids[y].bits)) self.row_gen[y] = generation;
            self.row_ids[y] = id;
        }
        for (self.row_gen[y..]) |*g| g.* = generation;
        try check(c.ghostty_render_state_clean(self.render));
        self.generation = generation;
    }
    /// Drops the per-row state; the next sync treats every row as changed.
    pub fn forgetRows(self: *Impl) void {
        self.allocator.free(self.row_gen);
        self.allocator.free(self.row_ids);
        self.row_gen = &.{};
        self.row_ids = &.{};
    }
    pub fn get(self: *Impl, comptime T: type, key: c.GhosttyTerminalData) T {
        return getData(T, self.terminal, key);
    }
    /// Encodes a complete ghostty snapshot into memory owned by `allocator`.
    pub fn encode(self: *Impl, allocator: std.mem.Allocator) Error![]u8 {
        var bytes: [*c]u8 = null;
        var len: usize = 0;
        try check(c.ghostty_snapshot_encode_alloc(self.terminal, &self.ca, &bytes, &len));
        defer c.ghostty_free(&self.ca, bytes, len);
        return allocator.dupe(u8, bytes[0..len]);
    }
    pub fn onAlternate(self: *Impl) bool {
        return self.get(
            c.GhosttyTerminalScreen,
            c.GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN,
        ) == c.GHOSTTY_TERMINAL_SCREEN_ALTERNATE;
    }
    pub fn endHistory(self: *Impl) void {
        const h = self.history orelse return;
        self.history = null;
        h.deinit(self.allocator);
    }
    pub fn newEpoch(self: *Impl) void {
        self.epoch += 1;
        self.oldest = 0;
        self.reset_seen = false;
    }
    pub fn reanchor(self: *Impl) Error!void {
        const y = self.get(usize, c.GHOSTTY_TERMINAL_DATA_TOTAL_ROWS) - self.get(
            u16,
            c.GHOSTTY_TERMINAL_DATA_ROWS,
        );
        // ACTIVE (0,0) is the same cell as SCREEN (0,total-rows), but
        // locating it starts at the active area rather than walking all
        // retained history pages on every anchor update.
        const pt: c.GhosttyPoint = .{
            .tag = c.GHOSTTY_POINT_TAG_ACTIVE,
            .value = .{ .coordinate = .{ .x = 0, .y = 0 } },
        };
        if (self.anchor == null)
            try check(c.ghostty_terminal_grid_ref_track(self.terminal, pt, &self.anchor))
        else
            try check(c.ghostty_tracked_grid_ref_set(self.anchor, self.terminal, pt));
        self.anchor_abs = self.oldest + y;
        self.anchor_room = self.anchorRoom();
    }
    /// How far the screen may scroll before libghostty can trim the
    /// anchor's page. It trims whole pages, oldest first, never the page
    /// holding the top of the active area, by one of two limits
    /// (`scrollback.zig` sets them):
    ///
    /// - The byte limit, when one is set (the line limit is then out of
    ///   reach): one page each time a new page would pass it. Before the
    ///   anchor's page goes, every page that still fits under the limit and
    ///   every page above the anchor's must be used up, so the screen may
    ///   start that many new pages but one (the last may be nearly full).
    ///   Pages hold at most a standard page's rows at this width, and new
    ///   ones at least half of that (styles and graphemes shrink a page,
    ///   never that far in practice); were one to hold fewer, the anchor
    ///   would be lost and the rows renumbered, never misnumbered.
    /// - Otherwise the line limit, while history holds more rows than it:
    ///   the anchor, `y` rows into its page, goes only once its page is the
    ///   oldest, so it survives `limit - y` rows. A page never holds more
    ///   rows than the smallest limit libghostty allows, so one row is
    ///   always safe.
    ///
    /// The alternate screen keeps no history: it scrolls in place and the
    /// anchor stays at its top.
    fn anchorRoom(self: *Impl) u64 {
        const unlimited = std.math.maxInt(u64);
        const screen = self.get(c.GhosttyTerminalScreen, c.GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN);
        if (screen == c.GHOSTTY_TERMINAL_SCREEN_ALTERNATE) return unlimited;
        var ref: c.GhosttyGridRef = std.mem.zeroes(c.GhosttyGridRef);
        if (c.ghostty_tracked_grid_ref_snapshot(self.anchor, &ref) != c.GHOSTTY_SUCCESS) return 1;
        var bytes: usize = 0;
        if (c.ghostty_terminal_get(
            self.terminal,
            c.GHOSTTY_TERMINAL_DATA_SCROLLBACK_MAX_BYTES,
            &bytes,
        ) != c.GHOSTTY_SUCCESS) {
            const lines = scrollback.configured(self.terminal) orelse return unlimited;
            return @max(1, lines -| ref.y);
        }
        const cols = self.get(u16, c.GHOSTTY_TERMINAL_DATA_COLS);
        const page = (scrollback.geometry(cols) catch null) orelse return 1;
        // Pages counted at no less than the mean size libghostty holds.
        const memory = scrollback.usage(self.terminal);
        const held = memory.primary_virtual_bytes;
        const size = @max(page.bytes, held / @max(1, memory.primary_pages), 1);
        const unused = (bytes -| held) / size;
        const history = self.get(usize, c.GHOSTTY_TERMINAL_DATA_SCROLLBACK_ROWS);
        const above = (history -| ref.y) / page.rows;
        return @max(1, ((unused + above) -| 1) * (page.rows / 2));
    }
    const color_options = [_]c.GhosttyTerminalOption{
        c.GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND,
        c.GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND,
        c.GHOSTTY_TERMINAL_OPT_COLOR_CURSOR,
    };
    const color_defaults = [_]c.GhosttyTerminalData{
        c.GHOSTTY_TERMINAL_DATA_COLOR_FOREGROUND_DEFAULT,
        c.GHOSTTY_TERMINAL_DATA_COLOR_BACKGROUND_DEFAULT,
        c.GHOSTTY_TERMINAL_DATA_COLOR_CURSOR_DEFAULT,
    };
    pub const Defaults = struct {
        colors: [3]?c.GhosttyColorRgb,
        /// The default palette, saved only when a query palette replaces it.
        palette: ?[256]c.GhosttyColorRgb,
    };
    pub fn queryDefaults(self: *Impl) Defaults {
        var out: Defaults = .{ .colors = @splat(null), .palette = null };
        for (color_defaults, 0..) |key, i| {
            var rgb: c.GhosttyColorRgb = undefined;
            if (c.ghostty_terminal_get(self.terminal, key, &rgb) == c.GHOSTTY_SUCCESS) out.colors[i] = rgb;
        }
        if (self.query_colors.palette != null) {
            var palette: [256]c.GhosttyColorRgb = undefined;
            if (c.ghostty_terminal_get(
                self.terminal,
                c.GHOSTTY_TERMINAL_DATA_COLOR_PALETTE_DEFAULT,
                &palette,
            ) == c.GHOSTTY_SUCCESS) out.palette = palette;
        }
        return out;
    }
    pub fn applyQueryDefaults(self: *Impl, saved: Defaults) Error!void {
        const colors = [_]?[3]u8{
            self.query_colors.fg,
            self.query_colors.bg,
            self.query_colors.cursor,
        };
        for (colors, color_options) |maybe_rgb, option| if (maybe_rgb) |rgb| {
            const value: c.GhosttyColorRgb = .{ .r = rgb[0], .g = rgb[1], .b = rgb[2] };
            try check(c.ghostty_terminal_set(self.terminal, option, &value));
        };
        // ANSI 0 to 15 from the query palette; 16 to 255 keep the default.
        if (self.query_colors.palette) |ansi| if (saved.palette) |base| {
            var palette = base;
            for (ansi, 0..) |rgb, i| palette[i] = .{ .r = rgb[0], .g = rgb[1], .b = rgb[2] };
            try check(c.ghostty_terminal_set(
                self.terminal,
                c.GHOSTTY_TERMINAL_OPT_COLOR_PALETTE,
                &palette,
            ));
        };
    }
    pub fn restoreDefaults(self: *Impl, saved: Defaults) void {
        for (saved.colors, color_options) |maybe_rgb, option| {
            if (maybe_rgb) |rgb| {
                _ = c.ghostty_terminal_set(self.terminal, option, &rgb);
            } else _ = c.ghostty_terminal_set(self.terminal, option, null);
        }
        if (saved.palette) |palette| _ = c.ghostty_terminal_set(
            self.terminal,
            c.GHOSTTY_TERMINAL_OPT_COLOR_PALETTE,
            &palette,
        );
    }

    /// Takes over the cell size a decoded snapshot carries: the program sized
    /// its images by it.
    pub fn adoptCellSize(self: *Impl) void {
        self.cell = .{
            .width = self.get(u32, c.GHOSTTY_TERMINAL_DATA_WIDTH_PX) /
                self.get(u16, c.GHOSTTY_TERMINAL_DATA_COLS),
            .height = self.get(u32, c.GHOSTTY_TERMINAL_DATA_HEIGHT_PX) /
                self.get(u16, c.GHOSTTY_TERMINAL_DATA_ROWS),
        };
    }
    pub fn setReplies(self: *Impl, replies: Vt.Replies) Error!void {
        if (replies.xtversion.len > self.xtversion_buf.len) return error.InvalidValue;
        const name: c.GhosttyString = .{
            .ptr = replies.terminfo_name.ptr,
            .len = replies.terminfo_name.len,
        };
        try check(c.ghostty_terminal_set(
            self.terminal,
            c.GHOSTTY_TERMINAL_OPT_TERMINFO_NAME,
            &name,
        ));
        @memcpy(self.xtversion_buf[0..replies.xtversion.len], replies.xtversion);
        self.xtversion_len = @intCast(replies.xtversion.len);
        self.color_scheme = replies.color_scheme;
    }
    /// A snapshot carries the current modes but not the values RIS restores,
    /// so set the reset default of mode 2027 again and keep the current value.
    pub fn restoreModeDefaults(self: *Impl) Error!void {
        var mode: c.GhosttyTerminalModeConfig = .{
            .mode = c.GHOSTTY_MODE_GRAPHEME_CLUSTER,
            .value = false,
        };
        try check(c.ghostty_terminal_get(self.terminal, c.GHOSTTY_TERMINAL_DATA_MODE, &mode));
        const current = mode.value;
        mode.value = Vt.grapheme_clustering_default;
        try check(c.ghostty_terminal_set(
            self.terminal,
            c.GHOSTTY_TERMINAL_OPT_MODE_DEFAULT,
            &mode,
        ));
        mode.value = current;
        try check(c.ghostty_terminal_set(self.terminal, c.GHOSTTY_TERMINAL_OPT_MODE, &mode));
    }
    /// A scratch copy of `snap`, this terminal's snapshot, switched back to
    /// the primary screen: a reader of the primary screen uses it while the
    /// alternate screen is active, and the live terminal does not change.
    /// The caller frees it.
    pub fn primaryCopy(self: *Impl, snap: []const u8) Error!c.GhosttyTerminal {
        var decoder: c.GhosttySnapshotDecoder = null;
        try check(c.ghostty_snapshot_decoder_new_buf(&self.ca, &decoder, snap.ptr, snap.len));
        defer c.ghostty_snapshot_decoder_free(decoder);
        // Its reader wants text.
        try setDecoderImageLimit(decoder, 0);
        var scratch: c.GhosttyTerminal = null;
        try check(c.ghostty_snapshot_decoder_decode(decoder, &scratch));
        errdefer c.ghostty_terminal_free(scratch);
        // CAN returns the parser to ground (any stray output lands on the
        // alternate screen, which is not read); the bytes are the wrapper's own.
        c.ghostty_terminal_vt_write(scratch, "\x18\x1b[?1049l", 9);
        if (getData(
            c.GhosttyTerminalScreen,
            scratch,
            c.GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN,
        ) != c.GHOSTTY_TERMINAL_SCREEN_PRIMARY) return error.Backend;
        return scratch;
    }
};
/// The options every snapshot decoder of a Vt gets: the continuation and
/// image limits, and continuation bytes and compressed history kept.
pub fn setDecoderOptions(
    decoder: c.GhosttySnapshotDecoder,
    continuation_bytes: *const usize,
    image_bytes: u64,
) Error!void {
    const enabled = true;
    try setDecoderImageLimit(decoder, image_bytes);
    try check(c.ghostty_snapshot_decoder_set(
        decoder,
        c.GHOSTTY_SNAPSHOT_DECODER_OPT_MAX_CONTINUATION_BYTES,
        continuation_bytes,
    ));
    try check(c.ghostty_snapshot_decoder_set(
        decoder,
        c.GHOSTTY_SNAPSHOT_DECODER_OPT_RETAIN_CONTINUATION,
        &enabled,
    ));
    try check(c.ghostty_snapshot_decoder_set(
        decoder,
        c.GHOSTTY_SNAPSHOT_DECODER_OPT_COMPRESS_HISTORY,
        &enabled,
    ));
}
fn setDecoderImageLimit(decoder: c.GhosttySnapshotDecoder, limit: u64) Error!void {
    try check(c.ghostty_snapshot_decoder_set(
        decoder,
        c.GHOSTTY_SNAPSHOT_DECODER_OPT_KITTY_IMAGE_STORAGE_LIMIT,
        &limit,
    ));
}
pub fn getData(comptime T: type, terminal: c.GhosttyTerminal, key: c.GhosttyTerminalData) T {
    var value: T = undefined;
    check(c.ghostty_terminal_get(terminal, key, &value)) catch unreachable;
    return value;
}
pub fn continuationLen(terminal: c.GhosttyTerminal) usize {
    var len: usize = 0;
    const r = c.ghostty_terminal_continuation_buf(terminal, null, 0, &len);
    return if (r == c.GHOSTTY_SUCCESS or r == c.GHOSTTY_OUT_OF_SPACE) len else 0;
}
pub fn refPrompt(ref: *const c.GhosttyGridRef) Error!Vt.RowPrompt {
    var raw: c.GhosttyRow = undefined;
    try check(c.ghostty_grid_ref_row(ref, &raw));
    var value: c.GhosttyRowSemanticPrompt = c.GHOSTTY_ROW_SEMANTIC_NONE;
    try check(c.ghostty_row_get(raw, c.GHOSTTY_ROW_DATA_SEMANTIC_PROMPT, &value));
    return switch (value) {
        c.GHOSTTY_ROW_SEMANTIC_PROMPT => .start,
        c.GHOSTTY_ROW_SEMANTIC_PROMPT_CONTINUATION => .continuation,
        else => .none,
    };
}
pub fn fromContext(ctx: ?*anyopaque) *Impl {
    return @ptrCast(@alignCast(ctx.?));
}
fn alloc(ctx: ?*anyopaque, len: usize, alignment: u8, ret: usize) callconv(.c) ?*anyopaque {
    const p = fromContext(ctx);
    // Pages and other structures are aligned: only byte buffers, which hold
    // what a program sent, are bounded.
    if (len > p.max_image_alloc and alignment == 0 and feeding == p) {
        p.alloc_refused = true;
        return null;
    }
    const memory = p.allocator.rawAlloc(len, @fromBackingInt(@intCast(alignment)), ret);
    if (memory != null and alignment == 0) p.byte_buffers += 1;
    return memory;
}
fn free(
    ctx: ?*anyopaque,
    memory: ?*anyopaque,
    len: usize,
    alignment: u8,
    ret: usize,
) callconv(.c) void {
    const p = fromContext(ctx);
    if (alignment == 0) p.byte_buffers -= 1;
    p.allocator.rawFree(
        @as([*]u8, @ptrCast(memory.?))[0..len],
        @fromBackingInt(@intCast(alignment)),
        ret,
    );
}
const allocator_vtable: c.GhosttyAllocatorVtable = .{
    .alloc = alloc,
    .resize = null,
    .remap = null,
    .free = free,
    .reserved = @splat(null),
};
