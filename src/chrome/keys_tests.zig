//! Key syntax and variables, bind parsing, the resolver's precedence and
//! problems, the JSON form, and the router over maps.
const std = @import("std");
const keys = @import("keys.zig");
const Tags = @import("tags.zig").Tags;
const testing = std.testing;
const eq = std.mem.eql;
const parseChord = keys.parseChord;
const parseSequence = keys.parseSequence;

fn chord(text: []const u8) keys.Chord {
    return parseChord(text).?;
}
/// The client actions and verbs a product would know.
fn known(name: []const u8) bool {
    for ([_][]const u8{
        "focus-left",
        "focus-right",
        "zoom",
        "detach",
        "clear",
        "pane.popup",
        "pane.open",
        "pane.split",
        "pane.resize",
    }) |k| {
        if (eq(u8, k, name)) return true;
    }
    return false;
}
const settings: keys.Settings = .{ .leader = parseChord("ctrl+b").?, .timeout_ms = 2000 };

/// Binds parsed in an arena, then resolved.
const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    binds: std.ArrayList(keys.Bind) = .empty,
    levels: std.ArrayList(keys.Level) = .empty,
    km: keys.Keymap = .{},

    fn init() Fixture {
        return .{ .arena = .init(testing.allocator) };
    }
    fn deinit(self: *Fixture) void {
        self.arena.deinit();
    }
    fn add(self: *Fixture, source: keys.Source, specs: []const keys.BindSpec) !void {
        const a = self.arena.allocator();
        for (specs) |spec| {
            const b = switch (try keys.parseBind(a, spec, .{
                .vars = settings.vars(),
                .source = source,
                .known = known,
            })) {
                .ok => |b| b,
                .failed => |f| {
                    std.debug.print("bind {s}: {s} {s}\n", .{ spec.keys, f.param, f.reason });
                    return error.TestUnexpectedResult;
                },
            };
            try self.binds.append(a, b);
        }
    }
    fn level(self: *Fixture, spec: keys.LevelSpec) !void {
        const a = self.arena.allocator();
        try self.levels.append(a, (try keys.parseLevel(a, spec, settings.vars())).ok);
    }
    fn resolve(self: *Fixture) !void {
        self.km = try keys.Keymap.resolve(
            self.arena.allocator(),
            self.binds.items,
            self.levels.items,
        );
    }
    fn press(self: *Fixture, r: *keys.Router, text: []const u8, now: i64) keys.Router.Outcome {
        return r.feed(settings, &self.km, null, chord(text), now);
    }
};
fn ran(o: keys.Router.Outcome) []const u8 {
    return switch (o) {
        .run => |b| b.target.do.name,
        else => "",
    };
}

