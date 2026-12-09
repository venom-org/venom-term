//! Key binds, client and server side: chord syntax with the `mod` and
//! `leader` variables, binds in named maps, one resolver (`Keymap`) with its
//! problems list, placeholders, the JSON form `keys.list` reports, and the
//! per-screen router. No terminal I/O and no config format: the module takes
//! typed values, so every client and the server resolve the same way.
//!
//! A bind is a key sequence in a map with a target. `root` is always on.
//! Other maps are entered by a bind: `stay` until `esc`, `once` for the next
//! bind (the leader's way), or `pass`, where every key but the map's own
//! binds goes to the pane (lock). A key is looked up in the active map, then
//! in `root` (not from a `pass` map), and otherwise goes to the pane. For one
//! key in one map, config beats registered beats built-in, in every map.
const std = @import("std");
const tags = @import("tags.zig");
const NamedKey = @import("types").Input.NamedKey;
const Tag = tags.Tag;
const Value = std.json.Value;
const eq = std.mem.eql;

// ------------------------------------------------------------------ chords

pub const Mods = struct {
    ctrl: bool = false,
    alt: bool = false,
    shift: bool = false,
    super: bool = false,
};
/// One key with modifiers, normalized so legacy and Kitty input of the same
/// key compare equal: a shifted character is the character itself (`%`,
/// `O`), legacy `ctrl+@` (NUL) is `ctrl+space`, and a legacy control byte is
/// Ctrl plus its key (`fromKey`).
pub const Chord = struct {
    cp: u21,
    mods: Mods = .{},
    pub fn eql(x: Chord, y: Chord) bool {
        return x.cp == y.cp and std.meta.eql(x.mods, y.mods);
    }
    pub fn plain(self: Chord) bool {
        return !self.mods.ctrl and !self.mods.alt and !self.mods.super;
    }
};

/// Named keys past Unicode use venom-term's `Input.NamedKey` values.
pub const named_base: u21 = @backingInt(NamedKey.up);
const Named = struct { name: []const u8, cp: u21 };
const named_keys = blk: {
    var out: []const Named = &.{
        .{ .name = "space", .cp = ' ' },
        .{ .name = "tab", .cp = 9 },
        .{ .name = "enter", .cp = 13 },
        .{ .name = "escape", .cp = 27 },
        .{ .name = "backspace", .cp = 127 },
    };
    const info = @typeInfo(NamedKey).@"enum";
    for (info.field_names, info.field_values) |n, v| {
        if (v >= named_base) out = out ++ &[_]Named{.{ .name = n, .cp = v }};
    }
    break :blk out;
};
const aliases = [_]Named{
    .{ .name = "esc", .cp = 27 },
    .{ .name = "return", .cp = 13 },
    .{ .name = "pageup", .cp = @backingInt(NamedKey.page_up) },
    .{ .name = "pagedown", .cp = @backingInt(NamedKey.page_down) },
    .{ .name = "plus", .cp = '+' },
};

fn namedKey(name: []const u8) ?u21 {
    var buf: [16]u8 = undefined;
    if (name.len > buf.len) return null;
    const lower = std.ascii.lowerString(&buf, name);
    for (named_keys) |n| if (eq(u8, n.name, lower)) return n.cp;
    for (aliases) |n| if (eq(u8, n.name, lower)) return n.cp;
    return null;
}
fn keyName(cp: u21) ?[]const u8 {
    for (named_keys) |n| if (n.cp == cp) return n.name;
    return null;
}

/// The variables of key text. `mod` stands for a set of modifiers inside a
/// chord (`mod+h`, `mod+shift+1`); `leader` is a whole key. Text that uses an
/// unset variable is not a key.
pub const Vars = struct {
    mod: ?Mods = null,
    leader: ?Chord = null,
};

/// One modifier name, or null.
fn modFlag(mods: *Mods, name: []const u8) ?*bool {
    if (eq(u8, name, "ctrl") or eq(u8, name, "control")) return &mods.ctrl;
    if (eq(u8, name, "alt")) return &mods.alt;
    if (eq(u8, name, "shift")) return &mods.shift;
    if (eq(u8, name, "super")) return &mods.super;
    return null;
}
/// A modifier set for `mod`: names joined with `+` (`alt`, `ctrl+alt`).
pub fn parseMods(text: []const u8) ?Mods {
    var mods: Mods = .{};
    var it = std.mem.splitScalar(u8, text, '+');
    while (it.next()) |m| {
        const flag = modFlag(&mods, m) orelse return null;
        if (flag.*) return null;
        flag.* = true;
    }
    return if (std.meta.eql(mods, Mods{})) null else mods;
}

/// Kitty-protocol names joined with `+`: `ctrl+space`, `alt+shift+left`,
/// `%`, `O`, `ctrl++`. Null when the text is not one key.
pub fn parseChord(text: []const u8) ?Chord {
    return parseChordIn(text, .{});
}
/// `parseChord` with the variables: `mod+h`, `leader`. A modifier given twice,
/// by name and through `mod`, is not a key.
pub fn parseChordIn(text: []const u8, vars: Vars) ?Chord {
    if (text.len == 0) return null;
    if (eq(u8, text, "leader")) return vars.leader;
    var mods: Mods = .{};
    var key: []const u8 = text;
    if (!eq(u8, text, "+")) {
        const split = if (std.mem.endsWith(u8, text, "++")) text.len - 2 else std.mem.lastIndexOfScalar(u8, text, '+');
        if (split) |at| {
            key = text[at + 1 ..];
            if (at == 0) return null;
            var it = std.mem.splitScalar(u8, text[0..at], '+');
            while (it.next()) |m| {
                if (eq(u8, m, "mod")) {
                    const v = vars.mod orelse return null;
                    if ((v.ctrl and mods.ctrl) or (v.alt and mods.alt) or
                        (v.shift and mods.shift) or (v.super and mods.super)) return null;
                    mods = .{
                        .ctrl = mods.ctrl or v.ctrl,
                        .alt = mods.alt or v.alt,
                        .shift = mods.shift or v.shift,
                        .super = mods.super or v.super,
                    };
                    continue;
                }
                const flag = modFlag(&mods, m) orelse return null;
                if (flag.*) return null;
                flag.* = true;
            }
        }
    }
    if (key.len == 0) return null;
    var cp: u21 = undefined;
    if (namedKey(key)) |n| {
        cp = n;
    } else {
        const len = std.unicode.utf8ByteSequenceLength(key[0]) catch return null;
        if (len != key.len) return null;
        cp = std.unicode.utf8Decode(key) catch return null;
        if (cp < 0x20 or cp == 0x7f or (cp >= 0x80 and cp < 0xa0)) return null;
    }
    return normalize(.{ .cp = cp, .mods = mods });
}
fn normalize(c: Chord) Chord {
    var out = c;
    // Shift of a letter is the capital letter; Ctrl letters are lowercase.
    if (out.cp < 0x80 and std.ascii.isLower(@intCast(out.cp)) and out.mods.shift and
        !out.mods.ctrl)
    {
        out.cp = std.ascii.toUpper(@intCast(out.cp));
        out.mods.shift = false;
    }
    if (out.mods.ctrl and out.cp == '@') out.cp = ' ';
    return out;
}

