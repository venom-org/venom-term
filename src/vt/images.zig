//! Images that programs send with the Kitty graphics protocol: how much a
//! Vt stores, the PNG decoder libghostty-vt calls, and what a screen needs
//! to draw them (`placements` and `image`). libghostty parses the protocol
//! and holds the pixels. Animations show their current frame: nothing here
//! plays them.
const std = @import("std");
const c = @import("ghostty_c");
const core = @import("core.zig");
const placeholder = @import("placeholder.zig");
const png = @import("png.zig");
const scrollback = @import("scrollback.zig");
const Impl = core.Impl;
const Error = core.Error;
const check = core.check;

/// One rectangle of an image on the screen. Draw them in the order given.
pub const Placement = struct {
    /// The id the program gave the image. `Vt.image` takes it.
    id: u32,
    /// The image's `generation`: with the same value the pixels are the same.
    generation: u64,
    /// Negative: text is drawn over the image.
    z: i32,
    /// The top left cell, counted from the first row and column asked for.
    /// Negative when the image starts above or left of them.
    row: i32,
    col: i32,
    /// The cells it covers, which may reach past the last row and column.
    cols: u32,
    rows: u32,
    /// Where the image starts inside its top left cell, in pixels.
    x_offset: u32,
    y_offset: u32,
    /// The size to draw it at, in pixels of the Vt's cell size.
    width: u32,
    height: u32,
    /// The part of the image to draw, in the image's own pixels.
    source: Source,
    /// Set for placeholder cells that the program printed: which cells of the
    /// image they are. Such an image comes as one placement for each run of
    /// cells in a row, and the source and size of each are rounded. To draw
    /// the runs so that they fit together, fit the whole image into `Part`.
    part: ?Part = null,

    pub const Source = struct { x: u32, y: u32, width: u32, height: u32 };
    /// The whole image, centred in `cols` by `rows` cells with its aspect
    /// ratio kept; the placement's top left cell is the one at `row`, `col`.
    pub const Part = struct { cols: u32, rows: u32, row: u16, col: u16 };
};

/// A stored image, uncompressed, row by row from the top left.
pub const Image = struct {
    width: u32,
    height: u32,
    format: Format,
    /// Changes whenever the pixels do. Never zero, and never the same for
    /// two images, in any Vt of the process.
    generation: u64,
    /// Borrowed until the next change of the Vt.
    pixels: []const u8,

    pub const Format = enum {
        gray,
        gray_alpha,
        rgb,
        rgba,

        pub fn bytesPerPixel(self: Format) u8 {
            return switch (self) {
                .gray => 1,
                .gray_alpha => 2,
                .rgb => 3,
                .rgba => 4,
            };
        }
    };
};

// ---- Limits ----

/// Stores up to `limit` bytes of pixels for each of the two screens. Zero
/// turns the protocol off and deletes every image: libghostty then drops
/// each graphics command, the query included, so a program that asks sees
/// no support.
pub fn setLimit(p: *Impl, limit: u64) Error!void {
    try check(c.ghostty_terminal_set(
        p.terminal,
        c.GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_STORAGE_LIMIT,
        &limit,
    ));
    p.image_bytes = limit;
    p.max_image_alloc = maxAlloc(limit);
}

/// Allows pixels in the command itself only. A program must not make this
/// process read files or shared memory by naming them. libghostty's
/// defaults are the same; this does not rely on it.
pub fn refuseFiles(p: *Impl) Error!void {
    const off = false;
    for ([_]c.GhosttyTerminalOption{
        c.GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_MEDIUM_FILE,
        c.GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_MEDIUM_SHARED_MEM,
    }) |medium| try check(c.ghostty_terminal_set(p.terminal, medium, &off));
    try check(c.ghostty_terminal_set(
        p.terminal,
        c.GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_MEDIUM_TEMP_FILE,
        null,
    ));
}

/// The largest byte buffer a program's output may make libghostty allocate.
/// libghostty checks the storage limit only once it holds an image's pixels,
/// up to 400 MB of them, so `Impl` refuses larger buffers during a feed.
/// Lists grow by half more than they need, and a clipboard write may hold
/// 64 MiB, so the bound leaves room for both.
fn maxAlloc(limit: u64) usize {
    const clipboard = 64 * 1024 * 1024;
    const need = std.math.cast(usize, @max(limit, clipboard)) orelse return std.math.maxInt(usize);
    return need +| need / 2 +| 64 * 1024;
}