test "key syntax: chords, sequences, normalization" {
    try testing.expect(parseChord("ctrl+space").?.eql(.{ .cp = ' ', .mods = .{ .ctrl = true } }));
    try testing.expect(parseChord("ctrl+@").?.eql(parseChord("ctrl+space").?));
    try testing.expect(parseChord("alt+shift+left").?.eql(
        .{ .cp = keys.named_base + 2, .mods = .{ .alt = true, .shift = true } },
    ));
    try testing.expect(parseChord("%").?.eql(.{ .cp = '%' }));
    try testing.expect(parseChord("shift+o").?.eql(parseChord("O").?));
    try testing.expect(parseChord("ctrl++").?.eql(.{ .cp = '+', .mods = .{ .ctrl = true } }));
    try testing.expect(parseChord("+").?.eql(.{ .cp = '+' }));
    try testing.expect(parseChord("PageUp").?.eql(parseChord("page_up").?));
    try testing.expect(parseChord("Escape").?.eql(parseChord("esc").?));
    try testing.expect(parseChord("f12").?.eql(
        .{ .cp = @backingInt(@import("types").Input.NamedKey.f12) },
    ));
    try testing.expect(
        parseChord("") == null and parseChord("ctrl+") == null and
            parseChord("ctrl+ctrl+a") == null and parseChord("hyper+a") == null and
            parseChord("ab") == null,
    );
    const s = parseSequence("a  ctrl+b %").?;
    try testing.expectEqual(@as(u8, 3), s.len);
    try testing.expect(parseSequence("a b c d e") == null and parseSequence("  ") == null);
    const text = try s.text(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("a ctrl+b %", text);
    const canon = try keys.chordText(testing.allocator, parseChord("shift+alt+Left").?);
    defer testing.allocator.free(canon);
    try testing.expectEqualStrings("alt+shift+left", canon);
    // Legacy and Kitty input of one key compare equal.
    try testing.expect(
        keys.fromKey('@', .{ .ctrl = true }, null, null).eql(parseChord("ctrl+space").?),
    );
    try testing.expect(keys.fromKey('5', .{ .shift = true }, '%', "%").eql(parseChord("%").?));
    try testing.expect(keys.fromKey('o', .{ .shift = true }, null, null).eql(parseChord("O").?));
    try testing.expect(
        keys.fromKey(9, .{ .shift = true }, null, null).eql(parseChord("shift+tab").?),
    );
    // `Input.parse` names a control byte; these are keys of their own, and ESC
    // 0x08 is Alt+Backspace.
    try testing.expect(
        keys.fromKey(0x0d, .{ .alt = true }, null, null).eql(parseChord("alt+enter").?),
    );
    try testing.expect(
        keys.fromKey(0x09, .{ .alt = true }, null, null).eql(parseChord("alt+tab").?),
    );
    try testing.expect(
        keys.fromKey(0x08, .{ .alt = true }, null, null).eql(parseChord("alt+backspace").?),
    );
    try testing.expect(
        keys.fromKey(0x7f, .{ .alt = true }, null, null).eql(parseChord("alt+backspace").?),
    );
    try testing.expect(
        keys.fromKey(0x1b, .{ .alt = true }, null, null).eql(parseChord("alt+escape").?),
    );
    // The same chord comes out of Kitty's letter and the parser's.
    try testing.expect(
        keys.fromKey('a', .{ .ctrl = true, .alt = true }, null, null).eql(
            parseChord("ctrl+alt+a").?,
        ),
    );
    try testing.expect(
        keys.legacyDeliverable(parseChord("ctrl+alt+a").?) and
            keys.legacyDeliverable(parseChord("ctrl+\\").?),
    );
    for ([_][]const u8{
        "ctrl+h",
        "ctrl+i",
        "ctrl+m",
        "ctrl+[",
        "ctrl+?",
        "ctrl+alt+h",
        "ctrl+alt+i",
        "ctrl+alt+m",
        "ctrl+alt+[",
        "ctrl+alt+?",
    }) |k| {
        try testing.expect(!keys.legacyDeliverable(parseChord(k).?));
    }
    try testing.expect(
        keys.legacyDeliverable(parseChord("ctrl+space").?) and
            keys.legacyDeliverable(parseChord("ctrl+b").?) and
            keys.legacyDeliverable(parseChord("alt+x").?),
    );
    try testing.expect(
        !keys.legacyDeliverable(parseChord("ctrl+shift+a").?) and
            !keys.legacyDeliverable(parseChord("super+a").?) and
            !keys.legacyDeliverable(parseChord("ctrl+1").?),
    );
    try testing.expectEqual(@as(?u8, 0), keys.legacyByte(parseChord("ctrl+space").?));
    try testing.expectEqual(@as(?u8, 2), keys.legacyByte(parseChord("ctrl+b").?));
}

test "variables: mod and leader substitute in key text" {
    const v = settings.vars();
    try testing.expect(keys.parseChordIn("mod+h", v).?.eql(chord("alt+h")));
    try testing.expect(keys.parseChordIn("mod+shift+h", v).?.eql(chord("alt+H")));
    try testing.expect(
        keys.parseChordIn("ctrl+mod+x", .{ .mod = keys.parseMods("super").? }).?.eql(chord("ctrl+super+x")),
    );
    try testing.expect(keys.parseChordIn("leader", v).?.eql(chord("ctrl+b")));
    const s = keys.parseSequenceIn("leader mod+w n", v).?;
    try testing.expectEqual(@as(u8, 3), s.len);
    try testing.expect(
        s.keys[0].eql(chord("ctrl+b")) and s.keys[1].eql(chord("alt+w")) and
            s.keys[2].eql(chord("n")),
    );
    // A modifier twice, an unset variable, or a variable without the API that
    // takes them, is not a key.
    try testing.expect(keys.parseChordIn("mod+alt+h", v) == null);
    try testing.expect(keys.parseChordIn("leader", .{ .mod = v.mod }) == null);
    try testing.expect(parseChord("mod+h") == null and parseChord("leader") == null);
    try testing.expect(
        keys.parseMods("ctrl+alt").?.ctrl and keys.parseMods("hyper") == null and
            keys.parseMods("alt+alt") == null,
    );
}

test "binds: one target, known actions, map entry, whole-element placeholders" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const o: keys.ParseOptions = .{ .vars = settings.vars(), .known = known };
    const resize = (try keys.parseBind(a, .{ .keys = "mod+r", .do = "map resize" }, o)).ok;
    try testing.expectEqualStrings("resize", resize.target.map.name);
    try testing.expectEqual(keys.How.stay, resize.target.map.how);
    try testing.expectEqual(
        keys.How.once,
        (try keys.parseBind(a, .{ .keys = "leader", .do = "map main once" }, o)).ok.target.map.how,
    );
    try testing.expect(
        (try keys.parseBind(a, .{ .keys = "x", .do = "send" }, o)).ok.target == .send,
    );
    try testing.expect(
        (try keys.parseBind(a, .{ .keys = "x", .unbind = true }, o)).ok.target == .unbind,
    );
    const verb = (try keys.parseBind(a, .{ .keys = "mod+g", .do = "pane.popup" }, o)).ok;
    try testing.expect(verb.target.do.isVerb());
    try testing.expect(
        !(try keys.parseBind(a, .{ .keys = "mod+h", .do = "focus-left" }, o)).ok.target.do.isVerb(),
    );
    const Case = struct { spec: keys.BindSpec, param: []const u8, reason: []const u8 };
    const ticket_args = try std.json.parseFromSliceLeaky(
        std.json.Value,
        a,
        "{\"ticket\":\"x{ticket}\"}",
        .{},
    );
    const list_args = try std.json.parseFromSliceLeaky(std.json.Value, a, "[1]", .{});
    const spliced_optional = try std.json.parseFromSliceLeaky(
        std.json.Value,
        a,
        "{\"argv\":[\"app\",\"in {pane?}\"]}",
        .{},
    );
    for ([_]Case{
        .{ .spec = .{ .keys = "x" }, .param = "do", .reason = "target" },
        .{
            .spec = .{ .keys = "x", .do = "zoom", .exec = &.{"a"} },
            .param = "do",
            .reason = "target",
        },
        .{ .spec = .{ .keys = "x", .do = "nope" }, .param = "do", .reason = "action" },
        .{ .spec = .{ .keys = "x", .do = "map Bad" }, .param = "do", .reason = "action" },
        .{ .spec = .{ .keys = "x", .do = "map r sometimes" }, .param = "do", .reason = "action" },
        .{
            .spec = .{ .keys = "x", .do = "pane.popup", .args = ticket_args },
            .param = "args",
            .reason = "args",
        },
        .{
            .spec = .{ .keys = "x", .do = "pane.popup", .args = list_args },
            .param = "args",
            .reason = "args",
        },
        .{
            .spec = .{ .keys = "x", .do = "send", .args = list_args },
            .param = "args",
            .reason = "args",
        },
        .{
            .spec = .{ .keys = "x", .exec = &.{ "app", "x{pane}" } },
            .param = "exec.1",
            .reason = "placeholder",
        },
        .{ .spec = .{ .keys = "x", .exec = &.{"{pane}"} }, .param = "exec.0", .reason = "exec" },
        .{ .spec = .{ .keys = "x", .exec = &.{"{pane?}"} }, .param = "exec.0", .reason = "exec" },
        .{
            .spec = .{ .keys = "x", .exec = &.{ "app", "x{pane?}" } },
            .param = "exec.1",
            .reason = "placeholder",
        },
        .{
            .spec = .{ .keys = "x", .exec = &.{ "app", "-n={pane?}" } },
            .param = "exec.1",
            .reason = "placeholder",
        },
        .{
            .spec = .{ .keys = "x", .exec = &.{ "app", "--a=b={workspace?}" } },
            .param = "exec.1",
            .reason = "placeholder",
        },
        .{
            .spec = .{ .keys = "x", .exec = &.{ "app", "{session?}x" } },
            .param = "exec.1",
            .reason = "placeholder",
        },
        .{
            .spec = .{ .keys = "x", .do = "pane.popup", .args = spliced_optional },
            .param = "args",
            .reason = "args",
        },
        .{ .spec = .{ .keys = "esc x", .do = "zoom" }, .param = "keys", .reason = "reserved" },
        .{
            .spec = .{ .keys = "x backspace", .do = "zoom" },
            .param = "keys",
            .reason = "reserved",
        },
        .{ .spec = .{ .keys = "mod+alt+x", .do = "zoom" }, .param = "keys", .reason = "key" },
        .{ .spec = .{ .map = "Nope", .keys = "x", .do = "zoom" }, .param = "map", .reason = "map" },
        .{
            .spec = .{ .keys = "x", .do = "zoom", .label = "" },
            .param = "label",
            .reason = "label",
        },
    }) |c| {
        const f = (try keys.parseBind(a, c.spec, o)).failed;
        try testing.expectEqualStrings(c.param, f.param);
        try testing.expectEqualStrings(c.reason, f.reason);
    }
    // `{ticket}` and `{pane}` as whole elements are fine.
    const exec = (try keys.parseBind(a, .{ .keys = "x", .exec = &.{ "app", "{pane}", "{ticket}" } }, o)).ok;
    try testing.expect(exec.target.needsTicket());
    // Optional ones as whole elements, or `--flag={x?}`, are fine too.
    _ = (try keys.parseBind(a, .{
        .keys = "x",
        .exec = &.{ "app", "{pane?}", "--near={pane?}", "--workspace={workspace?}" },
    }, o)).ok;
    const opt_args = try std.json.parseFromSliceLeaky(
        std.json.Value,
        a,
        "{\"pane\":\"{pane?}\",\"argv\":[\"app\",\"--near={pane?}\"]}",
        .{},
    );
    _ = (try keys.parseBind(a, .{ .keys = "x", .do = "pane.popup", .args = opt_args }, o)).ok;
}

