//! A PNG decoder for images that programs send to a pane: every colour type,
//! bit depth and interlacing, to 8-bit RGBA. The bytes come from any program,
//! so `parse` checks the whole file and its claimed size without allocating,
//! and `decode` then writes into a buffer the caller sized from the result.
//!
//! It ignores what does not change the pixels sent: gamma, colour profiles,
//! background and text chunks, and the animation frames of an APNG. It knows
//! nothing of libghostty.
const std = @import("std");
const flate = std.compress.flate;

/// The longest side accepted, in pixels: libghostty's own limit for images.
pub const max_side = 10_000;

pub const Error = error{
    OutOfMemory,
    /// Not a PNG, truncated, or corrupt.
    InvalidPng,
    /// A side over `max_side`, or more pixels than the caller allows.
    ImageTooLarge,
};

const signature = "\x89PNG\r\n\x1a\n";
/// The length, type and checksum around a chunk's data.
const chunk_overhead = 12;
/// Deflate spends at least 2 bits on a match, and a match gives at most 258
/// bytes, so no data inflates to more than this many times its size.
const max_inflate_ratio = 1032;

const ColorType = enum(u8) {
    gray = 0,
    rgb = 2,
    indexed = 3,
    gray_alpha = 4,
    rgba = 6,

    fn samples(self: ColorType) u8 {
        return switch (self) {
            .gray, .indexed => 1,
            .gray_alpha => 2,
            .rgb => 3,
            .rgba => 4,
        };
    }

    fn allowsDepth(self: ColorType, depth: u8) bool {
        return switch (depth) {
            1, 2, 4 => self == .gray or self == .indexed,
            8 => true,
            16 => self != .indexed,
            else => false,
        };
    }
};

/// One of the reduced images an interlaced PNG is sent as: every `dx`th
/// pixel of every `dy`th row, from `x`, `y`.
const Pass = struct {
    x: u8,
    y: u8,
    dx: u8,
    dy: u8,

    fn width(self: Pass, image: *const Png) usize {
        return (@as(usize, image.width) + self.dx - 1 - self.x) / self.dx;
    }
    fn height(self: Pass, image: *const Png) usize {
        return (@as(usize, image.height) + self.dy - 1 - self.y) / self.dy;
    }
};
const whole = [_]Pass{.{ .x = 0, .y = 0, .dx = 1, .dy = 1 }};
const adam7 = [_]Pass{
    .{ .x = 0, .y = 0, .dx = 8, .dy = 8 },
    .{ .x = 4, .y = 0, .dx = 8, .dy = 8 },
    .{ .x = 0, .y = 4, .dx = 4, .dy = 8 },
    .{ .x = 2, .y = 0, .dx = 4, .dy = 4 },
    .{ .x = 0, .y = 2, .dx = 2, .dy = 4 },
    .{ .x = 1, .y = 0, .dx = 2, .dy = 2 },
    .{ .x = 0, .y = 1, .dx = 1, .dy = 2 },
};

