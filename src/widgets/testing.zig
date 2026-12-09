//! Test support for programs that draw on a `Surface`: reading back what
//! was drawn. No tests live here.
const std = @import("std");
const Surface = @import("../surface.zig").Surface;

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