test "precedence: config beats registered beats built-in per key, in every map" {
    var f = Fixture.init();
    defer f.deinit();
    try f.add(.builtin, &.{
        .{ .keys = "mod+h", .do = "focus-left" },
        .{ .keys = "mod+l", .do = "focus-right" },
        .{ .keys = "mod+z", .do = "zoom" },
        .{ .map = "resize", .keys = "h", .do = "pane.resize" },
    });
    try f.add(.registered, &.{
        .{ .keys = "mod+h", .do = "detach" },
        .{ .keys = "mod+z", .do = "pane.popup" },
        .{ .map = "resize", .keys = "h", .do = "zoom" },
    });
    try f.add(.config, &.{
        .{ .keys = "mod+h", .do = "clear" },
        .{ .keys = "mod+l", .unbind = true },
        .{ .map = "resize", .keys = "h", .do = "detach" },
        // A new root bind leaves the built-ins alone.
        .{ .keys = "mod+g", .do = "pane.open" },
    });
    try f.resolve();
    const k = &f.km;
    try testing.expectEqualStrings(
        "clear",
        k.lookup(keys.root, &.{chord("alt+h")}, null).exact.target.do.name,
    );
    try testing.expectEqualStrings(
        "pane.popup",
        k.lookup(keys.root, &.{chord("alt+z")}, null).exact.target.do.name,
    );
    try testing.expect(k.lookup(keys.root, &.{chord("alt+l")}, null) == .none);
    try testing.expectEqualStrings(
        "detach",
        k.lookup("resize", &.{chord("h")}, null).exact.target.do.name,
    );
    try testing.expectEqualStrings(
        "pane.open",
        k.lookup(keys.root, &.{chord("alt+g")}, null).exact.target.do.name,
    );
    // Every bind dropped is listed as an override, with what beat it.
    try testing.expectEqual(@as(usize, 6), k.problems.len);
    for (k.problems) |p| {
        try testing.expectEqual(keys.Problem.Kind.override, p.kind);
        try testing.expect(@backingInt(p.by.source) > @backingInt(p.bind.source));
        try testing.expect(p.by.seq.overlaps(&p.bind.seq));
    }
}

