//! A terminal host for a small full-screen program: raw mode, the alternate
//! screen, Kitty keyboard flags, mouse and paste modes, resize and input
//! events, presenting a Surface, and putting the terminal back on exit or on
//! a terminating signal. It connects to nothing: the program owns its terminal.
//!
//!     var host = try Host.init(gpa, io, env, .{});
//!     defer host.deinit();
//!     while (true) {
//!         try draw(&host.surface);
//!         try host.present();
//!         const event = (try host.next(null)) orelse continue;
//!         switch (event) {
//!             .key => |k| ...,
//!             .resize => {}, // host.surface already has the new size
//!             .quit => return,
//!             else => {},
//!         }
//!     }
//!
//! SIGTERM, SIGHUP and SIGINT arrive as a `quit` event from `next`, so the
//! program returns through `deinit`, which restores the terminal. Ctrl+Z and
//! SIGTSTP suspend the program the way a cooked terminal would: `next` puts
//! the terminal back, stops the job, takes the terminal again once the job
//! is continued and returns `continued`; the next `present` repaints the
//! whole frame. One Host may be active per process: it owns the process's
//! handlers for those signals, SIGCONT and SIGWINCH while it lives.
//!
//! A panic leaves the terminal raw unless the program installs the hook in
//! its root file: `pub const panic = term.Host.panic;`.
const std = @import("std");
const vaxis = @import("vaxis");
const posix = std.posix;
const system = posix.system;
const Surface = @import("surface.zig").Surface;
const Input = @import("input.zig").Input;

