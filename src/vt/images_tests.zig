//! Tests of images in a Vt: limits, refused media, replies, placements in
//! the live view and in history, and images carried by snapshots.
const std = @import("std");
const core = @import("core.zig");
const Vt = @import("root.zig").Vt;
const Replies = @import("testing.zig").Replies;
const testing = std.testing;
const a = testing.allocator;

const cell: Vt.CellSize = .{ .width = 10, .height = 20 };
const query = "\x1b_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\";
const query_ok = "\x1b_Gi=31;OK\x1b\\";

fn init(options: struct {
    rows: u16 = 6,
    scrollback_lines: usize = 1000,
    image_bytes: u64 = 1 << 20,
    replies: ?*Replies = null,
}) !Vt {
    return Vt.init(a, .{
        .cols = 40,
        .rows = options.rows,
        .scrollback_lines = options.scrollback_lines,
        .cell = cell,
        .image_bytes = options.image_bytes,
        .callbacks = if (options.replies) |r|
            .{ .context = r, .write_pty = Replies.cb }
        else
            .{},
    });
}

/// Feed one image of `width` by `height` RGB pixels, all bytes `value`.
/// `control` holds more keys, each with a comma after it.
fn send(vt: Vt, control: []const u8, width: usize, height: usize, value: u8) !void {
    const pixels = try a.alloc(u8, width * height * 3);
    defer a.free(pixels);
    @memset(pixels, value);
    try sendBytes(vt, control, width, height, pixels);
}

fn sendBytes(vt: Vt, control: []const u8, width: usize, height: usize, payload: []const u8) !void {
    const encoder = std.base64.standard.Encoder;
    const text = try a.alloc(u8, encoder.calcSize(payload.len));
    defer a.free(text);
    const command = try std.fmt.allocPrint(a, "\x1b_G{s}s={d},v={d};{s}\x1b\\", .{
        control,
        width,
        height,
        encoder.encode(text, payload),
    });
    defer a.free(command);
    try vt.feed(command);
}

fn live(vt: Vt) ![]Vt.ImagePlacement {
    const r = vt.rows();
    return vt.imagePlacements(a, r.epoch, r.active);
}

fn expectPixels(vt: Vt, id: u32, value: u8, len: usize) !void {
    const image = (try vt.image(id)) orelse return error.NoImage;
    try testing.expectEqual(len, image.pixels.len);
    try testing.expect(std.mem.allEqual(u8, image.pixels, value));
}

test "with an image limit the query is answered, on both screens, after RIS and restore" {
    var r: Replies = .{};
    defer r.deinit();
    var vt = try init(.{ .replies = &r });
    defer vt.deinit();
    try testing.expectEqualStrings(query_ok, try r.take(vt, query));
    try vt.feed("\x1bc\x1b[?1049h");
    try testing.expectEqualStrings(query_ok, try r.take(vt, query));
    const snap = try vt.snapshot(a);
    defer snap.deinit(a);
    var restored = try Vt.restore(a, snap, .{ .context = &r, .write_pty = Replies.cb });
    defer restored.deinit();
    try testing.expectEqualStrings(query_ok, try r.take(restored, query));
}

test "graphics replies can be held back while images are stored" {
    var r: Replies = .{};
    defer r.deinit();
    var vt = try init(.{ .replies = &r });
    defer vt.deinit();
    vt.setImageReplies(false);
    try testing.expectEqualStrings("\x1b[?62;22c", try r.take(vt, query ++ "\x1b[c"));
    try send(vt, "a=T,f=24,i=1,", 20, 20, 7);
    try expectPixels(vt, 1, 7, 20 * 20 * 3);
    vt.setImageReplies(true);
    try testing.expectEqualStrings(query_ok, try r.take(vt, query));
}

