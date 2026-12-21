//! The theme: the brand colour tokens
//! (`src/brand/tokens.json`) as typed data, plus helpers that
//! turn them into `Style`s for product chrome. Products draw by role and
//! never hard-code a colour or import a backend colour type.
//!
//! - `Theme` holds one theme. Its public names are the contract: `kind`
//!   (dark or light), the `roles` (`bg`, `fg`, `accent`, ...), the `hues`
//!   (`red` ... `purple`) and `ansi[16]`. Each colour is a `Swatch`: the
//!   exact RGB value and the ANSI colour it falls back to. `Theme.named`
//!   looks a role or a hue up by name; `parseColor` reads `#rrggbb`;
//!   `Theme.fromJson` and `Theme.jsonStringify` carry a theme as JSON text.
//!   The brand token names (`void`, `blood`, `ember`, ...) are not part of
//!   it: a built-in keeps each token once, under its role or hue. The
//!   `logo-*` tokens are not roles: they are brand guidance for the logo
//!   files. Nor is `nightshade`, one program's own signal colour.
//! - `trve` (dark, the default) and `bone` (light) are the brand built-ins.
//!   `builtins` adds palettes ported from other projects
//!   (`ported_themes.zig`: Catppuccin, Tokyo Night, gruvbox, Rosé Pine).
//! - `Chrome` resolves a theme for one signal (the theme's `accent`, or
//!   any `Swatch`) and one colour `Mode`. It returns chrome styles and the
//!   widgets' role theme (`widgets.Theme`).
//!
//! With 16 colours, each role falls back to the ANSI colour that means the
//! same thing in the brand palette (`ansi-1` red is blood, `ansi-8` is
//! dim output, and so on), not the RGB-nearest entry: by plain distance
//! `muted` would land on cyan and bone's paper on magenta. The ground and
//! the primary text fall back to the terminal's own default colours. With
//! 256 colours the other roles take the nearest palette entry.
const std = @import("std");
const types = @import("types");
const widgets_theme = @import("widgets/theme.zig");
const Color = types.Color;
const Style = types.Style;

pub const Rgb = [3]u8;

/// One brand colour: its truecolor value and what it becomes without
/// truecolor (`.default`, the terminal's own fg or bg, or an `.index`).
pub const Swatch = struct {
    rgb: Rgb,
    ansi: Color,
};

/// What the terminal can show, from least to most.
pub const Mode = enum {
    /// No colour at all (`NO_COLOR`): every colour is the terminal's own.
    none,
    /// The 16 ANSI colours only; roles use `Swatch.ansi`.
    ansi16,
    /// The xterm 256-colour palette; roles use the nearest entry of its
    /// colour cube or grey ramp.
    ansi256,
    /// 24-bit colour; roles use `Swatch.rgb`.
    truecolor,

    /// A non-empty `NO_COLOR` means `none`, whatever the terminal can do.
    /// Otherwise the first that knows wins: `backend`, what the renderer
    /// learnt from the terminal itself; `COLORTERM` (`truecolor` or
    /// `24bit`); `TERM` (`dumb` is `none`, a `-direct`, `truecolor` or
    /// `24bit` name is truecolor, a `256color` name is 256 colours). Anything
    /// else is ANSI 16.
    pub fn detect(backend: ?Mode, env: *const std.process.Environ.Map) Mode {
        if (env.get("NO_COLOR")) |v| if (v.len != 0) return .none;
        if (backend) |m| return m;
        if (env.get("COLORTERM")) |v| {
            if (std.mem.eql(u8, v, "truecolor") or std.mem.eql(u8, v, "24bit")) return .truecolor;
        }
        const term = env.get("TERM") orelse return .ansi16;
        if (std.mem.eql(u8, term, "dumb")) return .none;
        for ([_][]const u8{ "-direct", "truecolor", "24bit" }) |n| {
            if (std.mem.indexOf(u8, term, n) != null) return .truecolor;
        }
        if (std.mem.indexOf(u8, term, "256color") != null) return .ansi256;
        return .ansi16;
    }

    /// `c` as this mode can show it. RGB goes to the nearest 256-palette
    /// entry (colour cube or grey ramp, never 0–15, whose colours belong to
    /// the terminal) or to the nearest of the 16 conventional ANSI colours;
    /// a 256-palette index above 15 goes to the nearest of the 16 too. In
    /// `none` every colour becomes `.default`.
    pub fn downsample(self: Mode, c: Color) Color {
        return switch (self) {
            .truecolor => c,
            .ansi256 => switch (c) {
                .rgb => |rgb| .{ .index = nearest256(rgb) },
                else => c,
            },
            .ansi16 => switch (c) {
                .default => c,
                .index => |i| if (i < 16) c else .{ .index = nearestAnsi(palette256(i)) },
                .rgb => |rgb| .{ .index = nearestAnsi(rgb) },
            },
            .none => .default,
        };
    }
};

/// The six levels of each channel in the xterm 256-colour cube.
const cube_levels = [6]u8{ 0x00, 0x5f, 0x87, 0xaf, 0xd7, 0xff };

/// The RGB of 256-palette entry `i` (xterm's defaults for 0–15).
fn palette256(i: u8) Rgb {
    if (i < 16) return conventional_ansi[i];
    if (i >= 232) {
        const v = 8 + 10 * (i - 232);
        return .{ v, v, v };
    }
    const n = i - 16;
    return .{ cube_levels[n / 36], cube_levels[n / 6 % 6], cube_levels[n % 6] };
}

fn nearestLevel(v: u8) u8 {
    var best: u8 = 0;
    for (cube_levels, 0..) |l, i| {
        if (@abs(@as(i16, v) - l) < @abs(@as(i16, v) - cube_levels[best])) best = @intCast(i);
    }
    return best;
}

fn distance(a: Rgb, b: Rgb) u32 {
    var d: u32 = 0;
    for (a, b) |x, y| {
        const diff: i32 = @as(i32, x) - y;
        d += @intCast(diff * diff);
    }
    return d;
}

/// The nearest entry of the 256-colour cube (16–231) or grey ramp (232–255).
fn nearest256(rgb: Rgb) u8 {
    const cube: u8 = 16 + 36 * nearestLevel(rgb[0]) + 6 * nearestLevel(rgb[1]) + nearestLevel(rgb[2]);
    const avg: u16 = (@as(u16, rgb[0]) + rgb[1] + rgb[2]) / 3;
    const step: u8 = if (avg <= 8) 0 else @intCast(@min(23, (avg - 8 + 5) / 10));
    const grey: u8 = 232 + step;
    return if (distance(rgb, palette256(grey)) < distance(rgb, palette256(cube))) grey else cube;
}

/// Whether a theme is a dark or a light one.
pub const Kind = enum { dark, light };

