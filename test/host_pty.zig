//! Runs the host example on a pty and reads its output through a headless
//! Vt: it must draw a frame, take keys, split escape sequences and a resize,
//! leave the terminal as it found it when it quits, gets SIGTERM or panics,
//! and hand the terminal back while suspended. The example runs as a job
//! under a stand-in shell, so that Ctrl-Z stops it as it would in a shell.
//! The second program (test/host_guest.zig) hands the terminal to a
//! full-screen child, writes the clipboard and shows what the terminal
//! answered about itself.
//!
//!   host-pty <path to example-host> <path to host-guest>
const std = @import("std");
const Vt = @import("vt").Vt;
const posix = std.posix;

extern "c" fn forkpty(
    master: *c_int,
    name: ?[*]u8,
    termp: ?*const posix.termios,
    winp: ?*const posix.winsize,
) c_int;
extern "c" fn execv(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

/// Every wait gives up after this long.
const wait_ms = 5000;
const step_ms = 20;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) return error.MissingProgram;
    const program = try init.arena.allocator().dupeSentinel(u8, args[1], 0);
    const lender = try init.arena.allocator().dupeSentinel(u8, args[2], 0);
    const gpa = init.gpa;

    // Quits on a key, after keys and a resize.
    {
        var run = try Run.start(gpa, program, .kitty);
        defer run.deinit();
        try run.waitFor("size 40x10");
        try run.expectHeld();
        try run.send("a");
        try run.waitFor("key a");
        // Ctrl+B in the Kitty form the host asked for.
        try run.send("\x1b[98;5u");
        try run.waitFor("key ctrl+b");
        try run.resize(50, 12);
        try run.waitFor("size 50x12");
        // Up arrow in the legacy form, split across two reads.
        try run.sendAndWaitRead("\x1b");
        try run.send("[A");
        try run.waitFor("key up");
        // A lone Esc is the Escape key once nothing follows.
        try run.send("\x1b");
        try run.waitFor("key escape");
        try run.send("q");
        try run.waitExit(0);
        try run.expectRestored();
    }
    // Ctrl-Z hands the terminal back while stopped; SIGCONT redraws.
    {
        var run = try Run.start(gpa, program, .kitty);
        defer run.deinit();
        try run.waitFor("size 40x10");
        try run.send("a");
        try run.waitFor("key a");
        try run.send("\x1b[122;5u");
        try run.waitStopped();
        try run.expectRestored();
        if (std.c.kill(-(try run.job()), .CONT) != 0) return error.KillFailed;
        // Re-entering the alternate screen clears it: the text is a redraw.
        try run.waitFor("key a");
        try run.expectHeld();
        try run.send("q");
        try run.waitExit(0);
        try run.expectRestored();
    }
    // Quits on SIGTERM.
    {
        var run = try Run.start(gpa, program, .kitty);
        defer run.deinit();
        try run.waitFor("size 40x10");
        try run.expectHeld();
        if (std.c.kill(-(try run.job()), .TERM) != 0) return error.KillFailed;
        try run.waitExit(0);
        try run.expectRestored();
    }
    // A panic restores the terminal through the panic hook.
    {
        var run = try Run.start(gpa, program, .kitty);
        defer run.deinit();
        try run.waitFor("size 40x10");
        try run.send("!");
        try run.waitExit(128 + @as(u8, @intCast(@backingInt(posix.SIG.ABRT))));
        try run.expectRestored();
    }
    try childEnds(gpa, lender);
    try childCrashes(gpa, lender);
    try childStops(gpa, lender);
    try childOutlivesHost(gpa, lender);
    try childTakesForeground(gpa, lender);
    try terminalCloses(gpa, lender);
    for (std.enums.values(PanicMoment)) |moment| try panicAround(gpa, lender, moment);
    try clipboard(gpa, lender);
    try legacyTerminal(gpa, lender);
}

