//! Streamed snapshots in the `ghostty_format`: the sender splits one into a
//! prefix and history chunks (`streamSnapshot`), and the receiver decodes
//! the prefix into a live Vt (`Decoder`) and then feeds it the history
//! (`feedHistory`). The record walker both sides use is `snapshot_format.zig`.
const std = @import("std");
const c = @import("ghostty_c");
const core = @import("core.zig");
const format = @import("snapshot_format.zig");
const hooks = @import("hooks.zig");
const images = @import("images.zig");
const Vt = @import("root.zig").Vt;
const Impl = core.Impl;
const Error = core.Error;
const check = core.check;

/// Pane-stream `READY` row metadata for a streamed snapshot.
pub const Ready = struct {
    /// Row-address epoch of `oldest`, `top` and `active`.
    epoch: u64,
    /// Absolute row of the oldest retained row of the active screen.
    oldest: u64,
    /// Absolute row of the first row carried by the prefix. History rows
    /// `[oldest, top)` follow as history chunks.
    top: u64,
    /// Absolute row of the active area's first row.
    active: u64,
    cols: u16,
    rows: u16,
};

/// One record-aligned piece of history, newest first. `bytes` borrows the
/// SnapshotStream. It covers absolute rows `[end_row - rows, end_row)`.
pub const HistoryChunk = struct {
    bytes: []const u8,
    end_row: u64,
    rows: u32,
    /// The snapshot ends with this chunk.
    last: bool,
    /// Only pixels of images on screen, which come before all history. Send
    /// them even to a client that wants no history.
    on_screen: bool = false,
};

