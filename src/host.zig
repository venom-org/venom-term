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
//! whole frame. Images are sent again only by drawing their views again, so
//! draw before that `present`. One Host may be active per process: it owns
//! the process's handlers for those signals, SIGCONT and SIGWINCH while it
//! lives.
//!
//! `run` hands the terminal to another full-screen program, an editor say,
//! and `next` returns `ended` once the Host has it back. `copy` writes the
//! clipboard. With `probe`, `keyboard` and `clipboard` say what the terminal
//! answered. Call a Host from one thread only.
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
    /// Whether the Kitty keyboard flags are active. Read it after `probed`;
    /// it stays `unknown` without `Options.probe`.
    keyboard: Keyboard = .unknown,
    /// Whether the terminal takes a clipboard write. `init` recognizes some
    /// that do not; an answer to `Options.probe` can say that one does.
    clipboard: Clipboard = .unknown,
    /// The questions of `probe` are open; `enter` asks them.
    probing: bool,
    /// Clipboard writes need tmux's wrapper to reach the terminal.
    in_tmux: bool = false,
    /// The program that has the terminal; see `run`.
    guest: ?posix.pid_t = null,
    /// What `next` still has to say after `ended`.
    owed_quit: ?Quit = null,
    owed_resize: bool = false,
    old_actions: [signals.len]posix.Sigaction = undefined,
    old_guest_actions: [guest_signals.len]posix.Sigaction = undefined,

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
        /// Asks the terminal what it can do; `probed` says that `keyboard`
        /// and `clipboard` hold the answers.
        probe: bool = false,
        /// The most bytes `copy` takes. Many terminals and multiplexers
        /// silently drop a longer clipboard write than the default.
        clipboard_max: usize = 100_000,
    };
    pub const Keyboard = enum {
        /// Not asked, or not answered yet.
        unknown,
        /// Without the Kitty flags: Ctrl+Enter is Enter, Ctrl+H Backspace.
        legacy,
        /// All of `Options.kitty_flags` are active.
        kitty,
    };
    pub const Clipboard = enum {
        /// Most terminals that take a write do not say so. Neither does
        /// tmux, which by default drops it.
        unknown,
        /// The terminal says it takes one; its settings may still refuse.
        yes,
        /// The terminal is known not to take one; `copy` fails.
        no,
    };
    /// A program for `run`.
    pub const Program = struct {
        /// The words of the command, started without a shell. A name with
        /// no slash is looked up in PATH.
        argv: []const []const u8,
        cwd: std.process.Child.Cwd = .inherit,
        /// Null for the environment of this process.
        env: ?*const std.process.Environ.Map = null,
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
        /// The program started with `run` has ended, and the Host has the
        /// terminal again. `surface` has the terminal's size (`resize`
        /// follows when it changed); the next `present` repaints it all.
        ended: std.process.Child.Term,
        /// The terminal has answered: see `keyboard` and `clipboard`.
        probed,
    };

    /// The most descriptors `nextWith` waits on besides the terminal.
    pub const max_wake = 6;

    /// Takes over the terminal on `options.input` and `options.output`.
    /// `env` is read here and on the first `present`, and must outlive the
    /// Host.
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
            .probing = options.probe,
            .clipboard = clipboardOf(env),
            .in_tmux = inTmux(env),
        };
        // Handlers first, so a signal during setup still reaches `next`.
        host.installSignals();
        errdefer host.restoreSignals();
        errdefer {
            held = null;
            posix.tcsetattr(options.input, .FLUSH, saved) catch {};
        }
        try host.enter(.fresh);
        return host;
    }

    /// Restores the terminal before the default panic handler reports.
    pub const panic = std.debug.FullPanic(panicRestore);

    /// Puts the terminal of the active Host back as it was found, for a
    /// program's own panic or crash handler. Does nothing when no Host holds
    /// the terminal. A program that `run` gave it to is ended first.
    pub fn restoreTerminal() void {
        const h = held orelse return;
        held = null;
        if (h.lent and !h.reclaim()) return;
        var buf: [leave_max]u8 = undefined;
        const bytes = if (h.lent) guest_reset else leaveSequence(h.options, &buf);
        _ = system.write(h.output, bytes.ptr, bytes.len);
        posix.tcsetattr(h.input, .NOW, h.saved) catch {};
    }

    fn panicRestore(msg: []const u8, first_trace_addr: ?usize) noreturn {
        restoreTerminal();
        std.debug.defaultPanic(msg, first_trace_addr);
    }

    /// Raw mode and the modes the options ask for. After a guest, which may
    /// have crashed, the modes it can have left on go off first.
    fn enter(self: *Host, terminal: enum { fresh, after_guest }) !void {
        // NOW, not FLUSH: keys typed while the program starts (typeahead)
        // stay queued and arrive as its first events. What a guest left
        // unread is in the modes of the guest, and goes. When the shell has
        // the terminal, this stops the job until it is in the foreground.
        if (terminal == .after_guest) _ = held.?.reclaim();
        try posix.tcsetattr(
            self.options.input,
            if (terminal == .fresh) .NOW else .FLUSH,
            rawMode(self.saved),
        );
        held = .{
            .input = self.options.input,
            .output = self.options.output,
            .saved = self.saved,
            .options = self.options,
        };
        const w = &self.out.interface;
        if (terminal == .after_guest) try w.writeAll(guest_reset);
        if (self.options.alt_screen) try w.writeAll("\x1b[?1049h");
        if (terminal == .after_guest) try w.writeAll("\x1b[=0u");
        if (self.options.kitty_flags != 0) try w.print("\x1b[>{d}u", .{self.options.kitty_flags});
        if (self.options.mouse) try w.writeAll("\x1b[?1002h\x1b[?1006h");
        if (self.options.bracketed_paste) try w.writeAll("\x1b[?2004h");
        if (self.options.focus_events) try w.writeAll("\x1b[?1004h");
        // Every terminal answers the second (DA1), so an answer to that one
        // alone means no Kitty keyboard.
        if (self.probing) try w.writeAll("\x1b[?u\x1b[c");
        try w.flush();
    }

    /// Undoes `enter`; the Host stays usable for another `enter`.
    fn leave(self: *Host) void {
        const w = &self.out.interface;
        self.surface.deleteImages(w) catch {};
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
    fn repaintAll(self: *Host) !void {
        try self.surface.forgetImages();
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
        const ours = defaultStop();
        _ = system.kill(0, .TSTP);
        // Continued, and SIGCONT handled, by the time kill returns.
        posix.sigaction(.TSTP, &ours, null);
        try self.enter(.fresh);
        try self.repaintAll();
        const pending = readSignals();
        if (pending.quit) |q| return .{ .quit = q };
        return (try self.resized()) orelse .continued;
    }

    /// Hands the terminal, as `init` found it, to another program and
    /// returns once that has started. Go on calling `next`: until the
    /// program ends the Host reads no input and `present` writes nothing,
    /// while `next` still waits, times out and returns `ready` and `quit`.
    /// Then `next` takes the terminal back, whatever state the program left
    /// it in, and returns `ended`. When the program cannot be started, the
    /// Host has the terminal back and the error says why
    /// (`error.FileNotFound`: there is no such program).
    ///
    /// The program runs in this process's job, so Ctrl+Z in it stops both,
    /// and the shell continues both. Meanwhile SIGINT and SIGQUIT are the
    /// program's alone, and SIGCHLD has the Host's handler. Input that was
    /// read but not yet returned is dropped, because it was typed for the
    /// program, and so is what the program left unread. A shell that the
    /// program leaves behind on the terminal is ended too. When the terminal
    /// closes meanwhile, a `quit` follows `ended`.
    pub fn run(self: *Host, program: Program) !void {
        if (self.guest != null) return error.TerminalLent;
        self.in_start = 0;
        self.in_end = 0;
        self.esc_since = null;
        self.leave();
        held = .{
            .input = self.options.input,
            .output = self.options.output,
            .saved = self.saved,
            .options = self.options,
            .lent = true,
            .input_flags = fileFlags(self.options.input),
            .output_flags = fileFlags(self.options.output),
        };
        self.installGuestSignals();
        const child = std.process.spawn(self.io, .{
            .argv = program.argv,
            .cwd = program.cwd,
            .environ_map = program.env,
            .stdin = guestStdio(self.options.input, posix.STDIN_FILENO),
            .stdout = guestStdio(self.options.output, posix.STDOUT_FILENO),
        }) catch |err| {
            self.restoreGuestSignals();
            try self.takeBack();
            return err;
        };
        self.guest = child.id.?;
        held.?.guest = child.id.?;
    }

    /// What `next` has to say while a guest has the terminal.
    fn guestEvent(self: *Host, pid: posix.pid_t) !?Event {
        const pending = readSignals();
        // Ctrl+Z in the guest reaches the whole job. The guest has put the
        // terminal back, so this process only has to stop as well.
        if (pending.stop) {
            const ours = defaultStop();
            posix.raise(.TSTP) catch {};
            posix.sigaction(.TSTP, &ours, null);
        }
        // `fg` gives the job the terminal before it continues it; after `bg`
        // the shell keeps it.
        if (pending.stop or pending.cont) {
            held.?.background = tcgetpgrp(self.options.input) != getpgrp();
        }
        const term = reap(pid) orelse {
            return if (pending.quit) |q| .{ .quit = q } else null;
        };
        self.guest = null;
        held.?.guest = null;
        self.restoreGuestSignals();
        if (pending.quit) |q| self.owed_quit = q;
        try self.takeBack();
        return .{ .ended = term };
    }

    /// The Host's modes again after a guest. A terminal that has closed
    /// meanwhile is a `quit` to come, not an error.
    fn takeBack(self: *Host) !void {
        self.enter(.after_guest) catch |err| switch (err) {
            error.ProcessOrphaned, error.NotATerminal, error.WriteFailed => {
                self.owed_quit = self.owed_quit orelse .closed;
                return;
            },
            else => return err,
        };
        try self.repaintAll();
        if (try self.resized() != null) self.owed_resize = true;
    }

    /// Puts `data` on the clipboard of the host terminal (OSC 52), also over
    /// SSH. Any bytes are safe. Fails, with nothing written, on more than
    /// `Options.clipboard_max` bytes, in a terminal known not to take it
    /// (`clipboard`) and while a program has the terminal. A terminal does
    /// not confirm a write, so success means only that it was sent.
    pub fn copy(self: *Host, data: []const u8) !void {
        if (self.guest != null) return error.TerminalLent;
        if (self.clipboard == .no) return error.ClipboardUnsupported;
        if (data.len > self.options.clipboard_max) return error.ClipboardTooLarge;
        const w = &self.out.interface;
        errdefer {
            // Ends a sequence that was cut off, or the terminal would take
            // what is written next for a part of it.
            _ = w.consumeAll();
            _ = system.write(self.options.output, "\x1b\\", 2);
        }
        try writeClipboard(w, data, self.in_tmux);
        try w.flush();
    }

    /// Puts the terminal back as `init` found it and releases everything.
    /// A program that still has the terminal gets SIGTERM, and SIGKILL when
    /// it has not ended a second later.
    pub fn deinit(self: *Host) void {
        const w = &self.out.interface;
        const lent: ?Held = if (held) |h| (if (h.lent) h else null) else null;
        // Not when the shell has the terminal: it is in the shell's modes.
        const ours = if (lent) |h| h.reclaim() else true;
        if (self.guest != null) self.restoreGuestSignals();
        if (lent != null) {
            // The screen shows what the guest left, not the surface.
            var discard: std.Io.Writer.Discarding = .init(&.{});
            self.surface.deinit(&discard.writer);
            if (ours) w.writeAll(guest_reset) catch {};
        } else {
            // The surface resets what it drew with (cursor, style) while the
            // alternate screen still shows.
            self.surface.deinit(w);
            var buf: [leave_max]u8 = undefined;
            w.writeAll(leaveSequence(self.options, &buf)) catch {};
        }
        w.flush() catch {};
        if (ours) posix.tcsetattr(self.options.input, .FLUSH, self.saved) catch {};
        held = null;
        self.restoreSignals();
        closeSignalPipe();
        self.gpa.free(self.out_buf);
        self.gpa.free(self.in_buf);
        self.* = undefined;
    }

    /// Writes what changed on `surface` since the last present; nothing
    /// while a program has the terminal, or when that closed meanwhile and
    /// `next` is about to say so.
    pub fn present(self: *Host) !void {
        if (self.guest != null or self.owed_quit != null) return;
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
            if (self.owed_quit) |q| {
                self.owed_quit = null;
                return .{ .quit = q };
            }
            if (self.guest) |pid| {
                if (try self.guestEvent(pid)) |event| return event;
            } else {
                if (self.owed_resize) {
                    self.owed_resize = false;
                    return .{ .resize = .{
                        .cols = self.surface.width,
                        .rows = self.surface.height,
                    } };
                }
                if (try self.takeSignals()) |event| return event;
                if (self.parse()) |event| {
                    if (!self.options.suspend_key or !isSuspendKey(event)) return event;
                    return try self.suspendJob();
                }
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
            // A guest's input is not looked at: poll skips a negative fd.
            fds[1] = .{
                .fd = if (self.guest == null) self.options.input else -1,
                .events = posix.POLL.IN,
                .revents = 0,
            };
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
            const sequence = self.in_buf[self.in_start..][0..r.consumed];
            self.in_start += r.consumed;
            if (self.probing and r.event == null and self.takeAnswer(sequence)) return .probed;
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

    /// Notes an answer to the questions of `enter`; true on the last one.
    fn takeAnswer(self: *Host, sequence: []const u8) bool {
        if (!std.mem.startsWith(u8, sequence, "\x1b[?")) return false;
        const body = sequence[3 .. sequence.len - 1];
        switch (sequence[sequence.len - 1]) {
            'u' => {
                const active = std.fmt.parseInt(u16, body, 10) catch return false;
                const asked: u16 = self.options.kitty_flags;
                self.keyboard = if (asked != 0 and active & asked == asked) .kitty else .legacy;
                return false;
            },
            'c' => {
                if (self.keyboard == .unknown) self.keyboard = .legacy;
                var attributes = std.mem.splitScalar(u8, body, ';');
                while (attributes.next()) |attribute| {
                    if (std.mem.eql(u8, attribute, "52")) self.clipboard = .yes;
                }
                self.probing = false;
                return true;
            },
            else => return false,
        }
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
            try self.repaintAll();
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

    /// SIGCHLD wakes `next`. Ctrl+C and Ctrl+\ in a guest that leaves them
    /// to the terminal reach the whole job, and are not for this process:
    /// a handler, because an ignored signal would stay ignored in the guest.
    fn installGuestSignals(self: *Host) void {
        for (guest_signals, &self.old_guest_actions) |sig, *old| {
            const act: posix.Sigaction = .{
                .handler = .{ .handler = if (sig == .CHLD) onSignal else onIgnored },
                .mask = posix.sigemptyset(),
                .flags = posix.SA.RESTART | posix.SA.NOCLDSTOP,
            };
            posix.sigaction(sig, &act, old);
        }
    }

    fn restoreGuestSignals(self: *Host) void {
        for (guest_signals, &self.old_guest_actions) |sig, *old| posix.sigaction(sig, old, null);
    }
};

const signals = [_]posix.SIG{ .WINCH, .TERM, .HUP, .INT, .TSTP, .CONT };
const guest_signals = [_]posix.SIG{ .INT, .QUIT, .CHLD };
var signal_pipe: [2]posix.fd_t = .{ -1, -1 };

/// What the panic hook needs to put the terminal back, while a Host holds it
/// or has lent it.
const Held = struct {
    input: posix.fd_t,
    output: posix.fd_t,
    saved: posix.termios,
    options: Host.Options,
    /// Another program has the terminal, or had it last.
    lent: bool = false,
    guest: ?posix.pid_t = null,
    /// The job was continued with `bg` while the guest ran, so the terminal
    /// is the shell's.
    background: bool = false,
    /// What F_GETFL said of the two files before the guest, which shares
    /// them and can leave O_NONBLOCK on.
    input_flags: ?c_int = null,
    output_flags: ?c_int = null,

    /// Ends the guest if it still runs, and undoes what it did to the
    /// terminal other than its modes. False when the terminal is the
    /// shell's that runs this job. System calls only, for the panic hook.
    ///
    /// A shell in the guest makes its own process group the foreground one,
    /// and when it is killed, or outlives the guest, that stays so. This
    /// process would be stopped at its next change of modes. So it takes the
    /// foreground back and ends what is left in that group, which would go
    /// on using the terminal.
    fn reclaim(h: Held) bool {
        if (h.input_flags) |f| _ = system.fcntl(h.input, posix.F.SETFL, f);
        if (h.output_flags) |f| _ = system.fcntl(h.output, posix.F.SETFL, f);
        const own = getpgrp();
        const foreground = tcgetpgrp(h.input);
        // Negative: the terminal has closed.
        const lost = foreground > 1 and foreground != own;
        const shell = lost and (h.background or
            foreground == getsid(0) or foreground == getpgid(getppid()));
        if (!lost and h.guest == null) return true;

        // From the background, taking the foreground stops this process, and
        // so does a guest there that puts its modes back.
        const ignore: posix.Sigaction = .{
            .handler = .{ .handler = posix.SIG.IGN },
            .mask = posix.sigemptyset(),
            .flags = 0,
        };
        var ttou: posix.Sigaction = undefined;
        posix.sigaction(.TTOU, &ignore, &ttou);
        defer posix.sigaction(.TTOU, &ttou, null);
        if (lost and !shell) _ = tcsetpgrp(h.input, own);
        endGuest(h.guest, if (lost and !shell) foreground else null);
        // A shell gives the foreground to the group it got it from.
        if (lost and !shell) _ = tcsetpgrp(h.input, own);
        return !shell;
    }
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

/// Lets SIGTSTP stop the process; returns the action to put back.
fn defaultStop() posix.Sigaction {
    const default: posix.Sigaction = .{
        .handler = .{ .handler = posix.SIG.DFL },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    var ours: posix.Sigaction = undefined;
    posix.sigaction(.TSTP, &default, &ours);
    return ours;
}

fn guestStdio(fd: posix.fd_t, standard: posix.fd_t) std.process.SpawnOptions.StdIo {
    if (fd == standard) return .inherit;
    return .{ .file = .{ .handle = fd, .flags = .{ .nonblocking = false } } };
}

/// How the child `pid` ended; null while it runs.
fn reap(pid: posix.pid_t) ?std.process.Child.Term {
    var status: i32 = 0;
    const rc = system.waitpid(pid, &status, posix.W.NOHANG);
    // Reaped by other code of this process: how it ended is lost.
    if (posix.errno(rc) != .SUCCESS) return .{ .unknown = 0 };
    if (rc == 0) return null;
    return std.Io.Threaded.statusToTerm(@bitCast(status));
}

const guest_grace_ms = 1000;

/// Ends the child `pid` with SIGTERM, so that an editor can keep its
/// recovery file, and the process group `group` with SIGHUP, as when its
/// terminal closes; then both with SIGKILL.
fn endGuest(pid: ?posix.pid_t, group: ?posix.pid_t) void {
    const step_ms = 10;
    // One entry that is skipped, because some kernels check the address of
    // an empty list as well.
    var nothing = [_]posix.pollfd{.{ .fd = -1, .events = 0, .revents = 0 }};
    var child = pid;
    for ([_][2]posix.SIG{ .{ .TERM, .HUP }, .{ .KILL, .KILL } }) |sig| {
        // A stopped process gets the first signal only once it is continued.
        if (child) |p| {
            _ = system.kill(p, sig[0]);
            _ = system.kill(p, .CONT);
        }
        if (group) |g| {
            _ = system.kill(-g, sig[1]);
            _ = system.kill(-g, .CONT);
        }
        for (0..guest_grace_ms / step_ms) |_| {
            if (child) |p| if (reap(p) != null) {
                child = null;
            };
            // Signal 0 only asks whether the group exists.
            const group_gone = if (group) |g|
                posix.errno(system.kill(-g, @fromBackingInt(0))) == .SRCH
            else
                true;
            if (child == null and group_gone) return;
            _ = posix.poll(&nothing, step_ms) catch {};
        }
    }
}

/// Turns off what a full-screen program can have left on when it ended
/// without cleaning up, on the screen it was on, then goes to the primary
/// screen. Changes nothing after a program that did clean up.
const guest_reset =
    // Ends a sequence that was cut off, and a held-back frame.
    "\x1b\\\x1b[?2026l" ++
    // Mouse, focus and paste, colour scheme and size reports.
    "\x1b[?1000l\x1b[?1002l\x1b[?1003l\x1b[?1005l\x1b[?1006l\x1b[?1015l\x1b[?1016l" ++
    "\x1b[?1004l\x1b[?2004l\x1b[?2031l\x1b[?2048l" ++
    // Keys: Kitty flags, xterm's modifyOtherKeys, cursor keys and keypad.
    "\x1b[=0u\x1b[>4;0m\x1b[?1l\x1b>" ++
    // Drawing: insert, reversed screen, origin and wrap, ASCII, style.
    "\x1b[4l\x1b[?5l\x1b[?6l\x1b[?7h\x1b(B\x0f\x1b[0m" ++
    // Setting the margins moves the cursor.
    "\x1b7\x1b[r\x1b8" ++
    "\x1b[0 q\x1b[?25h\x1b[?1049l" ++
    // Each screen has Kitty flags of its own.
    "\x1b[=0u";

/// `no` for the terminals known not to take a clipboard write.
fn clipboardOf(env: *const std.process.Environ.Map) Host.Clipboard {
    const name = env.get("TERM") orelse "";
    for ([_][]const u8{ "linux", "dumb" }) |x| if (std.mem.eql(u8, name, x)) return .no;
    const program = env.get("TERM_PROGRAM") orelse "";
    return if (std.mem.eql(u8, program, "Apple_Terminal")) .no else .unknown;
}

/// TMUX is not passed on over SSH; TERM is.
fn inTmux(env: *const std.process.Environ.Map) bool {
    if (env.get("TMUX")) |tmux| if (tmux.len > 0) return true;
    return std.mem.startsWith(u8, env.get("TERM") orelse "", "tmux");
}

/// OSC 52 with `data` in base64. tmux takes that itself with its option
/// `set-clipboard on`, and passes on a wrapped one with `allow-passthrough
/// on`. It does not say which is on, so it gets both: with both on, the
/// terminal gets the same text twice.
fn writeClipboard(w: *std.Io.Writer, data: []const u8, tmux: bool) !void {
    const base64 = &std.base64.standard.Encoder;
    try w.writeAll("\x1b]52;c;");
    try base64.encodeWriter(w, data);
    try w.writeAll("\x1b\\");
    if (!tmux) return;
    // Inside the wrapper every ESC is doubled.
    try w.writeAll("\x1bPtmux;\x1b\x1b]52;c;");
    try base64.encodeWriter(w, data);
    try w.writeAll("\x1b\x1b\\\x1b\\");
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

fn onIgnored(_: posix.SIG) callconv(.c) void {}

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

extern "c" fn getpgrp() posix.pid_t;
extern "c" fn getpgid(pid: posix.pid_t) posix.pid_t;
extern "c" fn getppid() posix.pid_t;
extern "c" fn getsid(pid: posix.pid_t) posix.pid_t;
extern "c" fn tcgetpgrp(fd: posix.fd_t) posix.pid_t;
extern "c" fn tcsetpgrp(fd: posix.fd_t, group: posix.pid_t) c_int;

fn fileFlags(fd: posix.fd_t) ?c_int {
    const rc = system.fcntl(fd, posix.F.GETFL, @as(c_int, 0));
    return if (posix.errno(rc) == .SUCCESS) rc else null;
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
        .probing = false,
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

test "a clipboard write is one sequence, with a wrapped copy in tmux" {
    const cases = [_]struct { tmux: bool, want: []const u8 }{
        .{ .tmux = false, .want = "\x1b]52;c;G1xhB/8=\x1b\\" },
        .{
            .tmux = true,
            .want = "\x1b]52;c;G1xhB/8=\x1b\\" ++
                "\x1bPtmux;\x1b\x1b]52;c;G1xhB/8=\x1b\x1b\\\x1b\\",
        },
    };
    for (cases) |c| {
        var buf: [128]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try writeClipboard(&w, "\x1b\\a\x07\xff", c.tmux);
        try testing.expectEqualStrings(c.want, w.buffered());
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