/// A checked PNG, ready to decode. It borrows the bytes it was parsed from.
pub const Png = struct {
    width: u32,
    height: u32,
    depth: u8,
    color: ColorType,
    interlaced: bool,
    palette: [256][4]u8 = undefined,
    palette_len: usize = 0,
    /// The grey or RGB value that means transparent, in samples as stored.
    transparent: ?[3]u16 = null,
    /// From the first IDAT chunk on. The IDAT chunks follow each other.
    data: []const u8 = "",
    /// Compressed bytes in all IDAT chunks together.
    data_len: usize = 0,

    /// The size of the decoded image: 4 bytes a pixel.
    pub fn pixelBytes(self: *const Png) usize {
        return @as(usize, self.width) * self.height * 4;
    }

    /// Write the pixels to `out`, `pixelBytes()` long: 8-bit RGBA, row by row
    /// from the top left. On an error `out` holds a part of the image. `gpa`
    /// is for scratch memory: two rows, the inflate window and, when the file
    /// splits its data, a copy of the compressed bytes.
    pub fn decode(self: *const Png, gpa: std.mem.Allocator, out: []u8) Error!void {
        std.debug.assert(out.len == self.pixelBytes());

        const joined = try self.joinData(gpa);
        defer if (joined) |bytes| gpa.free(bytes);
        var input: std.Io.Reader = .fixed(joined orelse self.data[8..][0..self.data_len]);
        const window = try gpa.alloc(u8, flate.max_window_len);
        defer gpa.free(window);
        var inflate: flate.Decompress = .init(&input, .zlib, window);

        // Each row has one zero pixel in front of it, so the filters need no
        // case for the first pixel.
        const bpp = self.filterDistance();
        const row_len = bpp + self.rowBytes(self.width);
        const rows = try gpa.alloc(u8, 2 * row_len);
        defer gpa.free(rows);

        for (self.passes()) |pass| {
            const width = pass.width(self);
            // An empty pass has no rows in the data, not even filter bytes.
            if (width == 0) continue;
            const len = bpp + self.rowBytes(width);
            var row = rows[0..len];
            var above = rows[row_len..][0..len];
            @memset(rows, 0);

            for (0..pass.height(self)) |i| {
                const filter = inflate.reader.takeByte() catch return error.InvalidPng;
                inflate.reader.readSliceAll(row[bpp..]) catch return error.InvalidPng;
                try unfilter(filter, bpp, row, above);
                const y = pass.y + i * pass.dy;
                const start = (y * self.width + pass.x) * 4;
                try self.writeRow(row[bpp..], width, out[start..], @as(usize, pass.dx) * 4);
                std.mem.swap([]u8, &row, &above);
            }
        }
    }

    /// The IDAT chunks' data as one piece, or null when it already is.
    fn joinData(self: *const Png, gpa: std.mem.Allocator) Error!?[]u8 {
        const first = std.mem.readInt(u32, self.data[0..4], .big);
        if (first == self.data_len) return null;
        const joined = try gpa.alloc(u8, self.data_len);
        var len: usize = 0;
        var at: usize = 0;
        while (len < joined.len) {
            const n = std.mem.readInt(u32, self.data[at..][0..4], .big);
            @memcpy(joined[len..][0..n], self.data[at + 8 ..][0..n]);
            len += n;
            at += n + chunk_overhead;
        }
        return joined;
    }

    fn passes(self: *const Png) []const Pass {
        return if (self.interlaced) &adam7 else &whole;
    }

    fn rowBytes(self: *const Png, width: usize) usize {
        return (width * self.color.samples() * self.depth + 7) / 8;
    }

    /// Bytes between a byte and the one the filters call its left neighbour.
    fn filterDistance(self: *const Png) usize {
        return @max(1, @as(usize, self.color.samples()) * self.depth / 8);
    }

    /// The size of the inflated data: every row with its filter byte.
    fn inflatedBytes(self: *const Png) usize {
        var total: usize = 0;
        for (self.passes()) |pass| {
            const width = pass.width(self);
            if (width > 0) total += (1 + self.rowBytes(width)) * pass.height(self);
        }
        return total;
    }

    /// Write `width` pixels from `row`, `step` bytes apart.
    fn writeRow(self: *const Png, row: []const u8, width: usize, out: []u8, step: usize) Error!void {
        switch (self.depth) {
            inline 1, 2, 4, 8, 16 => |depth| switch (self.color) {
                .gray => for (0..width) |i| {
                    const v = sample(depth, row, i);
                    const alpha: u8 = if (self.isTransparent(.{ v, v, v })) 0 else 255;
                    const g = to8(depth, v);
                    out[i * step ..][0..4].* = .{ g, g, g, alpha };
                },
                .rgb => for (0..width) |i| {
                    const r = sample(depth, row, i * 3);
                    const g = sample(depth, row, i * 3 + 1);
                    const b = sample(depth, row, i * 3 + 2);
                    const alpha: u8 = if (self.isTransparent(.{ r, g, b })) 0 else 255;
                    out[i * step ..][0..4].* =
                        .{ to8(depth, r), to8(depth, g), to8(depth, b), alpha };
                },
                .indexed => for (0..width) |i| {
                    const v = sample(depth, row, i);
                    if (v >= self.palette_len) return error.InvalidPng;
                    out[i * step ..][0..4].* = self.palette[v];
                },
                .gray_alpha => for (0..width) |i| {
                    const g = to8(depth, sample(depth, row, i * 2));
                    const alpha = to8(depth, sample(depth, row, i * 2 + 1));
                    out[i * step ..][0..4].* = .{ g, g, g, alpha };
                },
                .rgba => for (0..width) |i| {
                    for (out[i * step ..][0..4], 0..) |*channel, n| {
                        channel.* = to8(depth, sample(depth, row, i * 4 + n));
                    }
                },
            },
            else => unreachable, // `parse` allows no other depth
        }
    }

    fn isTransparent(self: *const Png, pixel: [3]u16) bool {
        const key = self.transparent orelse return false;
        return key[0] == pixel[0] and key[1] == pixel[1] and key[2] == pixel[2];
    }
};

