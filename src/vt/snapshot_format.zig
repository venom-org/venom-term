//! Record walker for the pinned libghostty-vt snapshot stream.
//!
//! This is the only place in the ecosystem that reads ghostty snapshot bytes.
//! It walks the fixed record headers and a few plain header fields; it never
//! decodes cells. Everything here is private to venom-term: products see only
//! chunk boundaries and row counts.
const std = @import("std");

/// Snapshot envelope version this build understands (`GHOSTSNP` + u16).
pub const version: u16 = 1;
pub const envelope_len = 10;
pub const header_len = 10;

pub const Tag = enum(u16) {
    terminal = 1,
    screen = 2,
    page = 3,
    history = 4,
    ready = 5,
    finish = 6,
    continuation = 7,
    kitty_image_storage = 8,
    kitty_image_payload = 9,
    kitty_image_page_placements = 10,
    _,
};

pub const Header = struct {
    tag: Tag,
    len: u32,
    /// Offset of the record header in the walked buffer.
    start: usize,
    pub fn payloadStart(self: Header) usize {
        return self.start + header_len;
    }
    pub fn end(self: Header) usize {
        return self.start + header_len + self.len;
    }
};

pub const Error = error{InvalidSnapshot};

/// The header at `at`, or null when fewer than `header_len` bytes remain.
pub fn headerAt(bytes: []const u8, at: usize) ?Header {
    if (bytes.len < at or bytes.len - at < header_len) return null;
    return .{
        .tag = @fromBackingInt(std.mem.readInt(u16, bytes[at..][0..2], .little)),
        .len = std.mem.readInt(u32, bytes[at + 2 ..][0..4], .little),
        .start = at,
    };
}

/// The complete record at `at`, or null when it has not fully arrived.
pub fn recordAt(bytes: []const u8, at: usize) ?Header {
    const h = headerAt(bytes, at) orelse return null;
    if (bytes.len - h.payloadStart() < h.len) return null;
    return h;
}

fn readU16(bytes: []const u8, h: Header, offset: usize) Error!u16 {
    if (h.len < offset + 2) return error.InvalidSnapshot;
    return std.mem.readInt(u16, bytes[h.payloadStart() + offset ..][0..2], .little);
}
fn readU32(bytes: []const u8, h: Header, offset: usize) Error!u32 {
    if (h.len < offset + 4) return error.InvalidSnapshot;
    return std.mem.readInt(u32, bytes[h.payloadStart() + offset ..][0..4], .little);
}

/// Tab stops and palette overrides from a TERMINAL record's variable part:
/// fixed header, tab stops, original palette, override mask, overrides.
pub const TerminalTables = struct {
    cols: u16,
    /// One bit per column, least significant bit first.
    tabstops: []const u8,
    /// One bit per palette index, least significant bit first.
    mask: *const [32]u8,
    /// RGB of each set mask bit, by increasing index.
    overrides: []const u8,

    pub fn overridden(self: TerminalTables, index: u8) bool {
        return self.mask[index / 8] >> @intCast(index % 8) & 1 != 0;
    }
    /// True when the stops are the ones a fresh terminal of this width has:
    /// every 8 columns, except the first and last column.
    pub fn defaultTabstops(self: TerminalTables) bool {
        for (0..self.cols) |col| {
            const set = self.tabstops[col / 8] >> @intCast(col % 8) & 1 != 0;
            if (set != (col > 0 and col % 8 == 0 and col + 1 < self.cols)) return false;
        }
        return true;
    }
};

pub fn terminalTables(bytes: []const u8, h: Header) Error!TerminalTables {
    const fixed_len = 103;
    const cols = try readU16(bytes, h, 0);
    const tab_len = (@as(usize, cols) + 7) / 8;
    const mask_at = fixed_len + tab_len + 256 * 3;
    if (h.len < mask_at + 32) return error.InvalidSnapshot;
    const payload = bytes[h.payloadStart()..h.end()];
    const mask = payload[mask_at..][0..32];
    var count: usize = 0;
    for (mask) |byte| count += @popCount(byte);
    if (payload.len - mask_at - 32 < count * 3) return error.InvalidSnapshot;
    return .{
        .cols = cols,
        .tabstops = payload[fixed_len..][0..tab_len],
        .mask = mask,
        .overrides = payload[mask_at + 32 ..][0 .. count * 3],
    };
}

/// Row count from a PAGE record's plain header (LE u16 at payload byte 2).
pub fn pageRows(bytes: []const u8, h: Header) Error!u16 {
    std.debug.assert(h.tag == .page);
    return readU16(bytes, h, 2);
}