/// A child gets a cooked terminal and every key; then the host has its
/// modes, the new size and its picture back.
fn childEnds(gpa: std.mem.Allocator, lender: [:0]const u8) !void {
    var run = try Run.start(gpa, lender, .kitty);
    defer run.deinit();
    try run.startChild();
    try run.waitFor("cooked true");
    try run.send("abc");
    try run.waitFor("got abc");
    try run.resize(50, 12);
    // What Ctrl+C and Ctrl+\\ send to the whole job of a cooked child.
    for ([_]posix.SIG{ .INT, .QUIT }) |sig| {
        if (std.c.kill(try run.job(), sig) != 0) return error.KillFailed;
    }
    sleepMs(300);
    try run.send("q");
    try run.waitFor("ended exited with code 0");
    try run.waitFor("size 50x12");
    try run.waitFor("worked true");
    // The last key the host saw is the one that started the child.
    try run.waitFor("key e");
    try run.expectHeld();
    try run.expectReports();
    try run.send("\x1b[98;5u");
    try run.waitFor("key b");
    // A child that cannot start leaves the host as it was.
    try run.send("m");
    try run.waitFor("error FileNotFound");
    try run.waitFor("key m");
    try run.expectHeld();
    try run.send("q");
    try run.waitExit(0);
    try run.expectRestored();
}

fn childCrashes(gpa: std.mem.Allocator, lender: [:0]const u8) !void {
    var run = try Run.start(gpa, lender, .kitty);
    defer run.deinit();
    try run.startChild();
    try run.send("x");
    try run.waitFor("ended terminated with signal KILL");
    try run.waitFor("size 40x10");
    // The child made the terminal's file nonblocking.
    try run.waitFor("blocking true");
    try run.expectHeld();
    try run.expectReports();
    try run.send("q");
    try run.waitExit(0);
    try run.expectRestored();
}

/// Ctrl+Z in the child stops the host with it, and both go on.
fn childStops(gpa: std.mem.Allocator, lender: [:0]const u8) !void {
    var run = try Run.start(gpa, lender, .kitty);
    defer run.deinit();
    try run.stopAndContinueChild();
    try run.send("abc");
    try run.waitFor("got abc");
    try run.send("q");
    try run.waitFor("ended exited with code 0");
    try run.expectHeld();
    try run.expectReports();
    try run.send("q");
    try run.waitExit(0);
    try run.expectRestored();
}

/// SIGTERM to the host alone ends the child too.
fn childOutlivesHost(gpa: std.mem.Allocator, lender: [:0]const u8) !void {
    var run = try Run.start(gpa, lender, .kitty);
    defer run.deinit();
    try run.startChild();
    if (std.c.kill(try run.job(), .TERM) != 0) return error.KillFailed;
    try run.waitExit(0);
    run.lent = true;
    try run.expectRestored();
}

/// A child that makes itself the foreground job, as an interactive shell
/// does, and is killed: the host is in the foreground again, not stopped.
fn childTakesForeground(gpa: std.mem.Allocator, lender: [:0]const u8) !void {
    for ([_]enum { child_killed, host_terminated }{ .child_killed, .host_terminated }) |end| {
        var run = try Run.start(gpa, lender, .kitty);
        defer run.deinit();
        try run.startChild();
        try run.send("g");
        try run.waitFor("guest alone");
        switch (end) {
            .child_killed => {
                try run.send("x");
                try run.waitFor("ended terminated with signal KILL");
                try run.expectHeld();
                try expect(try run.job() == run.host, "host in the foreground");
                try run.send("q");
            },
            .host_terminated => {
                if (std.c.kill(run.host, .TERM) != 0) return error.KillFailed;
                run.lent = true;
            },
        }
        try run.waitExit(0);
        try run.expectRestored();
    }
}

/// The host says that the child has ended and then that it should quit; an
/// error would end it with another status.
fn terminalCloses(gpa: std.mem.Allocator, lender: [:0]const u8) !void {
    var run = try Run.start(gpa, lender, .kitty);
    defer run.deinit();
    try run.startChild();
    run.closeTerminal();
    try run.waitExit(0);
}

const PanicMoment = enum {
    child_runs,
    child_in_foreground,
    child_continued,
    child_ended,
    child_crashed,
};