/// The `i`th sample of a row, as stored.
inline fn sample(comptime depth: u8, row: []const u8, i: usize) u16 {
    if (depth == 16) return std.mem.readInt(u16, row[i * 2 ..][0..2], .big);
    if (depth == 8) return row[i];
    const per_byte = 8 / depth;
    const shift: u3 = @intCast((per_byte - 1 - i % per_byte) * depth);
    return (row[i / per_byte] >> shift) & ((1 << depth) - 1);
}

/// A sample scaled from its depth's range to 0 to 255, rounded.
inline fn to8(comptime depth: u8, v: u16) u8 {
    if (depth == 16) return @intCast((@as(u32, v) * 255 + 32895) >> 16);
    return @intCast(v * (255 / ((1 << depth) - 1)));
}

/// Undo a row's filter in place. `row` and `above` start with the `bpp` zero
/// bytes in front of their first pixel.
fn unfilter(filter: u8, bpp: usize, row: []u8, above: []const u8) Error!void {
    switch (filter) {
        0 => {},
        1 => for (bpp..row.len) |i| {
            row[i] +%= row[i - bpp];
        },
        2 => for (row, above) |*x, up| {
            x.* +%= up;
        },
        3 => for (bpp..row.len) |i| {
            row[i] +%= @intCast((@as(u16, row[i - bpp]) + above[i]) / 2);
        },
        4 => for (bpp..row.len) |i| {
            row[i] +%= paeth(row[i - bpp], above[i], above[i - bpp]);
        },
        else => return error.InvalidPng,
    }
}

/// The neighbour closest to left + up - corner; a tie goes to the earlier one.
fn paeth(left: u8, up: u8, corner: u8) u8 {
    const estimate = @as(i16, left) + up - corner;
    const by_left = @abs(estimate - left);
    const by_up = @abs(estimate - up);
    const by_corner = @abs(estimate - corner);
    if (by_left <= by_up and by_left <= by_corner) return left;
    return if (by_up <= by_corner) up else corner;
}

/// Check a PNG file, to the end of its last chunk. Refuses an image whose
/// pixels would take more than `max_bytes`, or whose data is too short for
/// the size it claims. Allocates nothing.
pub fn parse(bytes: []const u8, max_bytes: usize) Error!Png {
    if (!std.mem.startsWith(u8, bytes, signature)) return error.InvalidPng;
    var chunks: Chunks = .{ .bytes = bytes, .at = signature.len };

    const first = try chunks.next();
    if (first.kind != .IHDR) return error.InvalidPng;
    var png = try parseHeader(first.data);
    if (png.width > max_side or png.height > max_side) return error.ImageTooLarge;
    if (png.pixelBytes() > max_bytes) return error.ImageTooLarge;

    var previous = first.kind;
    while (true) {
        const start = chunks.at;
        const chunk = try chunks.next();
        switch (chunk.kind) {
            .IHDR => return error.InvalidPng,
            .PLTE => {
                if (png.palette_len > 0 or png.data.len > 0) return error.InvalidPng;
                try parsePalette(&png, chunk.data);
            },
            .tRNS => {
                if (png.data.len > 0) return error.InvalidPng;
                try parseTransparency(&png, chunk.data);
            },
            .IDAT => {
                if (png.data.len == 0) {
                    png.data = bytes[start..];
                } else if (previous != .IDAT) return error.InvalidPng;
                png.data_len += chunk.data.len;
            },
            .IEND => break,
            .other => {},
        }
        previous = chunk.kind;
    }

    if (png.color == .indexed and png.palette_len == 0) return error.InvalidPng;
    if (png.inflatedBytes() > png.data_len *| max_inflate_ratio) return error.InvalidPng;
    return png;
}