test "files and shared memory are refused" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // The name a temporary file needs; the pixels are valid.
    const name = "tty-graphics-protocol-pixel";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = "abc" });
    const path = try tmp.dir.realPathFileAlloc(testing.io, name, a);
    defer a.free(path);

    var r: Replies = .{};
    defer r.deinit();
    var vt = try init(.{ .replies = &r });
    defer vt.deinit();
    var restored = restored: {
        const snap = try vt.snapshot(a);
        defer snap.deinit(a);
        break :restored try Vt.restore(a, snap, .{ .context = &r, .write_pty = Replies.cb });
    };
    defer restored.deinit();
    for ([_]Vt{ vt, restored }) |each| {
        for ([_][]const u8{ "", "\x1b[?1049h" }) |before| {
            try each.feed(before);
            for ([_][]const u8{ "f", "t", "s" }) |medium| {
                var buf: [64]u8 = undefined;
                const control = try std.fmt.bufPrint(&buf, "a=T,f=24,i=1,t={s},", .{medium});
                r.buf.clearRetainingCapacity();
                try sendBytes(each, control, 1, 1, path);
                try testing.expectEqualStrings(
                    "\x1b_Gi=1;EINVAL: unsupported medium\x1b\\",
                    r.buf.items,
                );
                try testing.expectEqual(null, try each.image(1));
            }
        }
    }
    try tmp.dir.access(testing.io, name, .{});
}

test "a PNG is decoded to RGBA, and one over the limit is refused" {
    const file = @embedFile("testdata/png/rgb-8.png");
    var r: Replies = .{};
    defer r.deinit();
    var vt = try init(.{ .replies = &r });
    defer vt.deinit();
    try sendBytes(vt, "a=T,f=100,i=1,", 0, 0, file);
    try testing.expectEqualStrings("\x1b_Gi=1;OK\x1b\\", r.buf.items);
    const image = (try vt.image(1)).?;
    try testing.expectEqual(.rgba, image.format);
    try testing.expectEqual(11, image.width);
    try testing.expectEqual(9, image.height);
    try testing.expectEqual(0xc6e98401, std.hash.Crc32.hash(image.pixels));

    try vt.setImageLimit(11 * 9 * 4 - 1);
    try testing.expectEqual(null, try vt.image(1));
    r.buf.clearRetainingCapacity();
    try sendBytes(vt, "a=T,f=100,i=1,", 0, 0, file);
    try testing.expectEqualStrings("\x1b_Gi=1;EINVAL: invalid data\x1b\\", r.buf.items);
    try testing.expectEqual(null, try vt.image(1));
}

test "the limit drops the oldest images, and zero all of them" {
    const size = 20 * 20 * 3;
    var r: Replies = .{};
    defer r.deinit();
    var vt = try init(.{ .image_bytes = 2 * size, .replies = &r });
    defer vt.deinit();
    for (1..4) |n| {
        var buf: [32]u8 = undefined;
        try send(vt, try std.fmt.bufPrint(&buf, "a=t,f=24,i={d},", .{n}), 20, 20, @intCast(n));
    }
    try testing.expectEqual(null, try vt.image(1));
    try expectPixels(vt, 2, 2, size);
    try expectPixels(vt, 3, 3, size);
    try vt.setImageLimit(size);
    try testing.expectEqual(null, try vt.image(2));
    try expectPixels(vt, 3, 3, size);
    try vt.setImageLimit(0);
    try testing.expectEqual(null, try vt.image(3));
    try testing.expectEqualStrings("", try r.take(vt, query));
    try vt.setImageLimit(size);
    try testing.expectEqualStrings(query_ok, try r.take(vt, query));
}

test "a transfer over the buffer bound is given up, and the next image arrives" {
    var r: Replies = .{};
    defer r.deinit();
    var vt = try init(.{ .replies = &r });
    defer vt.deinit();
    core.Impl.of(vt.impl).max_image_alloc = 8 * 1024;
    // In chunks, as programs send: the first names the image.
    const chunk: [4096]u8 = @splat('A');
    try vt.feed("\x1b_Ga=T,f=24,i=1,s=100,v=100,m=1;" ++ chunk ++ "\x1b\\");
    for (0..8) |_| try vt.feed("\x1b_Gm=1;" ++ chunk ++ "\x1b\\");
    try vt.feed("\x1b_Gm=0;" ++ chunk ++ "\x1b\\");
    try testing.expectEqual(null, try vt.image(1));
    try testing.expect(std.mem.find(u8, r.buf.items, "ENOMEM") != null);
    try send(vt, "a=T,f=24,i=2,", 10, 10, 5);
    try expectPixels(vt, 2, 5, 10 * 10 * 3);
}