pub fn checkEnvelope(bytes: []const u8) Error!void {
    if (bytes.len < envelope_len) return error.InvalidSnapshot;
    if (!std.mem.eql(u8, bytes[0..8], "GHOSTSNP")) return error.InvalidSnapshot;
    if (std.mem.readInt(u16, bytes[8..10], .little) != version) return error.InvalidSnapshot;
}

/// End offset of the READY record, or null if it has not arrived yet.
/// Fails if a complete prefix is malformed.
pub fn readyEnd(bytes: []const u8) Error!?usize {
    if (bytes.len < envelope_len) return null;
    try checkEnvelope(bytes);
    var at: usize = envelope_len;
    while (recordAt(bytes, at)) |h| : (at = h.end()) {
        switch (h.tag) {
            .ready => return h.end(),
            .finish, .history => return error.InvalidSnapshot,
            else => {},
        }
    }
    return null;
}

/// Facts about one complete encoded snapshot that the stream API needs.
pub const Layout = struct {
    /// Offset just past READY: the `SNAPSHOT` prefix is `bytes[0..prefix_end]`.
    prefix_end: usize,
    /// Offset of the first history record. Only pixels of images on screen
    /// come between READY and this.
    history_start: usize,
    /// Offset just past FINISH.
    end: usize,
    /// Screen key (0 primary, 1 alternate) of the active screen.
    active_key: u16,
    /// Rows of the active screen carried before READY (active area plus any
    /// resident history overlap in the first page).
    prefix_rows: u64,
    /// Rows of the active screen's history pages after READY.
    history_rows: u64,
    /// Image pixels come after `history_start`.
    later_images: bool,
    /// TERMINAL and active SCREEN records, for fields the `vt` replay needs.
    terminal: Header,
    active_screen: Header,
};

pub fn layout(bytes: []const u8) Error!Layout {
    try checkEnvelope(bytes);
    var at: usize = envelope_len;
    var active_key: ?u16 = null;
    var terminal: ?Header = null;
    var screen_key: ?u16 = null;
    var active_screen: ?Header = null;
    var pages_left: u32 = 0;
    var prefix_rows: u64 = 0;
    var history_rows: u64 = 0;
    var prefix_end: ?usize = null;
    var history_start: ?usize = null;
    var later_images = false;
    while (true) {
        const h = recordAt(bytes, at) orelse return error.InvalidSnapshot;
        at = h.end();
        switch (h.tag) {
            .terminal => {
                active_key = try readU16(bytes, h, 21);
                terminal = h;
            },
            .screen, .history => {
                if (pages_left != 0) return error.InvalidSnapshot;
                if ((h.tag == .screen) != (prefix_end == null)) return error.InvalidSnapshot;
                if (h.tag == .history and history_start == null) history_start = h.start;
                screen_key = try readU16(bytes, h, 0);
                pages_left = if (h.tag == .screen) try readU16(bytes, h, 2) else try readU32(bytes, h, 2);
                if (h.tag == .screen and screen_key == active_key) active_screen = h;
            },
            .page => {
                if (pages_left == 0) return error.InvalidSnapshot;
                pages_left -= 1;
                if (screen_key != null and screen_key == active_key) {
                    const n = try pageRows(bytes, h);
                    if (prefix_end == null) prefix_rows += n else history_rows += n;
                }
            },
            .ready => {
                if (prefix_end != null or pages_left != 0) return error.InvalidSnapshot;
                prefix_end = at;
            },
            .kitty_image_payload => if (history_start != null) {
                later_images = true;
            },
            .finish => break,
            else => {},
        }
    }
    return .{
        .prefix_end = prefix_end orelse return error.InvalidSnapshot,
        .history_start = history_start orelse return error.InvalidSnapshot,
        .end = at,
        .active_key = active_key orelse return error.InvalidSnapshot,
        .prefix_rows = prefix_rows,
        .history_rows = history_rows,
        .later_images = later_images,
        .terminal = terminal orelse return error.InvalidSnapshot,
        .active_screen = active_screen orelse return error.InvalidSnapshot,
    };
}

/// Adds the image of every placement in a storage or page placements record.
fn putPlacedImages(
    set: *ImageSet,
    allocator: std.mem.Allocator,
    bytes: []const u8,
    h: Header,
) (Error || std.mem.Allocator.Error)!void {
    var reader: std.Io.Reader = .fixed(bytes[h.payloadStart()..h.end()]);
    return readPlacedImages(set, allocator, &reader, h.tag) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.EndOfStream, error.ReadFailed, error.InvalidSnapshot => error.InvalidSnapshot,
    };
}

