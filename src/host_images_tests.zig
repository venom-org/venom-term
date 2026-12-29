//! Tests of images from a pane's Vt to the host. A second Vt plays the host:
//! it stores what it is sent and says which images its placeholders show.
const std = @import("std");
const Vt = @import("vt").Vt;
const Surface = @import("surface.zig").Surface;
const VtView = @import("view.zig").VtView;
const Region = @import("types").Region;
const host_images = @import("host_images.zig");
const testing = std.testing;
const a = testing.allocator;

const cell: Vt.CellSize = .{ .width = 10, .height = 20 };

/// One pane drawn on a surface, presented to a host.
const Bench = struct {
    pane: Vt,
    host: Vt,
    surface: Surface,
    view: VtView = .{},
    region: Region = .{ .x = 2, .y = 1, .width = 10, .height = 6 },
    env: std.process.Environ.Map,
    out: std.Io.Writer.Allocating,

    fn init() !*Bench {
        const b = try a.create(Bench);
        b.* = .{
            .pane = try Vt.init(a, .{ .cols = 10, .rows = 6, .cell = cell, .image_bytes = 1 << 20 }),
            .host = try Vt.init(a, .{ .cols = 20, .rows = 8, .cell = cell, .image_bytes = 1 << 22 }),
            .surface = try Surface.init(a, 20, 8),
            .env = .init(a),
            .out = .init(a),
        };
        try b.surface.setImages(true);
        return b;
    }
    fn deinit(b: *Bench) void {
        b.surface.deinit(&b.out.writer);
        b.pane.deinit();
        b.host.deinit();
        b.env.deinit();
        b.out.deinit();
        a.destroy(b);
    }
    fn draw(b: *Bench) !void {
        try b.view.drawChanged(b.pane, &b.surface, b.region);
    }
    /// Presents, and returns what was written.
    fn present(b: *Bench) ![]const u8 {
        b.out.clearRetainingCapacity();
        try b.surface.present(testing.io, &b.env, &b.out.writer);
        try b.host.feed(b.out.written());
        return b.out.written();
    }
    fn frame(b: *Bench) ![]const u8 {
        try b.draw();
        return b.present();
    }
    /// How many cells of the host show an image, and the first of them.
    fn shown(b: *Bench) !struct { cells: usize, col: i32, row: i32 } {
        const r = b.host.rows();
        const list = try b.host.imagePlacements(a, r.epoch, r.active);
        defer a.free(list);
        var cells: usize = 0;
        var row: i32 = 1000;
        var col: i32 = 1000;
        for (list) |p| {
            cells += p.cols * p.rows;
            row = @min(row, p.row);
            col = @min(col, p.col);
        }
        return .{ .cells = cells, .col = col, .row = row };
    }
    fn expectShown(b: *Bench, cells: usize, col: i32, row: i32) !void {
        const got = try b.shown();
        try testing.expectEqual(cells, got.cells);
        if (cells == 0) return;
        try testing.expectEqual(col, got.col);
        try testing.expectEqual(row, got.row);
    }
    /// The image of the surface cell, as the host has it.
    fn hostImage(b: *Bench, x: u16, y: u16) !Vt.Image {
        const id = (b.surface.get(x, y).?.image orelse return error.NoImage).id;
        return (try b.host.image(id)) orelse error.NotOnHost;
    }
};

fn count(bytes: []const u8, what: []const u8) usize {
    return std.mem.count(u8, bytes, what);
}
const upload = "\x1b_Ga=t,";
const delete = "\x1b_Ga=d,";

/// Feeds an RGB image whose pixels are all `value`.
fn send(vt: Vt, control: []const u8, width: usize, height: usize, value: u8) !void {
    const pixels = try a.alloc(u8, width * height * 3);
    defer a.free(pixels);
    @memset(pixels, value);
    const text = try a.alloc(u8, std.base64.standard.Encoder.calcSize(pixels.len));
    defer a.free(text);
    const command = try std.fmt.allocPrint(a, "\x1b_Ga=T,f=24,q=2,{s}s={d},v={d};{s}\x1b\\", .{
        control,
        width,
        height,
        std.base64.standard.Encoder.encode(text, pixels),
    });
    defer a.free(command);
    try vt.feed(command);
}

