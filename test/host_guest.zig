//! Two programs for the terminal host's pty test (test/host_pty.zig). Without
//! an argument it is a program on `term.Host` that hands the terminal to a
//! child, writes the clipboard and shows what the terminal answered; SIGUSR1
//! makes it panic. With one it is that child: a full-screen program that
//! manages the terminal itself and leaves it as it is when it crashes.
const std = @import("std");
const term = @import("venom-term");
const posix = std.posix;

pub const panic = term.Host.panic;

var panic_now: std.atomic.Value(bool) = .init(false);

fn onPanicSignal(_: posix.SIG) callconv(.c) void {
    panic_now.store(true, .monotonic);
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len > 1) return guest();
    posix.sigaction(.USR1, &.{
        .handler = .{ .handler = onPanicSignal },
        .mask = posix.sigemptyset(),
        .flags = 0,
    }, null);

    var host = try term.Host.init(init.gpa, init.io, init.environ_map, .{
        .mouse = true,
        .bracketed_paste = true,
        .focus_events = true,
        .suspend_key = false,
        .probe = true,
        .clipboard_max = 64,
    });
    defer host.deinit();
    var status_buf: [64]u8 = undefined;
    var status: []const u8 = "none";
    var key: u8 = '-';
    var lent = false;
    // Whether this loop went round while the child had the terminal.
    var worked = false;
    while (true) {
        if (panic_now.load(.monotonic)) @panic("panic signal");
        const surface = &host.surface;
        try surface.clear(.{ .width = surface.width, .height = surface.height }, .{});
        try line(surface, 0, "size {d}x{d}", .{ surface.width, surface.height });
        try line(surface, 1, "key {c}", .{key});
        try line(surface, 2, "keyboard {t}", .{host.keyboard});
        try line(surface, 3, "clipboard {t}", .{host.clipboard});
        try line(surface, 4, "worked {}", .{worked});
        try line(surface, 5, "{s}", .{status});
        const flags = posix.system.fcntl(posix.STDOUT_FILENO, posix.F.GETFL, @as(c_int, 0));
        try line(surface, 6, "blocking {}", .{flags & nonblock == 0});
        try host.present();

        const event = (try host.next(20)) orelse {
            if (lent) worked = true;
            continue;
        };
        switch (event) {
            // A hangup ends the child too: the host has to say so, and then
            // that it has no terminal any more.
            .quit => |why| if (!lent or why != .hangup) return,
            .ended => |how| {
                lent = false;
                status = try std.fmt.bufPrint(&status_buf, "ended {f}", .{how});
            },
            .key => |k| {
                key = std.math.cast(u8, k.codepoint) orelse '?';
                const failed: anyerror = switch (key) {
                    'q' => return,
                    'e' => if (host.run(.{ .argv = &.{ args[0], "guest" } })) {
                        lent = true;
                        continue;
                    } else |err| err,
                    'm' => if (host.run(.{ .argv = &.{"no-such-program"} }))
                        continue
                    else |err|
                        err,
                    'c' => if (host.copy("a\x1b]0;title\x07\x1b\\\r\n\x00\xff"))
                        continue
                    else |err|
                        err,
                    'l' => if (host.copy(&@as([65]u8, @splat('x')))) continue else |err| err,
                    else => continue,
                };
                status = try std.fmt.bufPrint(&status_buf, "error {t}", .{failed});
            },
            else => {},
        }
    }
}

fn line(surface: *term.Surface, y: u16, comptime format: []const u8, args: anytype) !void {
    var buf: [96]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, format, args);
    try surface.text(.{ .y = y, .width = surface.width, .height = 1 }, text, .{});
}

const nonblock: c_int = @bitCast(posix.O{ .NONBLOCK = true });

/// `q` ends it, `x` crashes it, `z` suspends it as Ctrl+Z would, and `g`
/// makes it the foreground job, as an interactive shell does with itself.
fn guest() !void {
    const saved = try posix.tcgetattr(posix.STDIN_FILENO);
    try takeTerminal(saved);
    var buf: [128]u8 = undefined;
    write(try std.fmt.bufPrint(&buf, "guest ready\r\ncooked {}\r\n", .{saved.lflag.ICANON and
        saved.lflag.ECHO and saved.lflag.ISIG and saved.oflag.OPOST}));
    write("got ");
    while (true) {
        var byte: [1]u8 = undefined;
        if (try posix.read(posix.STDIN_FILENO, &byte) == 0) return;
        switch (byte[0]) {
            'q' => return giveBack(saved),
            'x' => {
                _ = posix.system.fcntl(posix.STDOUT_FILENO, posix.F.SETFL, nonblock);
                try posix.raise(.KILL);
            },
            'g' => {
                const own = std.c.getpid();
                _ = std.c.setpgid(0, 0);
                var ttou = posix.sigemptyset();
                posix.sigaddset(&ttou, .TTOU);
                posix.sigprocmask(posix.SIG.BLOCK, &ttou, null);
                _ = std.c.ioctl(
                    posix.STDIN_FILENO,
                    @bitCast(@as(u32, posix.T.IOCSPGRP)),
                    @intFromPtr(&own),
                );
                write("guest alone");
            },
            'z' => {
                try giveBack(saved);
                try posix.kill(0, .TSTP);
                try takeTerminal(saved);
                write("guest again\r\ngot ");
            },
            else => write(&byte),
        }
    }
}

/// Kitty flags on both screens, and modes that spoil the next program's
/// screen and keys when they are left on.
fn takeTerminal(saved: posix.termios) !void {
    try posix.tcsetattr(posix.STDIN_FILENO, .NOW, term.Host.rawMode(saved));
    write("\x1b[>1u\x1b[?1049h\x1b[>1u\x1b[?1003h\x1b[?1006h\x1b[?2004h\x1b[?25l" ++
        "\x1b[2;4r\x1b[?6h\x1b[?7l\x1b[H");
}

fn giveBack(saved: posix.termios) !void {
    write("\x1b[?7h\x1b[?6l\x1b[r\x1b[?25h\x1b[?2004l\x1b[?1006l\x1b[?1003l" ++
        "\x1b[<u\x1b[?1049l\x1b[<u");
    try posix.tcsetattr(posix.STDIN_FILENO, .NOW, saved);
}

fn write(bytes: []const u8) void {
    _ = posix.system.write(posix.STDOUT_FILENO, bytes.ptr, bytes.len);
}