/// The chord a host key event produced. `shifted` and `text` are the Kitty
/// alternate key and associated text; legacy input reports the character
/// itself. `Input.parse` has already named the legacy control bytes: Ctrl+Space
/// arrives here as `ctrl+@`, and ESC ^A as Ctrl and Alt with `a`. Only ESC 0x08
/// comes as the byte, for the pane's sake: that is Alt+Backspace.
pub fn fromKey(cp: u21, mods: Mods, shifted: ?u21, text: ?[]const u8) Chord {
    var out: Chord = .{
        .cp = if (cp == 0x08 and !mods.ctrl) backspace_key.cp else cp,
        .mods = mods,
    };
    if (mods.shift) {
        if (shifted) |s| {
            out.cp = s;
            out.mods.shift = false;
        } else if (text) |t| if (t.len > 0 and t[0] >= 0x20 and t[0] != 0x7f) {
            const n = std.unicode.utf8ByteSequenceLength(t[0]) catch 0;
            if (n == t.len) if (std.unicode.utf8Decode(t)) |ch| {
                out.cp = ch;
                out.mods.shift = false;
            } else |_| {};
        };
    }
    if (out.mods.ctrl and out.cp == '@') out.cp = ' ';
    return normalize(out);
}

/// Canonical text: modifiers in the order `ctrl+alt+shift+super`, named
/// keys by their venom-term name (`escape`, `page_up`).
pub fn formatChord(w: *std.Io.Writer, c: Chord) !void {
    if (c.mods.ctrl) try w.writeAll("ctrl+");
    if (c.mods.alt) try w.writeAll("alt+");
    if (c.mods.shift) try w.writeAll("shift+");
    if (c.mods.super) try w.writeAll("super+");
    if (keyName(c.cp)) |n| return w.writeAll(n);
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(c.cp, &buf) catch return w.writeAll("?");
    try w.writeAll(buf[0..n]);
}
pub fn chordText(a: std.mem.Allocator, c: Chord) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    formatChord(&out.writer, c) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// A bind's keys: 1 to `max_sequence` chords.
pub const max_sequence = 4;
pub const Sequence = struct {
    keys: [max_sequence]Chord = undefined,
    len: u8 = 0,
    pub fn slice(self: *const Sequence) []const Chord {
        return self.keys[0..self.len];
    }
    pub fn push(self: *Sequence, c: Chord) bool {
        if (self.len >= self.keys.len) return false;
        self.keys[self.len] = c;
        self.len += 1;
        return true;
    }
    /// One sequence is a prefix of (or equal to) the other: both cannot be
    /// reachable at once.
    pub fn overlaps(self: *const Sequence, other: *const Sequence) bool {
        const n = @min(self.len, other.len);
        for (self.keys[0..n], other.keys[0..n]) |x, y| if (!x.eql(y)) return false;
        return true;
    }
    pub fn startsWith(self: *const Sequence, head: []const Chord) bool {
        if (head.len > self.len) return false;
        for (self.keys[0..head.len], head) |x, y| if (!x.eql(y)) return false;
        return true;
    }
    pub fn format(self: *const Sequence, w: *std.Io.Writer) !void {
        for (self.slice(), 0..) |c, i| {
            if (i > 0) try w.writeAll(" ");
            try formatChord(w, c);
        }
    }
    pub fn text(self: *const Sequence, a: std.mem.Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(a);
        errdefer out.deinit();
        self.format(&out.writer) catch return error.OutOfMemory;
        return out.toOwnedSlice();
    }
};
/// Keys separated by spaces, 1–4 of them.
pub fn parseSequence(text: []const u8) ?Sequence {
    return parseSequenceIn(text, .{});
}
/// `parseSequence` with the variables: `mod+w n`, `leader w`.
pub fn parseSequenceIn(text: []const u8, vars: Vars) ?Sequence {
    var out: Sequence = .{};
    var it = std.mem.tokenizeScalar(u8, text, ' ');
    while (it.next()) |part| {
        if (out.len >= max_sequence) return null;
        _ = out.push(parseChordIn(part, vars) orelse return null);
    }
    return if (out.len == 0) null else out;
}

// --------------------------------------------------------- legacy delivery

/// Whether a terminal without the Kitty keyboard protocol can send this
/// chord at all (doctor reports a leader that needs Kitty). True for a Ctrl
/// chord exactly when `Input.parse` and `fromKey` get the same chord back from
/// those bytes: the bytes of `ctrl+h`, `ctrl+i`, `ctrl+m`, `ctrl+[` and `ctrl+?`
/// are Backspace, Tab, Enter, Escape and Backspace.
pub fn legacyDeliverable(c: Chord) bool {
    if (c.mods.super) return false;
    var base = c;
    base.mods.alt = false; // Alt is an ESC prefix in legacy input.
    if (base.mods.ctrl and base.mods.shift) return false;
    if (base.mods.ctrl) {
        if (base.cp == ' ') return true;
        return switch (base.cp) {
            'h', 'i', 'm' => false,
            'a'...'g', 'j'...'l', 'n'...'z', '\\', ']', '^', '_' => true,
            else => false,
        };
    }
    if (base.mods.shift) return base.cp == 9 or base.cp >= named_base;
    return true;
}
/// The single byte a legacy terminal sends for a Ctrl chord (raw attach).
pub fn legacyByte(c: Chord) ?u8 {
    if (!c.mods.ctrl or c.mods.alt or c.mods.shift or c.mods.super) return null;
    if (c.cp == ' ') return 0;
    if (c.cp >= 'a' and c.cp <= 'z') return @intCast(c.cp - 'a' + 1);
    if (c.cp >= '[' and c.cp <= '_') return @intCast(c.cp - '[' + 0x1b);
    return null;
}

// ------------------------------------------------------------ placeholders

/// `{pane}`, `{workspace}`, `{session}` of the focused pane and `{ticket}`, a
/// ticket the screen mints for this keypress. Substituted as whole argv
/// elements (and whole JSON string values of verb args) only.
pub const placeholders = [_][]const u8{ "{pane}", "{workspace}", "{session}", "{ticket}" };
pub const Placeholder = enum(u2) { pane, workspace, session, ticket };
pub fn placeholder(text: []const u8) ?usize {
    for (placeholders, 0..) |p, i| if (eq(u8, text, p)) return i;
    return null;
}
/// `{ticket}`: minted per use.
pub fn isTicket(i: usize) bool {
    return i == @backingInt(Placeholder.ticket);
}