fn readPlacedImages(
    set: *ImageSet,
    allocator: std.mem.Allocator,
    r: *std.Io.Reader,
    tag: Tag,
) (Error || std.mem.Allocator.Error || std.Io.Reader.Error)!void {
    const screen = try r.takeInt(u16, .little);
    var count: u32 = undefined;
    if (tag == .kitty_image_storage) {
        // The next image and placement IDs.
        try r.discardAll(8);
        const images = try r.takeInt(u32, .little);
        count = try r.takeInt(u32, .little);
        // Whether a transmission is in progress; it comes last.
        try r.discardAll(1);
        for (0..images) |_| {
            // ID, number, width, height, format, flags, length.
            try r.discardAll(4 * 4 + 2 + 8);
            if (try r.takeByte() == 0) continue;
            // An animation: its state and four numbers, then its frames,
            // each a gap and a length.
            try r.discardAll(1 + 4 * 4);
            const frames = try r.takeInt(u32, .little);
            try r.discardAll64(@as(u64, frames) * 12);
        }
    } else count = try r.takeInt(u32, .little);
    const placement_key_len = 9;
    for (0..count) |_| {
        const id = try r.takeInt(u32, .little);
        try r.discardAll(placement_key_len - 4);
        try set.put(allocator, .{ .screen = screen, .id = id }, {});
        try r.discardAll(switch (try r.takeByte()) {
            // On a cell: page (known in a page's own record), row, column.
            0 => if (tag == .kitty_image_storage) 6 else 4,
            // Drawn by placeholder characters.
            1 => 0,
            // Beside another placement.
            2 => placement_key_len + 8,
            else => return error.InvalidSnapshot,
        });
        // Offsets, source rectangle, size and layer.
        try r.discardAll(9 * 4);
    }
}

const Image = struct { screen: u16, id: u32 };
const ImageSet = std.AutoHashMapUnmanaged(Image, void);

/// Whole records that follow each other: `bytes[start..end]`.
pub const Run = struct { start: usize, end: usize };

/// Splits the history part of a complete snapshot into record-aligned chunks.
pub const Chunker = struct {
    bytes: []const u8,
    at: usize,
    /// End of the run of records that `at` is in.
    end: usize,
    /// The runs to send after this one, when `limit` left records out.
    later: []const Run = &.{},
    history_start: usize,
    active_key: u16,
    screen_key: ?u16 = null,
    end_row: u64,
    done: bool = false,

    pub const Chunk = struct {
        bytes: []const u8,
        end_row: u64,
        rows: u32,
        last: bool,
        on_screen: bool,
    };

    /// Ends the history before the first page of the active screen that
    /// would make it more than `max_rows` rows, or that is larger than
    /// `max_page_bytes` with its placements. Pages of another screen are left
    /// out. Pixels stay, except those of images placed only on pages left
    /// out. Call it before `next`. The caller frees the result, which `next`
    /// uses.
    pub fn limit(
        self: *Chunker,
        allocator: std.mem.Allocator,
        max_rows: u64,
        max_page_bytes: usize,
    ) (Error || std.mem.Allocator.Error)![]const Run {
        std.debug.assert(self.later.len == 0 and !self.done);
        var sent: ImageSet = .empty;
        defer sent.deinit(allocator);
        var left_out: ImageSet = .empty;
        defer left_out.deinit(allocator);
        var runs: std.ArrayList(Run) = .empty;
        defer runs.deinit(allocator);
        var cut: ?usize = null;
        var rows: u64 = 0;
        var history: ?Header = null;
        var at: usize = envelope_len;
        while (at < self.end) {
            const h = recordAt(self.bytes, at) orelse return error.InvalidSnapshot;
            at = h.end();
            switch (h.tag) {
                .history => history = h,
                .page => if (history) |sequence| {
                    if (cut != null) continue;
                    rows += try pageRows(self.bytes, h);
                    const key = try readU16(self.bytes, sequence, 0);
                    if (key == self.active_key and rows <= max_rows and
                        self.pageEnd(h) - h.start <= max_page_bytes) continue;
                    // A sequence that would lose all its pages goes whole.
                    cut = if (sequence.end() == h.start) sequence.start else h.start;
                },
                .kitty_image_storage, .kitty_image_page_placements => try putPlacedImages(
                    if (cut == null) &sent else &left_out,
                    allocator,
                    self.bytes,
                    h,
                ),
                .kitty_image_payload => if (cut != null) {
                    const image: Image = .{
                        .screen = try readU16(self.bytes, h, 0),
                        .id = try readU32(self.bytes, h, 2),
                    };
                    if (left_out.contains(image) and !sent.contains(image)) continue;
                    if (runs.items.len > 0 and runs.items[runs.items.len - 1].end == h.start) {
                        runs.items[runs.items.len - 1].end = at;
                    } else try runs.append(allocator, .{ .start = h.start, .end = at });
                },
                else => {},
            }
        }
        const later = try runs.toOwnedSlice(allocator);
        if (cut) |end| self.end = end;
        self.later = later;
        return later;
    }

    /// End of a PAGE with its placements.
    fn pageEnd(self: *const Chunker, page: Header) usize {
        const following = recordAt(self.bytes, page.end()) orelse return page.end();
        return if (following.tag == .kitty_image_page_placements) following.end() else page.end();
    }

    /// Goes on at the next run, if there is one.
    fn nextRun(self: *Chunker) void {
        if (self.later.len == 0) return;
        self.at = self.later[0].start;
        self.end = self.later[0].end;
        self.later = self.later[1..];
    }

    /// The next chunk of at most `max_bytes` bytes, or of one record when a
    /// single record is larger. A PAGE stays together with its placements,
    /// and the pixels of images on screen never share a chunk with history.
    pub fn next(self: *Chunker, max_bytes: usize) Error!?Chunk {
        if (self.done) return null;
        // `limit` may have left nothing in the first run.
        if (self.at == self.end) self.nextRun();
        const start = self.at;
        var rows: u64 = 0;
        while (self.at < self.end) {
            const h = recordAt(self.bytes, self.at) orelse return error.InvalidSnapshot;
            const taken = self.at > start;
            const whole = if (h.tag == .page) self.pageEnd(h) else h.end();
            if (taken and h.tag != .kitty_image_page_placements and whole - start > max_bytes) break;
            if (taken and h.start == self.history_start) break;
            switch (h.tag) {
                .history => self.screen_key = try readU16(self.bytes, h, 0),
                .page => if (self.screen_key == self.active_key) {
                    rows += try pageRows(self.bytes, h);
                },
                else => {},
            }
            self.at = h.end();
        }
        const chunk = self.bytes[start..self.at];
        const on_screen = chunk.len > 0 and self.at <= self.history_start;
        if (self.at == self.end) {
            if (self.later.len > 0) self.nextRun() else self.done = true;
        }
        const end_row = self.end_row;
        if (rows > end_row or rows > std.math.maxInt(u32)) return error.InvalidSnapshot;
        self.end_row -= rows;
        return .{
            .bytes = chunk,
            .end_row = end_row,
            .rows = @intCast(rows),
            .last = self.done,
            .on_screen = on_screen,
        };
    }
};

