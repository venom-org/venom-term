//! Test support for the vt tests: collecting what a Vt writes back to the
//! pane. No tests live here.
const std = @import("std");
const Vt = @import("root.zig").Vt;

/// The pane's side of `write_pty`: query replies, gathered in `buf`.
pub const Replies = struct {
    buf: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *Replies) void {
        self.buf.deinit(std.testing.allocator);
    }
    /// The `write_pty` callback; `ctx` is the `Replies`.
    pub fn cb(ctx: ?*anyopaque, bytes: []const u8) void {
        const self: *Replies = @ptrCast(@alignCast(ctx.?));
        self.buf.appendSlice(std.testing.allocator, bytes) catch @panic("OOM");
    }
    /// Feed `query` and return what it wrote back, valid until the next call.
    pub fn take(self: *Replies, vt: Vt, query: []const u8) ![]const u8 {
        self.buf.clearRetainingCapacity();
        try vt.feed(query);
        return self.buf.items;
    }
};
