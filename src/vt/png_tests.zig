//! Tests of the PNG decoder: every kind of image against libpng's pixels,
//! files that must be refused, and random damage.
const std = @import("std");
const png = @import("png.zig");
const testing = std.testing;

/// 11 by 9 pixels of noise in every colour type and depth, whole and
/// interlaced, using all five row filters. The interlaced ones have
/// transparency where the kind allows it, and the RGB ones split their data
/// over two chunks. Each comes with the CRC-32 of the RGBA that libpng 1.6
/// decodes it to.
const kinds = .{
    .{ "gray-1-interlaced", 0x42fd491f },
    .{ "gray-1", 0x0ba5bca8 },
    .{ "gray-16-interlaced", 0x05fdaabc },
    .{ "gray-16", 0xbef6662a },
    .{ "gray-2-interlaced", 0xe00145bd },
    .{ "gray-2", 0x9369933b },
    .{ "gray-4-interlaced", 0xfc105bcb },
    .{ "gray-4", 0x6d92a316 },
    .{ "gray-8-interlaced", 0x1ed19a26 },
    .{ "gray-8", 0x22e60cce },
    .{ "gray-alpha-16-interlaced", 0xc49122d5 },
    .{ "gray-alpha-16", 0xef506a5b },
    .{ "gray-alpha-8-interlaced", 0xaaeda513 },
    .{ "gray-alpha-8", 0xe6b8cdbd },
    .{ "indexed-1-interlaced", 0x86653024 },
    .{ "indexed-1", 0x685c557e },
    .{ "indexed-2-interlaced", 0x4a399a42 },
    .{ "indexed-2", 0x48ba49ba },
    .{ "indexed-4-interlaced", 0x4a7c8316 },
    .{ "indexed-4", 0xcc618846 },
    .{ "indexed-8-interlaced", 0xe2f346f8 },
    .{ "indexed-8", 0x07dc4aca },
    .{ "rgb-16-interlaced", 0xc456b5e2 },
    .{ "rgb-16", 0x9ccbb455 },
    .{ "rgb-8-interlaced", 0x4d6d8a90 },
    .{ "rgb-8", 0xc6e98401 },
    .{ "rgba-16-interlaced", 0x5e66e96a },
    .{ "rgba-16", 0x67f75f72 },
    .{ "rgba-8-interlaced", 0xbbb5739c },
    .{ "rgba-8", 0xd293e773 },
};

fn fixture(comptime name: []const u8) *const [@embedFile("testdata/png/" ++ name ++ ".png").len:0]u8 {
    return @embedFile("testdata/png/" ++ name ++ ".png");
}

/// Parse and decode; the pixels belong to the caller.
fn decode(bytes: []const u8, max_bytes: usize) ![]u8 {
    const image = try png.parse(bytes, max_bytes);
    const out = try testing.allocator.alloc(u8, image.pixelBytes());
    errdefer testing.allocator.free(out);
    try image.decode(testing.allocator, out);
    return out;
}

test "every colour type, depth and interlacing decodes to libpng's pixels" {
    inline for (kinds) |kind| {
        errdefer std.debug.print("kind: {s}\n", .{kind[0]});
        const pixels = try decode(fixture(kind[0]), 11 * 9 * 4);
        defer testing.allocator.free(pixels);
        try testing.expectEqual(11 * 9 * 4, pixels.len);
        try testing.expectEqual(@as(u32, kind[1]), std.hash.Crc32.hash(pixels));
    }
}

test "a file cut short anywhere is refused" {
    inline for (.{ "rgb-8", "indexed-4-interlaced" }) |name| {
        const whole = fixture(name);
        for (0..whole.len) |len| {
            try testing.expectError(error.InvalidPng, png.parse(whole[0..len], 1 << 20));
        }
    }
}