/// `{pane?}`, `{workspace?}`, `{session?}`: optional placeholders. A client
/// with no value for one runs the bind without it: an argv element that is
/// the placeholder, or `--flag={x?}`, is dropped, and so is a verb args
/// member whose value is one.
pub const optional_placeholders = [_][]const u8{ "{pane?}", "{workspace?}", "{session?}" };
pub const Optional = struct {
    /// Index into `placeholders`.
    which: usize,
    /// `--flag=` before it, else empty.
    flag: []const u8,
};
/// `text` as an optional placeholder: exactly `{x?}` or `--flag={x?}`.
pub fn optional(text: []const u8) ?Optional {
    for (optional_placeholders, 0..) |p, i| if (std.mem.endsWith(u8, text, p)) {
        const flag = text[0 .. text.len - p.len];
        if (flag.len == 0) return .{ .which = i, .flag = flag };
        const name = flag[0 .. flag.len - 1];
        if (name.len > 2 and std.mem.startsWith(u8, name, "--") and flag[flag.len - 1] == '=' and
            std.mem.indexOfAny(u8, name, "={}") == null) return .{ .which = i, .flag = flag };
    };
    return null;
}

/// A placeholder spliced into a longer string is refused, never expanded;
/// `--flag={x?}` is the one optional form that is not a splice.
pub fn spliced(text: []const u8) bool {
    if (placeholder(text) != null or optional(text) != null) return false;
    for (placeholders ++ optional_placeholders) |p| if (std.mem.indexOf(u8, text, p) != null) return true;
    return false;
}
/// Any string in a JSON value is `spliced`.
pub fn splicedValue(v: Value) bool {
    return switch (v) {
        .string => |s| spliced(s),
        .array => |arr| for (arr.items) |x| {
            if (splicedValue(x)) break true;
        } else false,
        .object => |o| blk: {
            var it = o.iterator();
            while (it.next()) |e| if (splicedValue(e.value_ptr.*)) break :blk true;
            break :blk false;
        },
        else => false,
    };
}
/// Any string in a JSON value is `{ticket}`.
fn ticketValue(v: Value) bool {
    return switch (v) {
        .string => |s| if (placeholder(s)) |i| isTicket(i) else false,
        .array => |arr| for (arr.items) |x| {
            if (ticketValue(x)) break true;
        } else false,
        .object => |o| blk: {
            var it = o.iterator();
            while (it.next()) |e| if (ticketValue(e.value_ptr.*)) break :blk true;
            break :blk false;
        },
        else => false,
    };
}

/// Placeholder values known to a client; a missing value is substituted as
/// the empty string. Clients that report missing values instead classify
/// elements with `placeholder` themselves.
pub const Placeholders = struct {
    pane: []const u8 = "",
    workspace: []const u8 = "",
    session: []const u8 = "",
    ticket: []const u8 = "",

    pub fn lookup(self: Placeholders, s: []const u8) ?[]const u8 {
        const i = placeholder(s) orelse return null;
        return switch (@as(Placeholder, @fromBackingInt(@intCast(i)))) {
            .pane => self.pane,
            .workspace => self.workspace,
            .session => self.session,
            .ticket => self.ticket,
        };
    }
    /// Substitute whole argv elements only; `x{pane}` stays literal.
    pub fn argv(
        self: Placeholders,
        a: std.mem.Allocator,
        in: []const []const u8,
    ) ![]const []const u8 {
        const out = try a.alloc([]const u8, in.len);
        for (in, out) |x, *o| o.* = self.lookup(x) orelse x;
        return out;
    }
    /// A copy of verb args with whole JSON string values substituted,
    /// recursively. Allocates in `a` (an arena).
    pub fn args(self: Placeholders, a: std.mem.Allocator, v: Value) !Value {
        return copyValue(a, v, self);
    }
    pub fn needsTicket(argv_in: []const []const u8) bool {
        for (argv_in) |x| if (placeholder(x)) |i| if (isTicket(i)) return true;
        return false;
    }
};

/// A deep copy of `v` in `a`, with placeholders substituted when `with` is set.
fn copyValue(a: std.mem.Allocator, v: Value, with: ?Placeholders) !Value {
    return switch (v) {
        .string => |s| .{
            .string = if (with) |p| (p.lookup(s) orelse try a.dupe(u8, s)) else try a.dupe(u8, s),
        },
        .number_string => |s| .{ .number_string = try a.dupe(u8, s) },
        .array => |l| blk: {
            var out: std.json.Array = .init(a);
            for (l.items) |x| try out.append(try copyValue(a, x, with));
            break :blk .{ .array = out };
        },
        .object => |o| blk: {
            var out: std.json.ObjectMap = .empty;
            var it = o.iterator();
            while (it.next()) |e| try out.put(
                a,
                try a.dupe(u8, e.key_ptr.*),
                try copyValue(a, e.value_ptr.*, with),
            );
            break :blk .{ .object = out };
        },
        else => v,
    };
}
fn valueEql(x: Value, y: Value) bool {
    if (std.meta.activeTag(x) != std.meta.activeTag(y)) return false;
    return switch (x) {
        .null => true,
        .bool => |b| b == y.bool,
        .integer => |n| n == y.integer,
        .float => |f| f == y.float,
        .number_string => |s| eq(u8, s, y.number_string),
        .string => |s| eq(u8, s, y.string),
        .array => |l| l.items.len == y.array.items.len and for (l.items, y.array.items) |p, q| {
            if (!valueEql(p, q)) break false;
        } else true,
        .object => |o| blk: {
            if (o.count() != y.object.count()) break :blk false;
            var it = o.iterator();
            while (it.next()) |e| {
                const other = y.object.get(e.key_ptr.*) orelse break :blk false;
                if (!valueEql(e.value_ptr.*, other)) break :blk false;
            }
            break :blk true;
        },
    };
}

// ------------------------------------------------------------------- binds

/// The map that is always on.
pub const root = "root";
/// The map a leader opens.
pub const main = "main";

/// Where a bind came from, lowest precedence first.
pub const Source = enum { builtin, registered, config };

/// How a map is entered. `stay`: until `esc` or a bind that leaves it;
/// unbound keys fall through to `root`. `once`: for the next bind, then back
/// to the map before it; an unbound key ends it and is swallowed. `pass`:
/// only the map's own binds are taken; every other key goes to the pane,
/// `esc` too (lock).
pub const How = enum { stay, once, pass };

/// Map names: `[a-z][a-z0-9-]{0,31}`.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 32 or !std.ascii.isLower(name[0])) return false;
    for (name[1..]) |ch| if (!std.ascii.isLower(ch) and !std.ascii.isDigit(ch) and ch != '-') return false;
    return true;
}
/// Action names: a client action (`focus-left`) or, with a dot, a verb
/// (`pane.open`). 1–64 bytes of `[a-z0-9._-]`.
pub fn validAction(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |ch| if (!std.ascii.isLower(ch) and !std.ascii.isDigit(ch) and ch != '.' and
        ch != '-' and ch != '_') return false;
    return true;
}

