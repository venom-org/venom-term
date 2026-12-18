//! A completion dropdown for a single-line `TextInput`: a short list of
//! candidates drawn under the input (above it when there is no room
//! below), the typed part of each highlighted.
//!
//! The dropdown is generic over a `Source`, which turns the input's text
//! and cursor into candidates and the span of text they replace
//! (`PathSource` completes directory and file paths). It does not own the
//! input: the caller routes each key to `handleKey` first and, when it
//! returns null, to the input, then calls `refresh` after the input
//! reports `edited` (typing refilters and reopens the list) and `close`
//! after `moved`:
//!
//! ```zig
//! if (try dropdown.handleKey(&input, key) == null) {
//!     if (try input.handleKey(key)) |action| switch (action) {
//!         .edited => try dropdown.refresh(&input),
//!         .moved => dropdown.close(),
//!         .submit => {},
//!     };
//! }
//! ```
//!
//! Keys while the list is open: ↑/↓ and Ctrl-P/Ctrl-N move the selection,
//! Tab completes the candidates' common prefix or, when there is none to
//! add or the selection was moved, accepts the selected candidate, and Esc
//! closes the list (but not the form). Accepting refreshes, so a source
//! can offer the next level at once. While the list is closed every key,
//! Tab and Esc included, is the caller's. Enter is always the caller's; a
//! form that wants Enter to accept calls `accept`.
//!
//! Draw it after the rest of the form, with the region the input was drawn
//! in: it draws over whatever is below or above.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types");
const Region = types.Region;
const Key = types.Input.Key;
const Surface = @import("../surface.zig").Surface;
const theme_mod = @import("theme.zig");
const Theme = theme_mod.Theme;
const text = @import("text.zig");
const Span = text.Span;
const keys = @import("keys.zig");
const list = @import("list.zig");
const TextInput = @import("input.zig").TextInput;
const testing = @import("testing.zig");

/// What a source offers for the input's text.
pub const Completion = struct {
    /// The byte span of the text that a candidate replaces.
    start: usize,
    end: usize,
    /// In display order, each the full replacement for `start..end`.
    items: []const []const u8,

    pub const none: Completion = .{ .start = 0, .end = 0, .items = &.{} };
};

/// Turns the input's text into candidates. Implementations allocate the
/// candidates in `arena`, which lives until the next `refresh`. A source
/// fails only when out of memory; anything else (a missing directory, say)
/// is no candidates.
pub const Source = struct {
    ctx: *const anyopaque,
    completeFn: *const fn (
        ctx: *const anyopaque,
        arena: Allocator,
        str: []const u8,
        cursor: usize,
    ) Allocator.Error!Completion,

    pub fn complete(
        self: Source,
        arena: Allocator,
        str: []const u8,
        cursor: usize,
    ) Allocator.Error!Completion {
        return self.completeFn(self.ctx, arena, str, cursor);
    }
};

pub const Action = enum {
    /// The selection moved.
    moved,
    /// The input's text changed (a candidate or a common prefix went in).
    edited,
    /// Esc closed the list.
    closed,
};

pub const Options = struct {
    /// The most rows shown at once; the list scrolls to its selection.
    max_rows: u16 = 8,
};