fn panicAround(gpa: std.mem.Allocator, lender: [:0]const u8, moment: PanicMoment) !void {
    var run = try Run.start(gpa, lender, .kitty);
    defer run.deinit();
    switch (moment) {
        .child_runs => try run.startChild(),
        .child_in_foreground => {
            try run.startChild();
            try run.send("g");
            try run.waitFor("guest alone");
        },
        .child_continued => try run.stopAndContinueChild(),
        .child_ended, .child_crashed => {
            try run.startChild();
            try run.send(if (moment == .child_ended) "q" else "x");
            try run.waitFor("ended");
        },
    }
    if (std.c.kill(run.host, .USR1) != 0) return error.KillFailed;
    // Also waits for the end of output: the child is gone as well.
    try run.waitExit(128 + @as(u8, @intCast(@backingInt(posix.SIG.ABRT))));
    run.lent = moment != .child_ended and moment != .child_crashed;
    try run.expectRestored();
}

fn clipboard(gpa: std.mem.Allocator, lender: [:0]const u8) !void {
    var run = try Run.start(gpa, lender, .kitty);
    defer run.deinit();
    try run.waitFor("keyboard kitty");
    try run.waitFor("clipboard yes");
    try run.send("c");
    try run.waitFor("key c");
    const text = "a\x1b]0;title\x07\x1b\\\r\n\x00\xff";
    try expect(std.mem.eql(u8, run.copied.items, text), "the clipboard holds the copied text");
    var base64: [64]u8 = undefined;
    var sequence: [96]u8 = undefined;
    const want = try std.fmt.bufPrint(
        &sequence,
        "\x1b]52;c;{s}\x1b\\",
        .{std.base64.standard.Encoder.encode(&base64, text)},
    );
    try expect(std.mem.count(u8, run.output.items, want) == 1, "one clipboard sequence");
    // Over the limit: an error, and nothing on the terminal.
    try run.send("l");
    try run.waitFor("error ClipboardTooLarge");
    try expect(std.mem.count(u8, run.output.items, "]52;") == 1, "no second clipboard write");
    try run.send("q");
    try run.waitExit(0);
    try run.expectRestored();
}

fn legacyTerminal(gpa: std.mem.Allocator, lender: [:0]const u8) !void {
    var run = try Run.start(gpa, lender, .legacy);
    defer run.deinit();
    try run.waitFor("keyboard legacy");
    try run.waitFor("clipboard unknown");
    try run.send("q");
    try run.waitExit(0);
}

fn sleepMs(ms: u32) void {
    const ts: std.c.timespec = .{ .sec = 0, .nsec = @as(isize, ms) * std.time.ns_per_ms };
    _ = std.c.nanosleep(&ts, null);
}