/// A snapshot split for pane streaming. Owns its bytes; immutable
/// once taken, so the Vt may keep changing while it is sent.
pub const SnapshotStream = struct {
    /// Opaque `ghostty_format` bytes up to and including READY: the
    /// payload of the `SNAPSHOT` frames (split them however you like).
    prefix: []const u8,
    ready: Ready,
    /// Pixels of images that are not on screen follow, with the history or
    /// after it: more than rows is lost when the history is cut short.
    later_images: bool,
    // Private.
    bytes: []u8,
    chunker: format.Chunker,
    /// What `limitHistory` left to send after the rows.
    runs: []const format.Run = &.{},

    /// Limits what `nextHistory` returns to about `max_rows` rows, in whole
    /// pages, for a client that wants less than all of it. The history also
    /// ends before a page of more than `max_page_bytes` bytes, which a sender
    /// may have no room for. The primary screen's history is left out while
    /// the alternate screen is active.
    ///
    /// Images are no part of the limit. The pixels of those on any row that is
    /// sent still come, and of those on no row, which a program may place
    /// later. Only images that are nowhere but on rows left out are left out.
    ///
    /// Call it at most once, before `nextHistory`, with the allocator that
    /// `deinit` gets.
    pub fn limitHistory(
        self: *SnapshotStream,
        allocator: std.mem.Allocator,
        max_rows: u64,
        max_page_bytes: usize,
    ) Error!void {
        self.runs = try self.chunker.limit(allocator, max_rows, max_page_bytes);
    }

    /// The next history chunk of at most `max_bytes` bytes (a single
    /// record larger than that is returned alone), or null when done.
    /// Every stream ends with a chunk whose `last` is true; it may have
    /// zero rows, and no bytes after `limitHistory`.
    pub fn nextHistory(self: *SnapshotStream, max_bytes: usize) Error!?HistoryChunk {
        const chunk = (try self.chunker.next(max_bytes)) orelse return null;
        return .{
            .bytes = chunk.bytes,
            .end_row = chunk.end_row,
            .rows = chunk.rows,
            .last = chunk.last,
            .on_screen = chunk.on_screen,
        };
    }
    pub fn deinit(self: *SnapshotStream, allocator: std.mem.Allocator) void {
        allocator.free(self.runs);
        allocator.free(self.bytes);
        self.* = undefined;
    }
};
pub const DecoderOptions = struct {
    continuation_bytes: usize = 1024 * 1024,
    /// `Vt.Options.image_bytes` of the new Vt. The snapshot does not carry
    /// the sender's; images that do not fit are left out, oldest first.
    image_bytes: u64 = 0,
    /// Local callbacks for the Vt. Emulating clients leave `write_pty`
    /// unset: only the daemon's Vt answers terminal queries.
    callbacks: Vt.Callbacks = .{},
};
/// Incremental receiver of a streamed `ghostty_format` snapshot.
/// Feed the `SNAPSHOT` prefix bytes, then call `ready()` with the
/// `READY` metadata to get a live Vt. History chunks then go to
/// `Vt.feedHistory()`.
pub const Decoder = struct {
    impl: *anyopaque,
    pub fn init(allocator: std.mem.Allocator, options: DecoderOptions) Error!Decoder {
        if (options.continuation_bytes == 0) return error.InvalidValue;
        const p = try Impl.create(allocator, options.callbacks);
        errdefer allocator.destroy(p);
        p.image_bytes = options.image_bytes;
        const h = try allocator.create(History);
        h.* = .{ .vt = p, .continuation_bytes = options.continuation_bytes };
        return .{ .impl = h };
    }
    fn history(self: Decoder) *History {
        return @ptrCast(@alignCast(self.impl));
    }
    /// Frees a decoder that has not produced a Vt.
    pub fn deinit(self: *Decoder) void {
        const h = self.history();
        const allocator = h.vt.allocator;
        allocator.destroy(h.vt);
        h.deinit(allocator);
        self.* = undefined;
    }
    /// Appends `SNAPSHOT` chunk bytes; chunk boundaries do not matter.
    pub fn feedPrefix(self: Decoder, bytes: []const u8) Error!void {
        const h = self.history();
        try h.buf.appendSlice(h.vt.allocator, bytes);
    }
    /// Decodes the prefix and returns the live Vt, positioned at `meta`'s
    /// row addresses. Consumes the decoder on success: do not deinit it.
    /// On failure the decoder stays owned by the caller.
    pub fn ready(self: *Decoder, meta: Ready) Error!Vt {
        const h = self.history();
        const p = h.vt;
        const end = (try format.readyEnd(h.buf.items)) orelse return error.InvalidSnapshot;
        if (end != h.buf.items.len or meta.epoch == 0 or meta.top > meta.active or
            meta.oldest > meta.top) return error.InvalidSnapshot;
        const reader: c.GhosttyReader = .{ .read = History.read, .userdata = h };
        try check(c.ghostty_snapshot_decoder_new(&p.ca, &h.decoder, reader));
        try core.setDecoderOptions(h.decoder, &h.continuation_bytes, p.image_bytes);
        check(c.ghostty_snapshot_decoder_ready(h.decoder, &p.terminal)) catch |err| {
            c.ghostty_snapshot_decoder_free(h.decoder);
            h.decoder = null;
            h.read_pos = 0;
            return err;
        };
        errdefer {
            c.ghostty_snapshot_decoder_free(h.decoder);
            h.decoder = null;
            h.read_pos = 0;
            c.ghostty_terminal_free(p.terminal);
            p.terminal = null;
        }
        const vt: Vt = .{ .impl = p };
        const total = p.get(usize, c.GHOSTTY_TERMINAL_DATA_TOTAL_ROWS);
        const sz = vt.size();
        if (h.read_pos != end or sz.cols != meta.cols or sz.rows != meta.rows or
            meta.active + sz.rows - meta.top != total) return error.InvalidSnapshot;
        p.epoch = meta.epoch;
        p.oldest = meta.top;
        p.since_ground = if (p.get(bool, c.GHOSTTY_TERMINAL_DATA_VT_GROUND))
            0
        else
            core.continuationLen(p.terminal);
        try images.setLimit(p, p.image_bytes);
        try images.refuseFiles(p);
        p.adoptCellSize();
        try p.restoreModeDefaults();
        try hooks.install(p);
        try p.reanchor();
        h.epoch = meta.epoch;
        h.step_pos = end;
        h.compact(0);
        p.history = h;
        self.* = undefined;
        return vt;
    }
};

/// Takes a `ghostty_format` snapshot split for streaming:
/// the prefix through READY, its row metadata, and history chunks with
/// absolute row labels. Call it between feeds; the result is independent
/// of later changes to this Vt. `Unavailable`: the Vt is inside an escape
/// sequence longer than `Vt.Options.continuation_bytes`; after its end there
/// is a snapshot again.
pub fn streamSnapshot(vt: Vt, allocator: std.mem.Allocator) Error!SnapshotStream {
    const p = Impl.of(vt.impl);
    const bytes = p.encode(allocator) catch |err| {
        const kept = p.get(usize, c.GHOSTTY_TERMINAL_DATA_CONTINUATION_MAX_BYTES);
        return if (err == error.InvalidValue and p.since_ground > kept) error.Unavailable else err;
    };
    errdefer allocator.free(bytes);
    const lay = try format.layout(bytes);
    const r = vt.rows();
    const sz = vt.size();
    // The pages of the active screen must account for exactly the rows
    // the Vt addresses; anything else means the pinned format drifted.
    if (lay.prefix_rows > r.end - r.oldest or lay.prefix_rows < sz.rows or
        lay.prefix_rows + lay.history_rows != r.end - r.oldest) return error.Backend;
    const top = r.end - lay.prefix_rows;
    return .{
        .prefix = bytes[0..lay.prefix_end],
        .ready = .{
            .epoch = r.epoch,
            .oldest = r.oldest,
            .top = top,
            .active = r.active,
            .cols = sz.cols,
            .rows = sz.rows,
        },
        .later_images = lay.later_images,
        .bytes = bytes,
        .chunker = .{
            .bytes = bytes,
            .at = lay.prefix_end,
            .end = lay.end,
            .history_start = lay.history_start,
            .active_key = lay.active_key,
            .end_row = top,
        },
    };
}