/// The public roles of a theme: what chrome and apps draw with.
pub const Roles = struct {
    /// The ground of the screen outside every frame: the gaps between tiles,
    /// the margins and the moats around overlays.
    bg: Swatch,
    /// The ground inside a frame: tiles, drawers, floats, popups, toasts.
    /// Every built-in sets it. A theme built without it takes `bg_raised`:
    /// read it through `pane()` or `named("bg_pane")`.
    bg_pane: ?Swatch = null,
    /// A raised ground: cards.
    bg_raised: Swatch,
    /// Bars: the status bar, inactive tabs.
    bg_bar: Swatch,
    /// Selection and hover fill.
    selection: Swatch,
    /// Hairlines and inactive borders.
    border: Swatch,
    /// Control borders.
    border_strong: Swatch,
    /// Primary text.
    fg: Swatch,
    /// Secondary text.
    fg_dim: Swatch,
    /// Labels, timestamps, headers.
    muted: Swatch,
    /// Disabled text.
    faint: Swatch,
    /// The theme's accent.
    accent: Swatch,
    /// Text on an accent (or any signal) fill.
    on_accent: Swatch,
    /// Success, paired with ●.
    ok: Swatch,
    /// Warning, paired with ▲.
    warn: Swatch,
    /// Error, paired with ✕.
    danger: Swatch,
    /// Info, paired with ◆.
    info: Swatch,
    /// The cursor and the keyboard focus ring.
    cursor: Swatch,

    /// The ground inside a frame: `bg_pane`, else `bg_raised`.
    pub fn pane(self: Roles) Swatch {
        return self.bg_pane orelse self.bg_raised;
    }
};

/// The swatch behind the role or hue `n` of `group`: a `bg_pane` that is
/// not set is `bg_raised`.
fn swatchOf(group: anytype, comptime n: []const u8) Swatch {
    const v = @field(group, n);
    if (@TypeOf(v) == ?Swatch) return v orelse group.bg_raised;
    return v;
}

/// The swatch behind `n` in `group` to write to; a `bg_pane` that is not
/// set starts as `bg_raised`.
fn swatchRef(group: anytype, comptime n: []const u8) *Swatch {
    const f = &@field(group, n);
    if (@TypeOf(f.*) != ?Swatch) return f;
    if (f.* == null) f.* = group.bg_raised;
    return &f.*.?;
}

/// The public hues of a theme, for tags that name a colour.
pub const Hues = struct {
    red: Swatch,
    orange: Swatch,
    yellow: Swatch,
    green: Swatch,
    cyan: Swatch,
    blue: Swatch,
    purple: Swatch,
};

/// One theme: its name, kind, roles, hues and ANSI palette.
pub const Theme = struct {
    /// A built-in's own name (`trve`, `catppuccin-mocha`, ...); a theme read
    /// from JSON takes the name its caller gives it.
    name: []const u8,
    kind: Kind,
    roles: Roles,
    hues: Hues,
    /// `ansi-0` … `ansi-15`: the palette a multiplexer hands to panes. Entry `i`
    /// falls back to ANSI index `i`.
    ansi: [16]Rgb,

    /// The role or hue called `name` (`accent`, `bg_bar`, `orange`, ...),
    /// or null for any other name.
    pub fn named(self: *const Theme, name: []const u8) ?Swatch {
        inline for (@typeInfo(Roles).@"struct".field_names) |n| {
            if (std.mem.eql(u8, n, name)) return swatchOf(self.roles, n);
        }
        inline for (@typeInfo(Hues).@"struct".field_names) |n| {
            if (std.mem.eql(u8, n, name)) return @field(self.hues, n);
        }
        return null;
    }

    /// A colour as tags and status styles write it: a role, a hue or
    /// `#rrggbb`. Null for anything else.
    pub fn lookup(self: *const Theme, text: []const u8) ?Swatch {
        return self.named(text) orelse parseColor(text);
    }

    pub const JsonError = error{
        BadTheme,
        UnknownTheme,
        UnknownName,
        BadColour,
    } || std.mem.Allocator.Error;

    /// Reads a theme from JSON text:
    ///
    /// `{ "inherits": "trve", "kind": "dark", "roles": { "accent": "#ff8800" },
    ///    "hues": { ... }, "ansi": [ 16 × "#rrggbb" ] }`
    ///
    /// Every key is optional. The theme starts as the built-in it
    /// `inherits`, else the built-in of its `kind` (`trve` for dark, `bone`
    /// for light), else `trve`; the colours given replace that built-in's
    /// RGB and keep its ANSI fallback. Unknown keys and names are errors.
    /// `gpa` is only used while parsing; the theme's `name` is `name`.
    pub fn fromJson(gpa: std.mem.Allocator, text: []const u8, name: []const u8) JsonError!Theme {
        const parsed = std.json.parseFromSlice(std.json.Value, gpa, text, .{}) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.BadTheme,
        };
        defer parsed.deinit();
        const root = switch (parsed.value) {
            .object => |o| o,
            else => return error.BadTheme,
        };
        var kind: ?Kind = null;
        if (root.get("kind")) |v| {
            const k = if (v == .string) v.string else return error.BadTheme;
            kind = std.meta.stringToEnum(Kind, k) orelse return error.BadTheme;
        }
        var base: *const Theme = if (kind == .light) &bone else &trve;
        if (root.get("inherits")) |v| {
            base = byName(if (v == .string) v.string else return error.BadTheme) orelse return error.UnknownTheme;
        }
        var t = base.*;
        t.name = name;
        if (kind) |k| t.kind = k;
        var it = root.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            const v = entry.value_ptr.*;
            if (std.mem.eql(u8, key, "kind") or std.mem.eql(u8, key, "inherits")) continue;
            if (std.mem.eql(u8, key, "roles")) {
                try readSwatches(Roles, &t.roles, v);
            } else if (std.mem.eql(u8, key, "hues")) {
                try readSwatches(Hues, &t.hues, v);
            } else if (std.mem.eql(u8, key, "ansi")) {
                const items = if (v == .array) v.array.items else return error.BadTheme;
                if (items.len != 16) return error.BadTheme;
                for (items, &t.ansi) |item, *out| out.* = try hexValue(item);
            } else return error.UnknownName;
        }
        return t;
    }

    /// Writes the theme as one JSON object: `kind`, every role, every hue
    /// and `ansi`, all as `#rrggbb`. `fromJson` reads it back. Used by
    /// `std.json.Stringify`.
    pub fn jsonStringify(self: *const Theme, jw: anytype) !void {
        try jw.beginObject();
        try self.writeJsonFields(jw);
        try jw.endObject();
    }

    /// The fields of `jsonStringify`, written into an object the caller
    /// opened, so a reply can put its own fields beside them.
    pub fn writeJsonFields(self: *const Theme, jw: anytype) !void {
        try jw.objectField("kind");
        try jw.write(@tagName(self.kind));
        inline for (.{ .{ "roles", Roles }, .{ "hues", Hues } }) |group| {
            try jw.objectField(group[0]);
            try jw.beginObject();
            const swatches = &@field(self, group[0]);
            inline for (@typeInfo(group[1]).@"struct".field_names) |n| {
                try jw.objectField(n);
                try jw.write(hexText(swatchOf(swatches.*, n).rgb));
            }
            try jw.endObject();
        }
        try jw.objectField("ansi");
        try jw.beginArray();
        for (self.ansi) |rgb| try jw.write(hexText(rgb));
        try jw.endArray();
    }
};

/// Reads `#rrggbb` (either case) as a colour. Without truecolor it falls
/// back to the nearest of the 16 ANSI colours in a conventional palette:
/// that is all an arbitrary RGB value says about its meaning. Null for any
/// other text.
pub fn parseColor(text: []const u8) ?Swatch {
    const rgb = parseHex(text) catch return null;
    return .{ .rgb = rgb, .ansi = .{ .index = nearestAnsi(rgb) } };
}