test "overlapping sequences in one source are reported; the first one is kept" {
    var f = Fixture.init();
    defer f.deinit();
    try f.add(.config, &.{
        .{ .keys = "g", .do = "zoom" },
        .{ .keys = "g g", .do = "detach" },
        .{ .keys = "x", .do = "zoom" },
        .{ .keys = "x", .do = "clear" },
        // Another map, or tags that never match one pane together, do not overlap.
        .{ .map = "other", .keys = "g g", .do = "detach" },
    });
    try f.add(.registered, &.{
        .{ .keys = "t", .do = "zoom", .when = &.{.{ .key = "app", .value = "a" }} },
        .{ .keys = "t t", .do = "zoom", .when = &.{.{ .key = "app", .value = "b" }} },
    });
    try f.resolve();
    try testing.expectEqual(@as(usize, 2), f.km.problems.len);
    for (f.km.problems) |p| try testing.expectEqual(keys.Problem.Kind.overlap, p.kind);
    try testing.expectEqualStrings("g g", f.km.problems[0].bind.keys);
    try testing.expectEqualStrings("g", f.km.problems[0].by.keys);
    try testing.expectEqualStrings("clear", f.km.problems[1].bind.target.do.name);
    try testing.expectEqualStrings(
        "zoom",
        f.km.lookup(keys.root, &.{chord("g")}, null).exact.target.do.name,
    );
}

test "the same key resolves identically one-shot and stay" {
    var f = Fixture.init();
    defer f.deinit();
    try f.add(.builtin, &keys.leader_binds);
    try f.add(.config, &.{
        .{ .keys = "mod+m", .do = "map main" },
        .{ .map = keys.main, .keys = "z", .do = "zoom" },
        .{ .map = keys.main, .keys = "w n", .do = "pane.open" },
        .{ .keys = "mod+h", .do = "focus-left" },
    });
    try f.resolve();
    var once: keys.Router = .{};
    var stay: keys.Router = .{};
    try testing.expect(f.press(&once, "ctrl+b", 0) == .map);
    try testing.expectEqualStrings(keys.main, once.activeMap());
    try testing.expect(f.press(&stay, "alt+m", 0) == .map);
    try testing.expectEqualStrings(keys.main, stay.activeMap());
    for ([_][]const []const u8{ &.{"z"}, &.{ "w", "n" }, &.{"alt+h"} }) |typed| {
        if (eq(u8, once.activeMap(), keys.root)) _ = f.press(&once, "ctrl+b", 0);
        var a: keys.Router.Outcome = undefined;
        var b: keys.Router.Outcome = undefined;
        for (typed) |t| {
            a = f.press(&once, t, 0);
            b = f.press(&stay, t, 0);
        }
        try testing.expect(a == .run and b == .run);
        try testing.expectEqual(a.run, b.run);
        // One-shot goes back to root after the bind; stay stays.
        try testing.expectEqualStrings(keys.root, once.activeMap());
        try testing.expectEqualStrings(keys.main, stay.activeMap());
    }
    // The leader twice sends it to the pane; an unbound key after it is
    // swallowed and ends the map.
    _ = f.press(&once, "ctrl+b", 0);
    try testing.expect(f.press(&once, "ctrl+b", 0) == .pass);
    try testing.expectEqualStrings(keys.root, once.activeMap());
    _ = f.press(&once, "ctrl+b", 0);
    try testing.expect(f.press(&once, "q", 0).cancelled.keys[0].eql(chord("q")));
    try testing.expectEqualStrings(keys.root, once.activeMap());
    // In stay, an unbound key goes to the pane and esc leaves.
    try testing.expect(f.press(&stay, "q", 0) == .pass);
    try testing.expect(f.press(&stay, "esc", 0) == .map);
    try testing.expectEqualStrings(keys.root, stay.activeMap());
}