test "a flood of tiny images or placements stays bounded, in one feed" {
    // Ended by ST, and by the ESC of the next command, which never grounds.
    for ([_][]const u8{ "\x1b\\", "" }) |end| {
        for ([_][]const u8{ "a=p,i=1,C=1,q=2,p=", "a=t,f=24,s=1,v=1,q=2,i=" }) |command| {
            var vt = try init(.{});
            defer vt.deinit();
            const p = core.Impl.of(vt.impl);
            try send(vt, "a=t,f=24,i=1,", 1, 1, 1);
            const buffers = p.byte_buffers;
            var bytes: std.ArrayList(u8) = .empty;
            defer bytes.deinit(a);
            for (2..12_000) |n| try bytes.print(a, "\x1b_G{s}{d};AAAA{s}", .{ command, n, end });
            try bytes.appendSlice(a, "\x1b\\");
            try vt.feed(bytes.items);
            // Far fewer than sent, and images still work.
            try testing.expect(p.byte_buffers < buffers + 6000);
            const list = try live(vt);
            defer a.free(list);
            try testing.expect(list.len < 6000);
            try send(vt, "a=T,f=24,i=1,", 10, 20, 5);
            try expectPixels(vt, 1, 5, 10 * 20 * 3);
        }
    }
}

test "a flood of placements stays bounded when every count falls on the other screen" {
    var vt = try init(.{});
    defer vt.deinit();
    try send(vt, "a=t,f=24,i=1,", 1, 1, 1);
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    for (0..15) |round| {
        for (0..800) |n| try bytes.print(a, "\x1b_Ga=p,i=1,C=1,q=2,p={d}\x1b\\", .{round * 800 + n + 1});
        try bytes.appendSlice(a, "\x1b[?47h\x1b_X");
        try bytes.appendNTimes(a, 'x', 33_000);
        try bytes.appendSlice(a, "\x1b\\\x1b[?47l");
    }
    try vt.feed(bytes.items);
    const list = try live(vt);
    defer a.free(list);
    try testing.expect(list.len < 8000);
}

test "a placement's cells, offsets, source and order" {
    var vt = try init(.{});
    defer vt.deinit();
    try vt.feed("\x1b[2;4H");
    const before = try vt.imageGeneration();
    try send(vt, "a=T,f=24,i=1,X=3,Y=4,x=5,y=6,w=20,h=30,C=1,", 40, 40, 1);
    try send(vt, "a=T,f=24,i=2,z=-1,C=1,", 10, 20, 2);
    try testing.expect(before != try vt.imageGeneration());
    const list = try live(vt);
    defer a.free(list);
    try testing.expectEqual(2, list.len);
    try testing.expectEqual(2, list[0].id);
    try testing.expectEqual(-1, list[0].z);
    try testing.expectEqual(Vt.ImagePlacement{
        .id = 1,
        .generation = (try vt.image(1)).?.generation,
        .z = 0,
        .row = 1,
        .col = 3,
        .cols = 3,
        .rows = 2,
        .x_offset = 3,
        .y_offset = 4,
        .width = 20,
        .height = 30,
        .source = .{ .x = 5, .y = 6, .width = 20, .height = 30 },
    }, list[1]);
}

test "a new cell size moves no rows and changes the cells an image covers" {
    var vt = try init(.{});
    defer vt.deinit();
    try send(vt, "a=T,f=24,i=1,C=1,", 40, 40, 1);
    const rows = vt.rows();
    const before = try vt.imageGeneration();
    try vt.setCellSize(.{ .width = 20, .height = 40 });
    try testing.expectEqual(rows, vt.rows());
    try testing.expect(before != try vt.imageGeneration());
    const list = try live(vt);
    defer a.free(list);
    try testing.expectEqual(2, list[0].cols);
    try testing.expectEqual(1, list[0].rows);
}