/// The xterm default palette, the usual meaning of ANSI 0–15.
const conventional_ansi = [16]Rgb{
    .{ 0x00, 0x00, 0x00 }, .{ 0xcd, 0x00, 0x00 }, .{ 0x00, 0xcd, 0x00 }, .{ 0xcd, 0xcd, 0x00 },
    .{ 0x00, 0x00, 0xee }, .{ 0xcd, 0x00, 0xcd }, .{ 0x00, 0xcd, 0xcd }, .{ 0xe5, 0xe5, 0xe5 },
    .{ 0x7f, 0x7f, 0x7f }, .{ 0xff, 0x00, 0x00 }, .{ 0x00, 0xff, 0x00 }, .{ 0xff, 0xff, 0x00 },
    .{ 0x5c, 0x5c, 0xff }, .{ 0xff, 0x00, 0xff }, .{ 0x00, 0xff, 0xff }, .{ 0xff, 0xff, 0xff },
};

fn nearestAnsi(rgb: Rgb) u8 {
    var best: u8 = 0;
    var best_d: u32 = std.math.maxInt(u32);
    for (conventional_ansi, 0..) |c, i| {
        const d = distance(rgb, c);
        if (d < best_d) {
            best_d = d;
            best = @intCast(i);
        }
    }
    return best;
}

fn hexValue(v: std.json.Value) Theme.JsonError!Rgb {
    const text = if (v == .string) v.string else return error.BadColour;
    return parseHex(text) catch error.BadColour;
}

/// Replaces the RGB of the swatches `v` names, keeping their fallbacks.
fn readSwatches(comptime T: type, out: *T, v: std.json.Value) Theme.JsonError!void {
    const obj = if (v == .object) v.object else return error.BadTheme;
    var it = obj.iterator();
    next: while (it.next()) |entry| {
        inline for (@typeInfo(T).@"struct".field_names) |n| {
            if (std.mem.eql(u8, n, entry.key_ptr.*)) {
                swatchRef(out, n).rgb = try hexValue(entry.value_ptr.*);
                continue :next;
            }
        }
        return error.UnknownName;
    }
}

fn hexText(rgb: Rgb) [7]u8 {
    var out: [7]u8 = undefined;
    _ = std.fmt.bufPrint(&out, "#{x:0>2}{x:0>2}{x:0>2}", .{ rgb[0], rgb[1], rgb[2] }) catch unreachable;
    return out;
}

/// Trve: the dark default theme, pure-black ground.
pub const trve: Theme = builtin("trve", .dark, .{
    .bg = sw("#000000", .default),
    .bg_pane = sw("#000000", .default),
    .bg_raised = sw("#0c0908", .default),
    .bg_bar = sw("#211816", idx(0)),
    .selection = sw("#2a2a2a", idx(0)),
    .border = sw("#3a2f2c", idx(8)),
    .border_strong = sw("#8a6565", idx(8)),
    .fg = sw("#f1f1f1", .default),
    .fg_dim = sw("#c1c1c1", idx(7)),
    .muted = sw("#8a8a8a", idx(8)),
    .faint = sw("#505050", idx(8)),
    .on_accent = sw("#000000", .default),
}, .{
    .red = sw("#fc302e", idx(1)),
    .orange = sw("#e78a43", idx(11)),
    .yellow = sw("#eecc6c", idx(3)),
    .green = sw("#99bbaa", idx(2)),
    .cyan = sw("#5f8787", idx(6)),
    .blue = sw("#7799bb", idx(4)),
}, .{
    "#211816", "#fc302e", "#99bbaa", "#eecc6c", "#7799bb", "#a8a1de", "#5f8787", "#c1c1c1",
    "#505050", "#ff6b5e", "#ddeecc", "#fbcb97", "#a6c1dc", "#c7c1ee", "#8fb3b3", "#f8f7f2",
});

/// Bone: the light theme, tuned separately (warm paper, dried-blood ink).
/// Its ANSI fallbacks assume a light terminal with a conventional palette.
pub const bone: Theme = builtin("bone", .light, .{
    .bg = sw("#f3f2f2", .default),
    .bg_pane = sw("#ebe7e6", .default),
    .bg_raised = sw("#ebe7e6", .default),
    .bg_bar = sw("#e5d6d7", idx(7)),
    .selection = sw("#d6cbcb", idx(7)),
    .border = sw("#c9b8b9", idx(8)),
    .border_strong = sw("#7a5c5d", idx(8)),
    .fg = sw("#211212", .default),
    .fg_dim = sw("#4a3434", .default),
    .muted = sw("#6c5151", idx(8)),
    .faint = sw("#a08c8c", idx(7)),
    .on_accent = sw("#ffffff", .default),
}, .{
    .red = sw("#ae0200", idx(1)),
    .orange = sw("#8a3f0e", idx(3)),
    .yellow = sw("#6e5612", idx(3)),
    .green = sw("#375a4c", idx(2)),
    .cyan = sw("#325c4f", idx(6)),
    .blue = sw("#2f5d8f", idx(4)),
}, .{
    "#211212", "#ae0200", "#3f6656", "#6e5612", "#3a6ea5", "#5d4f8f", "#325c4f", "#4a3434",
    "#6c5151", "#c4302b", "#4b6b3f", "#9a4a12", "#2f5b8a", "#756482", "#2a7070", "#211212",
});

/// The brand built-ins, pinned to `brand/tokens.json`.
const brand = [_]*const Theme{ &trve, &bone };

/// Every built-in theme: the brand's own, then the ported ones by family.
pub const builtins = brand ++ @import("ported_themes.zig").all;

/// Look up a built-in theme by its name (`trve`, `bone`, `rose-pine`, ...).
pub fn byName(name: []const u8) ?*const Theme {
    for (builtins) |t| if (std.mem.eql(u8, t.name, name)) return t;
    return null;
}

/// A status always pairs a colour with a glyph, so it survives colour
/// blindness and monochrome terminals.
pub const Status = enum {
    ok,
    warn,
    danger,
    info,
    idle,

    pub fn glyph(self: Status) []const u8 {
        return switch (self) {
            .ok => "●",
            .warn => "▲",
            .danger => "✕",
            .info => "◆",
            .idle => "○",
        };
    }

    pub fn swatch(self: Status, t: *const Theme) Swatch {
        return switch (self) {
            .ok => t.roles.ok,
            .warn => t.roles.warn,
            .danger => t.roles.danger,
            .info => t.roles.info,
            .idle => t.roles.muted,
        };
    }
};

/// A status glyph and the style to draw it in.
pub const Mark = struct { glyph: []const u8, style: Style };

