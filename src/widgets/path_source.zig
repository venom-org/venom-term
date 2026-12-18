//! A completion source for paths, for `completion.Dropdown`: directories
//! only (the default), or directories and files (`Options.kind = .all`).
//!
//! It completes the path before the cursor: `~` and `~/` expand against a
//! given home, the entries in the typed parent whose names start with the
//! typed tail are listed (dot entries only when the tail starts with `.`),
//! sorted and capped. A directory ends with `/`, so accepting one lists the
//! next level at once; a file has no suffix, and once its whole name is
//! typed it is no longer offered. A parent that is missing or unreadable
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

/// What a source lists.
pub const Kind = enum {
    /// Directories only.
    dirs,
    /// Directories and files (any entry that is not a directory).
    all,
};

/// One entry of a listed directory.
pub const Entry = struct {
    name: []const u8,
    /// A directory, or a symlink to one.
    dir: bool,
};

/// Lists the entries of a directory.
pub const Fs = struct {
    ctx: *const anyopaque,
    /// The entries of `path` that `kind` asks for, in any order, allocated
    /// in `arena`: its directories (symlinks to directories count) and,
    /// for `.all`, its other entries too. `path` is as typed after `~`
    /// expansion: absolute or relative, maybe with a trailing `/`.
    listFn: *const fn (
        ctx: *const anyopaque,
        arena: Allocator,
        path: []const u8,
        kind: Kind,
    ) anyerror![]const Entry,

    pub fn list(self: Fs, arena: Allocator, path: []const u8, kind: Kind) anyerror![]const Entry {
        return self.listFn(self.ctx, arena, path, kind);
    }
};

/// The real filesystem. Relative paths resolve against the process's
/// working directory. A symlink is listed as what it points at; one that
/// points nowhere is left out.
pub const Disk = struct {
    io: std.Io,

    pub fn fs(self: *const Disk) Fs {
        return .{ .ctx = self, .listFn = list };
    }

    fn list(
        ctx: *const anyopaque,
        arena: Allocator,
        path: []const u8,
        kind: Kind,
    ) anyerror![]const Entry {
        const self: *const Disk = @ptrCast(@alignCast(ctx));
        const cwd = std.Io.Dir.cwd();
        var dir = try cwd.openDir(self.io, path, .{ .iterate = true });
        defer dir.close(self.io);
        var entries: std.ArrayList(Entry) = .empty;
        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            const is_dir = switch (entry.kind) {
                .directory => true,
                // A symlink (or a filesystem that doesn't report kinds)
                // is what it points at.
                .sym_link, .unknown => blk: {
                    const st = dir.statFile(self.io, entry.name, .{}) catch continue;
                    break :blk st.kind == .directory;
                },
                else => false,
            };
            if (!is_dir and kind == .dirs) continue;
            const name = try arena.dupe(u8, entry.name);
            try entries.append(arena, .{ .name = name, .dir = is_dir });
        }
        return entries.items;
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
    /// Directories only, or files too.
    kind: Kind = .dirs,
};