test "root: bound keys run, every other key reaches the pane" {
    var f = Fixture.init();
    defer f.deinit();
    try f.add(.builtin, &.{
        .{ .keys = "mod+h", .do = "focus-left" },
        .{ .keys = "mod+w n", .do = "pane.open" },
        .{ .keys = "mod+r", .do = "map resize" },
        .{ .map = "resize", .keys = "h", .do = "pane.resize" },
        .{ .map = "resize", .keys = "escape", .do = "clear" },
        .{ .keys = "ctrl+alt+l", .do = "map locked pass" },
        .{ .map = "locked", .keys = "ctrl+alt+l", .do = "map root" },
    });
    try f.resolve();
    var r: keys.Router = .{};
    for ([_][]const u8{ "ctrl+c", "shift+tab", "escape", "a", "h", "alt+enter" }) |k| {
        try testing.expect(f.press(&r, k, 0) == .pass);
    }
    try testing.expectEqualStrings("focus-left", ran(f.press(&r, "alt+h", 0)));
    // A sequence: partial, then the bind; esc and an unbound key cancel.
    try testing.expect(f.press(&r, "alt+w", 0) == .partial);
    try testing.expect(r.pending());
    try testing.expectEqualStrings("pane.open", ran(f.press(&r, "n", 0)));
    _ = f.press(&r, "alt+w", 0);
    try testing.expect(f.press(&r, "esc", 0) == .cancelled);
    _ = f.press(&r, "alt+w", 0);
    try testing.expectEqual(@as(u8, 2), f.press(&r, "q", 0).cancelled.len);
    // Backspace takes back a key; at the first it ends the sequence.
    _ = f.press(&r, "alt+w", 0);
    try testing.expect(f.press(&r, "backspace", 0) == .cancelled);
    try testing.expect(!r.pending());
    // A pending sequence times out.
    _ = f.press(&r, "alt+w", 100);
    try testing.expectEqual(@as(?i64, 2100), r.nextDeadline());
    try testing.expect(!r.tick(2099));
    try testing.expect(r.tick(2100));
    try testing.expect(f.press(&r, "n", 2200) == .pass);
    // A stay map falls through to root; a bound escape runs instead of leaving.
    _ = f.press(&r, "alt+r", 0);
    try testing.expectEqualStrings("pane.resize", ran(f.press(&r, "h", 0)));
    try testing.expectEqualStrings("focus-left", ran(f.press(&r, "alt+h", 0)));
    try testing.expectEqualStrings("clear", ran(f.press(&r, "esc", 0)));
    try testing.expectEqualStrings("resize", r.activeMap());
    try testing.expect(r.nextDeadline() == null);
    r.reset();
    // Pass (lock): only the map's own binds; root and esc go to the pane.
    try testing.expect(f.press(&r, "ctrl+alt+l", 0) == .map);
    for ([_][]const u8{ "alt+h", "esc", "alt+r" }) |k| try testing.expect(
        f.press(&r, k, 0) == .pass,
    );
    try testing.expect(f.press(&r, "ctrl+alt+l", 0) == .map);
    try testing.expectEqualStrings(keys.root, r.activeMap());
}

test "a once map times out back to where it was entered" {
    var f = Fixture.init();
    defer f.deinit();
    try f.add(.builtin, &keys.leader_binds);
    try f.add(.builtin, &.{
        .{ .keys = "mod+r", .do = "map resize" },
        .{ .map = keys.main, .keys = "z", .do = "zoom" },
    });
    try f.resolve();
    var r: keys.Router = .{};
    _ = f.press(&r, "alt+r", 0);
    _ = f.press(&r, "ctrl+b", 10);
    try testing.expectEqualStrings(keys.main, r.activeMap());
    try testing.expect(r.pending());
    try testing.expect(r.tick(2010));
    try testing.expectEqualStrings("resize", r.activeMap());
    _ = f.press(&r, "ctrl+b", 3000);
    try testing.expectEqualStrings("zoom", ran(f.press(&r, "z", 3001)));
    try testing.expectEqualStrings("resize", r.activeMap());
}