pub const Dropdown = struct {
    source: Source,
    opts: Options,
    /// Holds what the source returned, until the next refresh.
    arena: std.heap.ArenaAllocator,
    found: Completion = .none,
    /// The input's text from `found.start` to the cursor at the last
    /// refresh: the part of each candidate that is highlighted.
    typed: []const u8 = "",
    open: bool = false,
    selected: usize = 0,
    /// The selection was moved since the last refresh, so Tab takes it
    /// instead of the common prefix.
    picked: bool = false,
    /// First visible candidate.
    top: usize = 0,
    /// Region of the last draw; empty when nothing was drawn.
    area: Region = .{ .width = 0, .height = 0 },

    pub fn init(gpa: Allocator, source: Source, opts: Options) Dropdown {
        return .{ .source = source, .opts = opts, .arena = .init(gpa) };
    }

    pub fn deinit(self: *Dropdown) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Open, with something to show.
    pub fn isOpen(self: *const Dropdown) bool {
        return self.open and self.found.items.len > 0;
    }

    /// The candidates of the last refresh, open or not.
    pub fn candidates(self: *const Dropdown) []const []const u8 {
        return self.found.items;
    }

    /// The selected candidate while the list is open.
    pub fn selection(self: *const Dropdown) ?[]const u8 {
        return if (self.isOpen()) self.found.items[self.selected] else null;
    }

    /// Asks the source again for the input's current text and opens the
    /// list when there are candidates. The selection goes back to the first.
    pub fn refresh(self: *Dropdown, input: *const TextInput) Allocator.Error!void {
        self.found = .none;
        self.typed = "";
        _ = self.arena.reset(.retain_capacity);
        const arena = self.arena.allocator();
        const str = input.value();
        const cursor = @min(input.cursor, str.len);
        var found = try self.source.complete(arena, str, cursor);
        found.end = @min(found.end, str.len);
        found.start = @min(found.start, found.end);
        self.found = found;
        if (found.start <= cursor) self.typed = try arena.dupe(u8, str[found.start..cursor]);
        self.open = found.items.len > 0;
        self.selected = 0;
        self.picked = false;
        self.top = 0;
    }

    pub fn close(self: *Dropdown) void {
        self.open = false;
    }

    /// Puts the selected candidate into the input in place of the span it
    /// replaces, then refreshes. Does nothing while the list is closed.
    pub fn accept(self: *Dropdown, input: *TextInput) !void {
        const item = self.selection() orelse return;
        try input.replace(self.found.start, self.found.end, item);
        try self.refresh(input);
    }

    /// Extends the typed part to the candidates' common prefix when that
    /// adds something and the cursor ends the span. Returns false if not.
    fn completePrefix(self: *Dropdown, input: *TextInput) !bool {
        const items = self.found.items;
        if (self.picked or items.len < 2 or input.cursor != self.found.end) return false;
        const prefix = commonPrefix(items);
        if (prefix.len <= self.typed.len) return false;
        if (!std.mem.startsWith(u8, prefix, self.typed)) return false;
        try input.replace(self.found.start, self.found.end, prefix);
        try self.refresh(input);
        return true;
    }

    fn move(self: *Dropdown, delta: isize) void {
        const last: isize = @intCast(self.found.items.len - 1);
        const at: isize = @intCast(self.selected);
        self.selected = @intCast(std.math.clamp(at + delta, 0, last));
        self.picked = true;
    }

    /// Applies a key while the list is open. Returns null for keys that
    /// are the caller's (every key while the list is closed).
    pub fn handleKey(self: *Dropdown, input: *TextInput, key: Key) !?Action {
        if (!keys.pressed(key) or !self.isOpen()) return null;
        if (keys.named(key, .up) or keys.ctrl(key, 'p')) {
            self.move(-1);
            return .moved;
        }
        if (keys.named(key, .down) or keys.ctrl(key, 'n')) {
            self.move(1);
            return .moved;
        }
        if (keys.named(key, .escape)) {
            self.close();
            return .closed;
        }
        if (keys.named(key, .tab)) {
            if (!try self.completePrefix(input)) try self.accept(input);
            return .edited;
        }
        return null;
    }

    /// Where the list goes for an input drawn in `anchor`: below it when
    /// it fits there or there is no more room above, else above.
    fn place(self: *const Dropdown, surface: *const Surface, anchor: Region) Region {
        const want: u16 = @intCast(@min(self.found.items.len, self.opts.max_rows));
        const bottom: u32 = @as(u32, anchor.y) + anchor.height;
        const below: u16 = @intCast(@as(u32, surface.height) -| bottom);
        const above: u16 = @min(anchor.y, surface.height);
        const width = @min(anchor.width, surface.width -| anchor.x);
        if (below >= want or below >= above) {
            return .{
                .x = anchor.x,
                .y = @intCast(@min(bottom, surface.height)),
                .width = width,
                .height = @min(want, below),
            };
        }
        const height = @min(want, above);
        return .{ .x = anchor.x, .y = anchor.y - height, .width = width, .height = height };
    }

    /// Draws the open list next to the input drawn in `anchor`, as wide as
    /// it. Draws nothing while the list is closed.
    pub fn draw(self: *Dropdown, surface: *Surface, anchor: Region, theme: *const Theme) !void {
        self.area = .{ .x = anchor.x, .y = anchor.y, .width = 0, .height = 0 };
        if (!self.isOpen()) return;
        const region = self.place(surface, anchor);
        if (region.width == 0 or region.height == 0) return;
        self.area = region;
        self.top = list.scrollTop(.{
            .top = self.top,
            .selected = self.selected,
            .count = self.found.items.len,
            .room = region.height,
        }, {}, list.oneLine);

        const blank = theme.style(.normal);
        const sel_style = theme.style(.selection);
        for (0..region.height) |row| {
            const y = region.y + @as(u16, @intCast(row));
            const i = self.top + row;
            if (i >= self.found.items.len) {
                const line: Region = .{ .x = region.x, .y = y, .width = region.width, .height = 1 };
                try surface.clear(line, blank);
                continue;
            }
            const is_sel = i == self.selected;
            const fill = if (is_sel) theme_mod.overlay(blank, sel_style) else blank;
            // A one-column gutter marks the selection.
            try surface.put(
                region.x,
                y,
                if (is_sel) .{ .text = "▌", .style = theme.style(.accent) } else .{ .style = fill },
            );
            const item = self.found.items[i];
            const hl = if (std.mem.startsWith(u8, item, self.typed)) self.typed.len else 0;
            const spans = [_]Span{
                .{ .text = item[0..hl], .role = .accent },
                .{ .text = item[hl..] },
            };
            _ = try text.drawSpans(surface, region.x + 1, y, region.width - 1, &spans, theme, .{
                .overlay = if (is_sel) sel_style else null,
                .ellipsis = true,
                .fill = fill,
            });
        }
    }
};