/// Applies one history chunk of the snapshot this Vt was decoded from
/// (`Decoder.ready`). Returns the rows of the active screen added to its
/// top; `rows().oldest` moves down by that amount. A page whose record
/// ends a chunk is applied once the next chunk (or FINISH) arrives,
/// because ghostty must see the following record header first; after the
/// `last` chunk every row is applied, unless the sender stopped early: call
/// `finishHistory` then. Call between `feed()`/`resize()`.
/// After an epoch change (resize, clear, reset, screen switch) the rest
/// of the history no longer fits: returns `StaleRows` and stops.
pub fn feedHistory(vt: Vt, bytes: []const u8) Error!u64 {
    const p = Impl.of(vt.impl);
    const h = p.history orelse return error.InvalidValue;
    errdefer p.endHistory();
    if (h.epoch != p.epoch) return error.StaleRows;
    try h.buf.appendSlice(p.allocator, bytes);
    var applied: u64 = 0;
    while (format.nextStep(h.buf.items[h.step_pos..])) |n| {
        applied += (try step(p, h)) orelse {
            p.endHistory();
            return applied;
        };
        h.step_pos += n;
    }
    h.compact(@min(h.step_pos, h.read_pos));
    return applied;
}

/// Ends the history after the sender's last chunk, also when it stopped before
/// the snapshot's end: applies the page that `feedHistory` still holds back,
/// and returns its rows. After an epoch change that page no longer fits.
pub fn finishHistory(vt: Vt) Error!u64 {
    const p = Impl.of(vt.impl);
    const h = p.history orelse return 0;
    defer p.endHistory();
    if (h.epoch != p.epoch or !format.holdsPage(h.buf.items[h.step_pos..])) return 0;
    // ghostty applies the page before it finds that nothing follows, and
    // says so only on the step after this one.
    return (try step(p, h)) orelse 0;
}

/// Runs one decoder step and returns the rows it added to the active screen,
/// or null after FINISH.
fn step(p: *Impl, h: *History) Error!?u64 {
    const before = p.get(usize, c.GHOSTTY_TERMINAL_DATA_TOTAL_ROWS);
    const result = c.ghostty_snapshot_decoder_next(h.decoder);
    if (result == c.GHOSTTY_NO_VALUE) return null;
    try check(result);
    const added = p.get(usize, c.GHOSTTY_TERMINAL_DATA_TOTAL_ROWS) - before;
    if (added > p.oldest) return error.InvalidSnapshot;
    p.oldest -= added;
    return added;
}

/// Receive state of a streamed snapshot, from the first prefix byte until
/// FINISH, an error, or abandonment.
pub const History = struct {
    vt: *Impl,
    continuation_bytes: usize,
    decoder: c.GhosttySnapshotDecoder = null,
    /// Received bytes not yet dropped. ghostty reads from `read_pos`.
    buf: std.ArrayList(u8) = .empty,
    read_pos: usize = 0,
    /// Start of the record at which the decoder's next step begins.
    step_pos: usize = 0,
    epoch: u64 = 0,
    pub fn deinit(self: *History, allocator: std.mem.Allocator) void {
        if (self.decoder != null) c.ghostty_snapshot_decoder_free(self.decoder);
        self.buf.deinit(allocator);
        allocator.destroy(self);
    }
    fn compact(self: *History, upto: usize) void {
        // A large record arrives in many pieces: don't copy it for each.
        if (upto == 0) return;
        const keep = self.buf.items[upto..];
        std.mem.copyForwards(u8, self.buf.items[0..keep.len], keep);
        self.buf.items.len = keep.len;
        self.read_pos -= upto;
        self.step_pos -= upto;
    }
    fn read(ctx: ?*anyopaque, buffer: [*c]u8, capacity: usize, out: [*c]usize) callconv(.c) bool {
        const self: *History = @ptrCast(@alignCast(ctx.?));
        const n = @min(capacity, self.buf.items.len - self.read_pos);
        @memcpy(buffer[0..n], self.buf.items[self.read_pos..][0..n]);
        self.read_pos += n;
        out.* = n;
        return true;
    }
};