pub const Host = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *std.process.Environ.Map,
    options: Options,
    /// Draw here, then `present`. Its size follows the terminal.
    surface: Surface,
    input: Input = .{},
    saved: posix.termios,
    out: std.Io.File.Writer,
    out_buf: []u8,
    in_buf: []u8,
    in_start: usize = 0,
    in_end: usize = 0,
    /// When a lone Esc at the end of the input was first seen, in ms.
    esc_since: ?i64 = null,
    old_actions: [signals.len]posix.Sigaction = undefined,

    pub const Options = struct {
        input: posix.fd_t = posix.STDIN_FILENO,
        output: posix.fd_t = posix.STDOUT_FILENO,
        alt_screen: bool = true,
        /// Kitty keyboard flags pushed on start and popped on exit; 0 pushes
        /// none. 1 (disambiguate) tells Ctrl+letter, Escape and Enter apart
        /// from the bytes they share in the legacy encoding.
        kitty_flags: u5 = 1,
        /// Button, drag and wheel reports in SGR form.
        mouse: bool = false,
        bracketed_paste: bool = false,
        focus_events: bool = false,
        /// Ctrl+Z suspends the program; false hands it over as a key.
        suspend_key: bool = true,
        /// How long a lone Esc waits for the rest of a sequence split across
        /// reads before it counts as the Escape key. With Kitty flags the
        /// Escape key is a whole sequence, so only a split waits.
        escape_ms: u16 = 50,
    };
    pub const Size = struct { cols: u16, rows: u16 };
    pub const Quit = enum {
        /// SIGTERM.
        terminate,
        /// SIGHUP: the terminal hung up.
        hangup,
        /// SIGINT, sent by another process (raw mode turns Ctrl+C into a key).
        interrupt,
        /// The input reached end of file.
        closed,
    };
    pub const Event = union(enum) {
        /// Key text is borrowed until the next call to `next`.
        key: Input.Key,
        mouse: Input.Mouse,
        mouse_leave,
        focus: bool,
        paste_start,
        paste_end,
        /// The terminal changed size; `surface` has been resized to match.
        resize: Size,
        /// The program was stopped and runs again; the next `present`
        /// repaints the whole frame. A size change comes as `resize` instead.
        continued,
        /// The program should return; `deinit` restores the terminal.
        quit: Quit,
        /// One of the descriptors passed to `nextWith` has input (or has
        /// hung up). It stays ready until the program reads it.
        ready: posix.fd_t,
    };

    /// The most descriptors `nextWith` waits on besides the terminal.
    pub const max_wake = 6;

    /// Takes over the terminal on `options.input` and `options.output`.
    /// `env` is read on the first `present` and must outlive the Host.
    pub fn init(
        gpa: std.mem.Allocator,
        io: std.Io,
        env: *std.process.Environ.Map,
        options: Options,
    ) !Host {
        if (signal_pipe[0] >= 0) return error.HostActive;
        const saved = posix.tcgetattr(options.input) catch return error.NotATerminal;
        const size = windowSize(options.output) orelse windowSize(options.input) orelse Size{ .cols = 80, .rows = 24 };
        var surface = try Surface.init(gpa, size.cols, size.rows);
        errdefer {
            var discard: std.Io.Writer.Discarding = .init(&.{});
            surface.deinit(&discard.writer);
        }
        const out_buf = try gpa.alloc(u8, 64 * 1024);
        errdefer gpa.free(out_buf);
        const in_buf = try gpa.alloc(u8, 4096);
        errdefer gpa.free(in_buf);
        try openSignalPipe();
        errdefer closeSignalPipe();
        const out_file: std.Io.File = .{
            .handle = options.output,
            .flags = .{ .nonblocking = false },
        };
        var host: Host = .{
            .gpa = gpa,
            .io = io,
            .env = env,
            .options = options,
            .surface = surface,
            .saved = saved,
            .out = out_file.writerStreaming(io, out_buf),
            .out_buf = out_buf,
            .in_buf = in_buf,
        };
        // Handlers first, so a signal during setup still reaches `next`.
        host.installSignals();
        errdefer host.restoreSignals();
        errdefer {
            held = null;
            posix.tcsetattr(options.input, .FLUSH, saved) catch {};
        }
        try host.enter();
        return host;
    }

    /// Restores the terminal before the default panic handler reports.
    pub const panic = std.debug.FullPanic(panicRestore);

    /// Puts the terminal of the active Host back as it was found, for a
    /// program's own panic or crash handler. Does nothing when no Host holds
    /// the terminal.
    pub fn restoreTerminal() void {
        const h = held orelse return;
        held = null;
        var buf: [leave_max]u8 = undefined;
        const bytes = leaveSequence(h.options, &buf);
        _ = system.write(h.output, bytes.ptr, bytes.len);
        posix.tcsetattr(h.input, .NOW, h.saved) catch {};
    }

    fn panicRestore(msg: []const u8, first_trace_addr: ?usize) noreturn {
        restoreTerminal();
        std.debug.defaultPanic(msg, first_trace_addr);
    }

    /// Raw mode and the modes the options ask for.
    fn enter(self: *Host) !void {
        // NOW, not FLUSH: keys typed while the program starts (typeahead)
        // stay queued and arrive as its first events.
        try posix.tcsetattr(self.options.input, .NOW, rawMode(self.saved));
        held = .{
            .input = self.options.input,
            .output = self.options.output,
            .saved = self.saved,
            .options = self.options,
        };
        const w = &self.out.interface;
        if (self.options.alt_screen) try w.writeAll("\x1b[?1049h");
        if (self.options.kitty_flags != 0) try w.print("\x1b[>{d}u", .{self.options.kitty_flags});
        if (self.options.mouse) try w.writeAll("\x1b[?1002h\x1b[?1006h");
        if (self.options.bracketed_paste) try w.writeAll("\x1b[?2004h");
        if (self.options.focus_events) try w.writeAll("\x1b[?1004h");
        try w.flush();
    }

    /// Undoes `enter`; the Host stays usable for another `enter`.
    fn leave(self: *Host) void {
        const w = &self.out.interface;
        if (self.surface.backend) |ptr| {
            const vx: *vaxis.Vaxis = @ptrCast(@alignCast(ptr));
            vx.resetState(w) catch {};
        }
        var buf: [leave_max]u8 = undefined;
        w.writeAll(leaveSequence(self.options, &buf)) catch {};
        w.flush() catch {};
        posix.tcsetattr(self.options.input, .NOW, self.saved) catch {};
        held = null;
    }

    /// The next `present` writes every cell, and the cursor shape.
    fn repaintAll(self: *Host) void {
        self.surface.damage = .{ .width = self.surface.width, .height = self.surface.height };
        if (self.surface.backend) |ptr| {
            const vx: *vaxis.Vaxis = @ptrCast(@alignCast(ptr));
            vx.queueRefresh();
            vx.screen_last.cursor_shape = .default;
        }
    }

    /// Stops the job as Ctrl+Z on a cooked terminal would, with the terminal
    /// put back meanwhile. The kernel does not stop a job no shell could
    /// continue (an orphaned process group); then this only redraws.
    fn suspendJob(self: *Host) !Event {
        self.leave();
        const default: posix.Sigaction = .{
            .handler = .{ .handler = posix.SIG.DFL },
            .mask = posix.sigemptyset(),
            .flags = 0,
        };
        var ours: posix.Sigaction = undefined;
        posix.sigaction(.TSTP, &default, &ours);
        _ = system.kill(0, .TSTP);
        // Continued, and SIGCONT handled, by the time kill returns.
        posix.sigaction(.TSTP, &ours, null);
        try self.enter();
        self.repaintAll();
        const pending = readSignals();
        if (pending.quit) |q| return .{ .quit = q };
        return (try self.resized()) orelse .continued;
    }

    /// Puts the terminal back as `init` found it and releases everything.
    pub fn deinit(self: *Host) void {
        const w = &self.out.interface;
        // The surface resets what it drew with (cursor, style) while the
        // alternate screen still shows.
        self.surface.deinit(w);
        var buf: [leave_max]u8 = undefined;
        w.writeAll(leaveSequence(self.options, &buf)) catch {};
        w.flush() catch {};
        posix.tcsetattr(self.options.input, .FLUSH, self.saved) catch {};
        held = null;
        self.restoreSignals();
        closeSignalPipe();
        self.gpa.free(self.out_buf);
        self.gpa.free(self.in_buf);
        self.* = undefined;
    }

    /// Writes what changed on `surface` since the last present.
    pub fn present(self: *Host) !void {
        try self.surface.present(self.io, self.env, &self.out.interface);
        try self.out.interface.flush();
    }

    /// Waits for the next event; null when `timeout_ms` passed with none.
    /// A pending signal comes before pending input.
    pub fn next(self: *Host, timeout_ms: ?u31) !?Event {
        return self.nextWith(timeout_ms, &.{});
    }

    /// `next`, also woken by input on any of `wake` (at most `max_wake`
    /// descriptors, a server connection say): that comes as `ready`, after
    /// the terminal's own events. A descriptor at end of file stays ready,
    /// so stop passing it once it has ended.
    pub fn nextWith(self: *Host, timeout_ms: ?u31, wake: []const posix.fd_t) !?Event {
        std.debug.assert(wake.len <= max_wake);
        while (true) {
            if (try self.takeSignals()) |event| return event;
            if (self.parse()) |event| {
                if (self.options.suspend_key and isSuspendKey(event)) return try self.suspendJob();
                return event;
            }
            var wait: i32 = if (timeout_ms) |t| t else -1;
            // A waiting lone Esc wakes the loop when its wait is over.
            var esc_wakes = false;
            if (self.esc_since) |since| {
                const left: i32 = @intCast(std.math.clamp(
                    since + self.options.escape_ms - self.now(),
                    0,
                    self.options.escape_ms,
                ));
                if (wait < 0 or left < wait) {
                    wait = left;
                    esc_wakes = true;
                }
            }
            var fds: [2 + max_wake]posix.pollfd = undefined;
            fds[0] = .{ .fd = signal_pipe[0], .events = posix.POLL.IN, .revents = 0 };
            fds[1] = .{ .fd = self.options.input, .events = posix.POLL.IN, .revents = 0 };
            for (wake, fds[2..][0..wake.len]) |fd, *p| {
                p.* = .{ .fd = fd, .events = posix.POLL.IN, .revents = 0 };
            }
            if (try posix.poll(fds[0 .. 2 + wake.len], wait) == 0) {
                if (esc_wakes) continue;
                return null;
            }
            if (fds[1].revents != 0) {
                if (try self.fill()) |event| return event;
                continue;
            }
            for (fds[2..][0..wake.len]) |p| {
                if (p.revents != 0) return .{ .ready = p.fd };
            }
        }
    }

    /// Reads more input after the bytes not yet parsed; `closed` once the
    /// input has ended.
    fn fill(self: *Host) !?Event {
        // Earlier events have been handed out: their bytes can go.
        std.mem.copyForwards(u8, self.in_buf, self.in_buf[self.in_start..self.in_end]);
        self.in_end -= self.in_start;
        self.in_start = 0;
        // A full buffer of one incomplete sequence never completes.
        if (self.in_end == self.in_buf.len) self.in_end = 0;
        const n = posix.read(self.options.input, self.in_buf[self.in_end..]) catch |err| {
            return readFailed(err);
        };
        if (n == 0) return .{ .quit = .closed };
        self.in_end += n;
        return null;
    }

    fn parse(self: *Host) ?Event {
        while (self.in_start < self.in_end) {
            // Without Kitty flags the Escape key is a lone Esc, and so is the
            // first read of a sequence split across two: wait for the rest.
            if (self.in_end - self.in_start == 1 and self.in_buf[self.in_start] == 0x1b and
                self.options.escape_ms > 0)
            {
                const now_ms = self.now();
                const since = self.esc_since orelse now_ms;
                self.esc_since = since;
                if (now_ms - since < self.options.escape_ms) return null;
            }
            self.esc_since = null;
            const r = self.input.parse(self.in_buf[self.in_start..self.in_end]) catch {
                self.in_start += 1;
                continue;
            };
            if (r.consumed == 0) return null;
            self.in_start += r.consumed;
            const event = r.event orelse continue;
            return switch (event) {
                .key => |k| .{ .key = k },
                .mouse => |m| .{ .mouse = m },
                .mouse_leave => .mouse_leave,
                .focus => |f| .{ .focus = f },
                .paste_start => .paste_start,
                .paste_end => .paste_end,
                // In-band resize reports are not enabled; SIGWINCH drives size.
                .resize => continue,
            };
        }
        return null;
    }

    fn now(self: *Host) i64 {
        return std.Io.Clock.awake.now(self.io).toMilliseconds();
    }

    fn takeSignals(self: *Host) !?Event {
        const pending = readSignals();
        if (pending.quit) |q| return .{ .quit = q };
        if (pending.stop) return try self.suspendJob();
        if (pending.cont) {
            // Continued after a stop the Host did not make (SIGSTOP), so the
            // terminal may have been used meanwhile.
            try posix.tcsetattr(self.options.input, .FLUSH, rawMode(self.saved));
            self.repaintAll();
            return (try self.resized()) orelse .continued;
        }
        if (!pending.winch) return null;
        return self.resized();
    }

    fn resized(self: *Host) !?Event {
        const size = windowSize(self.options.output) orelse windowSize(self.options.input) orelse return null;
        if (size.cols == self.surface.width and size.rows == self.surface.height) return null;
        try self.surface.resize(size.cols, size.rows);
        return .{ .resize = size };
    }

    /// `saved` in raw mode, as `cfmakeraw` makes it: bytes arrive one at a
    /// time, unechoed and untranslated, and no key sends a signal. For a
    /// program that drives the terminal itself rather than through a Host.
    pub fn rawMode(saved: posix.termios) posix.termios {
        var raw = saved;
        raw.iflag.IGNBRK = false;
        raw.iflag.BRKINT = false;
        raw.iflag.PARMRK = false;
        raw.iflag.ISTRIP = false;
        raw.iflag.INLCR = false;
        raw.iflag.IGNCR = false;
        raw.iflag.ICRNL = false;
        raw.iflag.IXON = false;
        raw.oflag.OPOST = false;
        raw.lflag.ECHO = false;
        raw.lflag.ECHONL = false;
        raw.lflag.ICANON = false;
        raw.lflag.ISIG = false;
        raw.lflag.IEXTEN = false;
        raw.cflag.CSIZE = .CS8;
        raw.cflag.PARENB = false;
        raw.cc[@backingInt(posix.V.MIN)] = 1;
        raw.cc[@backingInt(posix.V.TIME)] = 0;
        return raw;
    }

    fn installSignals(self: *Host) void {
        const act: posix.Sigaction = .{
            .handler = .{ .handler = onSignal },
            .mask = posix.sigemptyset(),
            .flags = posix.SA.RESTART,
        };
        for (signals, &self.old_actions) |sig, *old| posix.sigaction(sig, &act, old);
    }

    fn restoreSignals(self: *Host) void {
        for (signals, &self.old_actions) |sig, *old| posix.sigaction(sig, old, null);
    }
};