/// Length of the next decoder step at `bytes[0..]` that can run without
/// starving the ghostty decoder, or null if more bytes are needed.
///
/// ghostty's `decoder_next` applies one PAGE (plus its placements) or one
/// image payload, or validates FINISH. After a PAGE it reads the following
/// record header to look for placements, so that header must already be
/// present; if it is a placements record, the whole record must be.
/// The returned length is where the decoder's next step starts.
pub fn nextStep(bytes: []const u8) ?usize {
    var at: usize = 0;
    while (recordAt(bytes, at)) |h| {
        switch (h.tag) {
            .page => {
                const following = headerAt(bytes, h.end()) orelse return null;
                if (following.tag != .kitty_image_page_placements) return h.end();
                const placements = recordAt(bytes, h.end()) orelse return null;
                return placements.end();
            },
            .kitty_image_payload, .finish => return h.end(),
            else => at = h.end(),
        }
    }
    return null;
}

/// Whether `bytes`, from the start of a decoder step, end with a whole PAGE
/// that `nextStep` holds back for the record after it.
pub fn holdsPage(bytes: []const u8) bool {
    var at: usize = 0;
    while (recordAt(bytes, at)) |h| : (at = h.end()) {
        if (h.tag == .page) return h.end() == bytes.len;
    }
    return false;
}

test "headers need complete bytes" {
    var buf: [header_len + 2]u8 = undefined;
    std.mem.writeInt(u16, buf[0..2], @backingInt(Tag.page), .little);
    std.mem.writeInt(u32, buf[2..6], 3, .little);
    try std.testing.expectEqual(@as(?Header, null), headerAt(buf[0..9], 0));
    try std.testing.expect(headerAt(&buf, 0) != null);
    try std.testing.expectEqual(@as(?Header, null), recordAt(&buf, 0));
    try std.testing.expectEqual(@as(?usize, null), try readyEnd("GHOST"));
    try std.testing.expectError(error.InvalidSnapshot, readyEnd("NOTGHOST\x01\x00"));
}
