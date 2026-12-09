//! The smallest full-screen program on `term.Host`: it shows the terminal
//! size and the last key, quits on `q`, Ctrl-C or SIGTERM, suspends on Ctrl-Z
//! and panics on `!` to show the terminal restored. The pty test
//! (test/host_pty.zig) drives it.
//!
//!   zig build example-host
const std = @import("std");
const term = @import("venom-term");

/// A panic puts the terminal back before it reports.
pub const panic = term.Host.panic;

pub fn main(init: std.process.Init) !void {
    var host = try term.Host.init(init.gpa, init.io, init.environ_map, .{});
    defer host.deinit();
    var last: [64]u8 = undefined;
    var last_len: usize = 0;
    while (true) {
        try draw(&host.surface, last[0..last_len]);
        try host.present();
        const event = (try host.next(null)) orelse continue;
        switch (event) {
            .key => |k| {
                if (k.action == .release) continue;
                if (k.codepoint == 'q' and !k.mods.ctrl and !k.mods.alt) return;
                if (k.codepoint == 'c' and k.mods.ctrl) return;
                if (k.codepoint == '!') @panic("panic key");
                last_len = keyName(&last, k).len;
            },
            .quit => return,
            else => {},
        }
    }
}

fn draw(surface: *term.Surface, last: []const u8) !void {
    try surface.clear(.{ .width = surface.width, .height = surface.height }, .{});
    var buf: [96]u8 = undefined;
    const lines = [_][]const u8{
        "host example: q quits",
        try std.fmt.bufPrint(buf[0..32], "size {d}x{d}", .{ surface.width, surface.height }),
        try std.fmt.bufPrint(buf[32..], "key {s}", .{if (last.len == 0) "none" else last}),
    };
    for (lines, 0..) |line, y| try surface.text(
        .{ .x = 1, .y = @intCast(y), .width = surface.width -| 1, .height = 1 },
        line,
        .{},
    );
}

fn keyName(buf: []u8, k: term.Input.Key) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    if (k.mods.ctrl) w.writeAll("ctrl+") catch {};
    if (k.mods.alt) w.writeAll("alt+") catch {};
    if (k.mods.shift) w.writeAll("shift+") catch {};
    if (std.enums.fromInt(term.Input.NamedKey, k.codepoint)) |named| {
        w.writeAll(@tagName(named)) catch {};
    } else if (k.codepoint > ' ' and k.codepoint < 0x110000) {
        var cp: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(k.codepoint, &cp) catch 0;
        w.writeAll(cp[0..n]) catch {};
    } else w.print("U+{X}", .{k.codepoint}) catch {};
    return w.buffered();
}