test "an image is sent once and shows in its pane's cells" {
    const b = try Bench.init();
    defer b.deinit();
    // 40 by 40 pixels: 4 columns, 2 rows.
    try send(b.pane, "i=1,C=1,", 40, 40, 7);
    try testing.expectEqual(1, count(try b.frame(), upload));
    try b.expectShown(8, 2, 1);
    const image = try b.hostImage(2, 1);
    try testing.expectEqual(40 * 40 * 3, image.pixels.len);
    try testing.expect(std.mem.allEqual(u8, image.pixels, 7));

    // Nothing changed, text beside it, then a full draw: not sent again.
    try testing.expectEqual(0, (try b.frame()).len);
    try b.pane.feed("\x1b[1;8Hx");
    try testing.expectEqual(0, count(try b.frame(), "\x1b_G"));
    try b.view.draw(b.pane, &b.surface, b.region);
    try testing.expectEqual(0, (try b.present()).len);
    try b.expectShown(8, 2, 1);
}

test "text beside an image damages only its own cell" {
    const b = try Bench.init();
    defer b.deinit();
    try send(b.pane, "i=1,C=1,", 40, 40, 7);
    _ = try b.frame();
    try b.pane.feed("\x1b[1;8Hx");
    try b.draw();
    try testing.expectEqual(
        Region{ .x = 9, .y = 1, .width = 1, .height = 1 },
        b.surface.damage.?,
    );
}

test "what is drawn over an image covers it, and it comes back unsent" {
    const b = try Bench.init();
    defer b.deinit();
    try send(b.pane, "i=1,C=1,", 40, 40, 7);
    _ = try b.frame();
    try b.surface.clear(.{ .x = 2, .y = 1, .width = 20, .height = 1 }, .{});
    _ = try b.present();
    try b.expectShown(4, 2, 2);
    try b.surface.clear(.{ .width = 20, .height = 8 }, .{});
    for (0..5) |_| {
        b.surface.damage = .{ .width = 20, .height = 8 };
        _ = try b.present();
    }
    try b.expectShown(0, 0, 0);
    try b.view.draw(b.pane, &b.surface, b.region);
    try testing.expectEqual(0, count(try b.present(), "\x1b_G"));
    try b.expectShown(8, 2, 1);
}

test "an image is clipped to its region, scrolls with its rows and shows in history" {
    const b = try Bench.init();
    defer b.deinit();
    b.region.width = 3;
    try send(b.pane, "i=1,", 40, 80, 7);
    _ = try b.frame();
    try b.expectShown(3 * 4, 2, 1);
    try b.pane.feed("\r\n\n\n\n");
    try testing.expectEqual(0, count(try b.frame(), "\x1b_G"));
    const left = try b.shown();
    try testing.expect(left.cells > 0 and left.cells < 3 * 4);
    try b.pane.feed("\r\n\n\n\n\n");
    _ = try b.frame();
    try b.expectShown(0, 0, 0);
    try b.view.scrollTo(b.pane, b.pane.rows().oldest);
    try testing.expectEqual(0, count(try b.frame(), "\x1b_G"));
    try b.expectShown(3 * 4, 2, 1);
}

test "a view that starts below the first live row draws the image at its rows" {
    const b = try Bench.init();
    defer b.deinit();
    b.region.height = 4;
    try b.pane.feed("a\r\nb\r\nc\r\n");
    try send(b.pane, "i=1,C=1,", 20, 40, 7);
    try b.view.scrollTo(b.pane, b.pane.rows().active + 2);
    _ = try b.frame();
    // The image is on the fourth row, the second of the view.
    try b.expectShown(2 * 2, 2, 2);
}

test "a moved view moves the image without sending it" {
    const b = try Bench.init();
    defer b.deinit();
    try send(b.pane, "i=1,C=1,", 40, 40, 7);
    _ = try b.frame();
    b.region.x = 7;
    try b.surface.clear(.{ .width = 20, .height = 8 }, .{});
    try testing.expectEqual(0, count(try b.frame(), "\x1b_G"));
    try b.expectShown(8, 7, 1);
}