const Run = struct {
    gpa: std.mem.Allocator,
    master: posix.fd_t,
    pid: posix.pid_t,
    exited: bool = false,
    /// The last `pump` read something.
    pumped: bool = false,
    vt: Vt,
    /// Everything the program wrote.
    output: std.ArrayList(u8) = .empty,
    terminal: Terminal,
    /// The last clipboard write the terminal took.
    copied: std.ArrayList(u8) = .empty,
    /// The host ended while a child had the terminal.
    lent: bool = false,
    /// The program, set once it has started a child.
    host: posix.pid_t = -1,

    /// `legacy` answers no question about Kitty keyboard flags and does not
    /// say that it takes clipboard writes.
    const Terminal = enum { kitty, legacy };

    fn start(gpa: std.mem.Allocator, program: [:0]const u8, terminal: Terminal) !*Run {
        const self = try gpa.create(Run);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .master = -1,
            .pid = -1,
            .vt = undefined,
            .terminal = terminal,
        };
        self.vt = try Vt.init(gpa, .{
            .cols = 40,
            .rows = 10,
            .callbacks = .{
                .context = self,
                .write_pty = reply,
                .clipboard_write = if (terminal == .kitty) copy else null,
            },
        });
        errdefer self.vt.deinit();
        const ws: posix.winsize = .{ .row = 10, .col = 40, .xpixel = 0, .ypixel = 0 };
        var master: c_int = -1;
        const pid = forkpty(&master, null, null, &ws);
        if (pid < 0) return error.ForkPtyFailed;
        if (pid == 0) {
            _ = setenv("TERM", "xterm-256color", 1);
            _ = unsetenv("TERM_PROGRAM");
            _ = unsetenv("TMUX");
            // A shell that runs the program as a foreground job and exits
            // with its status (128 + the signal when one killed it).
            const job_pid = std.c.fork();
            if (job_pid < 0) std.c._exit(127);
            if (job_pid == 0) {
                _ = std.c.setpgid(0, 0);
                const ignore: posix.Sigaction = .{
                    .handler = .{ .handler = posix.SIG.IGN },
                    .mask = posix.sigemptyset(),
                    .flags = 0,
                };
                var old: posix.Sigaction = undefined;
                posix.sigaction(.TTOU, &ignore, &old);
                const self_pgrp = std.c.getpid();
                _ = std.c.ioctl(0, @bitCast(@as(u32, posix.T.IOCSPGRP)), @intFromPtr(&self_pgrp));
                posix.sigaction(.TTOU, &old, null);
                const argv = [_:null]?[*:0]const u8{program.ptr};
                _ = execv(program.ptr, &argv);
                std.c._exit(127);
            }
            _ = std.c.setpgid(job_pid, job_pid);
            // Stays to report the status when the terminal closes.
            const ignore_hup: posix.Sigaction = .{
                .handler = .{ .handler = posix.SIG.IGN },
                .mask = posix.sigemptyset(),
                .flags = 0,
            };
            posix.sigaction(.HUP, &ignore_hup, null);
            var status: c_int = 0;
            while (std.c.waitpid(job_pid, &status, 0) != job_pid) {}
            const st: u32 = @bitCast(status);
            std.c._exit(if (std.c.W.IFEXITED(st))
                std.c.W.EXITSTATUS(st)
            else
                @intCast(128 + @backingInt(std.c.W.TERMSIG(st))));
        }
        self.master = master;
        self.pid = pid;
        return self;
    }

    fn deinit(self: *Run) void {
        if (!self.exited) {
            if (self.host > 1) _ = std.c.kill(self.host, .KILL);
            if (self.job()) |pgrp| {
                if (pgrp != self.pid) _ = std.c.kill(-pgrp, .KILL);
            } else |_| {}
            _ = std.c.kill(self.pid, .KILL);
            _ = std.c.waitpid(self.pid, null, 0);
        }
        if (self.master >= 0) _ = std.c.close(self.master);
        self.output.deinit(self.gpa);
        self.copied.deinit(self.gpa);
        self.vt.deinit();
        self.gpa.destroy(self);
    }

    /// The pty's foreground process group: the program, once it runs.
    fn job(self: *Run) !posix.pid_t {
        var pgrp: posix.pid_t = 0;
        if (std.c.ioctl(self.master, @bitCast(@as(u32, posix.T.IOCGPGRP)), @intFromPtr(&pgrp)) != 0) return error.NoJob;
        // Signalling group 0 would hit this test's own group.
        if (pgrp <= 1) return error.NoJob;
        return pgrp;
    }

    /// Waits until the program is stopped, then reads what it wrote first.
    fn waitStopped(self: *Run) !void {
        var path_buf: [32]u8 = undefined;
        const path = try std.mem.printSentinel(&path_buf, "/proc/{d}/stat", .{try self.job()}, 0);
        var left: i32 = wait_ms;
        while (left > 0) : (left -= step_ms) {
            if (try procState(path) == 'T') {
                while (try self.pump(step_ms) and self.pumped) {}
                return;
            }
            _ = try self.pump(step_ms);
        }
        std.debug.print("the program did not stop\n", .{});
        return error.Timeout;
    }

    /// Answers the program's terminal queries, as a real terminal would.
    fn reply(ctx: ?*anyopaque, bytes: []const u8) void {
        const self: *Run = @ptrCast(@alignCast(ctx.?));
        if (self.terminal == .legacy and std.mem.startsWith(u8, bytes, "\x1b[?") and
            bytes[bytes.len - 1] == 'u') return;
        _ = std.c.write(self.master, bytes.ptr, bytes.len);
    }

    fn copy(ctx: ?*anyopaque, write: Vt.ClipboardWrite) void {
        const self: *Run = @ptrCast(@alignCast(ctx.?));
        self.copied.clearRetainingCapacity();
        self.copied.appendSlice(self.gpa, write.data) catch @panic("out of memory");
    }

    /// Has the host start its child, once the terminal's answers are in.
    fn startChild(self: *Run) !void {
        try self.waitFor("keyboard kitty");
        self.host = try self.job();
        try self.send("e");
        try self.waitFor("guest ready");
    }

    fn closeTerminal(self: *Run) void {
        _ = std.c.close(self.master);
        self.master = -1;
        self.pumped = false;
    }

    fn stopAndContinueChild(self: *Run) !void {
        try self.startChild();
        try self.send("z");
        try self.waitStopped();
        self.lent = true;
        try self.expectRestored();
        self.lent = false;
        if (std.c.kill(-(try self.job()), .CONT) != 0) return error.KillFailed;
        try self.waitFor("guest again");
    }

    fn send(self: *Run, bytes: []const u8) !void {
        if (std.c.write(self.master, bytes.ptr, bytes.len) != bytes.len) return error.WriteFailed;
    }

    /// Sends `bytes` and waits until the program has read them, so that
    /// what is sent next arrives in a read of its own.
    fn sendAndWaitRead(self: *Run, bytes: []const u8) !void {
        const before = try self.bytesRead();
        try self.send(bytes);
        var left: i32 = wait_ms;
        while (left > 0) : (left -= 1) {
            if (try self.bytesRead() >= before + bytes.len) return;
            sleepMs(1);
        }
        std.debug.print("the program did not read its input\n", .{});
        return error.Timeout;
    }

    /// Bytes the program has read so far, from any file: `rchar` in
    /// /proc/<pid>/io.
    fn bytesRead(self: *Run) !u64 {
        var path_buf: [32]u8 = undefined;
        const path = try std.mem.printSentinel(&path_buf, "/proc/{d}/io", .{try self.job()}, 0);
        const fd = std.c.open(path.ptr, .{});
        if (fd < 0) return error.NoProcess;
        defer _ = std.c.close(fd);
        var buf: [512]u8 = undefined;
        const n = std.c.read(fd, &buf, buf.len);
        if (n <= 0) return error.NoProcess;
        const prefix = "rchar: ";
        const io = buf[0..@intCast(n)];
        if (!std.mem.startsWith(u8, io, prefix)) return error.NoProcess;
        const end = std.mem.indexOfScalarPos(u8, io, prefix.len, '\n') orelse
            return error.NoProcess;
        return std.fmt.parseInt(u64, io[prefix.len..end], 10);
    }

    fn resize(self: *Run, cols: u16, rows: u16) !void {
        try self.vt.resize(cols, rows);
        const ws: posix.winsize = .{ .row = rows, .col = cols, .xpixel = 0, .ypixel = 0 };
        if (std.c.ioctl(
            self.master,
            @bitCast(@as(u32, posix.T.IOCSWINSZ)),
            @intFromPtr(&ws),
        ) != 0) return error.ResizeFailed;
    }

    /// Feeds what the program wrote within `timeout_ms`; false at end of output.
    fn pump(self: *Run, timeout_ms: i32) !bool {
        self.pumped = false;
        var fds = [_]posix.pollfd{.{ .fd = self.master, .events = posix.POLL.IN, .revents = 0 }};
        if (try posix.poll(&fds, timeout_ms) == 0) return true;
        self.pumped = true;
        var buf: [16 * 1024]u8 = undefined;
        const n = std.c.read(self.master, &buf, buf.len);
        // Linux reports EIO once the program has closed the pty.
        if (n <= 0) return false;
        try self.vt.feed(buf[0..@intCast(n)]);
        try self.output.appendSlice(self.gpa, buf[0..@intCast(n)]);
        return true;
    }

    fn screenText(self: *Run) ![]u8 {
        const r = self.vt.rows();
        return self.vt.exportRows(self.gpa, r.epoch, r.active, r.active + self.vt.size().rows);
    }

    fn waitFor(self: *Run, needle: []const u8) !void {
        var left: i32 = wait_ms;
        while (left > 0) : (left -= step_ms) {
            const text = try self.screenText();
            defer self.gpa.free(text);
            if (std.mem.indexOf(u8, text, needle) != null) return;
            if (!try self.pump(step_ms)) break;
        }
        const text = try self.screenText();
        defer self.gpa.free(text);
        std.debug.print("waited for '{s}'; the screen shows:\n{s}\n", .{ needle, text });
        return error.Timeout;
    }

    fn waitExit(self: *Run, code: u8) !void {
        var left: i32 = wait_ms;
        var status: c_int = 0;
        while (left > 0) {
            if (!self.exited and std.c.waitpid(self.pid, &status, std.c.W.NOHANG) == self.pid) self.exited = true;
            // Never wait on the master here: the kernel holds up the close of
            // the last slave descriptor while a reader waits on the master.
            const open = self.master >= 0 and try self.pump(0);
            if (self.exited and !open) break;
            if (!self.pumped) {
                sleepMs(step_ms);
                left -= step_ms;
            }
        } else return error.Timeout;
        if (!std.c.W.IFEXITED(@bitCast(status)) or std.c.W.EXITSTATUS(@bitCast(status)) != code) {
            std.debug.print(
                "program ended with status {d}, not exit code {d}; it wrote last:\n{s}\n",
                .{ status, code, self.output.items[self.output.items.len -| 2000..] },
            );
            return error.ProgramFailed;
        }
    }

    /// The program owns the terminal: raw mode, alternate screen, Kitty keys.
    fn expectHeld(self: *Run) !void {
        const t = try posix.tcgetattr(self.master);
        try expect(
            !t.lflag.ICANON and !t.lflag.ECHO and !t.lflag.ISIG and !t.iflag.ICRNL and
                !t.oflag.OPOST,
            "raw mode",
        );
        try expect(self.vt.screen() == .alternate, "alternate screen");
        try expect((try self.vt.inputModes()).kitty_flags == 1, "kitty flags pushed");
    }

    /// The modes host_guest.zig asks for on top of the usual ones.
    fn expectReports(self: *Run) !void {
        const modes = try self.vt.inputModes();
        try expect(modes.mouse_tracking and modes.bracketed_paste, "mouse and paste on");
    }

    /// A new pty's line discipline is cooked; the program must leave it so.
    fn expectRestored(self: *Run) !void {
        const t = try posix.tcgetattr(self.master);
        try expect(
            t.lflag.ICANON and t.lflag.ECHO and t.lflag.ISIG and t.iflag.ICRNL and t.oflag.OPOST,
            "cooked mode back",
        );
        try expect(self.vt.screen() == .primary, "primary screen back");
        try expect(self.vt.cursor().visible, "cursor visible");
        const modes = try self.vt.inputModes();
        // Each screen keeps its own Kitty flags, so leaving the alternate
        // screen hides a missing pop: look for the pop after the last push.
        const push = std.mem.lastIndexOf(u8, self.output.items, "\x1b[>1u") orelse
            return expect(false, "kitty flags pushed");
        try expect(
            self.lent or std.mem.indexOfPos(u8, self.output.items, push, "\x1b[<u") != null,
            "kitty flags popped",
        );
        try expect(modes.kitty_flags == 0, "no kitty flags on the primary screen");
        try expect(!modes.mouse_tracking and !modes.bracketed_paste, "mouse and paste off");
    }
};

fn expect(ok: bool, what: []const u8) !void {
    if (ok) return;
    std.debug.print("expected: {s}\n", .{what});
    return error.TestUnexpectedResult;
}

/// The state letter in /proc/<pid>/stat: 'T' when stopped.
fn procState(path: [:0]const u8) !u8 {
    const fd = std.c.open(path.ptr, .{});
    if (fd < 0) return error.NoProcess;
    defer _ = std.c.close(fd);
    var buf: [256]u8 = undefined;
    const n = std.c.read(fd, &buf, buf.len);
    if (n <= 0) return error.NoProcess;
    const stat = buf[0..@intCast(n)];
    const end = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return error.NoProcess;
    if (end + 2 >= stat.len) return error.NoProcess;
    return stat[end + 2];
}