pub const Failure = struct { param: []const u8, reason: []const u8 };
pub fn ParseResult(comptime T: type) type {
    return union(enum) { ok: T, failed: Failure };
}

/// Labels: 1–40 bytes of UTF-8 with no control characters.
pub const max_label = 40;
pub fn validLabel(text: []const u8) bool {
    return tags.validText(text, 1, max_label);
}

/// What a bind does.
pub const Target = union(enum) {
    /// A client action, or a verb when the name has a dot, with its params.
    do: Do,
    /// An argv the client runs with no shell and no server token.
    exec: []const []const u8,
    /// Enter a map; `root` leaves every map.
    map: Enter,
    /// The key goes to the pane.
    send,
    /// A config bind of `false`: hides every lower bind of its keys.
    unbind,

    pub const Do = struct {
        name: []const u8,
        /// A JSON object, or null for no params.
        args: ?Value = null,
        pub fn isVerb(self: Do) bool {
            return std.mem.indexOfScalar(u8, self.name, '.') != null;
        }
    };
    pub const Enter = struct { name: []const u8, how: How = .stay };

    pub fn eql(x: Target, y: Target) bool {
        if (std.meta.activeTag(x) != std.meta.activeTag(y)) return false;
        return switch (x) {
            .do => |d| eq(u8, d.name, y.do.name) and (d.args == null) == (y.do.args == null) and
                (d.args == null or valueEql(d.args.?, y.do.args.?)),
            .exec => |argv| argv.len == y.exec.len and for (argv, y.exec) |p, q| {
                if (!eq(u8, p, q)) break false;
            } else true,
            .map => |m| eq(u8, m.name, y.map.name) and m.how == y.map.how,
            .send, .unbind => true,
        };
    }
    /// What stands in for a missing label.
    pub fn name(self: Target) []const u8 {
        return switch (self) {
            .do => |d| d.name,
            .exec => |argv| argv[0],
            .map => |m| m.name,
            .send => "send",
            .unbind => "unbind",
        };
    }
    /// Whether running it needs a `{ticket}`.
    pub fn needsTicket(self: Target) bool {
        return switch (self) {
            .do => |d| if (d.args) |v| ticketValue(v) else false,
            .exec => |argv| Placeholders.needsTicket(argv),
            else => false,
        };
    }
};

/// `do` text: `send`, `map <name>` with `once` or `pass` after it for those
/// ways in, or an action name. Null when it is none of them. Borrows `text`.
pub fn parseAction(text: []const u8) ?Target {
    if (eq(u8, text, "send")) return .send;
    if (std.mem.startsWith(u8, text, "map ")) {
        var it = std.mem.tokenizeScalar(u8, text[4..], ' ');
        const name = it.next() orelse return null;
        if (!validName(name)) return null;
        const how: How = if (it.next()) |h| std.meta.stringToEnum(How, h) orelse return null else .stay;
        if (it.next() != null) return null;
        return .{ .map = .{ .name = name, .how = how } };
    }
    if (!validAction(text)) return null;
    return .{ .do = .{ .name = text } };
}
/// The `do` text of a target that has one (`do`, `map`, `send`).
pub fn actionText(a: std.mem.Allocator, t: Target) !?[]const u8 {
    return switch (t) {
        .do => |d| d.name,
        .map => |m| if (m.how == .stay)
            try std.fmt.allocPrint(a, "map {s}", .{m.name})
        else
            try std.fmt.allocPrint(a, "map {s} {s}", .{ m.name, @tagName(m.how) }),
        .send => "send",
        .exec, .unbind => null,
    };
}

pub const Bind = struct {
    map: []const u8 = root,
    /// The keys as written, variables and all.
    keys: []const u8,
    seq: Sequence,
    target: Target,
    label: ?[]const u8 = null,
    /// The label's short form, for narrow terminals.
    short: ?[]const u8 = null,
    /// The group the menu lists the bind under.
    section: ?[]const u8 = null,
    source: Source = .builtin,
    /// Who registered it (registered binds).
    owner: ?[]const u8 = null,
    /// Active only while the focused pane's tags match (registered binds).
    when: []const Tag = &.{},

    /// The label, or what stands in for a missing one.
    pub fn text(self: *const Bind) []const u8 {
        return self.label orelse self.target.name();
    }
};

/// A bind as config or a registrar gives it: exactly one of `do`, `exec` and
/// `unbind`; `args` only with an action `do`.
pub const BindSpec = struct {
    map: []const u8 = root,
    keys: []const u8 = "",
    do: ?[]const u8 = null,
    args: ?Value = null,
    exec: ?[]const []const u8 = null,
    unbind: bool = false,
    label: ?[]const u8 = null,
    short: ?[]const u8 = null,
    section: ?[]const u8 = null,
    when: []const Tag = &.{},
};

/// Accepts any well-formed action name: a client that does not know the
/// server's verbs.
pub fn anyAction(name: []const u8) bool {
    _ = name;
    return true;
}
pub const ParseOptions = struct {
    vars: Vars = .{},
    source: Source = .builtin,
    owner: ?[]const u8 = null,
    /// Whether an action name is known (client actions and verbs).
    known: *const fn ([]const u8) bool = anyAction,
};

/// `esc` cancels a pending sequence and leaves a `stay` map; `backspace`
/// goes back one key of a pending sequence.
const esc_key: Chord = .{ .cp = 27 };
const backspace_key: Chord = .{ .cp = 127 };
/// Keys the router takes for itself while a sequence is pending, so no bind
/// could ever run: `backspace` after the first key, and `esc` before the last.
fn unreachableSequence(seq: *const Sequence) bool {
    for (seq.slice(), 0..) |c, i| {
        if ((c.eql(backspace_key) and i > 0) or (c.eql(esc_key) and i + 1 < seq.len)) return true;
    }
    return false;
}

fn fail(a: std.mem.Allocator, param: []const u8, reason: []const u8) !Failure {
    return .{ .param = try a.dupe(u8, param), .reason = reason };
}

