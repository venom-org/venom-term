//! The images a Surface has on its host terminal, sent with the Kitty
//! graphics protocol: which are there, the commands that send and delete
//! them, and the pixels cut to what a placeholder can show. The pixels are
//! not kept: after `forget` a view has to `show` its images again.
const std = @import("std");
const Vt = @import("vt").Vt;
const placeholder = @import("vt").placeholder;

const Allocator = std.mem.Allocator;
const Source = Vt.ImagePlacement.Source;

/// The most bytes of pixels on the host at a time. kitty and Ghostty keep
/// about 320 MiB and then delete images themselves, visible ones too.
pub const max_bytes = 256 * 1024 * 1024;
/// The most images on the host at a time. Each crop of an image is one there,
/// and a small one hardly counts in bytes.
pub const max_count = 4096;
/// For how many presents an unsent image is kept though no view showed it.
/// Whatever hides it may present too, between two draws of its view.
pub const max_unsent = 120;
/// The largest side a terminal takes.
const max_side = 10_000;
/// Raw bytes in one command: 4096 of base64, the protocol's limit.
const chunk = 3072;

pub const HostImages = struct {
    allocator: Allocator,
    /// Whether the host can show images; see `Surface.setImages`.
    on: bool = false,
    /// Changes whenever what views drew before is void.
    epoch: u64 = 1,
    by_id: std.AutoArrayHashMapUnmanaged(u32, Entry) = .empty,
    by_key: std.AutoHashMapUnmanaged(Key, u32) = .empty,
    /// Images the host still has and nothing needs.
    deletes: std.ArrayList(u32) = .empty,
    /// Pixels of every entry, sent or waiting.
    bytes: usize = 0,
    /// Goes on for the Surface's life, so an old cell never names a new image.
    last_id: u32 = first_id,
    /// Counts the images refused for want of room, which a view may get later.
    refused: u64 = 0,
    /// Counts presents.
    frame: u64 = 2,

    /// Above the ids that programs outside this Surface tend to pick.
    const first_id = 0x760000;

    /// What the host needs a copy of its own for.
    const Key = struct {
        generation: u64,
        cut: Cut,
    };
    const Entry = struct {
        key: Key,
        /// In the Vt it came from, for `release`.
        origin: Origin,
        size: usize,
        /// The commands that send the pixels, until a present wrote them.
        upload: ?[]u8,
        /// The `frame` in which it was last drawn or shown.
        used: u64,
        released: bool = false,
        /// Index plus one is the placement id.
        grids: std.ArrayList(Grid) = .empty,
    };
    const Grid = struct {
        cols: u16,
        rows: u16,
        used: u64,
        sent: bool = false,
    };
    const Origin = struct { vt: *anyopaque, screen: Vt.Screen, id: u32 };

    /// What a cell needs to name a part of an image.
    pub const Shown = struct { id: u32, placement: u8 };

    pub fn deinit(self: *HostImages) void {
        self.clear();
        self.by_id.deinit(self.allocator);
        self.by_key.deinit(self.allocator);
        self.deletes.deinit(self.allocator);
        self.* = undefined;
    }

    /// The image of placement `p` of `vt`, sent by the next present when the
    /// host does not have it. Null when it cannot be shown: its pixels are
    /// gone, or it does not fit `max_bytes` with the others in view.
    pub fn show(self: *HostImages, vt: Vt, p: Vt.ImagePlacement) !?Shown {
        if (p.cols == 0 or p.rows == 0) return null;
        const image = (try vt.image(p.id)) orelse return null;
        const cut = Cut.of(p, image, vt.cellSize()) orelse return null;
        const key: Key = .{ .generation = image.generation, .cut = cut };
        const origin: Origin = .{ .vt = vt.impl, .screen = vt.screen(), .id = p.id };
        const id = self.by_key.get(key) orelse
            (try self.add(key, origin, image)) orelse return null;
        const entry = self.by_id.getPtr(id).?;
        entry.origin = origin;
        entry.used = self.frame;
        entry.released = false;
        const cols: u16 = @intCast(@min(if (p.part) |part| part.cols else p.cols, placeholder.max));
        const rows: u16 = @intCast(@min(if (p.part) |part| part.rows else p.rows, placeholder.max));
        const placement = try self.grid(entry, cols, rows) orelse return null;
        return .{ .id = id, .placement = placement };
    }

    fn add(self: *HostImages, key: Key, origin: Origin, image: Vt.Image) !?u32 {
        const a = self.allocator;
        // Terminals keep RGB as RGBA.
        const size = @as(usize, key.cut.width) * key.cut.height * 4;
        if (!try self.makeRoom(size)) {
            self.refused += 1;
            return null;
        }
        try self.by_id.ensureUnusedCapacity(a, 1);
        try self.by_key.ensureUnusedCapacity(a, 1);
        const id = self.nextId();
        const upload = try encode(a, id, key.cut, image);
        self.by_key.putAssumeCapacity(key, id);
        self.by_id.putAssumeCapacity(id, .{
            .key = key,
            .origin = origin,
            .size = size,
            .upload = upload,
            .used = self.frame,
        });
        self.bytes += size;
        return id;
    }

    /// Ids have 24 bits, what a cell's colour holds.
    fn nextId(self: *HostImages) u32 {
        while (true) {
            self.last_id = if (self.last_id == 0xffffff) 1 else self.last_id + 1;
            if (!self.by_id.contains(self.last_id)) return self.last_id;
        }
    }

    /// The placement id for a size in cells. One that no cell uses is taken
    /// over; the host then changes its size.
    fn grid(self: *HostImages, entry: *Entry, cols: u16, rows: u16) !?u8 {
        var free: ?usize = null;
        for (entry.grids.items, 0..) |*g, i| {
            if (g.cols == cols and g.rows == rows) {
                g.used = self.frame;
                return @intCast(i + 1);
            }
            if (!self.inUse(g.used)) free = i;
        }
        const new: Grid = .{ .cols = cols, .rows = rows, .used = self.frame };
        if (free) |i| {
            entry.grids.items[i] = new;
            return @intCast(i + 1);
        }
        if (entry.grids.items.len == std.math.maxInt(u8)) return null;
        try entry.grids.append(self.allocator, new);
        return @intCast(entry.grids.items.len);
    }

    /// Drawn since the last present, or in view at it.
    fn inUse(self: *const HostImages, used: u64) bool {
        return used + 1 >= self.frame;
    }

    /// Deletes images out of view, the oldest first, until one more of `size`
    /// bytes fits.
    fn makeRoom(self: *HostImages, size: usize) !bool {
        if (size > max_bytes) return false;
        while (self.bytes + size > max_bytes or self.by_id.count() >= max_count) {
            var oldest: ?usize = null;
            for (self.by_id.values(), 0..) |e, i| {
                if (self.inUse(e.used)) continue;
                if (oldest == null or e.used < self.by_id.values()[oldest.?].used) oldest = i;
            }
            try self.remove(oldest orelse return false);
        }
        return true;
    }

    fn remove(self: *HostImages, index: usize) !void {
        const entry = &self.by_id.values()[index];
        if (entry.upload == null) {
            try self.deletes.append(self.allocator, self.by_id.keys()[index]);
        }
        self.bytes -= entry.size;
        _ = self.by_key.remove(entry.key);
        self.freeEntry(entry);
        self.by_id.swapRemoveAt(index);
    }

    fn freeEntry(self: *HostImages, entry: *Entry) void {
        if (entry.upload) |u| self.allocator.free(u);
        entry.grids.deinit(self.allocator);
    }

    /// See `Surface.releaseImages`.
    pub fn release(self: *HostImages, vts: []const Vt) !void {
        for (self.by_id.values()) |*entry| {
            entry.released = for (vts) |vt| {
                const from = entry.origin;
                // Only the active screen's images can be read.
                if (vt.impl == from.vt and vt.screen() != from.screen) break false;
                const image = (try vt.image(from.id)) orelse continue;
                if (image.generation == entry.key.generation) break false;
            } else true;
        }
    }

    /// The host may have lost the images: views have to show them again. The
    /// next present deletes what it still has.
    pub fn forget(self: *HostImages) !void {
        for (self.by_id.keys(), self.by_id.values()) |id, e| {
            if (e.upload == null) try self.deletes.append(self.allocator, id);
        }
        self.clear();
        self.epoch += 1;
    }

    /// Deletes all that was sent, now, and forgets it.
    pub fn deleteAll(self: *HostImages, w: *std.Io.Writer) !void {
        // Also when the write fails: what the host has is not known then.
        defer {
            self.clear();
            self.deletes.clearRetainingCapacity();
            self.epoch += 1;
        }
        try self.writeDeletes(w);
        for (self.by_id.keys(), self.by_id.values()) |id, e| {
            if (e.upload == null) try writeDelete(w, id);
        }
    }

    fn clear(self: *HostImages) void {
        for (self.by_id.values()) |*entry| self.freeEntry(entry);
        self.by_id.clearRetainingCapacity();
        self.by_key.clearRetainingCapacity();
        self.bytes = 0;
    }

    pub fn has(self: *const HostImages, id: u32) bool {
        return self.by_id.contains(id);
    }

    /// Something for a present to do though no cell changed.
    pub fn pending(self: *const HostImages) bool {
        if (self.deletes.items.len != 0) return true;
        return for (self.by_id.values()) |e| {
            if (e.released and e.used != self.frame) break true;
        } else false;
    }

    /// Notes that a cell of this frame shows the image.
    pub fn mark(self: *HostImages, id: u32, placement: u8) void {
        const entry = self.by_id.getPtr(id) orelse return;
        entry.used = self.frame;
        const grids = entry.grids.items;
        if (placement == 0 or placement > grids.len) return;
        grids[placement - 1].used = self.frame;
    }

    /// Starts a frame: `mark` every image cell, then `beforeCells`, the
    /// cells, `afterCells`.
    pub fn beginFrame(self: *HostImages) void {
        self.frame += 1;
    }

    /// Writes what the frame's cells need on the host. An image that is wholly
    /// drawn over is not sent. Its commands are kept while a view goes on
    /// showing it, or each draw would encode it again, and dropped once no
    /// view did for `max_unsent` presents.
    pub fn beforeCells(self: *HostImages, w: *std.Io.Writer) !void {
        try self.writeDeletes(w);
        var i: usize = 0;
        while (i < self.by_id.count()) {
            const id = self.by_id.keys()[i];
            const entry = &self.by_id.values()[i];
            if (entry.used != self.frame) {
                if (entry.upload != null and entry.used + max_unsent < self.frame) {
                    try self.remove(i);
                } else i += 1;
                continue;
            }
            if (entry.upload) |bytes| {
                try w.writeAll(bytes);
                self.allocator.free(bytes);
                entry.upload = null;
            }
            for (entry.grids.items, 1..) |*g, placement| {
                if (g.sent or g.used != self.frame) continue;
                try w.print(
                    "\x1b_Ga=p,U=1,q=2,i={d},p={d},c={d},r={d}\x1b\\",
                    .{ id, placement, g.cols, g.rows },
                );
                g.sent = true;
            }
            i += 1;
        }
    }

    /// Deletes the released images, whose cells the frame has just replaced.
    pub fn afterCells(self: *HostImages, w: *std.Io.Writer) !void {
        var i: usize = 0;
        while (i < self.by_id.count()) {
            const entry = &self.by_id.values()[i];
            if (entry.released and entry.used != self.frame) try self.remove(i) else i += 1;
        }
        try self.writeDeletes(w);
    }

    fn writeDeletes(self: *HostImages, w: *std.Io.Writer) !void {
        for (self.deletes.items) |id| try writeDelete(w, id);
        self.deletes.clearRetainingCapacity();
    }

    fn writeDelete(w: *std.Io.Writer, id: u32) !void {
        try w.print("\x1b_Ga=d,d=I,q=2,i={d}\x1b\\", .{id});
    }
};