/// A theme resolved for one signal and colour mode. Cheap to copy.
pub const Chrome = struct {
    theme: *const Theme = &trve,
    mode: Mode = .ansi16,
    /// The signal colour, for example from `Theme.lookup`; the theme's
    /// `accent` when null. Focus, active state and the session block
    /// draw in it.
    signal_swatch: ?Swatch = null,

    /// The signal colour: `signal_swatch`, or the theme's `accent`.
    pub fn signalSwatch(self: Chrome) Swatch {
        return self.signal_swatch orelse self.theme.roles.accent;
    }

    /// Text and icons on a fill of the signal: the theme's `on_accent`.
    pub fn onSignalSwatch(self: Chrome) Swatch {
        return self.theme.roles.on_accent;
    }

    /// `s` in this mode. With 256 colours a swatch whose fallback is the
    /// terminal's own colour keeps it; any other takes the nearest palette
    /// entry.
    pub fn color(self: Chrome, s: Swatch) Color {
        return switch (self.mode) {
            .truecolor => .{ .rgb = s.rgb },
            .ansi256 => if (s.ansi == .default) .default else .{ .index = nearest256(s.rgb) },
            .ansi16 => s.ansi,
            .none => .default,
        };
    }

    /// ANSI palette entry `i` (0–15).
    pub fn ansi(self: Chrome, i: u4) Color {
        return switch (self.mode) {
            .truecolor => .{ .rgb = self.theme.ansi[i] },
            .ansi256, .ansi16 => .{ .index = i },
            .none => .default,
        };
    }

    pub fn signal(self: Chrome) Color {
        return self.color(self.signalSwatch());
    }

    /// The ground: `bg`. The terminal's own background without truecolor.
    pub fn background(self: Chrome) Color {
        return self.color(self.theme.roles.bg);
    }

    /// The ground inside a frame: `bg_pane`. The terminal's own background
    /// without truecolor.
    pub fn paneBackground(self: Chrome) Color {
        return self.color(self.theme.roles.pane());
    }

    /// The primary text: `fg`. The terminal's own foreground without truecolor.
    pub fn foreground(self: Chrome) Color {
        return self.color(self.theme.roles.fg);
    }

    /// Text in `s` on the ground.
    pub fn text(self: Chrome, s: Swatch) Style {
        return .{ .fg = self.color(s) };
    }

    /// A fill of `ground` with `on` text. Without truecolor a coloured fill
    /// is drawn as reverse video, so the text takes the terminal's own
    /// background (black in a dark terminal, paper in a light one), which
    /// is what the `on-` tokens are. With no colour at all, plain reverse
    /// video.
    pub fn fill(self: Chrome, ground: Swatch, on: Swatch) Style {
        if (self.mode != .truecolor and ground.ansi != .default)
            return .{ .fg = self.color(ground), .reverse = true };
        return .{ .fg = self.color(on), .bg = self.color(ground) };
    }

    /// The focused pane border: the signal.
    pub fn focusedBorder(self: Chrome) Style {
        return .{ .fg = self.signal() };
    }

    /// Inactive pane borders and hairlines: `border`.
    pub fn inactiveBorder(self: Chrome) Style {
        return self.text(self.theme.roles.border);
    }

    /// The status bar: `fg_dim` on `bg_bar`.
    pub fn statusBar(self: Chrome) Style {
        const r = self.theme.roles;
        return .{ .fg = self.color(r.fg_dim), .bg = self.color(r.bg_bar) };
    }

    /// A status segment in style `name` (a role, a hue or `#rrggbb`, through
    /// `Theme.lookup`) on the status bar; the bar's own text for `""` or a
    /// name the theme doesn't know. `danger` is bold as well.
    pub fn statusSegment(self: Chrome, name: []const u8) Style {
        var s = self.statusBar();
        if (self.theme.lookup(name)) |c| s.fg = self.color(c);
        s.bold = std.mem.eql(u8, name, "danger");
        return s;
    }

    /// The status bar's session block: `on_accent` on the signal, bold
    /// (the `label` type style).
    pub fn sessionBlock(self: Chrome) Style {
        var s = self.fill(self.signalSwatch(), self.onSignalSwatch());
        s.bold = true;
        return s;
    }

    /// Labels, timestamps, group headers: `muted`.
    pub fn mutedText(self: Chrome) Style {
        return self.text(self.theme.roles.muted);
    }

    /// Disabled text: `faint`, dimmed as well with 16 colours or none.
    pub fn faintText(self: Chrome) Style {
        var s = self.text(self.theme.roles.faint);
        s.dim = self.mode == .ansi16 or self.mode == .none;
        return s;
    }

    pub fn statusMark(self: Chrome, status: Status) Mark {
        return .{ .glyph = status.glyph(), .style = self.text(status.swatch(self.theme)) };
    }

    /// The widgets' role theme in this chrome.
    pub fn widgets(self: Chrome) widgets_theme.Theme {
        const r = self.theme.roles;
        var accent = self.text(self.signalSwatch());
        accent.bold = true;
        var title_focus = self.text(r.fg);
        title_focus.bold = true;
        return .{
            .normal = self.text(r.fg),
            .secondary = self.text(r.fg_dim),
            .muted = self.mutedText(),
            .faint = self.faintText(),
            .accent = accent,
            .ok = self.text(r.ok),
            .warn = self.text(r.warn),
            .err = self.text(r.danger),
            .info = self.text(r.info),
            .border = self.inactiveBorder(),
            .border_focus = self.focusedBorder(),
            .title = self.text(r.fg_dim),
            .title_focus = title_focus,
            .selection = .{ .bg = self.color(r.bg_bar) },
        };
    }
};

fn idx(comptime i: u8) Color {
    return .{ .index = i };
}

fn hex(comptime s: []const u8) Rgb {
    if (s.len != 7 or s[0] != '#') @compileError("colour must be #rrggbb: " ++ s);
    var out: Rgb = undefined;
    for (&out, 0..) |*byte, i| byte.* = nibble(s[1 + 2 * i]) << 4 | nibble(s[2 + 2 * i]);
    return out;
}

fn nibble(comptime c: u8) u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        else => @compileError("colour must be lowercase hex"),
    };
}

fn sw(comptime s: []const u8, comptime ansi_fallback: Color) Swatch {
    return .{ .rgb = hex(s), .ansi = ansi_fallback };
}

/// A built-in theme from its own colours: `roles` without the roles that
/// alias another colour, `hues` without `purple`. The rest follow
/// tokens.json: `accent` and `danger` are `red`, `ok` is `green`, `warn` is
/// `yellow`, `info` is `blue` and `cursor` is `fg`. The palette has no
/// purple token; the hue is the theme's ANSI magenta.
fn builtin(
    comptime name: []const u8,
    comptime kind: Kind,
    comptime roles: anytype,
    comptime hues: anytype,
    comptime palette: [16][]const u8,
) Theme {
    var ansi: [16]Rgb = undefined;
    for (palette, &ansi) |s, *out| out.* = hex(s);
    return .{
        .name = name,
        .kind = kind,
        .roles = .{
            .bg = roles.bg,
            .bg_pane = roles.bg_pane,
            .bg_raised = roles.bg_raised,
            .bg_bar = roles.bg_bar,
            .selection = roles.selection,
            .border = roles.border,
            .border_strong = roles.border_strong,
            .fg = roles.fg,
            .fg_dim = roles.fg_dim,
            .muted = roles.muted,
            .faint = roles.faint,
            .accent = hues.red,
            .on_accent = roles.on_accent,
            .ok = hues.green,
            .warn = hues.yellow,
            .danger = hues.red,
            .info = hues.blue,
            .cursor = roles.fg,
        },
        .hues = .{
            .red = hues.red,
            .orange = hues.orange,
            .yellow = hues.yellow,
            .green = hues.green,
            .cyan = hues.cyan,
            .blue = hues.blue,
            .purple = .{ .rgb = ansi[5], .ansi = idx(5) },
        },
        .ansi = ansi,
    };
}

/// One public hue, by name.
pub const Hue = std.meta.FieldEnum(Hues);