test "a deleted image goes from the cells, and from the host once released" {
    const b = try Bench.init();
    defer b.deinit();
    try send(b.pane, "i=1,C=1,", 40, 40, 7);
    _ = try b.frame();
    const id = b.surface.get(2, 1).?.image.?.id;
    try b.surface.releaseImages(&.{b.pane});
    try testing.expectEqual(0, (try b.present()).len);

    // The primary screen's images are kept while a program is on the other.
    try b.pane.feed("\x1b[?1049h");
    try b.draw();
    try b.surface.releaseImages(&.{b.pane});
    try testing.expectEqual(0, count(try b.present(), delete));
    try b.expectShown(0, 0, 0);
    try b.pane.feed("\x1b[?1049l");
    try testing.expectEqual(0, count(try b.frame(), "\x1b_G"));
    try b.expectShown(8, 2, 1);

    try b.pane.feed("\x1b_Ga=d,d=I,i=1\x1b\\");
    try b.draw();
    try b.surface.releaseImages(&.{b.pane});
    try testing.expectEqual(1, count(try b.present(), delete));
    try b.expectShown(0, 0, 0);
    try testing.expectEqual(null, try b.host.image(id));
}

test "an image out of view is deleted without a changed cell once released" {
    const b = try Bench.init();
    defer b.deinit();
    try send(b.pane, "i=1,C=1,", 40, 40, 7);
    _ = try b.frame();
    try b.surface.clear(.{ .width = 20, .height = 8 }, .{});
    _ = try b.present();
    try b.surface.releaseImages(&.{});
    try testing.expectEqual(1, count(try b.present(), delete));
    try testing.expectEqual(0, (try b.present()).len);
}

test "two panes may use the same image id" {
    const b = try Bench.init();
    defer b.deinit();
    var other = try Vt.init(a, .{ .cols = 6, .rows = 6, .cell = cell, .image_bytes = 1 << 20 });
    defer other.deinit();
    try send(b.pane, "i=1,C=1,", 20, 20, 7);
    try send(other, "i=1,C=1,", 20, 20, 9);
    try b.draw();
    var view: VtView = .{};
    try view.draw(other, &b.surface, .{ .x = 13, .y = 1, .width = 6, .height = 6 });
    _ = try b.present();
    try testing.expectEqual(7, (try b.hostImage(2, 1)).pixels[0]);
    try testing.expectEqual(9, (try b.hostImage(13, 1)).pixels[0]);
}

test "images are sent again after the host may have lost them, and deleted at the end" {
    const b = try Bench.init();
    defer b.deinit();
    try send(b.pane, "i=1,C=1,", 40, 40, 7);
    _ = try b.frame();
    try b.surface.forgetImages();
    // Presented without drawing: blank cells, no placeholder.
    const blank = try b.present();
    try testing.expectEqual(1, count(blank, delete));
    try testing.expectEqual(0, count(blank, "\u{10EEEE}"));
    try testing.expectEqual(1, count(try b.frame(), upload));
    try b.expectShown(8, 2, 1);

    b.out.clearRetainingCapacity();
    try b.surface.deleteImages(&b.out.writer);
    try testing.expectEqual(1, count(b.out.written(), delete));
    try testing.expectEqual(1, count(try b.frame(), upload));
    // Off: the text under the image shows, nothing of the protocol.
    try b.surface.setImages(false);
    try testing.expectEqual(1, count(try b.frame(), delete));
    try b.expectShown(0, 0, 0);
    try b.surface.setImages(true);
    b.surface.setDepth(.ansi256);
    try testing.expectEqual(0, count(try b.frame(), upload));
}

test "restyling a cell leaves its image alone, and its text is a space" {
    const b = try Bench.init();
    defer b.deinit();
    try send(b.pane, "i=1,C=1,", 20, 20, 7);
    _ = try b.frame();
    var c = b.surface.get(2, 1).?;
    try testing.expectEqualStrings(" ", c.text);
    c.style = .{ .fg = .{ .index = 1 }, .bg = .{ .index = 2 }, .dim = true, .reverse = true };
    try b.surface.put(2, 1, c);
    try testing.expectEqual(0, count(try b.present(), "\u{10EEEE}"));
    try b.expectShown(2, 2, 1);
}