/// Builds a PNG chunk by chunk, with right checksums, to hold wrong things.
const Builder = struct {
    buf: [512]u8 = undefined,
    len: usize = 0,

    fn init(width: u32, height: u32, depth: u8, color: u8) Builder {
        var self: Builder = .{};
        @memcpy(self.buf[0..8], "\x89PNG\r\n\x1a\n");
        self.len = 8;
        var header: [13]u8 = @splat(0);
        std.mem.writeInt(u32, header[0..4], width, .big);
        std.mem.writeInt(u32, header[4..8], height, .big);
        header[8] = depth;
        header[9] = color;
        self.chunk("IHDR", &header);
        return self;
    }
    fn chunk(self: *Builder, kind: *const [4]u8, data: []const u8) void {
        const at = self.buf[self.len..];
        std.mem.writeInt(u32, at[0..4], @intCast(data.len), .big);
        @memcpy(at[4..8], kind);
        @memcpy(at[8..][0..data.len], data);
        const crc = std.hash.Crc32.hash(at[4..][0 .. 4 + data.len]);
        std.mem.writeInt(u32, at[8 + data.len ..][0..4], crc, .big);
        self.len += data.len + 12;
    }
    fn bytes(self: *const Builder) []const u8 {
        return self.buf[0..self.len];
    }
};

/// Two rows of one pixel, one byte each, no filter: zlib, one stored block.
const two_rows = "\x78\x01\x01\x04\x00\xfb\xff\x00\x01\x00\x00\x00\x07\x00\x02";

test "corrupt files are refused" {
    const Case = struct {
        name: []const u8,
        depth: u8 = 8,
        color: u8 = 0,
        chunks: []const struct { *const [4]u8, []const u8 },
    };
    const cases = [_]Case{
        .{ .name = "no data", .chunks = &.{.{ "IEND", "" }} },
        .{ .name = "no end", .chunks = &.{.{ "IDAT", two_rows }} },
        .{ .name = "colour type", .color = 5, .chunks = &.{
            .{ "IDAT", two_rows }, .{ "IEND", "" },
        } },
        .{ .name = "depth", .depth = 3, .chunks = &.{
            .{ "IDAT", two_rows }, .{ "IEND", "" },
        } },
        .{ .name = "depth for the colour type", .depth = 4, .color = 2, .chunks = &.{
            .{ "IDAT", two_rows }, .{ "IEND", "" },
        } },
        .{ .name = "no palette", .color = 3, .chunks = &.{
            .{ "IDAT", two_rows }, .{ "IEND", "" },
        } },
        .{ .name = "palette length", .color = 3, .chunks = &.{
            .{ "PLTE", "rgbr" }, .{ "IDAT", two_rows }, .{ "IEND", "" },
        } },
        .{ .name = "pixel outside the palette", .color = 3, .chunks = &.{
            .{ "PLTE", "rgb" }, .{ "IDAT", two_rows }, .{ "IEND", "" },
        } },
        .{ .name = "more alphas than colours", .color = 3, .chunks = &.{
            .{ "PLTE", "rgb" }, .{ "tRNS", "aa" }, .{ "IDAT", two_rows }, .{ "IEND", "" },
        } },
        .{ .name = "data in two places", .chunks = &.{
            .{ "IDAT", two_rows[0..5] }, .{ "teXt", "" },
            .{ "IDAT", two_rows[5..] },  .{ "IEND", "" },
        } },
        .{ .name = "unknown chunk that matters", .chunks = &.{
            .{ "WhAT", "" }, .{ "IDAT", two_rows }, .{ "IEND", "" },
        } },
        .{ .name = "unknown filter", .chunks = &.{
            .{ "IDAT", "\x78\x01\x01\x04\x00\xfb\xff\x05\x01\x00\x00" }, .{ "IEND", "" },
        } },
        .{ .name = "one row missing", .chunks = &.{
            .{ "IDAT", "\x78\x01\x01\x02\x00\xfd\xff\x00\x01" }, .{ "IEND", "" },
        } },
        .{ .name = "not zlib", .chunks = &.{
            .{ "IDAT", "not zlib at all" }, .{ "IEND", "" },
        } },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        var file: Builder = .init(1, 2, case.depth, case.color);
        for (case.chunks) |chunk| file.chunk(chunk[0], chunk[1]);
        try testing.expectError(error.InvalidPng, decode(file.bytes(), 1 << 20));
    }

    // The same rows in a whole file, so the cases fail for their own reason.
    var good: Builder = .init(1, 2, 8, 0);
    good.chunk("IDAT", two_rows);
    good.chunk("IEND", "");
    const pixels = try decode(good.bytes(), 8);
    defer testing.allocator.free(pixels);
    try testing.expectEqualSlices(u8, &.{ 1, 1, 1, 255, 0, 0, 0, 255 }, pixels);

    good.buf[good.len - 13] ^= 1; // the checksum of the data
    try testing.expectError(error.InvalidPng, png.parse(good.bytes(), 8));
}