/// A built-in theme ported from another project's palette. `roles` gives
/// as `#rrggbb` every role but those that name a hue: `accent` is the hue
/// `accent`, `ok` is `green`, `warn` is `yellow`, `danger` is `red` and
/// `info` is `blue`. `hues` gives all seven hues, `palette` the 16 ANSI
/// colours. Without truecolor each role and hue falls back to the same ANSI
/// colour as in `trve` (dark) or `bone` (light); `accent` to its hue's.
pub fn ported(
    comptime name: []const u8,
    comptime kind: Kind,
    comptime roles: anytype,
    comptime hues: anytype,
    comptime accent: Hue,
    comptime palette: [16][]const u8,
) Theme {
    const aliases = .{ "accent", "ok", "warn", "danger", "info" };
    const role_names = @typeInfo(Roles).@"struct".field_names;
    const hue_names = @typeInfo(Hues).@"struct".field_names;
    if (@typeInfo(@TypeOf(roles)).@"struct".field_names.len != role_names.len - aliases.len) {
        @compileError(name ++ ": roles must give every role but accent, ok, warn, danger, info");
    }
    if (@typeInfo(@TypeOf(hues)).@"struct".field_names.len != hue_names.len) {
        @compileError(name ++ ": hues must give all seven hues");
    }

    var t = if (kind == .dark) trve else bone;
    t.name = name;
    t.kind = kind;
    inline for (role_names) |n| {
        const alias = inline for (aliases) |a| {
            if (comptime std.mem.eql(u8, a, n)) break true;
        } else false;
        if (!alias) swatchRef(&t.roles, n).rgb = hex(@field(roles, n));
    }
    inline for (hue_names) |n| @field(t.hues, n).rgb = hex(@field(hues, n));
    t.roles.accent = @field(t.hues, @tagName(accent));
    t.roles.ok = t.hues.green;
    t.roles.warn = t.hues.yellow;
    t.roles.danger = t.hues.red;
    t.roles.info = t.hues.blue;
    for (palette, &t.ansi) |s, *out| out.* = hex(s);
    return t;
}

// ---------------------------------------------------------------- tests

/// tokens.json colours that are deliberately not `Theme` roles: the
/// `logo-*` colours belong to the logo files (the bright colours stay in
/// the UI), and `nightshade` is one program's own signal, which it passes
/// itself (`Chrome.signal_swatch`).
const brand_only_prefixes = [_][]const u8{"logo-"};
const brand_only_names = [_][]const u8{ "nightshade", "on-nightshade" };

fn isBrandOnly(name: []const u8) bool {
    for (brand_only_prefixes) |prefix| if (std.mem.startsWith(u8, name, prefix)) return true;
    for (brand_only_names) |only| if (std.mem.eql(u8, name, only)) return true;
    return false;
}

/// tokens.json colours that a built-in keeps under a role named for
/// another token: every `on-` token is the same colour, `on_accent`.
const folded_tokens = [_][2][]const u8{
    .{ "on_accent", "on-ember" },
    .{ "on_accent", "on-lichen" },
};

/// The built-in RGB value for a tokens.json colour token name, through the
/// role or hue it maps to, or null when the theme has none.
fn builtinValue(t: *const Theme, name: []const u8) ?Rgb {
    if (std.mem.startsWith(u8, name, "ansi-")) {
        const i = std.fmt.parseInt(u4, name["ansi-".len..], 10) catch return null;
        return t.ansi[i];
    }
    for (public_tokens ++ folded_tokens) |pair| {
        if (std.mem.eql(u8, pair[1], name)) return t.named(pair[0]).?.rgb;
    }
    return null;
}

fn parseHex(s: []const u8) !Rgb {
    if (s.len != 7 or s[0] != '#') return error.BadColour;
    return .{
        try std.fmt.parseInt(u8, s[1..3], 16),
        try std.fmt.parseInt(u8, s[3..5], 16),
        try std.fmt.parseInt(u8, s[5..7], 16),
    };
}

/// A token's value in one theme, following `{alias}` references.
fn tokenValue(
    tokens: []const std.json.Value,
    name: []const u8,
    theme_id: []const u8,
    depth: u8,
) !Rgb {
    if (depth > 4) return error.AliasLoop;
    for (tokens) |tok| {
        if (!std.mem.eql(u8, tok.object.get("name").?.string, name)) continue;
        const v = tok.object.get("value").?.object.get(theme_id).?.string;
        if (v.len > 2 and v[0] == '{' and v[v.len - 1] == '}') return tokenValue(
            tokens,
            v[1 .. v.len - 1],
            theme_id,
            depth + 1,
        );
        return parseHex(v);
    }
    return error.UnknownToken;
}

test "built-in themes match brand/tokens.json" {
    const a = std.testing.allocator;
    const bytes = @embedFile("brand/tokens.json");
    const parsed = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
    defer parsed.deinit();
    const color = parsed.value.object.get("color").?.object;
    const tokens = color.get("tokens").?.array.items;
    const themes = color.get("themes").?.array.items;
    try std.testing.expectEqual(brand.len, themes.len);
    var checked: usize = 0;
    var brand_only: usize = 0;
    for (themes) |th| {
        const id = th.object.get("id").?.string;
        const t = byName(id) orelse {
            std.debug.print("tokens.json theme '{s}' has no built-in\n", .{id});
            return error.MissingTheme;
        };
        for (tokens) |tok| {
            const name = tok.object.get("name").?.string;
            const want = try tokenValue(tokens, name, id, 0);
            if (isBrandOnly(name)) {
                brand_only += 1;
                continue;
            }
            const got = builtinValue(t, name) orelse {
                std.debug.print("tokens.json colour '{s}' has no role in theme.Theme\n", .{name});
                return error.MissingRole;
            };
            if (!std.mem.eql(u8, &want, &got)) {
                std.debug.print(
                    "{s}.{s}: built-in #{x:0>2}{x:0>2}{x:0>2}, tokens.json #{x:0>2}{x:0>2}{x:0>2}\n",
                    .{ id, name, got[0], got[1], got[2], want[0], want[1], want[2] },
                );
                return error.TokenMismatch;
            }
            checked += 1;
        }
    }
    try std.testing.expect(checked >= brand.len * (16 + 19 + 4 + 1));
    try std.testing.expect(brand_only > 0);
}

/// The tokens.json colour behind each public name in the built-ins.
const public_tokens = [_][2][]const u8{
    .{ "bg", "void" },                   .{ "bg_pane", "pane" },     .{ "bg_raised", "crypt" },
    .{ "bg_bar", "grave" },              .{ "selection", "ash" },    .{ "border", "rule" },
    .{ "border_strong", "rule-strong" }, .{ "fg", "bone" },          .{ "fg_dim", "bone-dim" },
    .{ "muted", "muted" },               .{ "faint", "faint" },      .{ "accent", "blood" },
    .{ "on_accent", "on-blood" },        .{ "ok", "status-ok" },     .{ "warn", "status-warn" },
    .{ "danger", "status-danger" },      .{ "info", "status-info" }, .{ "cursor", "focus" },
    .{ "red", "blood" },                 .{ "orange", "ember" },     .{ "yellow", "gold" },
    .{ "green", "lichen" },              .{ "cyan", "verdigris" },   .{ "blue", "frost" },
    .{ "purple", "ansi-5" },
};

test "every public name resolves in both built-ins, pinned to tokens.json" {
    const a = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(
        std.json.Value,
        a,
        @embedFile("brand/tokens.json"),
        .{},
    );
    defer parsed.deinit();
    const tokens = parsed.value.object.get("color").?.object.get("tokens").?.array.items;
    const names = @typeInfo(Roles).@"struct".field_names.len + @typeInfo(Hues).@"struct".field_names.len;
    try std.testing.expectEqual(names, public_tokens.len);
    for (brand) |t| {
        for (public_tokens) |pair| {
            const got = t.named(pair[0]) orelse {
                std.debug.print("{s}: no public name '{s}'\n", .{ t.name, pair[0] });
                return error.MissingRole;
            };
            const want = try tokenValue(tokens, pair[1], t.name, 0);
            try std.testing.expectEqual(want, got.rgb);
            try std.testing.expect((Chrome{ .theme = t }).color(got) != .rgb);
            try std.testing.expectEqual(got, t.lookup(pair[0]).?);
        }
    }
    try std.testing.expectEqual(Kind.dark, trve.kind);
    try std.testing.expectEqual(Kind.light, bone.kind);
    try std.testing.expectEqual(@as(?Swatch, null), trve.named("blood"));
    try std.testing.expectEqual(@as(?Swatch, null), trve.named("ansi"));
}