/// A bind from its spec, copied into `a` (an arena). A failure names the
/// spec field (`keys`, `do`, `args`, `exec.2`, `label`, `when`) and why.
pub fn parseBind(a: std.mem.Allocator, b: BindSpec, opts: ParseOptions) !ParseResult(Bind) {
    if (!validName(b.map)) return .{ .failed = try fail(a, "map", "map") };
    const seq = parseSequenceIn(b.keys, opts.vars) orelse return .{
        .failed = try fail(a, "keys", "key"),
    };
    if (unreachableSequence(&seq)) return .{ .failed = try fail(a, "keys", "reserved") };
    inline for (.{ "label", "short", "section" }) |field| {
        if (@field(b, field)) |l| if (!validLabel(l)) return .{
            .failed = try fail(a, field, "label"),
        };
    }
    if (b.when.len > tags.max_tags) return .{ .failed = try fail(a, "when", "count") };
    for (b.when) |w| if (!tags.validKey(w.key) or !tags.validValue(w.value)) return .{
        .failed = try fail(a, "when", "tag"),
    };
    const given = @as(u8, @intFromBool(b.do != null)) + @intFromBool(b.exec != null) + @intFromBool(b.unbind);
    if (given != 1) return .{ .failed = try fail(a, "do", "target") };
    var target: Target = undefined;
    if (b.do) |text| {
        const parsed = parseAction(text) orelse return .{ .failed = try fail(a, "do", "action") };
        switch (parsed) {
            .do => |d| {
                if (!opts.known(d.name)) return .{ .failed = try fail(a, "do", "action") };
                var args: ?Value = null;
                if (b.args) |v| {
                    if (v != .object or splicedValue(v)) return .{
                        .failed = try fail(a, "args", "args"),
                    };
                    args = try copyValue(a, v, null);
                }
                target = .{ .do = .{ .name = try a.dupe(u8, d.name), .args = args } };
            },
            .map => |m| {
                if (b.args != null) return .{ .failed = try fail(a, "args", "args") };
                target = .{ .map = .{ .name = try a.dupe(u8, m.name), .how = m.how } };
            },
            else => {
                if (b.args != null) return .{ .failed = try fail(a, "args", "args") };
                target = parsed;
            },
        }
    } else if (b.exec) |argv| {
        if (b.args != null) return .{ .failed = try fail(a, "args", "args") };
        if (argv.len == 0 or argv.len > 64) return .{ .failed = try fail(a, "exec", "exec") };
        const out = try a.alloc([]const u8, argv.len);
        for (argv, out, 0..) |arg, *dst, i| {
            const bad = arg.len == 0 or arg.len > 4096 or
                std.mem.indexOfScalar(u8, arg, 0) != null or
                (i == 0 and (placeholder(arg) != null or optional(arg) != null));
            if (bad or spliced(arg)) return .{
                .failed = .{
                    .param = try std.fmt.allocPrint(a, "exec.{d}", .{i}),
                    .reason = if (bad) "exec" else "placeholder",
                },
            };
            dst.* = try a.dupe(u8, arg);
        }
        target = .{ .exec = out };
    } else {
        if (b.args != null) return .{ .failed = try fail(a, "args", "args") };
        target = .unbind;
    }
    const when = try a.alloc(Tag, b.when.len);
    for (b.when, when) |w, *dst| dst.* = .{
        .key = try a.dupe(u8, w.key),
        .value = try a.dupe(u8, w.value),
    };
    return .{ .ok = .{
        .map = try a.dupe(u8, b.map),
        .keys = try a.dupe(u8, b.keys),
        .seq = seq,
        .target = target,
        .label = if (b.label) |l| try a.dupe(u8, l) else null,
        .short = if (b.short) |l| try a.dupe(u8, l) else null,
        .section = if (b.section) |l| try a.dupe(u8, l) else null,
        .source = opts.source,
        .owner = if (opts.owner) |o| try a.dupe(u8, o) else null,
        .when = when,
    } };
}

/// The two binds a leader brings, built-in: in `root` it opens `main` for
/// one bind, and pressed again there it goes to the pane. Add them when
/// `Settings.leader` is set; a config bind of `leader` overrides the first.
pub const leader_binds = [_]BindSpec{
    .{ .keys = "leader", .do = "map main once", .label = "leader" },
    .{ .map = main, .keys = "leader", .do = "send", .label = "send leader" },
};

/// A name for a level of keys (`w` before `w n`), for the menu and the popup.
pub const Level = struct {
    map: []const u8 = root,
    seq: Sequence,
    label: []const u8,
    section: ?[]const u8 = null,
};
pub const LevelSpec = struct {
    map: []const u8 = root,
    keys: []const u8 = "",
    label: []const u8 = "",
    section: ?[]const u8 = null,
};
pub fn parseLevel(a: std.mem.Allocator, l: LevelSpec, vars: Vars) !ParseResult(Level) {
    if (!validName(l.map)) return .{ .failed = try fail(a, "map", "map") };
    const seq = parseSequenceIn(l.keys, vars) orelse return .{
        .failed = try fail(a, "keys", "key"),
    };
    if (!validLabel(l.label)) return .{ .failed = try fail(a, "label", "label") };
    if (l.section) |s| if (!validLabel(s)) return .{ .failed = try fail(a, "section", "label") };
    return .{
        .ok = .{
            .map = try a.dupe(u8, l.map),
            .seq = seq,
            .label = try a.dupe(u8, l.label),
            .section = if (l.section) |s| try a.dupe(u8, s) else null,
        },
    };
}

/// `keys` settings, parsed. `mod` is `alt` and there is no leader by default.
pub const Settings = struct {
    mod: Mods = .{ .alt = true },
    leader: ?Chord = null,
    /// How long after a key the menu of what follows appears; 0 shows it at once.
    menu_delay_ms: u32 = 200,
    /// How long a pending sequence or a `once` map waits for a key; 0 waits
    /// forever.
    timeout_ms: u32 = 2000,

    pub fn vars(self: Settings) Vars {
        return .{ .mod = self.mod, .leader = self.leader };
    }
};

/// Bind activity for `when`; null treats every bind as active (reports).
pub const Active = struct {
    ctx: *const anyopaque,
    f: *const fn (*const anyopaque, []const Tag) bool,
    /// Binds whose `when` the focused pane's tags match. An empty filter is
    /// active on any pane (and with no pane focused).
    pub fn matching(t: *const tags.Tags) Active {
        return .{ .ctx = t, .f = struct {
            fn f(ctx: *const anyopaque, when: []const Tag) bool {
                const have: *const tags.Tags = @ptrCast(@alignCast(ctx));
                return have.matches(when);
            }
        }.f };
    }
    fn on(active: ?Active, when: []const Tag) bool {
        const act = active orelse return true;
        return act.f(act.ctx, when);
    }
};

// -------------------------------------------------------------- resolution

/// Two binds of one map that cannot both be reached: one's keys equal or
/// begin the other's (`g` and `g g`), and their `when` filters can match one
/// pane together. `overlap`: same source, the first one given is kept.
/// `override`: the higher source is kept.
pub const Problem = struct {
    pub const Kind = enum { overlap, override };
    kind: Kind,
    /// The bind dropped.
    bind: *const Bind,
    /// The bind kept over it.
    by: *const Bind,
};

/// One key that may follow what was typed: one row of the popup or menu.
pub const Next = struct {
    key: Chord,
    /// The first bind reached through it.
    bind: *const Bind,
    /// More keys follow before a bind runs: a `+` row.
    more: bool,
    /// The bind's label; for a `more` row the level's label, or `…`.
    label: []const u8,

    /// Binds with the same target and label share one row.
    pub fn sameRow(x: Next, y: Next) bool {
        if (x.more or y.more or !eq(u8, x.label, y.label)) return false;
        return x.bind.target.eql(y.bind.target);
    }
};