/// After a refused buffer libghostty may wait for the rest of the image
/// forever and take every later one for it. A command that names a file ends
/// that; it is refused itself, and `q=2` keeps it from answering. The parser
/// must be at ground.
pub fn abandonLoad(p: *Impl) void {
    const command = "\x1b_Ga=t,t=f,q=2;AAAA\x1b\\";
    c.ghostty_terminal_vt_write(p.terminal, command, command.len);
}

/// How many images, and how many placements, a Vt holds at most. The byte
/// limit does not bound them: an image may be one pixel and a placement is
/// free, but libghostty walks every placement for each new one.
pub const max_count = 4096;
/// Bytes of escape sequences between two counts. The shortest command that
/// adds one is over 10 bytes, so no more than about 3,000 come in between.
pub const count_interval = 32 * 1024;

/// Counts what is stored once `count_interval` bytes went to a screen, and
/// deletes every image when a program went over `max_count`: libghostty offers
/// no way to find the oldest. `bytes` were just written, with the alternate
/// screen active before them or not. Placements can be counted on the active
/// screen only, so a count due on the other one waits until it is back.
pub fn boundCount(p: *Impl, alternate: bool, bytes: usize) Error!void {
    if (p.image_bytes == 0) return;
    p.uncounted_bytes[@intFromBool(alternate)] += bytes;
    const uncounted = &p.uncounted_bytes[@intFromBool(p.onAlternate())];
    if (uncounted.* < count_interval) return;
    uncounted.* = 0;
    if (!tooManyBuffers(p) and try placementCount(p) <= max_count) return;
    const limit = p.image_bytes;
    try setLimit(p, 0);
    try setLimit(p, limit);
}

/// A compressed page of history is a byte buffer too, and no image.
fn tooManyBuffers(p: *Impl) bool {
    return p.byte_buffers > max_count and
        p.byte_buffers - max_count > scrollback.usage(p.terminal).primary_pages;
}

/// Placements stored for the active screen, in view or not. A program adds
/// them there only.
fn placementCount(p: *Impl) Error!usize {
    if (try storageEmpty(p)) return 0;
    var it: c.GhosttyKittyGraphicsPlacementIterator = null;
    try check(c.ghostty_kitty_graphics_placement_iterator_new(&p.ca, &it));
    defer c.ghostty_kitty_graphics_placement_iterator_free(it);
    try check(c.ghostty_kitty_graphics_get(
        try storage(p),
        c.GHOSTTY_KITTY_GRAPHICS_DATA_PLACEMENT_ITERATOR,
        @ptrCast(&it),
    ));
    var n: usize = 0;
    while (c.ghostty_kitty_graphics_placement_next(it)) n += 1;
    return n;
}

// ---- PNG ----

const Install = enum(u8) { no, running, done };
var install_state: std.atomic.Value(Install) = .init(.no);

/// Gives libghostty the PNG decoder, once for the process. libghostty reads
/// the setting without a lock, so this must come before any use of a
/// terminal: `Impl.create` calls it.
pub fn installDecoder() void {
    if (install_state.load(.acquire) == .done) return;
    if (install_state.cmpxchgStrong(.no, .running, .acquire, .acquire) == null) {
        _ = c.ghostty_sys_set(c.GHOSTTY_SYS_OPT_DECODE_PNG, @ptrCast(&decodePng));
        install_state.store(.done, .release);
        return;
    }
    while (install_state.load(.acquire) != .done) std.atomic.spinLoopHint();
}

/// Runs inside a feed. libghostty does not say for which terminal, so the
/// feed does (`core.feeding`), and that Vt's limit holds before any memory
/// for pixels is allocated.
fn decodePng(
    _: ?*anyopaque,
    allocator: [*c]const c.GhosttyAllocator,
    data: [*c]const u8,
    len: usize,
    out: [*c]c.GhosttySysImage,
) callconv(.c) bool {
    const p = core.feeding orelse return false;
    if (len == 0) return false;
    const limit = std.math.cast(usize, p.image_bytes) orelse std.math.maxInt(usize);
    const parsed = png.parse(data[0..len], limit) catch return false;
    const size = parsed.pixelBytes();
    const pixels = c.ghostty_alloc(allocator, size) orelse return false;
    parsed.decode(p.allocator, pixels[0..size]) catch {
        c.ghostty_free(allocator, pixels, size);
        return false;
    };
    out.* = .{ .width = parsed.width, .height = parsed.height, .data = pixels, .data_len = size };
    return true;
}

// ---- Reading ----