fn luma(rgb: Rgb) u32 {
    return 299 * @as(u32, rgb[0]) + 587 * @as(u32, rgb[1]) + 114 * @as(u32, rgb[2]);
}

test "every built-in has a valid name, its kind and distinct fg and bg" {
    const want = [_]struct { []const u8, Kind }{
        .{ "trve", .dark },              .{ "bone", .light },
        .{ "catppuccin-mocha", .dark },  .{ "catppuccin-macchiato", .dark },
        .{ "catppuccin-frappe", .dark }, .{ "catppuccin-latte", .light },
        .{ "tokyonight-night", .dark },  .{ "tokyonight-storm", .dark },
        .{ "tokyonight-moon", .dark },   .{ "tokyonight-day", .light },
        .{ "gruvbox-dark", .dark },      .{ "gruvbox-light", .light },
        .{ "rose-pine", .dark },         .{ "rose-pine-moon", .dark },
        .{ "rose-pine-dawn", .light },
    };
    try std.testing.expectEqual(want.len, builtins.len);
    for (want, builtins) |w, t| {
        try std.testing.expectEqualStrings(w[0], t.name);
        try std.testing.expectEqual(w[1], t.kind);
        try std.testing.expectEqual(t, byName(w[0]).?);
        for (t.name) |ch| {
            try std.testing.expect(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_');
        }
        const bg = luma(t.roles.bg.rgb);
        const fg = luma(t.roles.fg.rgb);
        try std.testing.expect(if (t.kind == .dark) bg < fg else bg > fg);
    }
}

test "parseColor reads #rrggbb with an ANSI fallback" {
    try std.testing.expectEqual(
        Swatch{ .rgb = .{ 0xff, 0x00, 0x00 }, .ansi = .{ .index = 9 } },
        parseColor("#ff0000").?,
    );
    try std.testing.expectEqual(
        Swatch{ .rgb = .{ 0xc1, 0xc1, 0xc1 }, .ansi = .{ .index = 7 } },
        parseColor("#C1C1C1").?,
    );
    try std.testing.expectEqual(Color{ .index = 4 }, parseColor("#1010e0").?.ansi);
    inline for (.{ "", "ff0000", "#fff", "#ff00001", "#gg0000", "accent" }) |bad| {
        try std.testing.expectEqual(@as(?Swatch, null), parseColor(bad));
    }
    try std.testing.expectEqual(trve.roles.accent, trve.lookup("accent").?);
    try std.testing.expectEqual(bone.hues.orange, bone.lookup("orange").?);
    try std.testing.expectEqual(parseColor("#ff8800").?, trve.lookup("#ff8800").?);
    try std.testing.expectEqual(@as(?Swatch, null), trve.lookup("ember"));
}

test "a theme round-trips through JSON" {
    const a = std.testing.allocator;
    for (builtins) |t| {
        const text = try std.json.Stringify.valueAlloc(a, t, .{ .whitespace = .indent_2 });
        defer a.free(text);
        const back = try Theme.fromJson(a, text, t.name);
        // Every colour comes back. The ANSI fallbacks are not in the JSON:
        // they come from `trve` or `bone`, so only those come back whole.
        const again = try std.json.Stringify.valueAlloc(a, back, .{ .whitespace = .indent_2 });
        defer a.free(again);
        try std.testing.expectEqualStrings(text, again);
        if (t == &trve or t == &bone) try std.testing.expectEqualDeep(t.*, back);
    }
    // A small file inherits the rest, and keeps the inherited fallbacks.
    const mine = try Theme.fromJson(a,
        \\{ "inherits": "trve", "roles": { "accent": "#ff8800", "border": "#333333" }, "hues": { "purple": "#aa00ff" } }
    , "mine");
    try std.testing.expectEqualStrings("mine", mine.name);
    try std.testing.expectEqual(Kind.dark, mine.kind);
    try std.testing.expectEqual(
        Swatch{ .rgb = .{ 0xff, 0x88, 0x00 }, .ansi = trve.roles.accent.ansi },
        mine.roles.accent,
    );
    try std.testing.expectEqual(
        Swatch{ .rgb = .{ 0x33, 0x33, 0x33 }, .ansi = .{ .index = 8 } },
        mine.roles.border,
    );
    try std.testing.expectEqual(trve.roles.fg, mine.roles.fg);
    try std.testing.expectEqual(trve.ansi, mine.ansi);
    // Without `inherits`, the kind picks the built-in.
    const light = try Theme.fromJson(a, "{\"kind\":\"light\"}", "pale");
    try std.testing.expectEqual(bone.roles, light.roles);
    try std.testing.expectError(
        error.UnknownTheme,
        Theme.fromJson(a, "{\"inherits\":\"navy\"}", "x"),
    );
    try std.testing.expectError(
        error.UnknownName,
        Theme.fromJson(a, "{\"roles\":{\"blood\":\"#000000\"}}", "x"),
    );
    try std.testing.expectError(error.UnknownName, Theme.fromJson(a, "{\"colours\":{}}", "x"));
    try std.testing.expectError(
        error.BadColour,
        Theme.fromJson(a, "{\"hues\":{\"red\":\"red\"}}", "x"),
    );
    try std.testing.expectError(error.BadTheme, Theme.fromJson(a, "{\"ansi\":[\"#000000\"]}", "x"));
    try std.testing.expectError(error.BadTheme, Theme.fromJson(a, "{\"kind\":\"dim\"}", "x"));
    try std.testing.expectError(error.BadTheme, Theme.fromJson(a, "[1]", "x"));
}

test "bg_pane: set on every built-in, falls back to bg_raised, read from a theme file" {
    const a = std.testing.allocator;
    for (builtins) |t| {
        try std.testing.expect(t.roles.bg_pane != null);
        try std.testing.expectEqual(t.roles.bg_pane.?, t.lookup("bg_pane").?);
        try std.testing.expectEqual(t.roles.pane(), t.named("bg_pane").?);
        // Without truecolor the swatch still has an ANSI fallback.
        try std.testing.expect((Chrome{ .theme = t, .mode = .ansi16 }).paneBackground() != .rgb);
    }
    try std.testing.expectEqual(try parseHex("#000000"), trve.lookup("bg_pane").?.rgb);
    try std.testing.expectEqual(try parseHex("#000000"), trve.lookup("bg").?.rgb);
    try std.testing.expectEqual(bone.roles.bg_raised, bone.lookup("bg_pane").?);
    try std.testing.expectEqual(try parseHex("#1e1e2e"), byName("catppuccin-mocha").?.lookup("bg_pane").?.rgb);
    try std.testing.expectEqual(try parseHex("#11111b"), byName("catppuccin-mocha").?.lookup("bg").?.rgb);

    // A theme built without the role resolves it to bg_raised.
    var bare = trve;
    bare.roles.bg_pane = null;
    bare.roles.bg_raised = .{ .rgb = .{ 0x20, 0x20, 0x20 }, .ansi = .default };
    try std.testing.expectEqual(bare.roles.bg_raised, bare.lookup("bg_pane").?);
    try std.testing.expectEqual(bare.roles.bg_raised, bare.roles.pane());
    const c: Chrome = .{ .theme = &bare, .mode = .truecolor };
    try std.testing.expectEqual(Color{ .rgb = .{ 0x20, 0x20, 0x20 } }, c.paneBackground());

    // A theme file sets it, and keeps the base's fallback.
    const flat = try Theme.fromJson(a,
        \\{ "inherits": "trve", "roles": { "bg_pane": "#101010" } }
    , "flat");
    try std.testing.expectEqual(try parseHex("#101010"), flat.lookup("bg_pane").?.rgb);
    try std.testing.expectEqual(trve.roles.bg_pane.?.ansi, flat.lookup("bg_pane").?.ansi);
    try std.testing.expectEqual(trve.roles.bg_raised, flat.roles.bg_raised);
    // Changing bg_raised alone leaves the base's bg_pane.
    const raised = try Theme.fromJson(a,
        \\{ "inherits": "trve", "roles": { "bg_raised": "#202020" } }
    , "raised");
    try std.testing.expectEqual(trve.roles.bg_pane, raised.roles.bg_pane);
    try std.testing.expectEqual(try parseHex("#202020"), raised.roles.bg_raised.rgb);
    // A theme with no bg_pane is written with it resolved, and reads back.
    const text = try std.json.Stringify.valueAlloc(a, bare, .{});
    defer a.free(text);
    const back = try Theme.fromJson(a, text, "bare");
    try std.testing.expectEqual(try parseHex("#202020"), back.lookup("bg_pane").?.rgb);
}

test "every built-in's bar ground differs from the gaps' ground" {
    for (builtins) |t| {
        try std.testing.expect(!std.mem.eql(u8, &t.roles.bg_bar.rgb, &t.roles.bg.rgb));
    }
}

test "chrome signal: the theme's accent, or a signal swatch" {
    const plain_signal: Chrome = .{ .theme = &bone, .mode = .truecolor };
    try std.testing.expectEqual(bone.roles.accent, plain_signal.signalSwatch());
    try std.testing.expectEqual(bone.roles.on_accent, plain_signal.onSignalSwatch());
    const c: Chrome = .{
        .theme = &bone,
        .mode = .truecolor,
        .signal_swatch = bone.lookup("blue").?,
    };
    try std.testing.expectEqual(Color{ .rgb = bone.hues.blue.rgb }, c.signal());
    try std.testing.expectEqual(
        Style{
            .fg = .{ .rgb = bone.roles.on_accent.rgb },
            .bg = .{ .rgb = bone.hues.blue.rgb },
            .bold = true,
        },
        c.sessionBlock(),
    );
    try std.testing.expectEqual(Color{ .rgb = bone.hues.blue.rgb }, c.widgets().accent.fg);
    const plain: Chrome = .{ .signal_swatch = parseColor("#ff0000").? };
    try std.testing.expectEqual(Style{ .fg = .{ .index = 9 } }, plain.focusedBorder());
}

test "status glyphs pair a colour with a glyph" {
    const glyphs = [_][]const u8{ "●", "▲", "✕", "◆", "○" };
    const fallback = [_]u8{ 2, 3, 1, 4, 8 };
    for (std.enums.values(Status), glyphs, fallback) |status, g, i| {
        const plain = (Chrome{}).statusMark(status);
        try std.testing.expectEqualStrings(g, plain.glyph);
        try std.testing.expectEqual(Color{ .index = i }, plain.style.fg);
        const rgb = (Chrome{ .mode = .truecolor }).statusMark(status);
        try std.testing.expectEqualStrings(g, rgb.glyph);
        try std.testing.expectEqual(Color{ .rgb = status.swatch(&trve).rgb }, rgb.style.fg);
    }
    try std.testing.expectEqual(
        Color{ .rgb = .{ 0x99, 0xbb, 0xaa } },
        (Chrome{ .mode = .truecolor }).statusMark(.ok).style.fg,
    );
    try std.testing.expectEqual(
        Color{ .rgb = .{ 0x37, 0x5a, 0x4c } },
        (Chrome{ .theme = &bone, .mode = .truecolor }).statusMark(.ok).style.fg,
    );
}

test "without truecolor every role falls back to an ANSI colour" {
    for (builtins) |t| {
        for ([_]?Swatch{ null, t.hues.orange, t.hues.green }) |signal| {
            const c: Chrome = .{ .theme = t, .signal_swatch = signal, .mode = .ansi16 };
            for (0..16) |i| try std.testing.expectEqual(
                Color{ .index = @intCast(i) },
                c.ansi(@intCast(i)),
            );
            inline for (.{
                "focusedBorder",
                "inactiveBorder",
                "statusBar",
                "sessionBlock",
                "mutedText",
                "faintText",
            }) |helper| {
                const s = @field(Chrome, helper)(c);
                try std.testing.expect(s.fg != .rgb and s.bg != .rgb);
            }
            const w = c.widgets();
            inline for (@typeInfo(widgets_theme.Theme).@"struct".field_names) |n| {
                try std.testing.expect(@field(w, n).fg != .rgb and @field(w, n).bg != .rgb);
            }
        }
    }
    const orange: Chrome = .{ .signal_swatch = trve.hues.orange };
    try std.testing.expectEqual(Style{ .fg = .{ .index = 11 } }, orange.focusedBorder());
    try std.testing.expectEqual(Style{ .fg = .{ .index = 8 } }, orange.inactiveBorder());
    try std.testing.expectEqual(
        Style{ .fg = .{ .index = 7 }, .bg = .{ .index = 0 } },
        orange.statusBar(),
    );
    // A signal fill is reverse video, so the text is the terminal's ground.
    try std.testing.expectEqual(
        Style{ .fg = .{ .index = 11 }, .reverse = true, .bold = true },
        orange.sessionBlock(),
    );
    try std.testing.expectEqual(Style{ .fg = .{ .index = 8 }, .dim = true }, orange.faintText());
    // The ground and the primary text keep the terminal's own colours.
    try std.testing.expectEqual(Color.default, orange.color(trve.roles.bg));
    try std.testing.expectEqual(Color.default, orange.color(trve.roles.fg));
}

test "truecolor uses the exact brand RGB" {
    const r = trve.roles;
    const orange: Color = .{ .rgb = trve.hues.orange.rgb };
    const c: Chrome = .{ .theme = &trve, .signal_swatch = trve.hues.orange, .mode = .truecolor };
    try std.testing.expectEqual(Style{ .fg = orange }, c.focusedBorder());
    try std.testing.expectEqual(Style{ .fg = .{ .rgb = r.border.rgb } }, c.inactiveBorder());
    try std.testing.expectEqual(
        Style{ .fg = .{ .rgb = r.fg_dim.rgb }, .bg = .{ .rgb = r.bg_bar.rgb } },
        c.statusBar(),
    );
    try std.testing.expectEqual(
        Style{ .fg = .{ .rgb = r.on_accent.rgb }, .bg = orange, .bold = true },
        c.sessionBlock(),
    );
    try std.testing.expectEqual(Style{ .fg = .{ .rgb = r.muted.rgb } }, c.mutedText());
    try std.testing.expectEqual(Style{ .fg = .{ .rgb = r.faint.rgb } }, c.faintText());
    try std.testing.expectEqual(Color{ .rgb = trve.ansi[15] }, c.ansi(15));
    const light: Chrome = .{ .theme = &bone, .signal_swatch = bone.hues.green, .mode = .truecolor };
    try std.testing.expectEqual(
        Style{
            .fg = .{ .rgb = bone.roles.on_accent.rgb },
            .bg = .{ .rgb = bone.hues.green.rgb },
            .bold = true,
        },
        light.sessionBlock(),
    );
}

test "status segments take a role, a hue or #rrggbb, else the bar's text" {
    const c: Chrome = .{ .theme = &trve, .mode = .truecolor };
    const bar = c.statusBar();
    inline for (.{ "accent", "ok", "muted", "orange" }) |name| {
        try std.testing.expectEqual(
            Style{ .fg = c.color(trve.lookup(name).?), .bg = bar.bg },
            c.statusSegment(name),
        );
    }
    try std.testing.expectEqual(
        Style{ .fg = .{ .rgb = .{ 0xff, 0x88, 0x00 } }, .bg = bar.bg },
        c.statusSegment("#ff8800"),
    );
    try std.testing.expectEqual(
        Style{ .fg = c.color(trve.roles.danger), .bg = bar.bg, .bold = true },
        c.statusSegment("danger"),
    );
    for ([_][]const u8{ "", "error", "ember", "#12" }) |name| try std.testing.expectEqual(bar, c.statusSegment(name));
}

test "background and foreground are bg and fg, or the terminal's own without truecolor" {
    const dark: Chrome = .{ .mode = .truecolor };
    try std.testing.expectEqual(Color{ .rgb = .{ 0, 0, 0 } }, dark.background());
    try std.testing.expectEqual(Color{ .rgb = .{ 0xf1, 0xf1, 0xf1 } }, dark.foreground());
    const light: Chrome = .{ .theme = &bone, .mode = .truecolor };
    try std.testing.expectEqual(Color{ .rgb = .{ 0xf3, 0xf2, 0xf2 } }, light.background());
    try std.testing.expectEqual(Color{ .rgb = .{ 0x21, 0x12, 0x12 } }, light.foreground());
    try std.testing.expectEqual(Color.default, (Chrome{}).background());
    try std.testing.expectEqual(Color.default, (Chrome{}).foreground());
}

test "colour mode: NO_COLOR, then the backend, then COLORTERM, then TERM" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try std.testing.expectEqual(Mode.ansi16, Mode.detect(null, &env));
    try env.put("TERM", "xterm");
    try std.testing.expectEqual(Mode.ansi16, Mode.detect(null, &env));
    try env.put("TERM", "dumb");
    try std.testing.expectEqual(Mode.none, Mode.detect(null, &env));
    try env.put("TERM", "xterm-direct");
    try std.testing.expectEqual(Mode.truecolor, Mode.detect(null, &env));
    try env.put("TERM", "screen-256color");
    try std.testing.expectEqual(Mode.ansi256, Mode.detect(null, &env));
    // COLORTERM beats TERM when it names truecolor, and is ignored otherwise.
    try env.put("COLORTERM", "yes");
    try std.testing.expectEqual(Mode.ansi256, Mode.detect(null, &env));
    try env.put("COLORTERM", "truecolor");
    try std.testing.expectEqual(Mode.truecolor, Mode.detect(null, &env));
    try env.put("COLORTERM", "24bit");
    try std.testing.expectEqual(Mode.truecolor, Mode.detect(null, &env));
    // The backend beats both.
    try std.testing.expectEqual(Mode.ansi16, Mode.detect(.ansi16, &env));
    try std.testing.expectEqual(Mode.ansi256, Mode.detect(.ansi256, &env));
    // NO_COLOR beats everything, unless it is empty.
    try env.put("NO_COLOR", "");
    try std.testing.expectEqual(Mode.truecolor, Mode.detect(.truecolor, &env));
    try env.put("NO_COLOR", "1");
    try std.testing.expectEqual(Mode.none, Mode.detect(.truecolor, &env));
}