/// Every bind resolved: what each map holds, and the problems.
pub const Keymap = struct {
    /// The binds kept, highest source first, in the order given within one
    /// source. No `unbind` among them.
    binds: []const *const Bind = &.{},
    problems: []const Problem = &.{},
    levels: []const Level = &.{},

    pub const Match = union(enum) { none, partial, exact: *const Bind };

    /// Resolve `binds` (any maps, any sources). Allocates the lists in `a`
    /// (an arena); they point into `binds` and `levels`, which must outlive
    /// the keymap.
    pub fn resolve(a: std.mem.Allocator, binds: []const Bind, levels: []const Level) !Keymap {
        const order = try a.alloc(*const Bind, binds.len);
        for (binds, order) |*b, *o| o.* = b;
        std.mem.sort(*const Bind, order, {}, struct {
            fn gt(_: void, x: *const Bind, y: *const Bind) bool {
                return @backingInt(x.source) > @backingInt(y.source);
            }
        }.gt);
        var kept: std.ArrayList(*const Bind) = .empty;
        var problems: std.ArrayList(Problem) = .empty;
        outer: for (order) |b| {
            for (kept.items) |k| {
                if (!eq(u8, k.map, b.map) or !k.seq.overlaps(&b.seq) or !tags.compatible(k.when, b.when)) continue;
                try problems.append(a, .{
                    .kind = if (k.source == b.source) .overlap else .override,
                    .bind = b,
                    .by = k,
                });
                continue :outer;
            }
            try kept.append(a, b);
        }
        var out: std.ArrayList(*const Bind) = .empty;
        for (kept.items) |b| if (b.target != .unbind) try out.append(a, b);
        return .{ .binds = out.items, .problems = problems.items, .levels = levels };
    }

    /// `keys` in `map`, among the binds active for `active`.
    pub fn lookup(
        self: *const Keymap,
        map: []const u8,
        keys: []const Chord,
        active: ?Active,
    ) Match {
        var partial = false;
        for (self.binds) |b| {
            if (!eq(u8, b.map, map) or !Active.on(active, b.when) or !b.seq.startsWith(keys)) continue;
            if (b.seq.len == keys.len) return .{ .exact = b };
            partial = true;
        }
        return if (partial) .partial else .none;
    }
    /// The distinct keys that may follow `pending` in `map`, in bind order.
    pub fn next(
        self: *const Keymap,
        a: std.mem.Allocator,
        map: []const u8,
        pending: []const Chord,
        active: ?Active,
    ) ![]Next {
        var out: std.ArrayList(Next) = .empty;
        for (self.binds) |b| {
            if (!eq(u8, b.map, map) or !Active.on(active, b.when)) continue;
            if (b.seq.len <= pending.len or !b.seq.startsWith(pending)) continue;
            const key = b.seq.keys[pending.len];
            const dup = for (out.items) |x| {
                if (x.key.eql(key)) break true;
            } else false;
            if (dup) continue;
            const more = b.seq.len > pending.len + 1;
            const label = if (more) self.levelLabel(map, b.seq.keys[0 .. pending.len + 1]) orelse "…" else b.text();
            try out.append(a, .{ .key = key, .bind = b, .more = more, .label = label });
        }
        return out.items;
    }
    /// The label a level of `map` was given, if any.
    pub fn levelLabel(self: *const Keymap, map: []const u8, keys: []const Chord) ?[]const u8 {
        for (self.levels) |l| if (eq(u8, l.map, map) and sameChords(l.seq.slice(), keys)) return l.label;
        return null;
    }
    /// One name per key typed in `map`: the level's label, else the key.
    /// Allocates in `a`.
    pub fn path(
        self: *const Keymap,
        a: std.mem.Allocator,
        map: []const u8,
        pending: []const Chord,
    ) ![]const []const u8 {
        const out = try a.alloc([]const u8, pending.len);
        for (out, 0..) |*dst, i| dst.* = self.levelLabel(map, pending[0 .. i + 1]) orelse try chordText(a, pending[i]);
        return out;
    }
};
fn sameChords(x: []const Chord, y: []const Chord) bool {
    if (x.len != y.len) return false;
    for (x, y) |p, q| if (!p.eql(q)) return false;
    return true;
}

// ---------------------------------------------------------------- JSON form

/// One bind as `keys.list` reports it and clients read it back. `keys` is
/// the canonical text, with the variables already substituted.
pub fn bindJson(a: std.mem.Allocator, b: *const Bind) !Value {
    var o: std.json.ObjectMap = .empty;
    try o.put(a, "map", .{ .string = b.map });
    try o.put(a, "keys", .{ .string = try b.seq.text(a) });
    switch (b.target) {
        .do => |d| {
            try o.put(a, "do", .{ .string = d.name });
            if (d.args) |v| try o.put(a, "args", v);
        },
        .exec => |argv| {
            var arr: std.json.Array = .init(a);
            for (argv) |x| try arr.append(.{ .string = x });
            try o.put(a, "exec", .{ .array = arr });
        },
        .unbind => try o.put(a, "unbind", .{ .bool = true }),
        .map, .send => try o.put(a, "do", .{ .string = (try actionText(a, b.target)).? }),
    }
    if (b.label) |l| try o.put(a, "label", .{ .string = l });
    if (b.short) |l| try o.put(a, "short", .{ .string = l });
    if (b.section) |l| try o.put(a, "section", .{ .string = l });
    try o.put(a, "source", .{ .string = @tagName(b.source) });
    if (b.owner) |s| try o.put(a, "owner", .{ .string = s });
    if (b.when.len > 0) {
        var when: std.json.Array = .init(a);
        for (b.when) |w| {
            var t: std.json.ObjectMap = .empty;
            try t.put(a, "key", .{ .string = w.key });
            try t.put(a, "value", .{ .string = w.value });
            try when.append(.{ .object = t });
        }
        try o.put(a, "when", .{ .array = when });
    }
    return .{ .object = o };
}
/// A bind record from JSON into `a`; null when it is not a valid bind.
/// `source` and `owner` in the record win over `opts`.
pub fn bindFromJson(a: std.mem.Allocator, v: Value, opts: ParseOptions) !?Bind {
    if (v != .object) return null;
    const o = v.object;
    var spec: BindSpec = .{
        .keys = str(o.get("keys")) orelse return null,
        .do = str(o.get("do")),
        .args = o.get("args"),
    };
    if (o.get("map")) |m| spec.map = if (m == .string) m.string else return null;
    inline for (.{ "label", "short", "section" }) |field| {
        if (o.get(field)) |l| @field(spec, field) = if (l == .string) l.string else return null;
    }
    if (o.get("unbind")) |u| spec.unbind = if (u == .bool) u.bool else return null;
    if (o.get("exec")) |e| {
        if (e != .array) return null;
        const argv = try a.alloc([]const u8, e.array.items.len);
        for (e.array.items, argv) |x, *dst| dst.* = if (x == .string) x.string else return null;
        spec.exec = argv;
    }
    if (o.get("when")) |w| spec.when = (try tagsFromJson(a, w)) orelse return null;
    var with = opts;
    if (o.get("source")) |s| with.source = std.meta.stringToEnum(
        Source,
        if (s == .string) s.string else return null,
    ) orelse return null;
    if (o.get("owner")) |s| with.owner = if (s == .string) s.string else return null;
    return switch (try parseBind(a, spec, with)) {
        .ok => |b| b,
        .failed => null,
    };
}