test "tag-scoped binds are active only on matching panes; refocus ends a dead sequence" {
    var f = Fixture.init();
    defer f.deinit();
    try f.add(.registered, &.{
        .{ .keys = "mod+a s", .do = "pane.popup", .when = &.{.{ .key = "app", .value = "agent" }} },
        .{ .keys = "mod+a", .do = "zoom", .when = &.{.{ .key = "app", .value = "shell" }} },
    });
    try f.resolve();
    try testing.expectEqual(@as(usize, 0), f.km.problems.len);
    var agent: Tags = .{};
    defer agent.deinit(testing.allocator);
    try agent.put(testing.allocator, "app", "agent");
    var shell: Tags = .{};
    defer shell.deinit(testing.allocator);
    try shell.put(testing.allocator, "app", "shell");
    var r: keys.Router = .{};
    try testing.expect(r.feed(settings, &f.km, .matching(&agent), chord("alt+a"), 0) == .partial);
    try testing.expect(!r.refocus(&f.km, .matching(&agent)));
    try testing.expect(r.refocus(&f.km, .matching(&shell)));
    try testing.expect(!r.pending());
    try testing.expectEqualStrings(
        "zoom",
        ran(r.feed(settings, &f.km, .matching(&shell), chord("alt+a"), 0)),
    );
}

test "chordOf falls back to the Latin base key on a non-Latin layout" {
    var f = Fixture.init();
    defer f.deinit();
    try f.add(.builtin, &.{
        .{ .keys = "mod+d", .do = "detach" },
        .{ .keys = "mod+δ", .do = "zoom" },
    });
    try f.resolve();
    const alpha = 945; // Greek alpha, on the Latin `a` key.
    const delta = 948; // Greek delta, on the Latin `d` key.
    const alt: keys.Mods = .{ .alt = true };
    var r: keys.Router = .{};
    // A bound character keeps itself; an unbound one falls back to its base.
    try testing.expect(
        r.chordOf(&f.km, null, delta, alt, null, null, 'd').eql(.{ .cp = delta, .mods = alt }),
    );
    try testing.expect(r.chordOf(&f.km, null, alpha, alt, null, null, 'a').eql(chord("alt+a")));
    // Without a base key, a non-ASCII base, or a key already in ASCII: as it is.
    try testing.expect(
        r.chordOf(&f.km, null, alpha, alt, null, null, null).eql(.{ .cp = alpha, .mods = alt }),
    );
    try testing.expect(
        r.chordOf(&f.km, null, alpha, alt, null, null, 0x3b1).eql(.{ .cp = alpha, .mods = alt }),
    );
    try testing.expect(r.chordOf(&f.km, null, 'b', alt, null, null, 'a').eql(chord("alt+b")));
    // Shift goes with the base key: `D` from the Greek layout's capital.
    try testing.expect(
        r.chordOf(&f.km, null, delta, .{ .shift = true }, 916, null, 'd').eql(chord("D")),
    );
}

test "chordOf matches a shifted key by its shift+ spelling first" {
    var f = Fixture.init();
    defer f.deinit();
    try f.add(.builtin, &.{
        .{ .keys = "alt+shift+2", .do = "zoom" },
        .{ .keys = "alt+shift+8", .do = "detach" },
        .{ .keys = "alt+(", .do = "focus-left" },
        .{ .keys = "alt+?", .do = "clear" },
    });
    try f.resolve();
    const alt_shift: keys.Mods = .{ .alt = true, .shift = true };
    var r: keys.Router = .{};
    // German layout: Shift+2 types `"`, Shift+8 types `(`.
    try testing.expect(
        r.chordOf(&f.km, null, '2', alt_shift, '"', null, null).eql(chord("alt+shift+2")),
    );
    try testing.expect(
        r.chordOf(&f.km, null, '8', alt_shift, '(', null, null).eql(chord("alt+shift+8")),
    );
    // Nothing bound as shift+key: the character, as a legacy host gets it.
    try testing.expect(r.chordOf(&f.km, null, '/', alt_shift, '?', null, null).eql(chord("alt+?")));
    try testing.expect(r.chordOf(&f.km, null, '9', alt_shift, '(', null, null).eql(chord("alt+(")));
    // A host that sends no shifted key already gives the shift+ spelling.
    try testing.expect(
        r.chordOf(&f.km, null, '2', alt_shift, null, null, null).eql(chord("alt+shift+2")),
    );
    // Letters are capitals either way.
    try testing.expect(r.chordOf(&f.km, null, 'h', alt_shift, 'H', null, null).eql(chord("alt+H")));
}

test "chordOf takes a digit key's digit before the symbol it types" {
    var f = Fixture.init();
    defer f.deinit();
    try f.add(.builtin, &.{
        .{ .keys = "alt+1", .do = "zoom" },
        .{ .keys = "alt+shift+1", .do = "detach" },
        .{ .keys = "alt+&", .do = "clear" },
        .{ .keys = "alt+(", .do = "focus-left" },
    });
    try f.resolve();
    const alt: keys.Mods = .{ .alt = true };
    const alt_shift: keys.Mods = .{ .alt = true, .shift = true };
    var r: keys.Router = .{};
    // French layout: the 1 key types `&`, Shift+1 types `1`; the 5 key types `(`.
    const Case = struct { cp: u21, mods: keys.Mods, shifted: ?u21, base: ?u21, want: []const u8 };
    const cases = [_]Case{
        .{ .cp = '&', .mods = alt, .shifted = null, .base = '1', .want = "alt+1" },
        .{ .cp = '&', .mods = alt_shift, .shifted = '1', .base = '1', .want = "alt+shift+1" },
        // The digit unbound: the symbol's own bind.
        .{ .cp = '(', .mods = alt, .shifted = null, .base = '5', .want = "alt+(" },
        // No base key (a legacy host): the symbol.
        .{ .cp = '&', .mods = alt, .shifted = null, .base = null, .want = "alt+&" },
    };
    for (cases) |c| try testing.expect(
        r.chordOf(&f.km, null, c.cp, c.mods, c.shifted, null, c.base).eql(chord(c.want)),
    );
}

