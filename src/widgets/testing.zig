//! Test support for programs that draw on a `Surface`: reading back what
//! was drawn, and a fake directory tree for `DirSource`. No tests live
//! here.
const std = @import("std");
const Surface = @import("../surface.zig").Surface;
const Fs = @import("dir_source.zig").Fs;

/// The text of one surface row, wide tails skipped, trailing blanks
/// trimmed. Caller frees.
pub fn rowText(gpa: std.mem.Allocator, surface: *const Surface, y: u16) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (0..surface.width) |x| {
        const cell = surface.get(@intCast(x), y).?;
        if (cell.width == 0) continue;
        try out.appendSlice(gpa, if (cell.text.len == 0) " " else cell.text);
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == ' ') out.items.len -= 1;
    return out.toOwnedSlice(gpa);
}

/// A directory tree in memory, for `DirSource` in tests. A path that is
/// not listed does not exist.
pub const FakeTree = struct {
    dirs: []const Dir,

    pub const Dir = struct {
        /// Absolute, without a trailing `/` (except the root, `/`).
        path: []const u8,
        /// The names of the directories in it.
        children: []const []const u8 = &.{},
        /// False: listing it fails as with no permission.
        readable: bool = true,
    };

    pub fn fs(self: *const FakeTree) Fs {
        return .{ .ctx = self, .listDirsFn = listDirs };
    }

    fn listDirs(
        ctx: *const anyopaque,
        _: std.mem.Allocator,
        path: []const u8,
    ) anyerror![]const []const u8 {
        const self: *const FakeTree = @ptrCast(@alignCast(ctx));
        const trimmed = std.mem.trimEnd(u8, path, "/");
        const want = if (trimmed.len == 0 and path.len > 0) "/" else trimmed;
        for (self.dirs) |dir| {
            if (!std.mem.eql(u8, dir.path, want)) continue;
            if (!dir.readable) return error.AccessDenied;
            return dir.children;
        }
        return error.FileNotFound;
    }
};