test "images scroll into history with their rows, and a view there finds them" {
    var vt = try init(.{});
    defer vt.deinit();
    try vt.feed("one\r\ntwo\r\n");
    // Placed at a cell, and with placeholder cells the program prints.
    try send(vt, "a=T,f=24,i=1,C=1,", 20, 40, 1);
    try vt.feed("\x1b[10C");
    try send(vt, "a=T,f=24,i=2,U=1,c=1,r=1,", 10, 20, 2);
    try vt.feed("\x1b[38;5;2m\u{10EEEE}\u{0305}\u{0305}\x1b[m");
    for (0..20) |n| {
        var buf: [16]u8 = undefined;
        try vt.feed(try std.fmt.bufPrint(&buf, "\r\nline {d}", .{n}));
    }
    const r = vt.rows();
    try testing.expectEqual(1, r.epoch);
    const none = try live(vt);
    defer a.free(none);
    try testing.expectEqual(0, none.len);

    const drawn = try vt.changes();
    const row_gens = try a.dupe(u64, drawn.rows);
    defer a.free(row_gens);
    // Row 2 holds both: at the third row of a view from the top, and one
    // above a view that starts at row 3.
    for ([_]struct { top: u64, row: i32, len: usize }{
        .{ .top = r.oldest, .row = 2, .len = 2 },
        .{ .top = r.oldest + 3, .row = -1, .len = 1 },
        .{ .top = r.oldest + 4, .row = 0, .len = 0 },
    }) |case| {
        const list = try vt.imagePlacements(a, r.epoch, case.top);
        defer a.free(list);
        try testing.expectEqual(case.len, list.len);
        for (list) |p| {
            try testing.expectEqual(case.row, p.row);
            try testing.expectEqual(@as(i32, if (p.id == 1) 0 else 10), p.col);
        }
    }
    // Looking at history is no change of the live view, and hides none.
    try testing.expectEqual(r, vt.rows());
    try testing.expectEqualSlices(u64, row_gens, (try vt.changes()).rows);
    const text = try vt.exportRows(a, r.epoch, r.end - 1, r.end);
    defer a.free(text);
    try testing.expect(std.mem.startsWith(u8, text, "line 19"));
    try vt.feed("\x1b[H!");
    a.free(try vt.imagePlacements(a, r.epoch, r.active - 1));
    const after = try vt.changes();
    try testing.expect(after.rows[0] > row_gens[0]);
    try testing.expectEqual(row_gens[2], after.rows[2]);

    try testing.expectError(error.StaleRows, vt.imagePlacements(a, r.epoch + 1, r.oldest));
}

test "rows count from a top inside the live view" {
    var vt = try init(.{});
    defer vt.deinit();
    // Two cells high from the second row on, then text, then one of a cell.
    try vt.feed("one\r\n");
    try send(vt, "a=T,f=24,i=1,C=1,", 20, 40, 1);
    try vt.feed("\r\n\n\nfive\r\n");
    try send(vt, "a=T,f=24,i=2,C=1,", 10, 20, 2);
    const r = vt.rows();
    try testing.expectEqual(r.oldest, r.active);
    const Case = struct { top: u64, rows: []const i32 };
    for ([_]Case{
        .{ .top = 0, .rows = &.{ 1, 5 } },
        .{ .top = 1, .rows = &.{ 0, 4 } },
        .{ .top = 2, .rows = &.{ -1, 3 } },
        .{ .top = 3, .rows = &.{2} },
        .{ .top = 5, .rows = &.{0} },
        .{ .top = 6, .rows = &.{} },
        .{ .top = 1 << 40, .rows = &.{} },
    }) |case| {
        const list = try vt.imagePlacements(a, r.epoch, r.active + case.top);
        defer a.free(list);
        try testing.expectEqual(case.rows.len, list.len);
        for (list, case.rows) |p, row| try testing.expectEqual(row, p.row);
    }
}

test "images that scroll the screen keep row numbers and the epoch" {
    var vt = try init(.{ .rows = 50, .scrollback_lines = 400 });
    defer vt.deinit();
    try send(vt, "a=t,f=24,i=1,q=2,", 10, 10, 1);
    // Each image takes 40 rows and the line after it one. In one feed:
    // nothing but the images says how far it scrolls.
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    for (0..200) |n| try bytes.print(a, "\x1b_Ga=p,i=1,c=1,r=40,q=2\x1b\\\r\nL{d}\r\n", .{n});
    try vt.feed(bytes.items);
    const r = vt.rows();
    try testing.expectEqual(1, r.epoch);
    try testing.expect(r.oldest > 0);
    var row = r.oldest;
    while (row < r.end) : (row += 1) {
        const text = try vt.exportRows(a, r.epoch, row, row + 1);
        defer a.free(text);
        if (text[0] != 'L') continue;
        const end = std.mem.findScalar(u8, text, ' ').?;
        const n = try std.fmt.parseInt(u64, text[1..end], 10);
        try testing.expectEqual(n * 41 + 40, row);
    }
}