test "placeholders are whole argv elements and whole JSON strings" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p: keys.Placeholders = .{ .pane = "p4", .session = "s0", .ticket = "tk1" };
    const argv = try p.argv(a, &.{
        "app",
        "approve",
        "--pane",
        "{pane}",
        "x{pane}",
        "{session}",
        "{workspace}",
    });
    try testing.expectEqualStrings("p4", argv[3]);
    try testing.expectEqualStrings("x{pane}", argv[4]);
    try testing.expectEqualStrings("s0", argv[5]);
    try testing.expectEqualStrings("", argv[6]);
    const in = try std.json.parseFromSliceLeaky(
        std.json.Value,
        a,
        "{\"ticket\":\"{ticket}\",\"argv\":[\"app\",\"{pane}\"],\"note\":\"in {pane}\"}",
        .{},
    );
    const v = try p.args(a, in);
    try testing.expectEqualStrings("tk1", v.object.get("ticket").?.string);
    try testing.expectEqualStrings("p4", v.object.get("argv").?.array.items[1].string);
    try testing.expectEqualStrings("in {pane}", v.object.get("note").?.string);
    try testing.expectEqualStrings("{ticket}", in.object.get("ticket").?.string);
    try testing.expect(keys.Placeholders.needsTicket(&.{ "app", "{ticket}" }));
    try testing.expect(!keys.Placeholders.needsTicket(&.{"app"}));
    try testing.expect(
        keys.spliced("x{ticket}") and !keys.spliced("{ticket}") and !keys.spliced("pane"),
    );
    try testing.expect(
        keys.isTicket(keys.placeholder("{ticket}").?) and
            !keys.isTicket(keys.placeholder("{pane}").?),
    );
    try testing.expect(
        keys.placeholder("{screen_ticket}") == null and keys.placeholder("{popup_ticket}") == null,
    );
    // Optional forms: exactly `{x?}` or `--flag={x?}`.
    try testing.expectEqual(@as(usize, 1), keys.optional("{workspace?}").?.which);
    try testing.expectEqualStrings("--near=", keys.optional("--near={pane?}").?.flag);
    try testing.expect(
        keys.optional("x{pane?}") == null and keys.optional("-n={pane?}") == null and
            keys.optional("--a=b={pane?}") == null,
    );
    try testing.expect(keys.optional("{pane}") == null and keys.optional("{ticket?}") == null);
    try testing.expect(
        !keys.spliced("--near={pane?}") and keys.spliced("x{pane?}") and
            keys.spliced("--a=b={pane?}"),
    );
}

test "JSON round trip of binds, and levels name the keys typed" {
    var f = Fixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const args = try std.json.parseFromSliceLeaky(
        std.json.Value,
        a,
        "{\"argv\":[\"gitui\"],\"ticket\":\"{ticket}\"}",
        .{},
    );
    try f.add(.registered, &.{
        .{
            .keys = "mod+w n",
            .do = "pane.popup",
            .args = args,
            .label = "new",
            .section = "panes",
            .when = &.{.{ .key = "app", .value = "x" }},
        },
        .{ .keys = "mod+w e", .exec = &.{ "lazygit", "{pane}" }, .short = "lg" },
        .{ .keys = "mod+r", .do = "map resize pass" },
        .{ .map = "resize", .keys = "x", .do = "send" },
    });
    try f.level(.{ .keys = "mod+w", .label = "workspace" });
    try f.resolve();
    for (f.binds.items) |*b| {
        const back = (try keys.bindFromJson(a, try keys.bindJson(a, b), .{})).?;
        try testing.expect(back.target.eql(b.target));
        try testing.expect(back.seq.overlaps(&b.seq) and back.seq.len == b.seq.len);
        try testing.expectEqualStrings(b.map, back.map);
        try testing.expectEqual(keys.Source.registered, back.source);
        try testing.expectEqual(b.when.len, back.when.len);
        if (b.label) |l| try testing.expectEqualStrings(l, back.label.?);
    }
    try testing.expect(try keys.bindFromJson(a, .{ .string = "x" }, .{}) == null);
    // The popup rows and header after `mod+w`.
    var r: keys.Router = .{};
    _ = f.press(&r, "alt+w", 0);
    const rows = try r.next(a, &f.km, null);
    try testing.expectEqual(@as(usize, 2), rows.len);
    try testing.expectEqualStrings("new", rows[0].label);
    const path = try r.path(a, &f.km);
    try testing.expectEqualStrings("workspace", path[0]);
    r.reset();
    const top = try r.next(a, &f.km, null);
    try testing.expect(top[0].more);
    try testing.expectEqualStrings("workspace", top[0].label);
}