fn str(v: ?Value) ?[]const u8 {
    const x = v orelse return null;
    return if (x == .string) x.string else null;
}
/// `[{key, value}]` pairs (borrowed from `v`); null when malformed.
pub fn tagsFromJson(a: std.mem.Allocator, v: Value) !?[]Tag {
    if (v != .array) return null;
    const out = try a.alloc(Tag, v.array.items.len);
    for (v.array.items, out) |item, *dst| {
        if (item != .object) return null;
        dst.* = .{
            .key = str(item.object.get("key")) orelse return null,
            .value = str(item.object.get("value")) orelse return null,
        };
    }
    return out;
}

// ------------------------------------------------------------------ router

/// A map name held by value, so the router outlives the keymap it was fed.
const Name = struct {
    buf: [32]u8 = undefined,
    len: u8 = 0,
    fn set(self: *Name, text: []const u8) void {
        if (eq(u8, text, root) or text.len > self.buf.len) {
            self.len = 0;
            return;
        }
        @memcpy(self.buf[0..text.len], text);
        self.len = @intCast(text.len);
    }
    fn get(self: *const Name) []const u8 {
        return if (self.len == 0) root else self.buf[0..self.len];
    }
    fn isRoot(self: *const Name) bool {
        return self.len == 0;
    }
};

