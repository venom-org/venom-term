//! A completion source for directory paths, for `completion.Dropdown`.
//!
//! It completes the path before the cursor: `~` and `~/` expand against a
//! given home, the directories in the typed parent whose names start with
//! the typed tail are listed (dot directories only when the tail starts
//! with `.`), sorted and capped, each with a trailing `/` so accepting one
//! lists the next level at once. A parent that is missing or unreadable
//! gives no candidates, never an error.
//!
//! The filesystem sits behind `Fs`, so tests can list a fake tree
//! (`testing.FakeTree`); `Disk` reads the real one.
const std = @import("std");
const Allocator = std.mem.Allocator;
const completion = @import("completion.zig");
const Completion = completion.Completion;
const testing = @import("testing.zig");
const keys = @import("keys.zig");
const TextInput = @import("input.zig").TextInput;

/// Lists the directories in a directory.
pub const Fs = struct {
    ctx: *const anyopaque,
    /// The names of the directories in `path` (symlinks to directories
    /// count), in any order, allocated in `arena`. `path` is as typed
    /// after `~` expansion: absolute or relative, maybe with a trailing `/`.
    listDirsFn: *const fn (
        ctx: *const anyopaque,
        arena: Allocator,
        path: []const u8,
    ) anyerror![]const []const u8,

    pub fn listDirs(self: Fs, arena: Allocator, path: []const u8) anyerror![]const []const u8 {
        return self.listDirsFn(self.ctx, arena, path);
    }
};

/// The real filesystem. Relative paths resolve against the process's
/// working directory.
pub const Disk = struct {
    io: std.Io,

    pub fn fs(self: *const Disk) Fs {
        return .{ .ctx = self, .listDirsFn = listDirs };
    }

    fn listDirs(
        ctx: *const anyopaque,
        arena: Allocator,
        path: []const u8,
    ) anyerror![]const []const u8 {
        const self: *const Disk = @ptrCast(@alignCast(ctx));
        const cwd = std.Io.Dir.cwd();
        var dir = try cwd.openDir(self.io, path, .{ .iterate = true });
        defer dir.close(self.io);
        var names: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            const is_dir = switch (entry.kind) {
                .directory => true,
                // A symlink (or a filesystem that doesn't report kinds)
                // counts when what it points at is a directory.
                .sym_link, .unknown => blk: {
                    const st = dir.statFile(self.io, entry.name, .{}) catch break :blk false;
                    break :blk st.kind == .directory;
                },
                else => false,
            };
            if (is_dir) try names.append(arena, try arena.dupe(u8, entry.name));
        }
        return names.items;
    }
};

pub const Options = struct {
    /// What `~` expands to; empty: `~` paths give no candidates.
    home: []const u8 = "",
    /// Relative paths resolve against this when set, else as `Fs` resolves
    /// them (the process's working directory, for `Disk`).
    cwd: ?[]const u8 = null,
    /// The most candidates listed, after sorting.
    limit: usize = 50,
};