/// The longest prefix all `items` share, cut back to a UTF-8 boundary.
fn commonPrefix(items: []const []const u8) []const u8 {
    if (items.len == 0) return "";
    var n = items[0].len;
    for (items[1..]) |item| n = @min(n, std.mem.indexOfDiff(u8, items[0], item) orelse n);
    // Never end inside a multi-byte sequence.
    while (n > 0 and n < items[0].len and items[0][n] & 0xc0 == 0x80) n -= 1;
    return items[0][0..n];
}

/// A source over a fixed word list: the words that start with the text
/// before the cursor, replacing the whole text.
const Words = struct {
    words: []const []const u8,

    fn source(self: *const Words) Source {
        return .{ .ctx = self, .completeFn = complete };
    }

    fn complete(
        ctx: *const anyopaque,
        arena: Allocator,
        str: []const u8,
        cursor: usize,
    ) Allocator.Error!Completion {
        const self: *const Words = @ptrCast(@alignCast(ctx));
        var out: std.ArrayList([]const u8) = .empty;
        for (self.words) |w| {
            if (std.mem.startsWith(u8, w, str[0..cursor])) try out.append(arena, w);
        }
        return .{ .start = 0, .end = str.len, .items = out.items };
    }
};

/// Routes a key as the file comment shows a caller doing it.
fn press(dropdown: *Dropdown, input: *TextInput, key: Key) !void {
    if (try dropdown.handleKey(input, key) != null) return;
    if (try input.handleKey(key)) |action| switch (action) {
        .edited => try dropdown.refresh(input),
        .moved => dropdown.close(),
        .submit => {},
    };
}

fn typeText(dropdown: *Dropdown, input: *TextInput, str: []const u8) !void {
    for (str) |c| try press(dropdown, input, keys.testKey(c, .{}));
}

const NK = types.Input.NamedKey;

test "commonPrefix stops where the candidates differ, on a UTF-8 boundary" {
    const Case = struct { items: []const []const u8, want: []const u8 };
    const cases = [_]Case{
        .{ .items = &.{}, .want = "" },
        .{ .items = &.{"one"}, .want = "one" },
        .{ .items = &.{ "venom", "venomx", "venom-term" }, .want = "venom" },
        .{ .items = &.{ "abc", "xyz" }, .want = "" },
        // é is C3 A9, è is C3 A8: the shared C3 is not a prefix.
        .{ .items = &.{ "café", "cafè" }, .want = "caf" },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case.want, commonPrefix(case.items));
}