/// The part of an image to send, and the transparent space around it. A
/// placeholder shows a whole image, centred in its cells with its aspect
/// ratio kept, so a source rectangle and an offset go into the pixels.
const Cut = struct {
    source: Source,
    /// The size to send; larger than the source when there is an offset.
    width: u32,
    height: u32,
    /// Where the source starts in it.
    left: u32 = 0,
    top: u32 = 0,

    fn of(p: Vt.ImagePlacement, image: Vt.Image, cell: Vt.CellSize) ?Cut {
        // The host fits the whole image as the pane does.
        if (p.part != null) return .{
            .source = .{ .x = 0, .y = 0, .width = image.width, .height = image.height },
            .width = image.width,
            .height = image.height,
        };
        const x = @min(p.source.x, image.width);
        const y = @min(p.source.y, image.height);
        const width = @min(p.source.width, image.width - x);
        const height = @min(p.source.height, image.height - y);
        if (width == 0 or height == 0 or width > max_side or height > max_side) return null;
        const source: Source = .{ .x = x, .y = y, .width = width, .height = height };
        const plain: Cut = .{ .source = source, .width = width, .height = height };
        if (p.x_offset == 0 and p.y_offset == 0) return plain;
        return plain.padded(p, cell) orelse plain;
    }

    /// All the placement's cells, in the image's own pixels. Null when that
    /// is out of proportion: a large image drawn small would grow without
    /// bound.
    fn padded(self: Cut, p: Vt.ImagePlacement, cell: Vt.CellSize) ?Cut {
        if (p.width == 0 or p.height == 0) return null;
        // Image pixels for one pixel on the screen, the same both ways.
        const scale = @max(ratio(self.width, p.width), ratio(self.height, p.height));
        const width = @round(asFloat(p.cols) * asFloat(cell.width) * scale);
        const height = @round(asFloat(p.rows) * asFloat(cell.height) * scale);
        if (width > max_side or height > max_side) return null;
        const area = asFloat(self.width) * asFloat(self.height);
        if (width * height > @max(4 * area, 1024 * 1024)) return null;
        const out: Cut = .{
            .source = self.source,
            .width = @intFromFloat(width),
            .height = @intFromFloat(height),
            .left = @intFromFloat(@min(@round(asFloat(p.x_offset) * scale), max_side)),
            .top = @intFromFloat(@min(@round(asFloat(p.y_offset) * scale), max_side)),
        };
        // Rounding, or a grid that does not hold the image.
        if (out.left + self.width > out.width or out.top + self.height > out.height) return null;
        return out;
    }

    fn isPadded(self: Cut) bool {
        return self.width != self.source.width or self.height != self.source.height;
    }

    /// Bytes for one pixel as it is sent: RGB or RGBA.
    fn channels(self: Cut, format: Vt.Image.Format) u8 {
        return switch (format) {
            .gray, .rgb => if (self.isPadded()) 4 else 3,
            .gray_alpha, .rgba => 4,
        };
    }

    fn bytes(self: Cut, format: Vt.Image.Format) usize {
        return @as(usize, self.width) * self.height * self.channels(format);
    }
};