/// Per-screen key state: the active map and how it was entered, and the keys
/// of a pending sequence. It holds no allocation and no pointer into a
/// keymap: every call takes the current one.
///
/// A key in a pending sequence continues it in the map it started in;
/// `esc` cancels it (a bind of `escape` at that point runs instead), and
/// `backspace` takes back the last key. Otherwise a key is looked up in the
/// active map, then in `root` (not from a `pass` map). Unbound, it goes to the
/// pane, but in a `once` map it ends the map and is swallowed, and in a `stay`
/// map `esc` leaves the map.
pub const Router = struct {
    map: Name = .{},
    how: How = .stay,
    /// Where a `once` map goes back to.
    back: Name = .{},
    back_how: How = .stay,
    /// The map the pending keys are matched in.
    in: Name = .{},
    seq: Sequence = .{},
    deadline: i64 = no_deadline,

    /// `deadline` with nothing pending, or while `timeout_ms` is 0.
    pub const no_deadline = std.math.maxInt(i64);

    pub const Outcome = union(enum) {
        /// Send the key to the focused pane: unbound, or a `send` bind.
        pass,
        /// More keys follow.
        partial,
        /// A `do` or `exec` bind matched. It points into the keymap given.
        run: *const Bind,
        /// The active map changed: a `map` bind, `esc` out of a `stay` map,
        /// or a `once` map ended without a bind.
        map,
        /// The key was swallowed: an unbound key in a pending sequence or a
        /// `once` map, or `esc` or `backspace` ending a sequence. Holds what
        /// was typed, that key last.
        cancelled: Sequence,
    };

    pub fn feed(
        self: *Router,
        settings: Settings,
        km: *const Keymap,
        active: ?Active,
        ch: Chord,
        now: i64,
    ) Outcome {
        if (self.seq.len > 0) return self.feedPending(settings, km, active, ch, now);
        const one = [_]Chord{ch};
        const in_map = !self.map.isRoot();
        if (in_map) {
            const m = km.lookup(self.map.get(), &one, active);
            if (m != .none) return self.step(settings, self.map.get(), m, ch, now);
            if (self.how == .stay and ch.eql(esc_key)) {
                self.reset();
                return .map;
            }
        }
        if (!in_map or self.how != .pass) {
            const m = km.lookup(root, &one, active);
            if (m != .none) return self.step(settings, root, m, ch, now);
        }
        if (self.how == .once) {
            self.goBack();
            var typed: Sequence = .{};
            _ = typed.push(ch);
            return .{ .cancelled = typed };
        }
        return .pass;
    }
    fn step(
        self: *Router,
        settings: Settings,
        map: []const u8,
        m: Keymap.Match,
        ch: Chord,
        now: i64,
    ) Outcome {
        switch (m) {
            .exact => |b| return self.finish(settings, b, now),
            .partial => {
                var in: Name = .{};
                in.set(map);
                self.in = in;
                _ = self.seq.push(ch);
                self.deadline = deadlineAfter(settings, now);
                return .partial;
            },
            .none => unreachable,
        }
    }
    fn feedPending(
        self: *Router,
        settings: Settings,
        km: *const Keymap,
        active: ?Active,
        ch: Chord,
        now: i64,
    ) Outcome {
        if (ch.eql(esc_key)) return self.cancel(settings, km, active, ch, now);
        if (ch.eql(backspace_key)) {
            var typed = self.seq;
            _ = typed.push(ch);
            self.seq.len -= 1;
            if (self.seq.len == 0) {
                self.settle(settings, now);
                return .{ .cancelled = typed };
            }
            self.deadline = deadlineAfter(settings, now);
            return .partial;
        }
        if (!self.seq.push(ch)) return self.cancel(settings, km, active, ch, now);
        switch (km.lookup(self.in.get(), self.seq.slice(), active)) {
            .exact => |b| return self.finish(settings, b, now),
            .partial => {
                self.deadline = deadlineAfter(settings, now);
                return .partial;
            },
            .none => {
                self.seq.len -= 1;
                return self.cancel(settings, km, active, ch, now);
            },
        }
    }
    /// End the pending sequence on `ch`, which is not part of `seq` yet. A
    /// bound `escape` still runs.
    fn cancel(
        self: *Router,
        settings: Settings,
        km: *const Keymap,
        active: ?Active,
        ch: Chord,
        now: i64,
    ) Outcome {
        var typed = self.seq;
        const fits = typed.push(ch);
        if (fits and ch.eql(esc_key)) switch (km.lookup(self.in.get(), typed.slice(), active)) {
            .exact => |b| return self.finish(settings, b, now),
            else => {},
        };
        self.seq = .{};
        if (self.how == .once) self.goBack() else self.settle(settings, now);
        return .{ .cancelled = typed };
    }
    fn finish(self: *Router, settings: Settings, b: *const Bind, now: i64) Outcome {
        self.seq = .{};
        switch (b.target) {
            .map => |e| {
                self.enter(e.name, e.how);
                self.settle(settings, now);
                return .map;
            },
            .send => {
                if (self.how == .once) self.goBack();
                self.settle(settings, now);
                return .pass;
            },
            .do, .exec => {
                if (self.how == .once) self.goBack();
                self.settle(settings, now);
                return .{ .run = b };
            },
            .unbind => {
                self.settle(settings, now);
                return .pass;
            },
        }
    }
    fn deadlineAfter(settings: Settings, now: i64) i64 {
        return if (settings.timeout_ms == 0) no_deadline else now + settings.timeout_ms;
    }
    /// The deadline for the state now: a pending sequence or a `once` map waits.
    fn settle(self: *Router, settings: Settings, now: i64) void {
        self.deadline = if (self.seq.len > 0 or self.how == .once) deadlineAfter(settings, now) else no_deadline;
    }
    fn goBack(self: *Router) void {
        self.map = self.back;
        self.how = self.back_how;
        self.back = .{};
        self.back_how = .stay;
        self.seq = .{};
        self.deadline = no_deadline;
    }

    /// Enter `map`; `root` leaves every map. A `once` map remembers the map it
    /// was entered from. Clears a pending sequence. The deadline of a `once`
    /// map starts at the next `feed` or `settle`: call `tick` as usual.
    pub fn enter(self: *Router, map: []const u8, how: How) void {
        self.seq = .{};
        if (eq(u8, map, root)) return self.reset();
        if (how == .once) {
            if (self.how != .once) {
                self.back = self.map;
                self.back_how = self.how;
            }
        } else {
            self.back = .{};
            self.back_how = .stay;
        }
        self.map.set(map);
        self.how = how;
    }
    /// Back to `root`, nothing pending.
    pub fn reset(self: *Router) void {
        self.* = .{};
    }
    /// A pending sequence or a `once` map ends after `timeout_ms` without a
    /// key. True when it just ended.
    pub fn tick(self: *Router, now: i64) bool {
        if (self.deadline == no_deadline or now < self.deadline) return false;
        self.seq = .{};
        if (self.how == .once) self.goBack() else self.deadline = no_deadline;
        return true;
    }
    /// The focus moved: a pending sequence that no longer leads anywhere for
    /// the new pane's binds ends. Nothing runs. True when it just ended.
    pub fn refocus(self: *Router, km: *const Keymap, active: ?Active) bool {
        if (self.seq.len == 0 or km.lookup(self.in.get(), self.seq.slice(), active) == .partial) return false;
        self.seq = .{};
        if (self.how != .once) self.deadline = no_deadline;
        return true;
    }

    /// The chord to `feed` for a host key; the arguments are `fromKey`'s and
    /// the key's Kitty base-layout key. The pane still gets the key as it
    /// came.
    ///
    /// A Kitty host reports a shifted key as the key and Shift, with the
    /// character it types as the shifted key (`CSI 50:34;4u`, `alt+shift+2`
    /// typing `"` on a German layout). A bind spelled with `shift+` and the
    /// key matches it first, on any layout: `alt+shift+2` is the same keys
    /// everywhere, while the character Shift+2 types is not. Otherwise the
    /// character (`alt+"`) matches, as a legacy host, which sends only the
    /// character, gets it.
    ///
    /// On a non-Latin layout a Kitty host reports the layout's character with
    /// the Latin key as its base (`CSI 945::97;5u`), and binds are in Latin:
    /// fall back to the base, unless the character itself is bound here.
    ///
    /// A digit key that types a symbol without Shift (`&` on the 1 key of a
    /// French layout, `CSI 38::49;3u`) is its digit first: `alt+1` and
    /// `alt+shift+1` when bound, before the symbol's own bind.
    pub fn chordOf(
        self: *const Router,
        km: *const Keymap,
        active: ?Active,
        cp: u21,
        mods: Mods,
        shifted: ?u21,
        text: ?[]const u8,
        base_layout: ?u21,
    ) Chord {
        const exact = fromKey(cp, mods, shifted, text);
        const digit = digitKey(cp, base_layout);
        if (mods.shift or digit) {
            const keyed = fromKey(if (digit) base_layout.? else cp, mods, null, null);
            if (!keyed.eql(exact) and self.bound(km, active, keyed)) return keyed;
        }
        const base = base_layout orelse return exact;
        if (cp < 0x80 or cp >= named_base or base >= 0x80) return exact;
        if (self.bound(km, active, exact)) return exact;
        return fromKey(base, mods, null, null);
    }
    /// A symbol on a digit key, by its Kitty base-layout key.
    fn digitKey(cp: u21, base_layout: ?u21) bool {
        const base = base_layout orelse return false;
        if (base < '0' or base > '9' or cp >= 0x80) return false;
        return !std.ascii.isAlphanumeric(@intCast(cp));
    }
    fn bound(self: *const Router, km: *const Keymap, active: ?Active, ch: Chord) bool {
        if (self.seq.len > 0) {
            var typed = self.seq;
            return typed.push(ch) and km.lookup(self.in.get(), typed.slice(), active) != .none;
        }
        const one = [_]Chord{ch};
        if (!self.map.isRoot() and km.lookup(self.map.get(), &one, active) != .none) return true;
        return (self.map.isRoot() or self.how != .pass) and km.lookup(root, &one, active) != .none;
    }

    /// The active map's name (`root` when none).
    pub fn activeMap(self: *const Router) []const u8 {
        return self.map.get();
    }
    pub fn activeHow(self: *const Router) How {
        return self.how;
    }
    /// Keys are pending, or a `once` map waits for one: the popup's time.
    pub fn pending(self: *const Router) bool {
        return self.seq.len > 0 or self.how == .once;
    }
    /// When `tick` next ends something; null when nothing will.
    pub fn nextDeadline(self: *const Router) ?i64 {
        return if (self.deadline == no_deadline) null else self.deadline;
    }
    /// The map the next key is matched in first.
    fn level(self: *const Router) []const u8 {
        return if (self.seq.len > 0) self.in.get() else self.map.get();
    }
    /// What may follow: the binds of the pending level.
    pub fn next(
        self: *const Router,
        a: std.mem.Allocator,
        km: *const Keymap,
        active: ?Active,
    ) ![]Next {
        return km.next(a, self.level(), self.seq.slice(), active);
    }
    /// The popup header: the map (unless `root`), then one name per key typed.
    pub fn path(self: *const Router, a: std.mem.Allocator, km: *const Keymap) ![]const []const u8 {
        const map = self.level();
        const keys = try km.path(a, map, self.seq.slice());
        if (eq(u8, map, root)) return keys;
        const out = try a.alloc([]const u8, keys.len + 1);
        out[0] = try a.dupe(u8, map);
        @memcpy(out[1..], keys);
        return out;
    }
};

test {
    _ = @import("keys_tests.zig");
}