test "text shows over an image with a negative z-index" {
    const b = try Bench.init();
    defer b.deinit();
    try send(b.pane, "i=1,C=1,z=-1,", 40, 20, 7);
    try b.pane.feed(" ab");
    _ = try b.frame();
    try testing.expectEqualStrings("a", b.surface.get(3, 1).?.text);
    try testing.expectEqual(null, b.surface.get(4, 1).?.image);
    try b.expectShown(2, 2, 1);
}

test "half a wide character beside an image is not drawn" {
    const b = try Bench.init();
    defer b.deinit();
    try b.pane.feed("界界\x1b[1;2H");
    try send(b.pane, "i=1,C=1,", 20, 20, 7);
    _ = try b.frame();
    // Columns 1 and 2 are the image: the tail of one, the head of the next.
    for ([_]u16{ 2, 5 }) |x| {
        const c = b.surface.get(x, 1).?;
        try testing.expectEqual(null, c.image);
        try testing.expectEqual(1, c.width);
        try testing.expectEqualStrings(" ", std.mem.trimEnd(u8, c.text, "\x00"));
    }
    try b.expectShown(2, 3, 1);
}

test "a source rectangle and an offset are in the pixels that are sent" {
    const b = try Bench.init();
    defer b.deinit();
    // 2 by 2 pixels, gray 1 2 / 3 4 as RGB; the right column, 3 pixels in.
    try b.pane.feed("\x1b_Ga=T,f=24,q=2,i=1,C=1,s=2,v=2,x=1,w=1,h=2,X=3,Y=5;" ++
        "AQEBAgICAwMDBAQE\x1b\\");
    _ = try b.frame();
    const image = try b.hostImage(2, 1);
    try testing.expectEqual(.rgba, image.format);
    try testing.expectEqual([2]u32{ 10, 20 }, [2]u32{ image.width, image.height });
    for (0..20) |y| for (0..10) |x| {
        const pixel = image.pixels[(y * 10 + x) * 4 ..][0..4];
        const want: [4]u8 = if (x != 3 or y < 5 or y > 6)
            @splat(0)
        else if (y == 5) .{ 2, 2, 2, 255 } else .{ 4, 4, 4, 255 };
        try testing.expectEqual(want, pixel.*);
    };
}

test "a large image drawn small with an offset does not grow" {
    const b = try Bench.init();
    defer b.deinit();
    try send(b.pane, "i=1,C=1,c=1,r=1,X=9,Y=19,", 300, 300, 7);
    _ = try b.frame();
    const image = try b.hostImage(2, 1);
    try testing.expect(image.width <= 10_000 and image.height <= 10_000);
    try testing.expect(image.width * image.height <= 1024 * 1024);
}

test "one image at two sizes is sent once" {
    const b = try Bench.init();
    defer b.deinit();
    try send(b.pane, "i=1,p=1,C=1,", 20, 20, 7);
    try b.pane.feed("\x1b[3;1H\x1b_Ga=p,i=1,p=2,c=4,r=2,C=1,q=2\x1b\\");
    const out = try b.frame();
    try testing.expectEqual(1, count(out, upload));
    try testing.expectEqual(2, count(out, "\x1b_Ga=p,U=1,"));
    try b.expectShown(2 + 8, 2, 1);
}

test "a placeholder printed by a program shows its own image, never the host's" {
    const b = try Bench.init();
    defer b.deinit();
    // The program's id is one this surface gives out on the host.
    try send(b.pane, "i=1,C=1,", 20, 20, 7);
    _ = try b.frame();
    const id = b.surface.get(2, 1).?.image.?.id;
    try b.pane.feed("\x1b_Ga=d,d=A,q=2\x1b\\\x1b[H");
    var buf: [64]u8 = undefined;
    try b.pane.feed(try std.fmt.bufPrint(&buf, "\x1b[38;2;{d};{d};{d}m\u{10EEEE}\u{305}\u{305}", .{
        id >> 16,
        id >> 8 & 0xff,
        id & 0xff,
    }));
    _ = try b.frame();
    try testing.expectEqualStrings(" ", b.surface.get(2, 1).?.text);
    try b.expectShown(0, 0, 0);
}

