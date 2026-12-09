//! Leader popup, the part with no renderer: the key text and title it
//! shows, and when it is up. The client draws it, so a headless client core
//! can test its popup without libvaxis.
const std = @import("std");
const keys = @import("keys.zig");
const NamedKey = @import("types").Input.NamedKey;

/// A chord for a row: chord text, with arrows as glyphs and `escape` as `esc`
/// (`ctrl+←`). Allocates in `a` (an arena).
pub fn keyText(a: std.mem.Allocator, c: keys.Chord) ![]const u8 {
    const glyph: ?[]const u8 = if (c.cp == @backingInt(NamedKey.left))
        "←"
    else if (c.cp == @backingInt(NamedKey.down))
        "↓"
    else if (c.cp == @backingInt(NamedKey.up))
        "↑"
    else if (c.cp == @backingInt(NamedKey.right))
        "→"
    else if (c.cp == 27)
        "esc"
    else
        null;
    const full = try keys.chordText(a, c);
    const short = glyph orelse return full;
    const name = try keys.chordText(a, .{ .cp = c.cp });
    return std.fmt.allocPrint(a, "{s}{s}", .{ full[0 .. full.len - name.len], short });
}

/// `client › a › b`. `client` names who draws the popup: a product's popup
/// must name the product, so it cannot pass for the client's.
pub fn title(a: std.mem.Allocator, client: []const u8, path: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, client);
    for (path) |part| {
        if (out.items.len > 0) try out.appendSlice(a, " › ");
        try out.appendSlice(a, part);
    }
    return out.items;
}

/// When the popup is up. It holds no router: `State.of` reads what it
/// needs, and all times are in the router's clock, in milliseconds.
///
/// - After the first key of a sequence, or on entering a `once` map, it comes
///   up `menu_delay_ms` later, or at once for 0. A faster key restarts the
///   wait, so nobody who knows the keys sees it.
/// - Once up it stays up from level to level until nothing is pending, so
///   reading down a tree does not flicker.
pub const Timer = struct {
    shown: bool = false,
    due: ?i64 = null,
    last: State = .{},

    pub const State = struct {
        /// Something is pending (`Router.pending`).
        pending: bool = false,
        /// Keys typed in the pending sequence (`Router.seq.len`).
        level: u8 = 0,

        pub fn of(router: *const keys.Router) State {
            return .{ .pending = router.pending(), .level = router.seq.len };
        }
    };

    /// Call after anything that can change the router (`feed`, `tick`,
    /// `enter`, `reset`, `refocus`), and when `nextWake` passes; once per loop
    /// turn before drawing is simplest. Calling it more often changes nothing,
    /// but two keys fed between calls count as one. True when the frame is out
    /// of date: what the popup covered must be drawn again, then the popup if
    /// `visible`.
    pub fn sync(self: *Timer, state: State, delay_ms: u32, now: i64) bool {
        const before = self.shown;
        const was = self.last;
        self.last = state;
        if (!state.pending) {
            self.shown = false;
            self.due = null;
            return before;
        }
        const moved = state.level != was.level;
        if (!self.shown and (!was.pending or moved)) self.due = now +| delay_ms;
        if (self.due) |due| if (now >= due) {
            self.shown = true;
            self.due = null;
        };
        return before != self.shown or (self.shown and moved);
    }
    pub fn visible(self: *const Timer) bool {
        return self.shown;
    }
    /// When `sync` must run again; null when nothing is waiting, so an event
    /// loop need not wake for the popup, open or not.
    pub fn nextWake(self: *const Timer) ?i64 {
        return self.due;
    }
};

// ------------------------------------------------------------------- tests

const testing = std.testing;

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    km: keys.Keymap,
    router: keys.Router = .{},
    settings: keys.Settings = .{ .leader = keys.parseChord("ctrl+a").?, .timeout_ms = 0 },

    fn init(self: *Fixture) !void {
        self.* = .{ .arena = .init(testing.allocator), .km = .{} };
        const a = self.arena.allocator();
        const specs = keys.leader_binds ++ [_]keys.BindSpec{
            .{ .map = keys.main, .keys = "h", .do = "focus-left", .label = "focus left" },
            .{ .map = keys.main, .keys = "left", .do = "focus-left", .label = "focus left" },
            .{ .map = keys.main, .keys = "w n", .do = "pane.open", .label = "new" },
            .{ .map = keys.main, .keys = "escape", .do = "clear" },
            .{ .map = keys.main, .keys = "x", .exec = &.{"tool\xff"} },
            .{ .keys = "alt+w s", .do = "pane.split", .label = "split" },
        };
        const binds = try a.alloc(keys.Bind, specs.len);
        for (specs, binds) |s, *b| b.* = (try keys.parseBind(a, s, .{ .vars = self.settings.vars() })).ok;
        const levels = try a.alloc(keys.Level, 1);
        levels[0] = (try keys.parseLevel(a, .{ .map = keys.main, .keys = "w", .label = "workspace" }, .{})).ok;
        self.km = try keys.Keymap.resolve(a, binds, levels);
    }
    fn deinit(self: *Fixture) void {
        self.arena.deinit();
    }
    fn press(self: *Fixture, key: []const u8, now: i64) void {
        _ = self.router.feed(self.settings, &self.km, null, keys.parseChord(key).?, now);
    }
};

test "keyText keeps modifiers and shortens arrows and escape" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ "up", "↑" },
        .{ "down", "↓" },
        .{ "ctrl+left", "ctrl+←" },
        .{ "alt+shift+right", "alt+shift+→" },
        .{ "esc", "esc" },
        .{ "page_up", "page_up" },
        .{ "%", "%" },
    }) |c| try testing.expectEqualStrings(c[1], try keyText(a, keys.parseChord(c[0]).?));
}

/// `Timer.sync` from the router, as a client calls it.
fn step(t: *Timer, f: *Fixture, now: i64) bool {
    return t.sync(.of(&f.router), f.settings.menu_delay_ms, now);
}

test "delay: the popup comes up after menu_delay_ms; a faster key skips it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var t: Timer = .{};
    try testing.expect(!step(&t, &f, 0));
    f.press("ctrl+a", 1000);
    try testing.expect(!step(&t, &f, 1000));
    try testing.expectEqual(@as(?i64, 1200), t.nextWake());
    try testing.expect(!step(&t, &f, 1199));
    try testing.expect(step(&t, &f, 1200));
    try testing.expect(t.visible());
    // Down a level and back: out of date each time, never hidden.
    f.press("w", 1300);
    try testing.expect(step(&t, &f, 1300));
    try testing.expect(t.visible());
    f.press("backspace", 1400);
    try testing.expect(step(&t, &f, 1400));
    f.press("esc", 1500);
    try testing.expect(step(&t, &f, 1500));
    try testing.expect(!t.visible());
    // A bind before the delay: the popup never shows.
    f.press("ctrl+a", 2000);
    _ = step(&t, &f, 2000);
    f.press("h", 2100);
    try testing.expect(!step(&t, &f, 2100));
    try testing.expectEqual(@as(?i64, null), t.nextWake());
    try testing.expect(!t.visible());
}