/// Changes whenever `placements` of the active area may have. Call
/// `syncChanges` first.
pub fn generation(p: *Impl) Error!u64 {
    var value: u64 = 0;
    try check(c.ghostty_render_state_get(
        p.render,
        c.GHOSTTY_RENDER_STATE_DATA_IMAGE_PLACEMENTS_GENERATION,
        &value,
    ));
    return value;
}

/// The placements in the screen's rows from `above` rows over the active
/// area on, as many rows as the screen has; or from `below` rows under its
/// first. One of the two is zero. The caller frees them.
pub fn placements(
    p: *Impl,
    allocator: std.mem.Allocator,
    above: u64,
    below: u64,
) Error![]Placement {
    std.debug.assert(above == 0 or below == 0);
    // Before the viewport moves: it folds the damage the live view needs.
    try p.syncChanges();
    if (try storageEmpty(p)) return allocator.alloc(Placement, 0);
    if (below > 0) {
        const live = try list(p, allocator, p.render);
        defer allocator.free(live);
        return from(allocator, live, below);
    }
    if (above == 0) return list(p, allocator, p.render);

    // libghostty positions images in its viewport only. Nothing else here
    // moves the viewport, so it goes back to the active area at once.
    var state: c.GhosttyRenderState = null;
    try check(c.ghostty_render_state_new(&p.ca, &state));
    defer c.ghostty_render_state_free(state);
    try scroll(p, .{
        .tag = c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA,
        .value = .{ .delta = -(std.math.cast(isize, above) orelse return error.InvalidValue) },
    });
    defer scroll(p, .{
        .tag = c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM,
        .value = .{ .delta = 0 },
    }) catch unreachable;
    // The update takes damage flags away from the live view's state. There
    // are none left for the rows both show: the sync above took them.
    try check(c.ghostty_render_state_update(state, p.terminal));
    return list(p, allocator, state);
}

/// The placements that reach row `first` of the view they are in, with their
/// rows counted from there.
fn from(allocator: std.mem.Allocator, live: []const Placement, first: u64) Error![]Placement {
    var out: std.ArrayList(Placement) = .empty;
    errdefer out.deinit(allocator);
    for (live) |at| {
        if (@as(i64, at.row) + at.rows <= first) continue;
        var moved = at;
        // `first` is above the image's last row, so the difference fits.
        moved.row -= @intCast(first);
        try out.append(allocator, moved);
    }
    return out.toOwnedSlice(allocator);
}

fn scroll(p: *Impl, behavior: c.GhosttyTerminalScrollViewport) Error!void {
    try check(c.ghostty_terminal_scroll_viewport(p.terminal, behavior));
}

fn storage(p: *Impl) Error!c.GhosttyKittyGraphics {
    var graphics: c.GhosttyKittyGraphics = null;
    try check(c.ghostty_terminal_get(
        p.terminal,
        c.GHOSTTY_TERMINAL_DATA_KITTY_GRAPHICS,
        @ptrCast(&graphics),
    ));
    return graphics;
}

/// True when no program has touched the active screen's images.
fn storageEmpty(p: *Impl) Error!bool {
    var value: u64 = 0;
    try check(c.ghostty_kitty_graphics_get(
        try storage(p),
        c.GHOSTTY_KITTY_GRAPHICS_DATA_GENERATION,
        &value,
    ));
    return value == 0;
}

fn list(
    p: *Impl,
    allocator: std.mem.Allocator,
    state: c.GhosttyRenderState,
) Error![]Placement {
    var it: c.GhosttyRenderStateImageIterator = null;
    try check(c.ghostty_render_state_image_iterator_new(&p.ca, &it));
    defer c.ghostty_render_state_image_iterator_free(it);
    try check(c.ghostty_render_state_get(
        state,
        c.GHOSTTY_RENDER_STATE_DATA_IMAGE_ITERATOR,
        @ptrCast(&it),
    ));
    var out: std.ArrayList(Placement) = .empty;
    errdefer out.deinit(allocator);
    var grids: ?Grids = null;
    defer if (grids) |*g| g.deinit(allocator);
    while (c.ghostty_render_state_image_iterator_next(it)) {
        var next = try placement(it);
        var kind: c.GhosttyRenderStateKittyPlacementKind = 0;
        try check(c.ghostty_render_state_image_get(
            it,
            c.GHOSTTY_RENDER_STATE_IMAGE_DATA_KITTY_KIND,
            &kind,
        ));
        if (kind == c.GHOSTTY_RENDER_STATE_KITTY_PLACEMENT_KIND_VIRTUAL) {
            var id: u32 = 0;
            try check(c.ghostty_render_state_image_get(
                it,
                c.GHOSTTY_RENDER_STATE_IMAGE_DATA_KITTY_PLACEMENT_ID,
                &id,
            ));
            if (grids == null) grids = try virtualGrids(p, allocator);
            next.part = try partOf(p, next, grids.?.get(.{ .image = next.id, .placement = id }));
        }
        try out.append(allocator, next);
    }
    std.mem.sort(Placement, out.items, {}, drawnBefore);
    return out.toOwnedSlice(allocator);
}