test "bindFromJson: a malformed record is null, never a partial bind" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const records = [_][]const u8{
        "{\"do\":\"zoom\"}", // no keys
        "{\"keys\":1,\"do\":\"zoom\"}",
        "{\"keys\":\"a\"}", // no target
        "{\"keys\":\"a\",\"do\":1}",
        "{\"keys\":\"a\",\"do\":\"zoom\",\"exec\":[\"ls\"]}", // two targets
        "{\"keys\":\"a\",\"do\":\"zoom\",\"map\":1}",
        "{\"keys\":\"a\",\"do\":\"zoom\",\"label\":1}",
        "{\"keys\":\"a\",\"do\":\"zoom\",\"short\":[]}",
        "{\"keys\":\"a\",\"do\":\"zoom\",\"section\":null}",
        "{\"keys\":\"a\",\"unbind\":\"yes\"}",
        "{\"keys\":\"a\",\"exec\":\"ls\"}",
        "{\"keys\":\"a\",\"exec\":[\"ls\",1]}",
        "{\"keys\":\"a\",\"do\":\"zoom\",\"when\":\"app=x\"}",
        "{\"keys\":\"a\",\"do\":\"zoom\",\"when\":[{\"key\":\"app\"}]}",
        "{\"keys\":\"a\",\"do\":\"zoom\",\"when\":[\"app\"]}",
        "{\"keys\":\"a\",\"do\":\"zoom\",\"source\":\"plugin\"}",
        "{\"keys\":\"a\",\"do\":\"zoom\",\"source\":1}",
        "{\"keys\":\"a\",\"do\":\"zoom\",\"owner\":1}",
        "[\"a\",\"zoom\"]",
    };
    for (records) |text| {
        errdefer std.debug.print("record {s}\n", .{text});
        const v = try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
        try testing.expect(try keys.bindFromJson(a, v, .{}) == null);
    }
    const ok = try std.json.parseFromSliceLeaky(
        std.json.Value,
        a,
        "{\"keys\":\"a\",\"do\":\"zoom\",\"source\":\"config\",\"owner\":\"me\"}",
        .{},
    );
    const b = (try keys.bindFromJson(a, ok, .{})).?;
    try testing.expectEqual(keys.Source.config, b.source);
    try testing.expectEqualStrings("me", b.owner.?);
}

test "router edges: four-key sequences, no timeout, map names past 32 bytes" {
    var f = Fixture.init();
    defer f.deinit();
    try f.add(.builtin, &keys.leader_binds);
    try f.add(.builtin, &.{
        .{ .keys = "a b c d", .do = "zoom" },
        .{ .keys = "a b c escape", .do = "clear" },
    });
    try f.resolve();
    // After `a b c`, the fourth key.
    const Case = struct {
        key: []const u8,
        want: std.meta.Tag(keys.Router.Outcome),
        ran: []const u8 = "",
    };
    for ([_]Case{
        .{ .key = "d", .want = .run, .ran = "zoom" },
        .{ .key = "esc", .want = .run, .ran = "clear" },
        // A wrong key fills the sequence and is swallowed with it.
        .{ .key = "x", .want = .cancelled },
    }) |case| {
        errdefer std.debug.print("a b c {s}\n", .{case.key});
        var r: keys.Router = .{};
        for ([_][]const u8{ "a", "b", "c" }) |k| try testing.expect(f.press(&r, k, 0) == .partial);
        const got = f.press(&r, case.key, 0);
        try testing.expectEqual(case.want, std.meta.activeTag(got));
        switch (got) {
            .run => try testing.expectEqualStrings(case.ran, ran(got)),
            .cancelled => |typed| try testing.expectEqual(keys.max_sequence, typed.len),
            else => {},
        }
        try testing.expect(!r.pending());
    }
    // With timeout_ms 0, a pending sequence and a once map wait forever.
    const forever: keys.Settings = .{ .leader = settings.leader, .timeout_ms = 0 };
    var r: keys.Router = .{};
    try testing.expect(r.feed(forever, &f.km, null, chord("a"), 100) == .partial);
    try testing.expect(r.nextDeadline() == null and !r.tick(std.math.maxInt(i64) - 1));
    try testing.expect(r.pending());
    r.reset();
    try testing.expect(r.feed(forever, &f.km, null, chord("ctrl+b"), 100) == .map);
    try testing.expectEqualStrings(keys.main, r.activeMap());
    try testing.expect(r.nextDeadline() == null and !r.tick(std.math.maxInt(i64) - 1));
    // A name is held up to 32 bytes, as `validName` allows; a longer one
    // given to `enter` leaves every map.
    const longest: [32]u8 = @splat('m');
    r.enter(&longest, .stay);
    try testing.expectEqualStrings(&longest, r.activeMap());
    r.enter(&longest ++ "m", .stay);
    try testing.expectEqualStrings(keys.root, r.activeMap());
}