test "a size over the limits, or that the data cannot fill, is refused by parse" {
    const Case = struct { u32, u32, usize, png.Error };
    const cases = [_]Case{
        .{ 0, 1, 1 << 30, error.InvalidPng },
        .{ 10_001, 1, 1 << 30, error.ImageTooLarge },
        .{ 1, 10_001, 1 << 30, error.ImageTooLarge },
        .{ 0xffff_ffff, 0xffff_ffff, std.math.maxInt(usize), error.ImageTooLarge },
        .{ 1, 2, 7, error.ImageTooLarge },
        // 15 bytes of data claim 100 million pixels.
        .{ 10_000, 10_000, 1 << 30, error.InvalidPng },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {d} by {d}\n", .{ case[0], case[1] });
        var file: Builder = .init(case[0], case[1], 8, 0);
        file.chunk("IDAT", two_rows);
        file.chunk("IEND", "");
        try testing.expectError(case[3], png.parse(file.bytes(), case[2]));
    }
}

/// Damage a few bytes, then usually repair the checksums, so that the damage
/// gets past them.
fn damage(random: std.Random, bytes: []u8) void {
    for (0..random.intRangeAtMost(usize, 1, 4)) |_| {
        const at = random.uintLessThan(usize, bytes.len);
        bytes[at] = switch (random.uintLessThan(u8, 3)) {
            0 => random.int(u8),
            1 => bytes[at] ^ (@as(u8, 1) << random.int(u3)),
            else => if (random.boolean()) 0 else 0xff,
        };
    }
    if (random.uintLessThan(u8, 8) == 0) return;
    var at: usize = 8;
    while (at + 12 <= bytes.len) {
        const len = std.mem.readInt(u32, bytes[at..][0..4], .big);
        if (len > bytes.len - at - 12) return;
        const crc = std.hash.Crc32.hash(bytes[at + 4 ..][0 .. 4 + len]);
        std.mem.writeInt(u32, bytes[at + 8 + len ..][0..4], crc, .big);
        at += len + 12;
    }
}

test "fuzz: damaged files decode or fail, within the limit" {
    const max_bytes = 256 * 1024;
    var prng: std.Random.DefaultPrng = .init(0x706e67);
    const random = prng.random();
    var decoded: usize = 0;
    var refused: usize = 0;
    inline for (kinds) |kind| {
        for (0..300) |_| {
            var bytes = fixture(kind[0]).*;
            damage(random, &bytes);
            const pixels = decode(&bytes, max_bytes) catch |err| {
                try testing.expect(err != error.OutOfMemory);
                refused += 1;
                continue;
            };
            defer testing.allocator.free(pixels);
            try testing.expect(pixels.len <= max_bytes);
            decoded += 1;
        }
    }
    // Both ends are reached: the damage is neither harmless nor always caught
    // by the first check.
    try testing.expect(decoded > 100 and refused > 100);
}