pub const DirSource = struct {
    fs: Fs,
    opts: Options = .{},

    pub fn source(self: *const DirSource) completion.Source {
        return .{ .ctx = self, .completeFn = complete };
    }

    fn complete(
        ctx: *const anyopaque,
        arena: Allocator,
        text: []const u8,
        cursor: usize,
    ) Allocator.Error!Completion {
        const self: *const DirSource = @ptrCast(@alignCast(ctx));
        return self.candidates(arena, text, @min(cursor, text.len));
    }

    /// The candidates for the path in `text` before `cursor`. They replace
    /// the typed tail and, after the cursor, the rest of that name up to and
    /// including its `/`.
    pub fn candidates(
        self: *const DirSource,
        arena: Allocator,
        text: []const u8,
        cursor: usize,
    ) Allocator.Error!Completion {
        const typed = text[0..cursor];
        const slash = std.mem.lastIndexOfScalar(u8, typed, '/');
        const tail_start = if (slash) |s| s + 1 else 0;
        const tail = typed[tail_start..];
        const next_slash = std.mem.indexOfScalarPos(u8, text, cursor, '/');
        const rest_end = if (next_slash) |s| s + 1 else text.len;
        var out: Completion = .{ .start = tail_start, .end = rest_end, .items = &.{} };

        // A bare `~` completes to the home itself.
        if (slash == null and std.mem.eql(u8, tail, "~")) {
            if (self.opts.home.len == 0) return out;
            const items = try arena.alloc([]const u8, 1);
            items[0] = "~/";
            out.items = items;
            return out;
        }

        const parent = (try self.expand(arena, typed[0..tail_start])) orelse return out;
        const names = self.fs.listDirs(arena, parent) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Missing, unreadable, not a directory: nothing to offer.
            else => return out,
        };

        var kept: std.ArrayList([]const u8) = .empty;
        for (names) |name| {
            if (!std.mem.startsWith(u8, name, tail)) continue;
            if (name.len > 0 and name[0] == '.' and !(tail.len > 0 and tail[0] == '.')) continue;
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            if (!typeable(name)) continue;
            try kept.append(arena, name);
        }
        std.mem.sortUnstable([]const u8, kept.items, {}, lessThan);

        const n = @min(kept.items.len, self.opts.limit);
        const items = try arena.alloc([]const u8, n);
        for (kept.items[0..n], items) |name, *item| item.* = try std.mem.concat(
            arena,
            u8,
            &.{ name, "/" },
        );
        out.items = items;
        return out;
    }

    /// The directory to list for the typed parent (`""`, `~/`, `a/b/`, …),
    /// or null when it can't be expanded (`~user/`, or `~/` with no home).
    fn expand(
        self: *const DirSource,
        arena: Allocator,
        parent: []const u8,
    ) Allocator.Error!?[]const u8 {
        if (parent.len > 0 and parent[0] == '~') {
            if (!std.mem.startsWith(u8, parent, "~/") or self.opts.home.len == 0) return null;
            const home = std.mem.trimEnd(u8, self.opts.home, "/");
            return try std.mem.concat(arena, u8, &.{ home, parent[1..] });
        }
        if (parent.len > 0 and parent[0] == '/') return parent;
        const base = self.opts.cwd orelse return if (parent.len == 0) "." else parent;
        return try std.mem.concat(arena, u8, &.{ std.mem.trimEnd(u8, base, "/"), "/", parent });
    }
};

/// A name the input can hold as is: valid UTF-8 with no control
/// characters, which `TextInput.insert` would drop or change.
fn typeable(name: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(name)) return false;
    for (name) |c| if (c < 0x20 or c == 0x7f) return false;
    return true;
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

const tree: testing.FakeTree = .{ .dirs = &.{
    .{ .path = "/home/u", .children = &.{ "src", "notes", ".config", "Music", ".cache" } },
    .{ .path = "/home/u/src", .children = &.{ "venom-term", "venomx", "venom", "zig" } },
    .{ .path = "/home/u/locked", .readable = false },
    .{ .path = "/", .children = &.{ "home", "etc", "tmp" } },
    .{ .path = "/work", .children = &.{ "a", "b", "bad\x01name", "bad\xffname" } },
    .{ .path = "/work/a", .children = &.{"deep"} },
} };

test "candidates: expansion, filtering, hidden entries and unreadable parents" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The text with `|` at the cursor, and the candidates, joined by spaces.
    const Case = struct { text: []const u8, want: []const u8, home: []const u8 = "/home/u" };
    const cases = [_]Case{
        .{ .text = "~/|", .want = "Music/ notes/ src/" },
        .{ .text = "~/s|", .want = "src/" },
        .{ .text = "~/src/venom|", .want = "venom/ venom-term/ venomx/" },
        .{ .text = "~/.|", .want = ".cache/ .config/" },
        .{ .text = "~/.co|", .want = ".config/" },
        .{ .text = "~|", .want = "~/" },
        .{ .text = "~|", .want = "", .home = "" },
        .{ .text = "~/|", .want = "", .home = "" },
        .{ .text = "~/|", .want = "Music/ notes/ src/", .home = "/home/u/" },
        .{ .text = "~other/|", .want = "" },
        .{ .text = "/|", .want = "etc/ home/ tmp/" },
        .{ .text = "/h|", .want = "home/" },
        .{ .text = "/x|", .want = "" },
        // Missing, unreadable and not-a-directory parents list nothing.
        .{ .text = "/nope/|", .want = "" },
        .{ .text = "~/locked/|", .want = "" },
        .{ .text = "~/zzz/|", .want = "" },
        // Names the input can't hold are left out.
        .{ .text = "/work/|", .want = "a/ b/" },
        // Relative paths resolve against the cwd option.
        .{ .text = "a/|", .want = "deep/" },
        .{ .text = "|", .want = "a/ b/" },
        // Only the text before the cursor filters.
        .{ .text = "~/s|xyz", .want = "src/" },
    };
    for (cases) |case| {
        errdefer std.debug.print("case \"{s}\" home \"{s}\"\n", .{ case.text, case.home });
        const at = std.mem.indexOfScalar(u8, case.text, '|').?;
        const text = try std.mem.concat(arena, u8, &.{ case.text[0..at], case.text[at + 1 ..] });
        const src: DirSource = .{ .fs = tree.fs(), .opts = .{ .home = case.home, .cwd = "/work" } };
        const got = try src.candidates(arena, text, at);
        const joined = try std.mem.join(arena, " ", got.items);
        try std.testing.expectEqualStrings(case.want, joined);
    }
}