const signals = [_]posix.SIG{ .WINCH, .TERM, .HUP, .INT, .TSTP, .CONT };
var signal_pipe: [2]posix.fd_t = .{ -1, -1 };

/// What the panic hook needs to put the terminal back while a Host holds it.
const Held = struct {
    input: posix.fd_t,
    output: posix.fd_t,
    saved: posix.termios,
    options: Host.Options,
};
var held: ?Held = null;

const Pending = struct {
    winch: bool = false,
    quit: ?Host.Quit = null,
    stop: bool = false,
    cont: bool = false,

    /// Notes signals read from the pipe, one byte each. SIGTERM wins over
    /// the other quits; between SIGHUP and SIGINT the first one wins.
    fn add(pending: *Pending, bytes: []const u8) void {
        for (bytes) |byte| {
            if (byte == @backingInt(posix.SIG.WINCH)) {
                pending.winch = true;
            } else if (byte == @backingInt(posix.SIG.TERM)) {
                pending.quit = .terminate;
            } else if (byte == @backingInt(posix.SIG.HUP)) {
                pending.quit = pending.quit orelse .hangup;
            } else if (byte == @backingInt(posix.SIG.INT)) {
                pending.quit = pending.quit orelse .interrupt;
            } else if (byte == @backingInt(posix.SIG.TSTP)) {
                pending.stop = true;
            } else if (byte == @backingInt(posix.SIG.CONT)) {
                pending.cont = true;
            }
        }
    }
};