test "each tier downsamples colours it cannot show" {
    const red: Color = .{ .rgb = .{ 0xfc, 0x30, 0x2e } };
    const grey: Color = .{ .rgb = .{ 0x8a, 0x8a, 0x8a } };
    const idx196: Color = .{ .index = 196 };
    try std.testing.expectEqual(red, Mode.truecolor.downsample(red));
    try std.testing.expectEqual(idx196, Mode.truecolor.downsample(idx196));
    try std.testing.expectEqual(Color{ .index = 202 }, Mode.ansi256.downsample(red));
    try std.testing.expectEqual(Color{ .index = 245 }, Mode.ansi256.downsample(grey));
    try std.testing.expectEqual(
        Color{ .index = 16 },
        Mode.ansi256.downsample(.{ .rgb = .{ 0, 0, 0 } }),
    );
    try std.testing.expectEqual(idx196, Mode.ansi256.downsample(idx196));
    try std.testing.expectEqual(Color{ .index = 9 }, Mode.ansi16.downsample(red));
    try std.testing.expectEqual(Color{ .index = 8 }, Mode.ansi16.downsample(grey));
    try std.testing.expectEqual(Color{ .index = 9 }, Mode.ansi16.downsample(idx196));
    try std.testing.expectEqual(Color{ .index = 4 }, Mode.ansi16.downsample(.{ .index = 4 }));
    for ([_]Mode{ .truecolor, .ansi256, .ansi16, .none }) |m| try std.testing.expectEqual(
        Color.default,
        m.downsample(.default),
    );
    try std.testing.expectEqual(Color.default, Mode.none.downsample(red));
    try std.testing.expectEqual(Color.default, Mode.none.downsample(.{ .index = 1 }));
}