const Chunk = struct {
    kind: Kind,
    data: []const u8,

    const Kind = enum { IHDR, PLTE, tRNS, IDAT, IEND, other };
};

const Chunks = struct {
    bytes: []const u8,
    at: usize,

    /// The next chunk, its length and checksum checked. Fails at the end of
    /// the bytes, because a whole file ends with IEND.
    fn next(self: *Chunks) Error!Chunk {
        const rest = self.bytes[self.at..];
        if (rest.len < chunk_overhead) return error.InvalidPng;
        const len = std.mem.readInt(u32, rest[0..4], .big);
        if (len > rest.len - chunk_overhead) return error.InvalidPng;
        self.at += len + chunk_overhead;

        const kind = std.meta.stringToEnum(Chunk.Kind, rest[4..8]) orelse .other;
        if (kind == .other) {
            // An upper case first letter: the image cannot be shown without it.
            if (std.ascii.isUpper(rest[4])) return error.InvalidPng;
        } else {
            const crc = std.mem.readInt(u32, rest[8 + len ..][0..4], .big);
            if (crc != std.hash.Crc32.hash(rest[4..][0 .. 4 + len])) return error.InvalidPng;
        }
        return .{ .kind = kind, .data = rest[8..][0..len] };
    }
};

fn parseHeader(data: []const u8) Error!Png {
    if (data.len != 13) return error.InvalidPng;
    const color = std.enums.fromInt(ColorType, data[9]) orelse return error.InvalidPng;
    const png: Png = .{
        .width = std.mem.readInt(u32, data[0..4], .big),
        .height = std.mem.readInt(u32, data[4..8], .big),
        .depth = data[8],
        .color = color,
        .interlaced = data[12] == 1,
    };
    if (png.width == 0 or png.height == 0) return error.InvalidPng;
    if (!color.allowsDepth(png.depth)) return error.InvalidPng;
    // The compression and filter methods have one value each.
    if (data[10] != 0 or data[11] != 0 or data[12] > 1) return error.InvalidPng;
    return png;
}

fn parsePalette(png: *Png, data: []const u8) Error!void {
    if (data.len == 0 or data.len % 3 != 0 or data.len > 256 * 3) return error.InvalidPng;
    png.palette_len = data.len / 3;
    for (png.palette[0..png.palette_len], 0..) |*entry, i| {
        entry.* = data[i * 3 ..][0..3].* ++ .{255};
    }
}

fn parseTransparency(png: *Png, data: []const u8) Error!void {
    switch (png.color) {
        .gray => {
            if (data.len != 2) return error.InvalidPng;
            png.transparent = @splat(std.mem.readInt(u16, data[0..2], .big));
        },
        .rgb => {
            if (data.len != 6) return error.InvalidPng;
            png.transparent = .{
                std.mem.readInt(u16, data[0..2], .big),
                std.mem.readInt(u16, data[2..4], .big),
                std.mem.readInt(u16, data[4..6], .big),
            };
        },
        .indexed => {
            // The palette comes first; entries beyond `data` stay opaque.
            if (data.len > png.palette_len) return error.InvalidPng;
            for (png.palette[0..data.len], data) |*entry, alpha| entry[3] = alpha;
        },
        // These have an alpha channel already.
        .gray_alpha, .rgba => {},
    }
}

test {
    _ = @import("png_tests.zig");
}