/// What a failed read of the input means: nothing yet, the input has
/// ended (EIO: the terminal's other side has gone), or an error.
fn readFailed(err: posix.ReadError) !?Host.Event {
    return switch (err) {
        error.WouldBlock => null,
        error.InputOutput => .{ .quit = .closed },
        else => err,
    };
}

/// Drains the signal pipe.
fn readSignals() Pending {
    var pending: Pending = .{};
    var buf: [32]u8 = undefined;
    while (true) {
        const rc = system.read(signal_pipe[0], &buf, buf.len);
        if (posix.errno(rc) != .SUCCESS or rc <= 0) break;
        pending.add(buf[0..@intCast(rc)]);
    }
    return pending;
}

fn isSuspendKey(event: Host.Event) bool {
    const k = switch (event) {
        .key => |k| k,
        else => return false,
    };
    return k.codepoint == 'z' and k.action != .release and k.mods.ctrl and !k.mods.alt and
        !k.mods.shift and !k.mods.super;
}

const leave_max = 64;

/// Turns off the modes `enter` set, then leaves the alternate screen.
fn leaveSequence(options: Host.Options, buf: *[leave_max]u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    if (options.focus_events) w.writeAll("\x1b[?1004l") catch unreachable;
    if (options.bracketed_paste) w.writeAll("\x1b[?2004l") catch unreachable;
    if (options.mouse) w.writeAll("\x1b[?1006l\x1b[?1002l") catch unreachable;
    if (options.kitty_flags != 0) w.writeAll("\x1b[<u") catch unreachable;
    w.writeAll("\x1b[0m\x1b[?25h") catch unreachable;
    if (options.alt_screen) w.writeAll("\x1b[?1049l") catch unreachable;
    return w.buffered();
}