fn asFloat(value: u32) f64 {
    return @floatFromInt(value);
}
fn ratio(value: u32, of: u32) f64 {
    return asFloat(value) / asFloat(of);
}

/// The commands that send the cut pixels as image `id`. `q=2` keeps the host
/// from answering.
fn encode(a: Allocator, id: u32, cut: Cut, image: Vt.Image) ![]u8 {
    const whole = cut.width == image.width and cut.height == image.height and !cut.isPadded();
    const channels = cut.channels(image.format);
    const as_is = whole and channels == image.format.bytesPerPixel();
    const pixels = if (as_is) image.pixels else try convert(a, cut, image);
    defer if (!as_is) a.free(pixels);

    const encoder = std.base64.standard.Encoder;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    const chunks = std.math.divCeil(usize, pixels.len, chunk) catch unreachable;
    try out.ensureTotalCapacityPrecise(a, 80 + encoder.calcSize(pixels.len) + chunks * 16);
    var at: usize = 0;
    while (at < pixels.len) {
        const part = pixels[at..@min(at + chunk, pixels.len)];
        const more = @intFromBool(at + part.len < pixels.len);
        if (at == 0) try out.print(
            a,
            "\x1b_Ga=t,q=2,f={d},s={d},v={d},i={d},m={d};",
            .{ @as(u16, channels) * 8, cut.width, cut.height, id, more },
        ) else try out.print(a, "\x1b_Gq=2,m={d};", .{more});
        _ = encoder.encode(try out.addManyAsSlice(a, encoder.calcSize(part.len)), part);
        try out.appendSlice(a, "\x1b\\");
        at += part.len;
    }
    return out.toOwnedSlice(a);
}