test "a snapshot round trip keeps images, the limit and the cell size" {
    var vt = try init(.{});
    defer vt.deinit();
    try send(vt, "a=T,f=24,i=1,C=1,", 20, 40, 1);
    try vt.feed("\x1b[?1049h");
    try send(vt, "a=T,f=24,i=1,C=1,", 10, 20, 2);
    var snap = try vt.snapshot(a);
    defer snap.deinit(a);
    var restored = try Vt.restore(a, snap, .{});
    defer restored.deinit();
    try testing.expectEqual(cell, restored.cellSize());
    try expectPixels(restored, 1, 2, 10 * 20 * 3);
    try restored.feed("\x1b[?1049l");
    try expectPixels(restored, 1, 1, 20 * 40 * 3);
    const list = try live(restored);
    defer a.free(list);
    try testing.expectEqual(1, list.len);
    try testing.expectEqual(2, list[0].cols);
    try restored.resize(30, 5);
    try testing.expectEqual(cell, restored.cellSize());

    snap.image_bytes = 0;
    var without = try Vt.restore(a, snap, .{});
    defer without.deinit();
    try testing.expectEqual(null, try without.image(1));
}

test "a streamed snapshot brings the pixels after the screen" {
    var vt = try init(.{ .image_bytes = 1 << 20 });
    defer vt.deinit();
    try vt.feed("first\r\n");
    try send(vt, "a=T,f=24,i=1,", 20, 40, 1);
    for (0..500) |_| try vt.feed("\r\nmore");
    try send(vt, "a=T,f=24,i=2,C=1,", 100, 20, 2);
    // An image still on its way goes on where it stopped.
    try vt.feed("\x1b_Ga=t,f=24,i=3,s=2,v=1,m=1;AQEB\x1b\\");

    for ([_]u64{ 1 << 20, 0 }) |limit| {
        var stream = try vt.streamSnapshot(a);
        defer stream.deinit(a);
        var decoder = try Vt.Decoder.init(a, .{ .image_bytes = limit });
        var dst = dst: {
            errdefer decoder.deinit();
            try decoder.feedPrefix(stream.prefix);
            break :dst try decoder.ready(stream.ready);
        };
        defer dst.deinit();
        try testing.expectEqual(cell, dst.cellSize());
        try testing.expectEqual(null, try dst.image(2));
        const waiting = try live(dst);
        defer a.free(waiting);
        try testing.expectEqual(0, waiting.len);
        const before = try dst.imageGeneration();

        while (try stream.nextHistory(1024)) |chunk| {
            // In pieces, as a stream with a smaller frame sends them.
            var rest = chunk.bytes;
            while (rest.len > 0) {
                const n = @min(rest.len, 700);
                _ = try dst.feedHistory(rest[0..n]);
                rest = rest[n..];
            }
        }
        try testing.expectEqual(vt.rows(), dst.rows());
        try testing.expect(!dst.historyPending());
        if (limit == 0) {
            try testing.expectEqual(null, try dst.image(2));
            continue;
        }
        try testing.expect(before != try dst.imageGeneration());
        try expectPixels(dst, 2, 2, 100 * 20 * 3);
        const r = dst.rows();
        const top = try dst.imagePlacements(a, r.epoch, r.oldest);
        defer a.free(top);
        try testing.expectEqual(1, top.len);
        try testing.expectEqual(1, top[0].id);
        try testing.expectEqual(1, top[0].row);
        try dst.feed("\x1b_Gm=0;AQEB\x1b\\");
        try expectPixels(dst, 3, 1, 2 * 3);
    }
}

test "a streamed snapshot keeps the images on screen apart from the history" {
    var vt = try init(.{ .image_bytes = 1 << 20 });
    defer vt.deinit();
    // (fed before, on-screen chunks, later images). The images are small, so
    // only the boundary keeps them out of a chunk of 1 MiB.
    for ([_]struct { bytes: []const u8, on_screen: usize, later: bool }{
        .{ .bytes = "text", .on_screen = 0, .later = false },
        .{ .bytes = "\x1b_Ga=T,f=24,i=1,s=1,v=1,C=1;AAAA\x1b\\", .on_screen = 1, .later = false },
        // Stored and not placed: the program may place it later.
        .{ .bytes = "\x1b_Ga=t,f=24,i=2,s=1,v=1;AAAA\x1b\\", .on_screen = 1, .later = true },
        // Into history, with the rows of image 1.
        .{ .bytes = &@as([500]u8, @splat('\n')), .on_screen = 0, .later = true },
        .{ .bytes = "\x1b[?1049h", .on_screen = 0, .later = true },
        .{ .bytes = "\x1b_Ga=T,f=24,i=3,s=1,v=1,C=1;AAAA\x1b\\", .on_screen = 1, .later = true },
    }, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        try vt.feed(case.bytes);
        var stream = try vt.streamSnapshot(a);
        defer stream.deinit(a);
        try testing.expectEqual(case.later, stream.later_images);
        var on_screen: usize = 0;
        var history = false;
        while (try stream.nextHistory(1 << 20)) |chunk| {
            if (chunk.on_screen) {
                try testing.expect(!history and chunk.rows == 0 and !chunk.last);
                on_screen += 1;
            } else history = true;
        }
        try testing.expectEqual(case.on_screen, on_screen);
    }
}