test "a frame drawn over before it was presented is never sent" {
    const b = try Bench.init();
    defer b.deinit();
    for (0..3) |i| {
        try send(b.pane, "i=1,C=1,", 20, 20, @intCast(i));
        try b.draw();
    }
    try testing.expectEqual(1, count(try b.frame(), upload));
    try testing.expectEqual(2, (try b.hostImage(2, 1)).pixels[0]);
}

test "an image under something else is encoded once, and dropped when no view shows it" {
    const b = try Bench.init();
    defer b.deinit();
    try send(b.pane, "i=1,C=1,", 20, 20, 7);
    var first: ?[*]const u8 = null;
    for (0..3) |_| {
        try b.view.draw(b.pane, &b.surface, b.region);
        try b.surface.clear(b.region, .{});
        try testing.expectEqual(0, count(try b.present(), upload));
        const kept = b.surface.images.by_id.values()[0].upload.?;
        if (first) |ptr| try testing.expectEqual(ptr, kept.ptr) else first = kept.ptr;
        // What hides it changes on its own.
        for ([_][]const u8{ "x", "y" }) |text| {
            try b.surface.put(0, 0, .{ .text = text });
            _ = try b.present();
        }
    }
    for (0..host_images.max_unsent) |i| {
        try b.surface.put(0, 0, .{ .text = if (i % 2 == 0) "x" else "y" });
        _ = try b.present();
    }
    try testing.expectEqual(0, b.surface.images.by_id.count());
    try testing.expectEqual(0, b.surface.images.bytes);

    try b.view.draw(b.pane, &b.surface, b.region);
    try testing.expectEqual(1, count(try b.present(), upload));
    try b.expectShown(2, 2, 1);
}

test "images out of view make room, and one that cannot fit is not drawn" {
    const b = try Bench.init();
    defer b.deinit();
    try send(b.pane, "i=1,C=1,", 20, 20, 7);
    _ = try b.frame();
    const old = b.surface.get(2, 1).?.image.?.id;
    // As if other images filled the host.
    const filler = host_images.max_bytes - 20 * 20 * 4;
    b.surface.images.bytes += filler;
    try send(b.pane, "i=2,C=1,z=1,", 20, 20, 8);
    _ = try b.frame();
    try testing.expectEqual(null, b.surface.get(2, 1).?.image);
    // Two presents later the first image counts as out of view.
    for (0..2) |_| {
        b.surface.damage = .{ .width = 1, .height = 1 };
        _ = try b.present();
    }
    // A changed row is enough for the refused image to come whole.
    try b.pane.feed("\x1b[6;1Hx");
    try testing.expectEqual(1, count(try b.frame(), delete));
    try b.expectShown(2, 2, 1);
    try testing.expectEqual(null, try b.host.image(old));
    try testing.expectEqual(8, (try b.hostImage(2, 1)).pixels[0]);
    b.surface.images.bytes -= filler;
}

test "after a failed present no cell names an image that is gone" {
    const b = try Bench.init();
    defer b.deinit();
    try send(b.pane, "i=1,C=1,", 40, 40, 7);
    _ = try b.frame();
    try b.surface.put(0, 0, .{ .text = "x" });
    var small: [4]u8 = undefined;
    var full: std.Io.Writer = .fixed(&small);
    try testing.expectError(error.WriteFailed, b.surface.present(testing.io, &b.env, &full));
    try testing.expectEqual(0, count(try b.present(), "\u{10EEEE}"));
    try testing.expectEqual(1, count(try b.frame(), upload));
    try b.expectShown(8, 2, 1);
}

