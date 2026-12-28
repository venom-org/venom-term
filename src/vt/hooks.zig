//! The C callbacks libghostty-vt calls into a Vt, and the filters on the
//! colour query replies it writes to the PTY. Each forwards to the
//! embedder's `Vt.Callbacks` or answers from the Vt's own state.
const std = @import("std");
const c = @import("ghostty_c");
const core = @import("core.zig");
const Vt = @import("root.zig").Vt;
const Impl = core.Impl;
const Error = core.Error;
const check = core.check;
const fromContext = core.fromContext;

/// Points every callback of `p`'s terminal at `p`.
pub fn install(p: *Impl) Error!void {
    try check(c.ghostty_terminal_set(p.terminal, c.GHOSTTY_TERMINAL_OPT_USERDATA, p));
    try check(c.ghostty_terminal_set(
        p.terminal,
        c.GHOSTTY_TERMINAL_OPT_WRITE_PTY,
        @ptrCast(&writePty),
    ));
    try check(c.ghostty_terminal_set(
        p.terminal,
        c.GHOSTTY_TERMINAL_OPT_PROGRAM_STATUS,
        @ptrCast(&programStatus),
    ));
    try check(c.ghostty_terminal_set(
        p.terminal,
        c.GHOSTTY_TERMINAL_OPT_SEMANTIC_PROMPT,
        @ptrCast(&semanticPrompt),
    ));
    try check(c.ghostty_terminal_set(
        p.terminal,
        c.GHOSTTY_TERMINAL_OPT_RESET,
        @ptrCast(&reset),
    ));
    try check(c.ghostty_terminal_set(
        p.terminal,
        c.GHOSTTY_TERMINAL_OPT_BELL,
        @ptrCast(&bell),
    ));
    try check(c.ghostty_terminal_set(
        p.terminal,
        c.GHOSTTY_TERMINAL_OPT_DESKTOP_NOTIFICATION,
        @ptrCast(&desktopNotification),
    ));
    try check(c.ghostty_terminal_set(
        p.terminal,
        c.GHOSTTY_TERMINAL_OPT_XTVERSION,
        @ptrCast(&xtversion),
    ));
    try check(c.ghostty_terminal_set(
        p.terminal,
        c.GHOSTTY_TERMINAL_OPT_SIZE,
        @ptrCast(&sizeReport),
    ));
    try check(c.ghostty_terminal_set(
        p.terminal,
        c.GHOSTTY_TERMINAL_OPT_COLOR_SCHEME,
        @ptrCast(&colorScheme),
    ));
    try check(c.ghostty_terminal_set(
        p.terminal,
        c.GHOSTTY_TERMINAL_OPT_DEVICE_ATTRIBUTES,
        @ptrCast(&deviceAttributes),
    ));
    try installClipboard(p);
}
/// Installs libghostty's clipboard callbacks only for the ones set:
/// an installed read callback also turns Kitty paste events on.
pub fn installClipboard(p: *Impl) Error!void {
    try check(c.ghostty_terminal_set(
        p.terminal,
        c.GHOSTTY_TERMINAL_OPT_CLIPBOARD_WRITE,
        if (p.callbacks.clipboard_write != null) @ptrCast(&clipboardWrite) else null,
    ));
    try check(c.ghostty_terminal_set(
        p.terminal,
        c.GHOSTTY_TERMINAL_OPT_CLIPBOARD_READ,
        if (p.callbacks.clipboard_read != null) @ptrCast(&clipboardRead) else null,
    ));
}
fn string(s: c.GhosttyString) []const u8 {
    return if (s.len == 0) "" else s.ptr[0..s.len];
}
fn writePty(
    terminal: c.GhosttyTerminal,
    ctx: ?*anyopaque,
    data: [*c]const u8,
    len: usize,
) callconv(.c) void {
    const p = fromContext(ctx);
    if (p.drop_clipboard_reply) {
        p.drop_clipboard_reply = false;
        if (std.mem.startsWith(u8, data[0..len], "\x1b]52;")) return;
    }
    const cb = p.callbacks.write_pty orelse return;
    const bytes = data[0..len];
    if (!p.image_replies and std.mem.startsWith(u8, bytes, "\x1b_G")) return;
    if (p.query_colors.palette != null) return cb(p.callbacks.context, bytes);
    if (std.mem.startsWith(u8, bytes, osc21)) return filterOsc21(terminal, p, cb, bytes);
    if (!std.mem.startsWith(u8, bytes, osc4)) return cb(p.callbacks.context, bytes);
    // Without a query palette, the answers for ANSI 0 to 15 would be
    // libghostty's built-in colours, not the screen's: drop them, except
    // entries the program set itself. One OSC 4 reply holds one report per
    // queried index, each `ESC ] 4 ; n ; rgb:... ST`.
    const builtin: BuiltinAnsi = .init(terminal);
    var kept: usize = 0;
    var at: usize = 0;
    while (at < bytes.len) {
        const end = std.mem.indexOfPos(u8, bytes, at + 1, "\x1b]") orelse bytes.len;
        if (osc4Index(bytes[at..end])) |index| if (builtin.has(index)) {
            if (at > kept) cb(p.callbacks.context, bytes[kept..at]);
            kept = end;
        };
        at = end;
    }
    if (bytes.len > kept) cb(p.callbacks.context, bytes[kept..]);
}
/// The ANSI 0 to 15 entries that still hold libghostty's built-in colour:
/// no query palette replaced them and the program did not set them.
const BuiltinAnsi = struct {
    known: bool,
    current: [256]c.GhosttyColorRgb,
    defaults: [256]c.GhosttyColorRgb,
    fn init(terminal: c.GhosttyTerminal) BuiltinAnsi {
        var self: BuiltinAnsi = undefined;
        self.known = c.ghostty_terminal_get(
            terminal,
            c.GHOSTTY_TERMINAL_DATA_COLOR_PALETTE,
            &self.current,
        ) == c.GHOSTTY_SUCCESS and c.ghostty_terminal_get(
            terminal,
            c.GHOSTTY_TERMINAL_DATA_COLOR_PALETTE_DEFAULT,
            &self.defaults,
        ) == c.GHOSTTY_SUCCESS;
        return self;
    }
    fn has(self: *const BuiltinAnsi, index: u8) bool {
        return index < 16 and
            !(self.known and !std.meta.eql(self.current[index], self.defaults[index]));
    }
};
/// The OSC 21 (Kitty colour protocol) counterpart of the OSC 4 filter: one
/// reply, `ESC ] 21 ; key=value ; ... ST`. Drops the `n=...` items for
/// built-in ANSI entries, the way libghostty leaves out keys it has no
/// colour for, and the whole reply when no item is left.
fn filterOsc21(
    terminal: c.GhosttyTerminal,
    p: *Impl,
    cb: *const fn (?*anyopaque, []const u8) void,
    bytes: []const u8,
) void {
    const term_len: usize = if (std.mem.endsWith(u8, bytes, "\x1b\\"))
        2
    else if (std.mem.endsWith(u8, bytes, "\x07"))
        1
    else
        0;
    if (term_len == 0) return cb(p.callbacks.context, bytes);
    const body_end = bytes.len - term_len;
    const builtin: BuiltinAnsi = .init(terminal);
    // Two passes: the first only finds out whether any item stays.
    var pass: u2 = 0;
    while (pass < 2) : (pass += 1) {
        var kept: usize = 0;
        var any = false;
        var at = osc21.len - 1; // each item starts at its `;`
        while (at < body_end) {
            const end = std.mem.indexOfScalarPos(u8, bytes[0..body_end], at + 1, ';') orelse body_end;
            const item = bytes[at + 1 .. end];
            const eq = std.mem.indexOfScalar(u8, item, '=') orelse item.len;
            const index = std.fmt.parseInt(u8, item[0..eq], 10) catch null;
            if (index != null and builtin.has(index.?)) {
                if (pass == 1 and at > kept) cb(p.callbacks.context, bytes[kept..at]);
                kept = end;
            } else any = true;
            at = end;
        }
        if (!any) return;
        if (pass == 1 and bytes.len > kept) cb(p.callbacks.context, bytes[kept..]);
    }
}
const osc21 = "\x1b]21;";
const osc4 = "\x1b]4;";
/// The palette index of one OSC 4 report, or null if it is not one.
fn osc4Index(report: []const u8) ?u8 {
    if (!std.mem.startsWith(u8, report, osc4)) return null;
    const rest = report[osc4.len..];
    const semi = std.mem.indexOfScalar(u8, rest, ';') orelse return null;
    return std.fmt.parseInt(u8, rest[0..semi], 10) catch null;
}
fn programStatus(
    _: c.GhosttyTerminal,
    ctx: ?*anyopaque,
    raw: [*c]const c.GhosttyTerminalProgramStatus,
) callconv(.c) void {
    const p = fromContext(ctx);
    const r = raw.*;
    if (r.state > 5 or r.kind > 3) return;
    if (p.callbacks.program_status) |cb| cb(p.callbacks.context, .{
        .state = @fromBackingInt(@intCast(r.state)),
        .kind = @fromBackingInt(@intCast(r.kind)),
        .progress = if (r.progress < 0) null else @intCast(r.progress),
        .id = string(r.id),
        .app = string(r.app),
        .title = string(r.title),
        .message = string(r.message),
    });
}
fn semanticPrompt(
    _: c.GhosttyTerminal,
    ctx: ?*anyopaque,
    raw: [*c]const c.GhosttyTerminalSemanticPrompt,
) callconv(.c) void {
    const p = fromContext(ctx);
    const r = raw.*;
    if (r.kind < 1 or r.kind > 4 or r.prompt_kind > 3) return;
    if (p.callbacks.semantic_prompt) |cb| cb(p.callbacks.context, .{
        .kind = @fromBackingInt(@intCast(r.kind - 1)),
        .prompt = @fromBackingInt(@intCast(r.prompt_kind)),
        .exit_code = if (r.has_exit_code) r.exit_code else null,
        .command = string(r.command),
        .message = string(r.@"error"),
    });
}
fn bell(_: c.GhosttyTerminal, ctx: ?*anyopaque) callconv(.c) void {
    const p = fromContext(ctx);
    if (p.callbacks.bell) |cb| cb(p.callbacks.context);
}
fn desktopNotification(
    _: c.GhosttyTerminal,
    ctx: ?*anyopaque,
    raw: [*c]const c.GhosttyTerminalDesktopNotification,
) callconv(.c) void {
    const p = fromContext(ctx);
    if (p.callbacks.notification) |cb| cb(p.callbacks.context, .{
        .title = string(raw.*.title),
        .body = string(raw.*.body),
    });
}
fn xtversion(_: c.GhosttyTerminal, ctx: ?*anyopaque) callconv(.c) c.GhosttyString {
    const p = fromContext(ctx);
    return .{ .ptr = &p.xtversion_buf, .len = p.xtversion_len };
}
fn sizeReport(
    terminal: c.GhosttyTerminal,
    ctx: ?*anyopaque,
    out: [*c]c.GhosttySizeReportSize,
) callconv(.c) bool {
    const p = fromContext(ctx);
    var cols: u16 = 0;
    var rows: u16 = 0;
    if (c.ghostty_terminal_get(terminal, c.GHOSTTY_TERMINAL_DATA_COLS, &cols) != c.GHOSTTY_SUCCESS) return false;
    if (c.ghostty_terminal_get(terminal, c.GHOSTTY_TERMINAL_DATA_ROWS, &rows) != c.GHOSTTY_SUCCESS) return false;
    out.* = .{
        .rows = rows,
        .columns = cols,
        .cell_width = p.cell.width,
        .cell_height = p.cell.height,
    };
    return true;
}
fn colorScheme(
    _: c.GhosttyTerminal,
    ctx: ?*anyopaque,
    out: [*c]c.GhosttyColorScheme,
) callconv(.c) bool {
    const scheme = fromContext(ctx).color_scheme orelse return false;
    out.* = if (scheme == .dark) c.GHOSTTY_COLOR_SCHEME_DARK else c.GHOSTTY_COLOR_SCHEME_LIGHT;
    return true;
}
/// libghostty's default replies (`?62;22c`), plus OSC 52 in DA1
/// (`?62;22;52c`) when clipboard writes reach a callback.
fn deviceAttributes(
    _: c.GhosttyTerminal,
    ctx: ?*anyopaque,
    out: [*c]c.GhosttyDeviceAttributes,
) callconv(.c) bool {
    out.*.primary.conformance_level = c.GHOSTTY_DA_CONFORMANCE_VT220;
    out.*.primary.features[0] = c.GHOSTTY_DA_FEATURE_ANSI_COLOR;
    out.*.primary.features[1] = c.GHOSTTY_DA_FEATURE_CLIPBOARD;
    out.*.primary.num_features = if (fromContext(ctx).callbacks.clipboard_write != null) 2 else 1;
    out.*.secondary.device_type = c.GHOSTTY_DA_DEVICE_TYPE_VT220;
    return true;
}
fn clipboardSelection(location: c.GhosttyClipboardLocation) Vt.ClipboardSelection {
    return switch (location) {
        c.GHOSTTY_CLIPBOARD_LOCATION_PRIMARY => .primary,
        c.GHOSTTY_CLIPBOARD_LOCATION_SELECTION => .selection,
        else => .clipboard,
    };
}
/// Reports the text representation of a write. A write with none (Kitty
/// clipboard images only) is refused as unsupported.
fn clipboardWrite(
    _: c.GhosttyTerminal,
    ctx: ?*anyopaque,
    raw: [*c]const c.GhosttyClipboardWrite,
) callconv(.c) void {
    const p = fromContext(ctx);
    const w = raw.*;
    const contents = if (w.contents_len == 0) &[_]c.GhosttyClipboardContent{} else w.contents[0..w.contents_len];
    const text: ?[]const u8 = for (contents) |item| {
        if (std.mem.startsWith(u8, string(item.mime), "text/plain")) break string(item.data);
    } else if (contents.len == 0) "" else null;
    var reply: c.GhosttyClipboardWriteReply = .{
        .size = @sizeOf(c.GhosttyClipboardWriteReply),
        .result = c.GHOSTTY_CLIPBOARD_WRITE_RESULT_UNSUPPORTED,
        .remember = false,
    };
    if (text) |data| if (p.callbacks.clipboard_write) |cb| {
        cb(p.callbacks.context, .{ .selection = clipboardSelection(w.location), .data = data });
        reply.result = c.GHOSTTY_CLIPBOARD_WRITE_RESULT_SUCCESS;
    };
    w.reply.?(raw, &reply);
}
/// Reports a read and leaves it unanswered (see `drop_clipboard_reply`).
fn clipboardRead(
    _: c.GhosttyTerminal,
    ctx: ?*anyopaque,
    raw: [*c]const c.GhosttyClipboardRead,
) callconv(.c) void {
    const p = fromContext(ctx);
    if (p.callbacks.clipboard_read) |cb| cb(p.callbacks.context, .{
        .selection = clipboardSelection(raw.*.location),
    });
    p.drop_clipboard_reply = true;
}
fn reset(_: c.GhosttyTerminal, ctx: ?*anyopaque) callconv(.c) void {
    fromContext(ctx).reset_seen = true;
}