/// A copy of `src` made from a snapshot with at most `max_rows` of history,
/// and the rows its history was labelled with.
fn limited(src: Vt, max_rows: u64, max_page_bytes: usize) !struct { vt: Vt, rows: u64 } {
    var stream = try src.streamSnapshot(a);
    defer stream.deinit(a);
    try stream.limitHistory(a, max_rows, max_page_bytes);
    var decoder = try Vt.Decoder.init(a, .{ .image_bytes = 1 << 20 });
    var dst = dst: {
        errdefer decoder.deinit();
        try decoder.feedPrefix(stream.prefix);
        break :dst try decoder.ready(stream.ready);
    };
    errdefer dst.deinit();
    var labelled: u64 = 0;
    var added: u64 = 0;
    var last = false;
    while (try stream.nextHistory(2048)) |chunk| {
        try testing.expect(!last);
        last = chunk.last;
        // Only the end may say nothing.
        try testing.expect(last or chunk.bytes.len > 0);
        labelled += chunk.rows;
        added += try dst.feedHistory(chunk.bytes);
    }
    try testing.expect(last);
    added += try dst.finishHistory();
    try testing.expect(!dst.historyPending());
    try testing.expectEqual(labelled, added);
    return .{ .vt = dst, .rows = labelled };
}

/// Every image `src` shows on the rows `dst` has, `dst` shows as well.
fn expectSameImages(src: Vt, dst: Vt) !void {
    const r = dst.rows();
    try testing.expectEqual(src.rows().end, r.end);
    var top = r.oldest;
    while (top <= r.active) : (top += 1) {
        const want = try src.imagePlacements(a, src.rows().epoch, top);
        defer a.free(want);
        const got = try dst.imagePlacements(a, r.epoch, top);
        defer a.free(got);
        // Each Vt numbers its changes itself.
        for ([_][]Vt.ImagePlacement{ want, got }) |list| for (list) |*x| {
            x.generation = 0;
        };
        try testing.expectEqualDeep(want, got);
    }
}

test "a snapshot with less history shows the images of every row it has" {
    var vt = try init(.{ .scrollback_lines = 5000 });
    defer vt.deinit();
    const first = 100;
    const images = 120;
    // Placed on every tenth image's row, so on old and new rows.
    try send(vt, "a=t,f=24,i=1,", 4, 4, 1);
    // An animation: its frames stand before the placements.
    try send(vt, "a=t,f=24,i=2,", 1, 1, 2);
    try vt.feed("\x1b_Ga=f,f=24,i=2,s=1,v=1,z=50;AAAA\x1b\\");
    for (0..images) |i| {
        var buf: [96]u8 = undefined;
        const placed = try std.fmt.bufPrint(&buf, "a=T,f=24,C=1,q=2,p=7,i={d},", .{first + i});
        try send(vt, placed, 30, 20, 9);
        // Another image, beside this one.
        if (i % 7 == 0) {
            const beside = first + images + i;
            try send(vt, try std.fmt.bufPrint(&buf, "a=t,f=24,q=2,i={d},", .{beside}), 2, 2, 8);
            try vt.feed(try std.fmt.bufPrint(
                &buf,
                "\x1b_Ga=p,q=2,i={d},p=1,P={d},Q=7,H=5\x1b\\",
                .{ beside, first + i },
            ));
        }
        if (i % 10 == 0) try vt.feed("\x1b_Ga=p,C=1,q=2,i=1\x1b\\\x1b_Ga=p,C=1,q=2,i=2\x1b\\");
        for (0..30) |_| try vt.feed("\r\nline");
    }
    // Placed nowhere: the program may place it later.
    try send(vt, "a=t,f=24,i=3,", 3, 3, 3);

    const r = vt.rows();
    const all = r.active - r.oldest;
    var before: u64 = 0;
    var kinds: usize = 0;
    var max_rows: u64 = 0;
    while (max_rows <= all) : (max_rows += 150) {
        errdefer std.debug.print("at most {d} rows\n", .{max_rows});
        const copy = try limited(vt, max_rows, 1 << 20);
        var dst = copy.vt;
        defer dst.deinit();
        try testing.expect(copy.rows <= max_rows and copy.rows >= before);
        if (copy.rows > before) kinds += 1;
        before = copy.rows;
        try expectSameImages(vt, dst);
        try expectPixels(dst, 3, 3, 3 * 3 * 3);
        // The oldest image comes only with the oldest rows.
        const complete = dst.rows().oldest == r.oldest;
        try testing.expectEqual(complete, try dst.image(first) != null);
        // The copy goes on as the pane does.
        try dst.feed("\x1b_Ga=p,C=1,q=2,i=3\x1b\\");
        const shown = try live(dst);
        defer a.free(shown);
        try testing.expect(shown.len > 0);
    }
    try testing.expect(kinds > 2);

    // A page too large to send ends the history as well.
    const copy = try limited(vt, all, 100);
    var dst = copy.vt;
    defer dst.deinit();
    try testing.expectEqual(0, copy.rows);
    try expectSameImages(vt, dst);
}