fn onSignal(sig: posix.SIG) callconv(.c) void {
    const byte = [1]u8{@truncate(@backingInt(sig))};
    _ = system.write(signal_pipe[1], &byte, byte.len);
}

fn openSignalPipe() !void {
    var fds: [2]posix.fd_t = undefined;
    if (posix.errno(system.pipe(&fds)) != .SUCCESS) return error.PipeFailed;
    errdefer for (fds) |fd| {
        _ = system.close(fd);
    };
    const nonblocking: u32 = @bitCast(posix.O{ .NONBLOCK = true });
    for (fds) |fd| {
        if (posix.errno(system.fcntl(
            fd,
            posix.F.SETFD,
            @as(u32, posix.FD_CLOEXEC),
        )) != .SUCCESS) return error.PipeFailed;
        if (posix.errno(system.fcntl(fd, posix.F.SETFL, nonblocking)) != .SUCCESS) return error.PipeFailed;
    }
    signal_pipe = fds;
}

fn closeSignalPipe() void {
    for (signal_pipe) |fd| {
        if (fd >= 0) _ = system.close(fd);
    }
    signal_pipe = .{ -1, -1 };
}

fn windowSize(fd: posix.fd_t) ?Host.Size {
    var ws: posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
    if (posix.errno(system.ioctl(fd, posix.T.IOCGWINSZ, @intFromPtr(&ws))) != .SUCCESS) return null;
    if (ws.col == 0 or ws.row == 0) return null;
    return .{ .cols = ws.col, .rows = ws.row };
}