test "handleKey: what each key does while the list is open and closed" {
    const a = std.testing.allocator;
    const words: Words = .{ .words = &.{ "alpha", "alps", "amber", "beta" } };
    const up = keys.testNamed(.up);
    const down = keys.testNamed(.down);
    const tab = keys.testNamed(.tab);
    const esc = keys.testNamed(.escape);
    const enter = keys.testNamed(.enter);
    const ctrl_n = keys.testKey('n', .{ .ctrl = true });
    const ctrl_p = keys.testKey('p', .{ .ctrl = true });
    const shift_tab = keys.testKey(@backingInt(NK.tab), .{ .shift = true });
    const x = keys.testKey('x', .{});
    // From the typed text, with the list open, after `keys`: what the last
    // key returned, the input's text and the selection.
    const Case = struct {
        typed: []const u8,
        keys: []const Key,
        want: ?Action,
        text: []const u8,
        sel: ?[]const u8,
    };
    const cases = [_]Case{
        .{ .typed = "a", .keys = &.{down}, .want = .moved, .text = "a", .sel = "alps" },
        .{ .typed = "a", .keys = &.{ctrl_n}, .want = .moved, .text = "a", .sel = "alps" },
        // The selection stops at either end.
        .{ .typed = "a", .keys = &.{up}, .want = .moved, .text = "a", .sel = "alpha" },
        .{
            .typed = "a",
            .keys = &.{ down, down, ctrl_n },
            .want = .moved,
            .text = "a",
            .sel = "amber",
        },
        .{ .typed = "a", .keys = &.{ down, ctrl_p }, .want = .moved, .text = "a", .sel = "alpha" },
        // Tab with no common prefix to add accepts the selection.
        .{ .typed = "a", .keys = &.{tab}, .want = .edited, .text = "alpha", .sel = "alpha" },
        .{
            .typed = "a",
            .keys = &.{ down, down, tab },
            .want = .edited,
            .text = "amber",
            .sel = "amber",
        },
        // Tab completes the common prefix and keeps the list open.
        .{ .typed = "al", .keys = &.{tab}, .want = .edited, .text = "alp", .sel = "alpha" },
        // A moved selection wins over the common prefix.
        .{ .typed = "al", .keys = &.{ down, tab }, .want = .edited, .text = "alps", .sel = "alps" },
        // Esc closes the list; then Esc, Tab and the arrows are the caller's.
        .{ .typed = "a", .keys = &.{esc}, .want = .closed, .text = "a", .sel = null },
        .{ .typed = "a", .keys = &.{ esc, esc }, .want = null, .text = "a", .sel = null },
        .{ .typed = "a", .keys = &.{ esc, tab }, .want = null, .text = "a", .sel = null },
        .{ .typed = "a", .keys = &.{ esc, down }, .want = null, .text = "a", .sel = null },
        // Keys the list doesn't use go to the caller, and it stays open.
        .{ .typed = "a", .keys = &.{enter}, .want = null, .text = "a", .sel = "alpha" },
        .{ .typed = "a", .keys = &.{x}, .want = null, .text = "a", .sel = "alpha" },
        .{ .typed = "a", .keys = &.{shift_tab}, .want = null, .text = "a", .sel = "alpha" },
        // Nothing matches: the list is closed, so Tab is the caller's.
        .{ .typed = "q", .keys = &.{tab}, .want = null, .text = "q", .sel = null },
    };
    for (cases) |case| {
        errdefer std.debug.print("case \"{s}\" after {d} keys\n", .{ case.typed, case.keys.len });
        var input = TextInput.init(a, .{});
        defer input.deinit();
        var dropdown = Dropdown.init(a, words.source(), .{});
        defer dropdown.deinit();
        try typeText(&dropdown, &input, case.typed);
        var got: ?Action = null;
        for (case.keys) |key| got = try dropdown.handleKey(&input, key);
        try std.testing.expectEqual(case.want, got);
        try std.testing.expectEqualStrings(case.text, input.value());
        if (case.sel) |want| {
            try std.testing.expectEqualStrings(want, dropdown.selection().?);
        } else try std.testing.expect(dropdown.selection() == null);
    }
}