test "a chunk with rows keeps to the size asked for, with its placements" {
    var vt = try init(.{ .scrollback_lines = 5000 });
    defer vt.deinit();
    try send(vt, "a=t,f=24,i=1,", 1, 1, 1);
    for (0..3000) |i| {
        if (i % 3 == 0) try vt.feed("\x1b_Ga=p,C=1,q=2,i=1\x1b\\");
        try vt.feed("line\r\n");
    }
    var with_rows: usize = 0;
    var max_bytes: usize = 4096;
    while (max_bytes < 200_000) : (max_bytes += 500) {
        errdefer std.debug.print("at most {d} bytes\n", .{max_bytes});
        var stream = try vt.streamSnapshot(a);
        defer stream.deinit(a);
        try stream.limitHistory(a, 10_000, max_bytes);
        while (try stream.nextHistory(max_bytes)) |chunk| {
            if (chunk.rows == 0) continue;
            with_rows += 1;
            try testing.expect(chunk.bytes.len <= max_bytes);
        }
    }
    try testing.expect(with_rows > 0);
}

test "a snapshot of the alternate screen brings what the primary screen shows, not its history" {
    var vt = try init(.{ .scrollback_lines = 5000 });
    defer vt.deinit();
    try send(vt, "a=T,f=24,i=1,", 4, 4, 1);
    for (0..4000) |_| try vt.feed("\r\nline");
    try send(vt, "a=T,f=24,i=2,C=1,", 4, 4, 2);
    try vt.feed("\x1b[?1049h");
    try send(vt, "a=T,f=24,i=1,C=1,", 5, 5, 3);
    const copy = try limited(vt, 5000, 1 << 20);
    var dst = copy.vt;
    defer dst.deinit();
    try testing.expectEqual(0, copy.rows);
    try expectPixels(dst, 1, 3, 5 * 5 * 3);
    for ([_]Vt{ vt, dst }) |x| try x.feed("\x1b[?1049l");
    // An ID names an image on one screen: this one was on rows left out.
    try testing.expectEqual(null, try dst.image(1));
    try expectPixels(dst, 2, 2, 4 * 4 * 3);
}

test "a streamed snapshot waits for the end of a sequence too long to keep" {
    var vt = try Vt.init(a, .{ .cols = 40, .rows = 4, .continuation_bytes = 64 });
    defer vt.deinit();
    const half: [40]u8 = @splat('A');
    try vt.feed("\x1b_Ga=q;");
    try vt.feed(&half);
    var stream = try vt.streamSnapshot(a);
    stream.deinit(a);
    try vt.feed(&half);
    try testing.expectError(error.Unavailable, vt.streamSnapshot(a));
    try vt.feed("\x1b\\");
    stream = try vt.streamSnapshot(a);
    stream.deinit(a);
}

test "a vt replay leaves an image out and counts it as encoded" {
    var vt = try init(.{});
    defer vt.deinit();
    try send(vt, "i=1,a=T,f=24,q=2,", 100, 100, 7);
    const replay = try vt.vtSnapshot(a, .{});
    defer replay.deinit(a);
    try testing.expect(replay.bytes.len < 10_000);
    try testing.expect(replay.encoded > 100 * 100 * 3);
}