const testing = std.testing;

/// A Host reading a pipe instead of a terminal, for the parts of `next`
/// that need no terminal. Only the input side is set up: no surface, no
/// output, no signal handlers.
fn pipeHost(fd: posix.fd_t, in_buf: []u8) Host {
    return .{
        .gpa = testing.allocator,
        .io = testing.io,
        .env = undefined,
        .options = .{ .input = fd },
        .surface = undefined,
        .saved = undefined,
        .out = undefined,
        .out_buf = &.{},
        .in_buf = in_buf,
    };
}

const Pipe = struct {
    fds: [2]posix.fd_t,

    fn open() !Pipe {
        var fds: [2]posix.fd_t = undefined;
        if (posix.errno(system.pipe(&fds)) != .SUCCESS) return error.PipeFailed;
        return .{ .fds = fds };
    }
    fn write(p: Pipe, bytes: []const u8) !void {
        if (system.write(p.fds[1], bytes.ptr, bytes.len) != bytes.len) return error.WriteFailed;
    }
    fn closeWriter(p: *Pipe) void {
        _ = system.close(p.fds[1]);
        p.fds[1] = -1;
    }
    fn close(p: *Pipe) void {
        for (p.fds) |fd| {
            if (fd >= 0) _ = system.close(fd);
        }
    }
};

fn expectKey(event: ?Host.Event, codepoint: u21) !void {
    try testing.expect(event != null and event.? == .key);
    try testing.expectEqual(codepoint, event.?.key.codepoint);
}

test "next: null on timeout, keys, a dropped full buffer, closed at end of input" {
    var input = try Pipe.open();
    defer input.close();
    var buf: [4]u8 = undefined;
    var host = pipeHost(input.fds[0], &buf);
    try testing.expectEqual(null, try host.next(0));
    try testing.expectEqual(null, try host.next(5));
    try input.write("a");
    try expectKey(try host.next(0), 'a');
    // An unfinished sequence that fills the buffer is dropped for what follows.
    try input.write("\x1b[1;");
    try testing.expectEqual(null, try host.next(0));
    try input.write("b");
    try expectKey(try host.next(0), 'b');
    input.closeWriter();
    try testing.expectEqual(Host.Event{ .quit = .closed }, (try host.next(null)).?);
}