/// The cut as RGB or RGBA, transparent around the source.
fn convert(a: Allocator, cut: Cut, image: Vt.Image) ![]u8 {
    const to: usize = cut.channels(image.format);
    const from: usize = image.format.bytesPerPixel();
    const out = try a.alloc(u8, cut.bytes(image.format));
    if (cut.isPadded()) @memset(out, 0);
    for (0..cut.source.height) |y| {
        const in_at = ((cut.source.y + y) * image.width + cut.source.x) * from;
        const in = image.pixels[in_at..][0 .. cut.source.width * from];
        const out_at = ((cut.top + y) * cut.width + cut.left) * to;
        const row = out[out_at..][0 .. cut.source.width * to];
        if (from == to) {
            @memcpy(row, in);
            continue;
        }
        for (0..cut.source.width) |x| {
            const pixel = in[x * from ..][0..from];
            const target = row[x * to ..][0..to];
            switch (image.format) {
                .gray, .gray_alpha => @memset(target[0..3], pixel[0]),
                .rgb, .rgba => @memcpy(target[0..3], pixel[0..3]),
            }
            if (to == 4) target[3] = switch (image.format) {
                .gray, .rgb => 255,
                .gray_alpha => pixel[1],
                .rgba => pixel[3],
            };
        }
    }
    return out;
}

test {
    _ = @import("host_images_tests.zig");
}