test "typing refilters and reopens; a key release does nothing" {
    const a = std.testing.allocator;
    const words: Words = .{ .words = &.{ "alpha", "alps", "amber" } };
    var input = TextInput.init(a, .{});
    defer input.deinit();
    var dropdown = Dropdown.init(a, words.source(), .{});
    defer dropdown.deinit();
    try typeText(&dropdown, &input, "a");
    try std.testing.expectEqual(@as(usize, 3), dropdown.candidates().len);
    try press(&dropdown, &input, keys.testNamed(.escape));
    try std.testing.expect(!dropdown.isOpen());
    try typeText(&dropdown, &input, "l");
    try std.testing.expect(dropdown.isOpen());
    try std.testing.expectEqual(@as(usize, 2), dropdown.candidates().len);
    var release = keys.testNamed(.down);
    release.action = .release;
    try std.testing.expectEqual(@as(?Action, null), try dropdown.handleKey(&input, release));
    try std.testing.expectEqualStrings("alpha", dropdown.selection().?);
    // A cursor move closes it, as the routing above does.
    try press(&dropdown, &input, keys.testNamed(.left));
    try std.testing.expect(!dropdown.isOpen());
}

test "draw: below the input, above when there is no room, scrolled to the selection" {
    const a = std.testing.allocator;
    var discard: std.Io.Writer.Discarding = .init(&.{});
    var surface = try Surface.init(a, 12, 6);
    defer surface.deinit(&discard.writer);
    const theme: Theme = .default;
    const words: Words = .{ .words = &.{ "alpha", "alps", "amber", "apple" } };
    var input = TextInput.init(a, .{});
    defer input.deinit();
    var dropdown = Dropdown.init(a, words.source(), .{ .max_rows = 3 });
    defer dropdown.deinit();
    try typeText(&dropdown, &input, "a");

    // Below: rows 1 to 3, the typed part in the accent, the first selected.
    try dropdown.draw(&surface, .{ .x = 1, .y = 0, .width = 8, .height = 1 }, &theme);
    try std.testing.expectEqual(Region{ .x = 1, .y = 1, .width = 8, .height = 3 }, dropdown.area);
    const want_below = [_][]const u8{ " ▌alpha", "  alps", "  amber" };
    for (want_below, 1..) |want, y| {
        const row = try testing.rowText(a, &surface, @intCast(y));
        defer a.free(row);
        try std.testing.expectEqualStrings(want, row);
    }
    try std.testing.expectEqual(theme.style(.accent).fg, surface.get(2, 1).?.style.fg);
    try std.testing.expectEqual(theme.style(.normal).fg, surface.get(3, 1).?.style.fg);
    try std.testing.expectEqual(theme.style(.selection).bg, surface.get(4, 1).?.style.bg);
    try std.testing.expect(!std.meta.eql(theme.style(.selection).bg, surface.get(4, 2).?.style.bg));

    // Above: the input on the last row; moving past the third scrolls.
    for (0..3) |_| try press(&dropdown, &input, keys.testNamed(.down));
    try dropdown.draw(&surface, .{ .x = 0, .y = 5, .width = 12, .height = 1 }, &theme);
    try std.testing.expectEqual(Region{ .x = 0, .y = 2, .width = 12, .height = 3 }, dropdown.area);
    const want_above = [_][]const u8{ " alps", " amber", "▌apple" };
    for (want_above, 2..) |want, y| {
        const row = try testing.rowText(a, &surface, @intCast(y));
        defer a.free(row);
        try std.testing.expectEqualStrings(want, row);
    }

    // Closed: nothing drawn.
    try press(&dropdown, &input, keys.testNamed(.escape));
    try dropdown.draw(&surface, .{ .x = 0, .y = 5, .width = 12, .height = 1 }, &theme);
    try std.testing.expectEqual(@as(u16, 0), dropdown.area.height);
}