pub const PathSource = struct {
    fs: Fs,
    opts: Options = .{},

    pub fn source(self: *const PathSource) completion.Source {
        return .{ .ctx = self, .completeFn = complete };
    }

    fn complete(
        ctx: *const anyopaque,
        arena: Allocator,
        text: []const u8,
        cursor: usize,
    ) Allocator.Error!Completion {
        const self: *const PathSource = @ptrCast(@alignCast(ctx));
        return self.candidates(arena, text, @min(cursor, text.len));
    }

    /// The candidates for the path in `text` before `cursor`. They replace
    /// the typed tail and, after the cursor, the rest of that name up to and
    /// including its `/`. Directories end with `/`, files don't.
    pub fn candidates(
        self: *const PathSource,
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
        const entries = self.fs.list(arena, parent, self.opts.kind) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Missing, unreadable, not a directory: nothing to offer.
            else => return out,
        };

        var kept: std.ArrayList(Entry) = .empty;
        for (entries) |entry| {
            const name = entry.name;
            if (!entry.dir and self.opts.kind == .dirs) continue;
            if (!std.mem.startsWith(u8, name, tail)) continue;
            if (name.len > 0 and name[0] == '.' and !(tail.len > 0 and tail[0] == '.')) continue;
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            // A file typed whole has nothing left to complete.
            if (!entry.dir and name.len == tail.len) continue;
            if (!typeable(name)) continue;
            try kept.append(arena, entry);
        }
        std.mem.sortUnstable(Entry, kept.items, {}, lessThan);

        const n = @min(kept.items.len, self.opts.limit);
        const items = try arena.alloc([]const u8, n);
        for (kept.items[0..n], items) |entry, *item| item.* = if (entry.dir)
            try std.mem.concat(arena, u8, &.{ entry.name, "/" })
        else
            entry.name;
        out.items = items;
        return out;
    }

    /// The directory to list for the typed parent (`""`, `~/`, `a/b/`, …),
    /// or null when it can't be expanded (`~user/`, or `~/` with no home).
    fn expand(
        self: *const PathSource,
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

fn lessThan(_: void, a: Entry, b: Entry) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

const tree: testing.FakeTree = .{ .dirs = &.{
    .{
        .path = "/home/u",
        .children = &.{ "src", "notes", ".config", "Music", ".cache" },
        .files = &.{ "notes.md", ".bashrc", "Makefile" },
    },
    .{ .path = "/home/u/src", .children = &.{ "venom-term", "venomx", "venom", "zig" } },
    .{ .path = "/home/u/locked", .readable = false },
    .{ .path = "/", .children = &.{ "home", "etc", "tmp" } },
    .{
        .path = "/work",
        .children = &.{ "a", "b", "bad\x01name", "bad\xffname" },
        .files = &.{ "c.txt", "bad\x02file" },
    },
    .{ .path = "/work/a", .children = &.{"deep"} },
} };

test "candidates: expansion, filtering, hidden entries and unreadable parents" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The text with `|` at the cursor, and the candidates, joined by spaces.
    const Case = struct {
        text: []const u8,
        want: []const u8,
        home: []const u8 = "/home/u",
        kind: Kind = .dirs,
    };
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
        // Files too: no trailing `/`, sorted with the directories, the same
        // hidden and typeable rules; a file typed whole is not offered.
        .{ .text = "~/|", .want = "Makefile Music/ notes/ notes.md src/", .kind = .all },
        .{ .text = "~/no|", .want = "notes/ notes.md", .kind = .all },
        .{ .text = "~/notes|", .want = "notes/ notes.md", .kind = .all },
        .{ .text = "~/notes.md|", .want = "", .kind = .all },
        .{ .text = "~/.|", .want = ".bashrc .cache/ .config/", .kind = .all },
        .{ .text = "/work/|", .want = "a/ b/ c.txt", .kind = .all },
        .{ .text = "~/locked/|", .want = "", .kind = .all },
    };
    for (cases) |case| {
        errdefer std.debug.print(
            "case \"{s}\" home \"{s}\" kind {t}\n",
            .{ case.text, case.home, case.kind },
        );
        const at = std.mem.indexOfScalar(u8, case.text, '|').?;
        const text = try std.mem.concat(arena, u8, &.{ case.text[0..at], case.text[at + 1 ..] });
        const src: PathSource = .{
            .fs = tree.fs(),
            .opts = .{ .home = case.home, .cwd = "/work", .kind = case.kind },
        };
        const got = try src.candidates(arena, text, at);
        const joined = try std.mem.join(arena, " ", got.items);
        try std.testing.expectEqualStrings(case.want, joined);
    }
}

test "candidates replace the typed tail and the rest of its name" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const src: PathSource = .{ .fs = tree.fs(), .opts = .{ .home = "/home/u" } };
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
    const src: PathSource = .{ .fs = tree.fs(), .opts = .{ .home = "/home/u", .limit = 2 } };
    const got = try src.candidates(arena_state.allocator(), "~/src/", 6);
    try std.testing.expectEqual(@as(usize, 2), got.items.len);
    try std.testing.expectEqualStrings("venom/", got.items[0]);
    try std.testing.expectEqualStrings("venom-term/", got.items[1]);
}

test "in the dropdown: ~/ lists the home, Tab accepts and lists the children" {
    const a = std.testing.allocator;
    const src: PathSource = .{ .fs = tree.fs(), .opts = .{ .home = "/home/u" } };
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

test "Disk lists directories and symlinks to them, and files only with .all" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "one");
    try tmp.dir.createDirPath(io, "two/inner");
    try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "x" });
    try tmp.dir.symLink(io, "two", "link", .{ .is_directory = true });
    try tmp.dir.symLink(io, "file", "filelink", .{});
    try tmp.dir.symLink(io, "nowhere", "broken", .{});

    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const disk: Disk = .{ .io = io };
    const src: PathSource = .{ .fs = disk.fs(), .opts = .{ .home = root } };

    const top = try src.candidates(arena, "~/", 2);
    try std.testing.expectEqualStrings("link/ one/ two/", try std.mem.join(arena, " ", top.items));
    const inner = try src.candidates(arena, "~/link/", 7);
    try std.testing.expectEqualStrings("inner/", try std.mem.join(arena, " ", inner.items));
    const missing = try src.candidates(arena, "~/none/", 7);
    try std.testing.expectEqual(@as(usize, 0), missing.items.len);
    const file = try src.candidates(arena, "~/file/", 7);
    try std.testing.expectEqual(@as(usize, 0), file.items.len);

    const all: PathSource = .{ .fs = disk.fs(), .opts = .{ .home = root, .kind = .all } };
    const every = try all.candidates(arena, "~/", 2);
    try std.testing.expectEqualStrings(
        "file filelink link/ one/ two/",
        try std.mem.join(arena, " ", every.items),
    );
}