test "nextWith: a ready descriptor wakes it, after the terminal's own input" {
    var input = try Pipe.open();
    defer input.close();
    var server = try Pipe.open();
    defer server.close();
    var buf: [64]u8 = undefined;
    var host = pipeHost(input.fds[0], &buf);
    const wake = [_]posix.fd_t{server.fds[0]};
    try testing.expectEqual(null, try host.nextWith(0, &wake));
    try server.write("x");
    try input.write("a");
    try expectKey(try host.nextWith(null, &wake), 'a');
    const ready: Host.Event = .{ .ready = server.fds[0] };
    try testing.expectEqual(ready, (try host.nextWith(null, &wake)).?);
    // Still ready: the Host does not read it.
    try testing.expectEqual(ready, (try host.nextWith(0, &wake)).?);
}

test "a failed read is nothing yet, the end of input, or an error" {
    try testing.expectEqual(null, try readFailed(error.WouldBlock));
    try testing.expectEqual(Host.Event{ .quit = .closed }, (try readFailed(error.InputOutput)).?);
    try testing.expectError(error.AccessDenied, readFailed(error.AccessDenied));
}

test "signals: SIGTERM wins, else the first of SIGHUP and SIGINT" {
    const s = struct {
        fn byte(sig: posix.SIG) u8 {
            return @intCast(@backingInt(sig));
        }
    }.byte;
    const cases = [_]struct { bytes: []const u8, want: Pending }{
        .{ .bytes = &.{}, .want = .{} },
        .{ .bytes = &.{ s(.HUP), s(.TERM) }, .want = .{ .quit = .terminate } },
        .{ .bytes = &.{ s(.TERM), s(.INT) }, .want = .{ .quit = .terminate } },
        .{ .bytes = &.{ s(.INT), s(.HUP) }, .want = .{ .quit = .interrupt } },
        .{ .bytes = &.{ s(.HUP), s(.INT) }, .want = .{ .quit = .hangup } },
        .{
            .bytes = &.{ s(.WINCH), s(.TSTP), s(.CONT), 99 },
            .want = .{ .winch = true, .stop = true, .cont = true },
        },
    };
    for (cases) |c| {
        var got: Pending = .{};
        got.add(c.bytes);
        try testing.expectEqual(c.want, got);
    }
}

test "leaveSequence undoes the modes the options set" {
    const cases = [_]struct { options: Host.Options, want: []const u8 }{
        .{
            .options = .{ .alt_screen = false, .kitty_flags = 0 },
            .want = "\x1b[0m\x1b[?25h",
        },
        .{ .options = .{}, .want = "\x1b[<u\x1b[0m\x1b[?25h\x1b[?1049l" },
        .{
            .options = .{ .mouse = true, .bracketed_paste = true, .focus_events = true },
            .want = "\x1b[?1004l\x1b[?2004l\x1b[?1006l\x1b[?1002l\x1b[<u\x1b[0m\x1b[?25h" ++
                "\x1b[?1049l",
        },
    };
    for (cases) |c| {
        var buf: [leave_max]u8 = undefined;
        try testing.expectEqualStrings(c.want, leaveSequence(c.options, &buf));
    }
}

test "rawMode turns off line editing, echo, signals and output translation" {
    var cooked = std.mem.zeroes(posix.termios);
    cooked.lflag.ICANON = true;
    cooked.lflag.ECHO = true;
    cooked.lflag.ISIG = true;
    cooked.iflag.ICRNL = true;
    cooked.iflag.IXON = true;
    cooked.oflag.OPOST = true;
    cooked.cflag.PARENB = true;
    const raw = Host.rawMode(cooked);
    try testing.expect(!raw.lflag.ICANON and !raw.lflag.ECHO and !raw.lflag.ISIG);
    try testing.expect(!raw.iflag.ICRNL and !raw.iflag.IXON and !raw.oflag.OPOST);
    try testing.expect(!raw.cflag.PARENB and raw.cflag.CSIZE == .CS8);
    try testing.expectEqual(1, raw.cc[@backingInt(posix.V.MIN)]);
    try testing.expectEqual(0, raw.cc[@backingInt(posix.V.TIME)]);
}