test "chrome in 256 colours and in none" {
    const c256: Chrome = .{ .theme = &trve, .mode = .ansi256 };
    try std.testing.expectEqual(Color{ .index = 202 }, c256.signal());
    try std.testing.expectEqual(Color.default, c256.background());
    try std.testing.expectEqual(Color.default, c256.foreground());
    try std.testing.expectEqual(
        Style{ .fg = .{ .index = 202 }, .reverse = true, .bold = true },
        c256.sessionBlock(),
    );
    try std.testing.expectEqual(Color{ .index = 1 }, c256.ansi(1));
    const plain: Chrome = .{ .theme = &trve, .mode = .none };
    try std.testing.expectEqual(Color.default, plain.signal());
    try std.testing.expectEqual(Color.default, plain.ansi(1));
    try std.testing.expectEqual(Style{ .reverse = true, .bold = true }, plain.sessionBlock());
    try std.testing.expect(plain.faintText().dim);
}

test "the widgets' default theme is trve, its accent, ANSI 16" {
    // The ANSI-index roles widgets v0 shipped with.
    const v0: widgets_theme.Theme = .{
        .normal = .{},
        .secondary = .{ .fg = .{ .index = 7 } },
        .muted = .{ .fg = .{ .index = 8 } },
        .faint = .{ .fg = .{ .index = 8 }, .dim = true },
        .accent = .{ .fg = .{ .index = 1 }, .bold = true },
        .ok = .{ .fg = .{ .index = 2 } },
        .warn = .{ .fg = .{ .index = 3 } },
        .err = .{ .fg = .{ .index = 1 } },
        .info = .{ .fg = .{ .index = 4 } },
        .border = .{ .fg = .{ .index = 8 } },
        .border_focus = .{ .fg = .{ .index = 1 } },
        .title = .{ .fg = .{ .index = 7 } },
        .title_focus = .{ .bold = true },
        .selection = .{ .bg = .{ .index = 0 } },
    };
    try std.testing.expectEqualDeep(v0, (Chrome{}).widgets());
}