/// The sizes programs gave their virtual placements, in cells; zero is unset.
/// Placement 0 stands for the one that cells naming none show.
const Grids = std.AutoHashMapUnmanaged(
    struct { image: u32, placement: u32 },
    VirtualGrid,
);
const VirtualGrid = struct { cols: u32, rows: u32, id: u32 };

fn virtualGrids(p: *Impl, allocator: std.mem.Allocator) Error!Grids {
    var grids: Grids = .empty;
    errdefer grids.deinit(allocator);
    var it: c.GhosttyKittyGraphicsPlacementIterator = null;
    try check(c.ghostty_kitty_graphics_placement_iterator_new(&p.ca, &it));
    defer c.ghostty_kitty_graphics_placement_iterator_free(it);
    try check(c.ghostty_kitty_graphics_get(
        try storage(p),
        c.GHOSTTY_KITTY_GRAPHICS_DATA_PLACEMENT_ITERATOR,
        @ptrCast(&it),
    ));
    while (c.ghostty_kitty_graphics_placement_next(it)) {
        var virtual = false;
        var image_id: u32 = 0;
        var id: u32 = 0;
        var cols: u32 = 0;
        var rows: u32 = 0;
        inline for (.{
            .{ &virtual, c.GHOSTTY_KITTY_GRAPHICS_PLACEMENT_DATA_IS_VIRTUAL },
            .{ &image_id, c.GHOSTTY_KITTY_GRAPHICS_PLACEMENT_DATA_IMAGE_ID },
            .{ &id, c.GHOSTTY_KITTY_GRAPHICS_PLACEMENT_DATA_PLACEMENT_ID },
            .{ &cols, c.GHOSTTY_KITTY_GRAPHICS_PLACEMENT_DATA_COLUMNS },
            .{ &rows, c.GHOSTTY_KITTY_GRAPHICS_PLACEMENT_DATA_ROWS },
        }) |field| try check(c.ghostty_kitty_graphics_placement_get(it, field[1], field[0]));
        if (!virtual) continue;
        if (id != 0) try grids.put(
            allocator,
            .{ .image = image_id, .placement = id },
            .{ .cols = cols, .rows = rows, .id = id },
        );
        const any = try grids.getOrPut(allocator, .{ .image = image_id, .placement = 0 });
        if (!any.found_existing or preferred(id, any.value_ptr.id)) {
            any.value_ptr.* = .{ .cols = cols, .rows = rows, .id = id };
        }
    }
    return grids;
}

/// libghostty's choice among an image's virtual placements: the lowest id.
/// Its API does not tell an id the program gave from one it made up, which it
/// would take last; that matters only when an image has both.
fn preferred(id: u32, over: u32) bool {
    return id < over;
}

/// Which cells of the image the run `at` shows, from its first cell.
fn partOf(p: *Impl, at: Placement, grid: ?VirtualGrid) Error!?Placement.Part {
    const size = grid orelse return null;
    const picture = (try image(p, at.id)) orelse return null;
    if (p.cell.width == 0 or p.cell.height == 0) return null;
    // The viewport is where the placement was read, scrolled back or not.
    const point: c.GhosttyPoint = .{
        .tag = c.GHOSTTY_POINT_TAG_VIEWPORT,
        .value = .{ .coordinate = .{
            .x = std.math.cast(u16, at.col) orelse return null,
            .y = std.math.cast(u32, at.row) orelse return null,
        } },
    };
    var ref: c.GhosttyGridRef = std.mem.zeroes(c.GhosttyGridRef);
    try check(c.ghostty_terminal_grid_ref(p.terminal, point, &ref));
    var cps: [16]u32 = undefined;
    var count: usize = 0;
    const got = c.ghostty_grid_ref_graphemes(&ref, &cps, cps.len, &count);
    if (got == c.GHOSTTY_OUT_OF_SPACE) return null;
    try check(got);
    // A mark that is missing at the start of a run, or is none, means 0.
    return .{
        .cols = if (size.cols != 0) size.cols else divCeil(picture.width, p.cell.width),
        .rows = if (size.rows != 0) size.rows else divCeil(picture.height, p.cell.height),
        .row = if (count > 1) placeholder.index(cps[1]) orelse 0 else 0,
        .col = if (count > 2) placeholder.index(cps[2]) orelse 0 else 0,
    };
}

