const std = @import("std");
const vaxis = @import("vaxis");
const types = @import("types");
const Vt = @import("vt").Vt;
const Mode = @import("theme.zig").Mode;
const HostImages = @import("host_images.zig").HostImages;
const placeholder = @import("placeholder.zig");
const Cell = types.Cell;
const Region = types.Region;
const Style = types.Style;

pub const Surface = struct {
    allocator: std.mem.Allocator,
    width: u16,
    height: u16,
    cells: []Cell,
    damage: ?Region,
    backend: ?*anyopaque = null,
    cursor: ?Cursor = null,
    /// The cursor changed since the last present; no cell did.
    cursor_moved: bool = false,
    /// What `.default` colours present as; see `setDefaults`.
    defaults: Defaults = .{},
    /// What the terminal can show; see `setDepth`.
    depth: Mode = .truecolor,
    /// What views have the host show; see `setImages`.
    images: HostImages,
    pub const Cursor = struct { x: u16, y: u16, shape: types.CursorShape = .{} };
    /// `.default` leaves a colour to the terminal.
    pub const Defaults = struct { fg: types.Color = .default, bg: types.Color = .default };

    pub fn init(allocator: std.mem.Allocator, width: u16, height: u16) !Surface {
        if (width == 0 or height == 0) return error.InvalidSize;
        const cells = try allocator.alloc(Cell, @as(usize, width) * height);
        @memset(cells, .{ .text = "" });
        return .{
            .allocator = allocator,
            .width = width,
            .height = height,
            .cells = cells,
            .damage = .{ .width = width, .height = height },
            .images = .{ .allocator = allocator },
        };
    }
    /// Releases memory and writes terminal restoration if present() was used.
    pub fn deinit(self: *Surface, writer: *std.Io.Writer) void {
        self.images.deleteAll(writer) catch {};
        self.images.deinit();
        if (self.backend) |ptr| {
            const vx: *vaxis.Vaxis = @ptrCast(@alignCast(ptr));
            vx.deinit(self.allocator, writer);
            self.allocator.destroy(vx);
        }
        freeCells(self.allocator, self.cells);
        self.* = undefined;
    }
    pub fn get(self: *const Surface, x: u16, y: u16) ?Cell {
        if (x >= self.width or y >= self.height) return null;
        var cell = self.cells[@as(usize, y) * self.width + x];
        // Stored as what goes to the host.
        if (cell.image != null) cell.text = " ";
        return cell;
    }
    /// Copies text and link. Coordinates outside the surface are clipped.
    /// A width-2 cell must be followed by a width-0 continuation cell.
    /// Content never fails: text that is not valid UTF-8 or holds CR, LF or
    /// ESC becomes U+FFFD (keeping its width), a cell wider than 2 becomes
    /// U+FFFD of width 1, and a link holding a control character is dropped.
    /// An image placeholder becomes a space: only a view may show an image.
    /// `given` may borrow from this surface: restyling a cell read with `get`
    /// and putting it back keeps its text and link.
    pub fn put(self: *Surface, x: u16, y: u16, given: Cell) !void {
        if (x >= self.width or y >= self.height) return;
        var cell = given;
        var buf: [placeholder.max_len]u8 = undefined;
        if (cell.image) |image| {
            cell.text = if (image.row < placeholder.max and image.col < placeholder.max)
                placeholder.text(&buf, image.row, image.col)
            else
                " ";
            cell.width = 1;
            cell.link = "";
        } else if (cell.width > 2) {
            warnOnce(.cell_width, cell.text);
            cell.text = replacement;
            cell.width = 1;
        } else if (!std.unicode.utf8ValidateSlice(cell.text)) {
            warnOnce(.cell_utf8, cell.text);
            cell.text = replacement;
        } else if (std.mem.indexOfAny(u8, cell.text, "\r\n\x1b") != null) {
            // Cell text is written to the terminal as is.
            warnOnce(.cell_control, cell.text);
            cell.text = replacement;
        } else if (placeholder.isIn(cell.text)) {
            cell.text = " ";
        }
        // A link is written to the terminal inside an OSC 8 sequence.
        for (cell.link) |c| if (c < 0x20 or c == 0x7f) {
            warnOnce(.link_control, cell.link);
            cell.link = "";
            break;
        };
        const i = @as(usize, y) * self.width + x;
        const old = self.cells[i];
        if (old.width == cell.width and std.meta.eql(old.style, cell.style) and
            std.meta.eql(old.image, cell.image) and
            std.mem.eql(u8, old.text, cell.text) and std.mem.eql(u8, old.link, cell.link)) return;
        const owned = try self.allocator.dupe(u8, cell.text);
        errdefer self.allocator.free(owned);
        const link = try self.allocator.dupe(u8, cell.link);
        self.allocator.free(old.text);
        self.allocator.free(old.link);
        self.cells[i] = .{
            .text = owned,
            .width = cell.width,
            .style = cell.style,
            .link = link,
            .image = cell.image,
        };
        self.mark(.{ .x = x, .y = y, .width = 1, .height = 1 });
    }
    pub fn setCursor(self: *Surface, cursor: ?Cursor) void {
        if (std.meta.eql(self.cursor, cursor)) return;
        self.cursor = cursor;
        self.cursor_moved = true;
    }
    /// Colours for cells whose fg or bg is `.default`, so a product can own its
    /// ground on any terminal. Applied at present time: stored cells keep
    /// `.default`, so text drawn with no bg, and VT cells, need no extra style.
    /// Set both: the terminal's default fg is chosen for its own bg.
    pub fn setDefaults(self: *Surface, defaults: Defaults) void {
        if (std.meta.eql(self.defaults, defaults)) return;
        self.defaults = defaults;
        self.damage = .{ .width = self.width, .height = self.height };
    }
    /// The colour depth of the terminal this surface presents to (see
    /// `theme.Mode.detect`). Cells keep the colours they were drawn with;
    /// present downsamples any it cannot show, so RGB from a pane reaches
    /// a 256- or 16-colour terminal as its nearest palette entry and
    /// `none` presents no colour at all.
    pub fn setDepth(self: *Surface, depth: Mode) void {
        if (self.depth == depth) return;
        self.depth = depth;
        self.damage = .{ .width = self.width, .height = self.height };
    }
    /// Whether views draw images, off at first. Turn it on only for a
    /// terminal that has the Kitty graphics protocol with Unicode
    /// placeholders. It shows none at a depth below `truecolor` either,
    /// because a cell's colour says which image it is.
    pub fn setImages(self: *Surface, on: bool) !void {
        if (self.images.on == on) return;
        self.images.on = on;
        try self.forgetImages();
    }
    /// The terminal may have lost the images it was sent. Draw every view
    /// again after this: that sends them again.
    pub fn forgetImages(self: *Surface) !void {
        try self.images.forget();
        self.damage = .{ .width = self.width, .height = self.height };
    }
    /// Deletes the images from the terminal, for when another program gets
    /// it. As after `forgetImages`, drawing the views sends them again.
    pub fn deleteImages(self: *Surface, writer: *std.Io.Writer) !void {
        self.damage = .{ .width = self.width, .height = self.height };
        try self.images.deleteAll(writer);
    }
    /// Has the next present delete the images from the terminal that none of
    /// `vts` holds. An image out of view otherwise stays there, so that it
    /// need not be sent again, until the space is needed. Pass every Vt whose
    /// view may come back.
    pub fn releaseImages(self: *Surface, vts: []const Vt) !void {
        try self.images.release(vts);
    }
    /// For a view: changes when what it drew of images is void. Null while
    /// no image can be drawn.
    pub fn imageEpoch(self: *const Surface) ?u64 {
        return if (self.images.on and self.depth == .truecolor) self.images.epoch else null;
    }
    fn mark(self: *Surface, r: Region) void {
        if (self.damage) |d| {
            const x = @min(d.x, r.x);
            const y = @min(d.y, r.y);
            self.damage = .{
                .x = x,
                .y = y,
                .width = @max(d.x + d.width, r.x + r.width) - x,
                .height = @max(d.y + d.height, r.y + r.height) - y,
            };
        } else self.damage = r;
    }
    pub fn clear(self: *Surface, region: Region, style: Style) !void {
        const right = @min(@as(u32, region.x) + region.width, self.width);
        const bottom = @min(@as(u32, region.y) + region.height, self.height);
        for (@min(region.y, self.height)..bottom) |y| for (@min(region.x, self.width)..right) |x| {
            try self.put(@intCast(x), @intCast(y), .{ .style = style });
        };
    }
    pub fn resize(self: *Surface, width: u16, height: u16) !void {
        if (width == self.width and height == self.height) return;
        var next = try Surface.init(self.allocator, width, height);
        errdefer freeCells(self.allocator, next.cells);
        for (0..@min(height, self.height)) |y| for (0..@min(width, self.width)) |x| {
            try next.put(@intCast(x), @intCast(y), self.get(@intCast(x), @intCast(y)).?);
        };
        freeCells(self.allocator, self.cells);
        next.backend = self.backend;
        next.cursor = self.cursor;
        next.cursor_moved = true;
        next.defaults = self.defaults;
        next.depth = self.depth;
        next.images = self.images;
        self.* = next;
    }
    /// Writes one line, grapheme-aware, clipping complete glyphs at the region edge.
    /// Content never fails: ill-formed UTF-8 becomes U+FFFD, and a grapheme
    /// holding CR, LF or ESC, or measured wider than 2, becomes U+FFFD of width 1.
    pub fn text(self: *Surface, region: Region, given: []const u8, style: Style) !void {
        if (region.height == 0 or region.y >= self.height) return;
        var owned: ?[]u8 = null;
        defer if (owned) |o| self.allocator.free(o);
        const value = if (std.unicode.utf8ValidateSlice(given)) given else blk: {
            warnOnce(.text_utf8, given);
            owned = try std.fmt.allocPrint(self.allocator, "{f}", .{std.unicode.fmtUtf8(given)});
            break :blk owned.?;
        };
        var iter = vaxis.unicode.graphemeIterator(value);
        var x: u32 = region.x;
        const right = @min(@as(u32, region.x) + region.width, self.width);
        while (iter.next()) |g| {
            var grapheme = g.bytes(value);
            const measured = vaxis.gwidth.gwidth(grapheme, .unicode);
            var width: u8 = @intCast(@min(measured, 2));
            if (std.mem.indexOfAny(u8, grapheme, "\r\n\x1b") != null) {
                warnOnce(.text_control, grapheme);
                grapheme = replacement;
                width = 1;
            } else if (measured > 2) {
                warnOnce(.text_width, grapheme);
                grapheme = replacement;
                width = 1;
            }
            if (width == 0) continue;
            if (x + width > right) break;
            try self.put(@intCast(x), region.y, .{
                .text = grapheme,
                .width = width,
                .style = style,
            });
            if (width == 2) try self.put(@intCast(x + 1), region.y, .{
                .text = "",
                .width = 0,
                .style = style,
            });
            x += width;
        }
    }
    /// Headless writer presentation; no /dev/tty or threads are opened.
    /// io and environment are needed on the first call only.
    pub fn present(
        self: *Surface,
        io: std.Io,
        env: *std.process.Environ.Map,
        writer: *std.Io.Writer,
    ) !void {
        if (self.damage == null and !self.cursor_moved and !self.images.pending()) return;
        const vx: *vaxis.Vaxis = if (self.backend) |ptr| @ptrCast(@alignCast(ptr)) else blk: {
            const ptr = try self.allocator.create(vaxis.Vaxis);
            errdefer self.allocator.destroy(ptr);
            ptr.* = try vaxis.init(io, self.allocator, env, .{});
            self.backend = ptr;
            break :blk ptr;
        };
        // vaxis keeps the cells it was given, so only damage is rewritten.
        var d = self.damage orelse Region{ .width = 0, .height = 0 };
        if (vx.window().width != self.width or vx.window().height != self.height) {
            try vx.resize(self.allocator, writer, .{
                .cols = self.width,
                .rows = self.height,
                .x_pixel = 0,
                .y_pixel = 0,
            });
            d = .{ .width = self.width, .height = self.height };
        }
        const win = vx.window();
        win.hideCursor();
        // A hidden cursor gets the host's default shape back.
        win.setCursorShape(.default);
        if (self.cursor) |pos| {
            if (pos.x < self.width and pos.y < self.height) {
                win.showCursor(pos.x, pos.y);
                win.setCursorShape(vaxisShape(pos.shape));
            }
        }
        for (d.y..@min(@as(u32, d.y) + d.height, self.height)) |y| {
            for (d.x..@min(@as(u32, d.x) + d.width, self.width)) |x| {
                const stored = self.cells[y * self.width + x];
                const cell = if (stored.image != null) self.imageCell(stored) else stored;
                win.writeCell(@intCast(x), @intCast(y), .{
                    .char = .{
                        .grapheme = if (cell.text.len == 0) " " else cell.text,
                        .width = cell.width,
                    },
                    .link = .{ .uri = cell.link },
                    .style = .{
                        .fg = self.toColor(
                            if (cell.style.fg == .default) self.defaults.fg else cell.style.fg,
                        ),
                        .bg = self.toColor(
                            if (cell.style.bg == .default) self.defaults.bg else cell.style.bg,
                        ),
                        .ul = self.toColor(cell.style.ul),
                        .ul_style = @fromBackingInt(@intCast(@backingInt(cell.style.underline))),
                        .bold = cell.style.bold,
                        .dim = cell.style.dim,
                        .italic = cell.style.italic,
                        .blink = cell.style.blink,
                        .reverse = cell.style.reverse,
                        .invisible = cell.style.invisible,
                        .strikethrough = cell.style.strikethrough,
                    },
                });
            }
        }
        self.render(vx, writer) catch |err| {
            vx.queueRefresh();
            // Every cell, or one out of the damage would name an image that
            // is gone.
            self.forgetImages() catch {};
            return err;
        };
        self.damage = null;
        self.cursor_moved = false;
    }
    fn render(self: *Surface, vx: *vaxis.Vaxis, writer: *std.Io.Writer) !void {
        self.images.beginFrame();
        if (self.images.by_id.count() != 0) for (self.cells) |cell| {
            if (cell.image) |image| self.images.mark(image.id, image.placement);
        };
        try self.images.beforeCells(writer);
        try vx.render(writer);
        try self.images.afterCells(writer);
    }
    /// The cell as the host needs it: the image in its text and colours. A
    /// space when the host does not have the image.
    fn imageCell(self: *const Surface, cell: Cell) Cell {
        const image = cell.image.?;
        const id = image.id;
        if (self.imageEpoch() == null or !self.images.has(id)) return .{
            .text = " ",
            .style = .{ .bg = image.bg },
        };
        return .{
            .text = cell.text,
            .style = .{
                .fg = .{ .rgb = .{ @truncate(id >> 16), @truncate(id >> 8), @truncate(id) } },
                .bg = image.bg,
                .ul = .{ .index = image.placement },
            },
        };
    }
    fn freeCells(allocator: std.mem.Allocator, cells: []Cell) void {
        for (cells) |cell| {
            allocator.free(cell.text);
            allocator.free(cell.link);
        }
        allocator.free(cells);
    }
    fn toColor(self: *const Surface, color: types.Color) vaxis.Color {
        return switch (self.depth.downsample(color)) {
            .default => .default,
            .index => |i| .{ .index = i },
            .rgb => |rgb| .{ .rgb = rgb },
        };
    }
};
/// What a surface draws in place of content it cannot show.
const replacement = std.unicode.replacement_character_utf8[0..];
const log = std.log.scoped(.surface);
/// The checks that replace content; each one is logged the first time only.
const Check = enum {
    cell_width,
    cell_utf8,
    cell_control,
    link_control,
    text_utf8,
    text_control,
    text_width,
};
var warned: [std.enums.values(Check).len]std.atomic.Value(bool) = @splat(.init(false));
fn warnOnce(check: Check, bytes: []const u8) void {
    if (warned[@backingInt(check)].swap(true, .monotonic)) return;
    const shown = bytes[0..@min(bytes.len, 64)];
    log.warn(
        "replaced content that failed the {s} check ({d} bytes): {x}",
        .{ @tagName(check), bytes.len, shown },
    );
}
/// vaxis writes DECSCUSR with the enum's value, once per change.
fn vaxisShape(shape: types.CursorShape) vaxis.Cell.CursorShape {
    return switch (shape.kind) {
        .default => .default,
        .block => if (shape.blink) .block_blink else .block,
        .underline => if (shape.blink) .underline_blink else .underline,
        .bar => if (shape.blink) .beam_blink else .beam,
    };
}
test "surface owns strings and clips damage" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var surface = try Surface.init(a, 4, 2);
    defer surface.deinit(&out.writer);
    surface.damage = null;
    var buf = [_]u8{'a'};
    try surface.put(1, 1, .{ .text = &buf });
    buf[0] = 'z';
    try std.testing.expectEqualStrings("a", surface.get(1, 1).?.text);
    try std.testing.expectEqual(@as(u16, 1), surface.damage.?.width);
    try surface.clear(.{ .x = 3, .y = 1, .width = 65535, .height = 65535 }, .{});
    try surface.resize(2, 2);
    try std.testing.expectEqualStrings("a", surface.get(1, 1).?.text);
}
test "writer output replays Unicode styles and damage through headless VT" {
    const a = std.testing.allocator;
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var surface = try Surface.init(a, 12, 3);
    defer surface.deinit(&out.writer);
    try surface.text(
        .{ .width = 12, .height = 1 },
        "界e\xcc\x81",
        .{ .fg = .{ .index = 1 }, .bold = true },
    );
    surface.setCursor(.{ .x = 3, .y = 1 });
    try surface.present(std.testing.io, &env, &out.writer);
    const first = out.written().len;
    try surface.present(std.testing.io, &env, &out.writer);
    try std.testing.expectEqual(first, out.written().len);
    var vt = try Vt.init(a, .{ .cols = 12, .rows = 3 });
    defer vt.deinit();
    try vt.feed("\x1b[3;1Hdirty\x1b[H");
    try vt.feed(out.written());
    const cell = try vt.readCell(a, vt.rows().epoch, vt.rows().active, 0);
    defer a.free(cell.text);
    try std.testing.expectEqualStrings("界", cell.text);
    try std.testing.expect(cell.style.bold);
    const blank = try vt.readCell(a, vt.rows().epoch, vt.rows().active + 2, 0);
    defer a.free(blank.text);
    try std.testing.expectEqualStrings(" ", blank.text);
    try std.testing.expect(vt.cursor().visible);
    try std.testing.expectEqual(@as(u16, 3), vt.cursor().x);
    try surface.put(0, 1, .{ .text = "x" });
    try surface.present(std.testing.io, &env, &out.writer);
    try std.testing.expect(out.written().len > first);
    try vt.feed(out.written()[first..]);
    const changed = try vt.readCell(a, vt.rows().epoch, vt.rows().active + 1, 0);
    defer a.free(changed.text);
    try std.testing.expectEqualStrings("x", changed.text);
    try surface.resize(20, 5);
    try surface.present(std.testing.io, &env, &out.writer);
}
test "the cursor shape reaches the host once per change, and a hidden cursor gets the host's default" {
    const a = std.testing.allocator;
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var surface = try Surface.init(a, 8, 2);
    defer surface.deinit(&out.writer);
    var host = try Vt.init(a, .{ .cols = 8, .rows = 2 });
    defer host.deinit();
    const steps = [_]struct { ?Surface.Cursor, types.CursorShape }{
        .{ .{ .x = 1, .y = 0, .shape = .{ .kind = .bar } }, .{ .kind = .bar } },
        .{ .{ .x = 2, .y = 0, .shape = .{ .kind = .bar } }, .{ .kind = .bar } },
        .{
            .{ .x = 2, .y = 0, .shape = .{ .kind = .block, .blink = true } },
            .{ .kind = .block, .blink = true },
        },
        .{ .{ .x = 2, .y = 0, .shape = .{ .kind = .underline } }, .{ .kind = .underline } },
        .{ null, .{} },
        .{ .{ .x = 0, .y = 1 }, .{} },
    };
    for (steps) |step| {
        surface.setCursor(step[0]);
        const before = out.written().len;
        try surface.present(std.testing.io, &env, &out.writer);
        try host.feed(out.written()[before..]);
        try std.testing.expectEqual(step[1], try host.cursorShape());
    }
    // Only the move: no DECSCUSR is written again.
    surface.setCursor(.{ .x = 1, .y = 1 });
    const before = out.written().len;
    try surface.present(std.testing.io, &env, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written()[before..], " q") == null);
}
test "default colours present on default-coloured cells only, and leave the cells alone" {
    const a = std.testing.allocator;
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var surface = try Surface.init(a, 4, 1);
    defer surface.deinit(&out.writer);
    try surface.put(0, 0, .{ .text = "a", .width = 1 });
    try surface.put(1, 0, .{
        .text = "b",
        .width = 1,
        .style = .{ .fg = .{ .rgb = .{ 9, 9, 9 } }, .bg = .{ .rgb = .{ 8, 8, 8 } } },
    });
    surface.setDefaults(.{ .fg = .{ .rgb = .{ 1, 2, 3 } }, .bg = .{ .rgb = .{ 4, 5, 6 } } });
    try surface.present(std.testing.io, &env, &out.writer);
    try std.testing.expectEqual(types.Color.default, surface.get(0, 0).?.style.bg);
    var vt = try Vt.init(a, .{ .cols = 4, .rows = 1 });
    defer vt.deinit();
    try vt.feed(out.written());
    const row = vt.rows().active;
    const expectCell = struct {
        fn at(
            v: *Vt,
            al: std.mem.Allocator,
            r: u64,
            x: u16,
            fg: types.Color,
            bg: types.Color,
        ) !void {
            const cell = try v.readCell(al, v.rows().epoch, r, x);
            defer al.free(cell.text);
            try std.testing.expectEqual(fg, cell.style.fg);
            try std.testing.expectEqual(bg, cell.style.bg);
        }
    }.at;
    try expectCell(&vt, a, row, 0, .{ .rgb = .{ 1, 2, 3 } }, .{ .rgb = .{ 4, 5, 6 } });
    try expectCell(&vt, a, row, 1, .{ .rgb = .{ 9, 9, 9 } }, .{ .rgb = .{ 8, 8, 8 } });
    // An empty cell gets the ground too, and it survives a resize.
    try expectCell(&vt, a, row, 3, .{ .rgb = .{ 1, 2, 3 } }, .{ .rgb = .{ 4, 5, 6 } });
    try surface.resize(5, 1);
    try std.testing.expectEqual(types.Color{ .rgb = .{ 4, 5, 6 } }, surface.defaults.bg);
    // Changing them redraws every cell, with no cell having changed.
    try surface.present(std.testing.io, &env, &out.writer);
    surface.setDefaults(.{ .fg = .{ .rgb = .{ 1, 2, 3 } }, .bg = .{ .rgb = .{ 7, 7, 7 } } });
    try std.testing.expectEqual(@as(u16, 5), surface.damage.?.width);
    const before = out.written().len;
    try surface.present(std.testing.io, &env, &out.writer);
    try vt.resize(5, 1);
    try vt.feed(out.written()[before..]);
    try expectCell(&vt, a, vt.rows().active, 3, .{ .rgb = .{ 1, 2, 3 } }, .{ .rgb = .{ 7, 7, 7 } });
}
test "without default colours a surface leaves them to the terminal" {
    const a = std.testing.allocator;
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var surface = try Surface.init(a, 4, 1);
    defer surface.deinit(&out.writer);
    try surface.put(0, 0, .{ .text = "a", .width = 1 });
    surface.setDefaults(.{});
    try surface.present(std.testing.io, &env, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "48;2") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "38;2") == null);
}
test "failed presentation retains damage and redraws on retry" {
    const a = std.testing.allocator;
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var surface = try Surface.init(a, 8, 2);
    defer surface.deinit(&out.writer);
    try surface.text(.{ .width = 8, .height = 1 }, "first", .{});
    try surface.present(std.testing.io, &env, &out.writer);
    try surface.put(0, 0, .{ .text = "z" });
    var failed: std.Io.Writer = .failing;
    try std.testing.expectError(error.WriteFailed, surface.present(std.testing.io, &env, &failed));
    try std.testing.expect(surface.damage != null);
    const before = out.written().len;
    try surface.present(std.testing.io, &env, &out.writer);
    try std.testing.expectEqual(@as(?Region, null), surface.damage);
    try std.testing.expect(out.written().len > before);
}
test "a surface downsamples RGB for the depth it presents to" {
    const a = std.testing.allocator;
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    const red: types.Color = .{ .rgb = .{ 0xfc, 0x30, 0x2e } };
    const cases = [_]struct { Mode, types.Color }{
        .{ .truecolor, red },
        .{ .ansi256, .{ .index = 202 } },
        .{ .ansi16, .{ .index = 9 } },
        .{ .none, .default },
    };
    for (cases) |case| {
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        var surface = try Surface.init(a, 2, 1);
        defer surface.deinit(&out.writer);
        try surface.put(0, 0, .{ .text = "a", .width = 1, .style = .{ .fg = red, .bg = red } });
        surface.setDepth(case[0]);
        try surface.present(std.testing.io, &env, &out.writer);
        try std.testing.expectEqual(red, surface.get(0, 0).?.style.fg);
        var vt = try Vt.init(a, .{ .cols = 2, .rows = 1 });
        defer vt.deinit();
        try vt.feed(out.written());
        const cell = try vt.readCell(a, vt.rows().epoch, vt.rows().active, 0);
        defer a.free(cell.text);
        try std.testing.expectEqual(case[1], cell.style.fg);
        try std.testing.expectEqual(case[1], cell.style.bg);
    }
}
/// The replacement warning is expected in a test that draws bad content. A
/// passing test that writes to stderr is shown as a failed command by
/// `zig build test`, so keep it quiet. The runner does not reset the level
/// between tests: the caller restores the returned level with `defer`.
fn quietReplacementWarning() std.log.Level {
    const level = std.testing.log_level;
    std.testing.log_level = .err;
    return level;
}
test "put draws invalid UTF-8 as U+FFFD and keeps the width" {
    const level = quietReplacementWarning();
    defer std.testing.log_level = level;
    const a = std.testing.allocator;
    var surface = try Surface.init(a, 4, 1);
    var out: std.Io.Writer = .failing;
    defer surface.deinit(&out);
    try surface.put(0, 0, .{ .text = "\xff\xfe", .width = 1 });
    try std.testing.expectEqualStrings(replacement, surface.get(0, 0).?.text);
    try std.testing.expectEqual(@as(u8, 1), surface.get(0, 0).?.width);
}
test "put draws a cell wider than 2 as U+FFFD of width 1" {
    const level = quietReplacementWarning();
    defer std.testing.log_level = level;
    const a = std.testing.allocator;
    var surface = try Surface.init(a, 4, 1);
    var out: std.Io.Writer = .failing;
    defer surface.deinit(&out);
    try surface.put(0, 0, .{ .text = "abc", .width = 3 });
    try std.testing.expectEqualStrings(replacement, surface.get(0, 0).?.text);
    try std.testing.expectEqual(@as(u8, 1), surface.get(0, 0).?.width);
    // Logged at warn the first time; later ones are not logged again.
    try std.testing.expect(warned[@backingInt(Check.cell_width)].load(.monotonic));
}
test "put draws text holding CR, LF or ESC as U+FFFD and keeps the width" {
    const level = quietReplacementWarning();
    defer std.testing.log_level = level;
    const a = std.testing.allocator;
    var surface = try Surface.init(a, 4, 1);
    var out: std.Io.Writer = .failing;
    defer surface.deinit(&out);
    for ([_][]const u8{ "a\r", "\n", "\x1b[2J" }, 0..) |bad, x| {
        try surface.put(@intCast(x), 0, .{ .text = bad, .width = 1 });
        try std.testing.expectEqualStrings(replacement, surface.get(@intCast(x), 0).?.text);
        try std.testing.expectEqual(@as(u8, 1), surface.get(@intCast(x), 0).?.width);
    }
    try surface.put(3, 0, .{ .text = "z", .width = 1 });
    try std.testing.expectEqualStrings("z", surface.get(3, 0).?.text);
}
test "a cell put back with a new style keeps its link" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var surface = try Surface.init(a, 1, 1);
    defer surface.deinit(&out.writer);
    try surface.put(0, 0, .{ .text = "a", .link = "https://x" });
    var cell = surface.get(0, 0).?;
    cell.style.reverse = true;
    try surface.put(0, 0, cell);
    try std.testing.expectEqualStrings("a", surface.get(0, 0).?.text);
    try std.testing.expectEqualStrings("https://x", surface.get(0, 0).?.link);
    try std.testing.expect(surface.get(0, 0).?.style.reverse);
}
test "put drops a link that holds a control character" {
    const level = quietReplacementWarning();
    defer std.testing.log_level = level;
    const a = std.testing.allocator;
    var surface = try Surface.init(a, 4, 1);
    var out: std.Io.Writer = .failing;
    defer surface.deinit(&out);
    try surface.put(0, 0, .{ .text = "a", .link = "https://x\x1b]8;;\x07" });
    try std.testing.expectEqualStrings("a", surface.get(0, 0).?.text);
    try std.testing.expectEqualStrings("", surface.get(0, 0).?.link);
    try surface.put(1, 0, .{ .text = "b", .link = "https://x" });
    try std.testing.expectEqualStrings("https://x", surface.get(1, 0).?.link);
}
test "text draws invalid UTF-8 as U+FFFD" {
    const level = quietReplacementWarning();
    defer std.testing.log_level = level;
    const a = std.testing.allocator;
    var surface = try Surface.init(a, 4, 1);
    var out: std.Io.Writer = .failing;
    defer surface.deinit(&out);
    try surface.text(.{ .width = 4, .height = 1 }, "a\xffb", .{});
    try std.testing.expectEqualStrings("a", surface.get(0, 0).?.text);
    try std.testing.expectEqualStrings(replacement, surface.get(1, 0).?.text);
    try std.testing.expectEqualStrings("b", surface.get(2, 0).?.text);
}
test "text draws a grapheme holding CR, LF or ESC as U+FFFD of width 1" {
    const level = quietReplacementWarning();
    defer std.testing.log_level = level;
    const a = std.testing.allocator;
    var surface = try Surface.init(a, 8, 1);
    var out: std.Io.Writer = .failing;
    defer surface.deinit(&out);
    try surface.text(.{ .width = 8, .height = 1 }, "a\r\nb\x1bc界", .{});
    const want = [_][]const u8{ "a", replacement, "b", replacement, "c", "界", "" };
    for (want, 0..) |w, x| try std.testing.expectEqualStrings(
        w,
        surface.get(@intCast(x), 0).?.text,
    );
    try std.testing.expectEqual(@as(u8, 2), surface.get(5, 0).?.width);
    try std.testing.expectEqual(@as(u8, 0), surface.get(6, 0).?.width);
}