/// Prints `rows` by `cols` placeholder cells of image `id`, from `row` and
/// `col` of the image on; only the first of a line has marks when `brief`.
fn printPlaceholders(vt: Vt, id: u8, row: u16, col: u16, rows: u16, cols: u16, brief: bool) !void {
    const placeholder = @import("vt").placeholder;
    var buf: [64]u8 = undefined;
    try vt.feed(try std.fmt.bufPrint(&buf, "\x1b[H\x1b[38;5;{d}m", .{id}));
    for (0..rows) |y| {
        for (0..cols) |x| {
            var text: [placeholder.max_len]u8 = undefined;
            const all = placeholder.text(&text, @intCast(row + y), @intCast(col + x));
            try vt.feed(if (brief and x > 0) "\u{10EEEE}" else all);
        }
        try vt.feed("\r\n");
    }
}

test "an image a program shows with its own placeholders is one whole image on the host" {
    // Sizes whose rows round to different source heights and widths.
    for ([_][2]usize{ .{ 100, 50 }, .{ 53, 51 }, .{ 30, 90 } }) |size| {
        for ([_]bool{ false, true }) |brief| {
            const b = try Bench.init();
            defer b.deinit();
            try send(b.pane, "i=5,U=1,c=10,r=5,", size[0], size[1], 7);
            try printPlaceholders(b.pane, 5, 0, 0, 5, 10, brief);
            try testing.expectEqual(1, count(try b.frame(), upload));

            const pr = b.pane.rows();
            const want = try b.pane.imagePlacements(a, pr.epoch, pr.active);
            defer a.free(want);
            const hr = b.host.rows();
            const got = try b.host.imagePlacements(a, hr.epoch, hr.active);
            defer a.free(got);
            try testing.expect(want.len > 1);
            try testing.expectEqual(want.len, got.len);
            for (want, got) |w, g| {
                try testing.expectEqual(w.row + 1, g.row);
                try testing.expectEqual(w.col + 2, g.col);
                inline for (.{ "cols", "rows", "x_offset", "y_offset", "width", "height", "source" }) |f| {
                    try testing.expectEqual(@field(w, f), @field(g, f));
                }
            }
        }
    }
}

test "placeholders may show a part of an image, at the size of the placement they name" {
    const b = try Bench.init();
    defer b.deinit();
    try send(b.pane, "i=5,U=1,p=2,c=10,r=5,", 100, 100, 7);
    try b.pane.feed("\x1b_Ga=p,U=1,i=5,p=3,c=4,r=2,q=2\x1b\\\x1b[58;5;3m");
    try printPlaceholders(b.pane, 5, 1, 2, 1, 2, true);
    const out = try b.frame();
    try testing.expectEqual(1, count(out, ",c=4,r=2\x1b"));
    const image = b.surface.get(3, 1).?.image.?;
    try testing.expectEqual([2]u16{ 1, 3 }, [2]u16{ image.row, image.col });
}

test "an image is cut at the edge of a pane smaller than its region" {
    const b = try Bench.init();
    defer b.deinit();
    b.region = .{ .width = 18, .height = 8 };
    try b.pane.feed("\x1b[5;9H");
    try send(b.pane, "i=1,C=1,", 40, 80, 7);
    _ = try b.frame();
    try b.expectShown(2 * 2, 8, 4);
}

test "a program that keeps changing its crops cannot fill the host with images" {
    const b = try Bench.init();
    defer b.deinit();
    try send(b.pane, "i=1,C=1,", 100, 100, 7);
    var buf: [128]u8 = undefined;
    for (0..100) |i| {
        try b.pane.feed("\x1b_Ga=d,d=a,q=2\x1b\\");
        for (0..60) |j| try b.pane.feed(try std.fmt.bufPrint(
            &buf,
            "\x1b[{d};{d}H\x1b_Ga=p,q=2,C=1,i=1,x={d},y={d},w=1,h=1,c=1,r=1\x1b\\",
            .{ j / 10 + 1, j % 10 + 1, i, j },
        ));
        _ = try b.frame();
        try b.surface.releaseImages(&.{b.pane});
    }
    try testing.expectEqual(host_images.max_count, b.surface.images.by_id.count());
    try b.expectShown(60, 2, 1);
}