fn divCeil(a: u32, b: u32) u32 {
    return std.math.divCeil(u32, a, b) catch unreachable;
}

fn drawnBefore(_: void, a: Placement, b: Placement) bool {
    if (a.z != b.z) return a.z < b.z;
    return a.id < b.id;
}

fn placement(it: c.GhosttyRenderStateImageIterator) Error!Placement {
    var out: Placement = undefined;
    out.part = null;
    inline for (.{
        .{ &out.id, c.GHOSTTY_RENDER_STATE_IMAGE_DATA_IMAGE_ID },
        .{ &out.generation, c.GHOSTTY_RENDER_STATE_IMAGE_DATA_IMAGE_GENERATION },
        .{ &out.z, c.GHOSTTY_RENDER_STATE_IMAGE_DATA_Z },
        .{ &out.row, c.GHOSTTY_RENDER_STATE_IMAGE_DATA_VIEWPORT_ROW },
        .{ &out.col, c.GHOSTTY_RENDER_STATE_IMAGE_DATA_VIEWPORT_COL },
        .{ &out.cols, c.GHOSTTY_RENDER_STATE_IMAGE_DATA_GRID_COLS },
        .{ &out.rows, c.GHOSTTY_RENDER_STATE_IMAGE_DATA_GRID_ROWS },
        .{ &out.x_offset, c.GHOSTTY_RENDER_STATE_IMAGE_DATA_CELL_OFFSET_X },
        .{ &out.y_offset, c.GHOSTTY_RENDER_STATE_IMAGE_DATA_CELL_OFFSET_Y },
        .{ &out.width, c.GHOSTTY_RENDER_STATE_IMAGE_DATA_PIXEL_WIDTH },
        .{ &out.height, c.GHOSTTY_RENDER_STATE_IMAGE_DATA_PIXEL_HEIGHT },
        .{ &out.source.x, c.GHOSTTY_RENDER_STATE_IMAGE_DATA_SOURCE_X },
        .{ &out.source.y, c.GHOSTTY_RENDER_STATE_IMAGE_DATA_SOURCE_Y },
        .{ &out.source.width, c.GHOSTTY_RENDER_STATE_IMAGE_DATA_SOURCE_WIDTH },
        .{ &out.source.height, c.GHOSTTY_RENDER_STATE_IMAGE_DATA_SOURCE_HEIGHT },
    }) |field| try check(c.ghostty_render_state_image_get(it, field[1], field[0]));
    return out;
}

/// The active screen's image `id`, or null when there is none or its pixels
/// have not arrived yet.
pub fn image(p: *Impl, id: u32) Error!?Image {
    const handle = c.ghostty_kitty_graphics_image(try storage(p), id) orelse return null;
    var pixels: c.GhosttyString = undefined;
    const got = c.ghostty_kitty_graphics_image_get(
        handle,
        c.GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_PIXELS,
        &pixels,
    );
    if (got == c.GHOSTTY_NO_VALUE) return null;
    try check(got);
    var out: Image = undefined;
    var format: c.GhosttyKittyImageFormat = c.GHOSTTY_KITTY_IMAGE_FORMAT_RGB;
    inline for (.{
        .{ &out.width, c.GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_WIDTH },
        .{ &out.height, c.GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_HEIGHT },
        .{ &out.generation, c.GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_GENERATION },
        .{ &format, c.GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_FORMAT },
    }) |field| try check(c.ghostty_kitty_graphics_image_get(handle, field[1], field[0]));
    out.format = switch (format) {
        c.GHOSTTY_KITTY_IMAGE_FORMAT_GRAY => .gray,
        c.GHOSTTY_KITTY_IMAGE_FORMAT_GRAY_ALPHA => .gray_alpha,
        c.GHOSTTY_KITTY_IMAGE_FORMAT_RGB => .rgb,
        c.GHOSTTY_KITTY_IMAGE_FORMAT_RGBA => .rgba,
        else => return error.Backend,
    };
    out.pixels = pixels.ptr[0..pixels.len];
    return out;
}