test "candidates replace the typed tail and the rest of its name" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const src: DirSource = .{ .fs = tree.fs(), .opts = .{ .home = "/home/u" } };
    const Case = struct { text: []const u8, cursor: usize, start: usize, end: usize };
    const cases = [_]Case{
        .{ .text = "~/sr", .cursor = 4, .start = 2, .end = 4 },
        .{ .text = "~/", .cursor = 2, .start = 2, .end = 2 },
        .{ .text = "~/sr/zig", .cursor = 3, .start = 2, .end = 5 },
        .{ .text = "~/srcxyz", .cursor = 3, .start = 2, .end = 8 },
        .{ .text = "~", .cursor = 1, .start = 0, .end = 1 },
    };
    for (cases) |case| {
        const got = try src.candidates(arena_state.allocator(), case.text, case.cursor);
        try std.testing.expectEqual(case.start, got.start);
        try std.testing.expectEqual(case.end, got.end);
    }
}

test "the limit applies after sorting" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const src: DirSource = .{ .fs = tree.fs(), .opts = .{ .home = "/home/u", .limit = 2 } };
    const got = try src.candidates(arena_state.allocator(), "~/src/", 6);
    try std.testing.expectEqual(@as(usize, 2), got.items.len);
    try std.testing.expectEqualStrings("venom/", got.items[0]);
    try std.testing.expectEqualStrings("venom-term/", got.items[1]);
}

test "in the dropdown: ~/ lists the home, Tab accepts and lists the children" {
    const a = std.testing.allocator;
    const src: DirSource = .{ .fs = tree.fs(), .opts = .{ .home = "/home/u" } };
    var input = TextInput.init(a, .{});
    defer input.deinit();
    var dropdown = completion.Dropdown.init(a, src.source(), .{});
    defer dropdown.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Each step: keys typed (`\t` is Tab, `\n` is ↓), then the text and the
    // list, joined by spaces.
    const steps = [_]struct { keys: []const u8, text: []const u8, list: []const u8 }{
        .{ .keys = "~/", .text = "~/", .list = "Music/ notes/ src/" },
        .{ .keys = "\n\n\t", .text = "~/src/", .list = "venom/ venom-term/ venomx/ zig/" },
        .{ .keys = "v", .text = "~/src/v", .list = "venom/ venom-term/ venomx/" },
        .{ .keys = "\t", .text = "~/src/venom", .list = "venom/ venom-term/ venomx/" },
        .{ .keys = "\t", .text = "~/src/venom/", .list = "" },
    };
    for (steps) |step| {
        for (step.keys) |c| {
            const key = switch (c) {
                '\t' => keys.testNamed(.tab),
                '\n' => keys.testNamed(.down),
                else => keys.testKey(c, .{}),
            };
            if (try dropdown.handleKey(&input, key) != null) continue;
            if (try input.handleKey(key) == .edited) try dropdown.refresh(&input);
        }
        try std.testing.expectEqualStrings(step.text, input.value());
        const shown: []const []const u8 = if (dropdown.isOpen()) dropdown.candidates() else &.{};
        try std.testing.expectEqualStrings(step.list, try std.mem.join(arena, " ", shown));
    }
}

test "Disk lists directories and symlinks to them, not files" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "one");
    try tmp.dir.createDirPath(io, "two/inner");
    try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "x" });
    try tmp.dir.symLink(io, "two", "link", .{ .is_directory = true });
    try tmp.dir.symLink(io, "file", "filelink", .{});

    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const disk: Disk = .{ .io = io };
    const src: DirSource = .{ .fs = disk.fs(), .opts = .{ .home = root } };

    const top = try src.candidates(arena, "~/", 2);
    try std.testing.expectEqualStrings("link/ one/ two/", try std.mem.join(arena, " ", top.items));
    const inner = try src.candidates(arena, "~/link/", 7);
    try std.testing.expectEqualStrings("inner/", try std.mem.join(arena, " ", inner.items));
    const missing = try src.candidates(arena, "~/none/", 7);
    try std.testing.expectEqual(@as(usize, 0), missing.items.len);
    const file = try src.candidates(arena, "~/file/", 7);
    try std.testing.expectEqual(@as(usize, 0), file.items.len);
}
