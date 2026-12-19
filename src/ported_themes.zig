//! Built-in themes ported from other projects: every official flavour of
//! Catppuccin, Tokyo Night and Rosé Pine, and gruvbox at medium contrast.
//! Each family's palette is written under the project's own colour names
//! and mapped to our roles and hues once, by that project's own usage guide
//! where it has one. `ansi` is the project's own terminal palette. The
//! accent is the family's signature colour. The ANSI fallbacks come from
//! `trve` and `bone` (`theme.ported`). The brand themes are in `theme.zig`.
const theme = @import("theme.zig");
const Theme = theme.Theme;
const Kind = theme.Kind;

/// The ported built-ins, grouped by family, in the order `theme.builtins`
/// lists them.
pub const all = [_]*const Theme{
    &catppuccin_mocha,
    &catppuccin_macchiato,
    &catppuccin_frappe,
    &catppuccin_latte,
    &tokyonight_night,
    &tokyonight_storm,
    &tokyonight_moon,
    &tokyonight_day,
    &gruvbox_dark,
    &gruvbox_light,
    &rose_pine,
    &rose_pine_moon,
    &rose_pine_dawn,
};

// ------------------------------------------------------------ Catppuccin
//
// Catppuccin, https://github.com/catppuccin/catppuccin
// MIT License, Copyright (c) 2021 Catppuccin
// Palette: github.com/catppuccin/palette (palette.json). ANSI:
// github.com/catppuccin/kitty (themes/<flavour>.conf).
// Roles follow its style guide: base inside frames, crust in the gaps and
// margins outside them, mantle for raised panes and bars, surfaces for
// selection and borders, overlays for subtle text, base on accents,
// rosewater cursor. Accent: mauve.

fn catppuccin(
    comptime name: []const u8,
    comptime kind: Kind,
    comptime c: anytype,
    comptime ansi: [16][]const u8,
) Theme {
    return theme.ported(name, kind, .{
        .bg = c.crust,
        .bg_pane = c.base,
        .bg_raised = c.mantle,
        .bg_bar = c.mantle,
        .selection = c.surface1,
        .border = c.surface1,
        .border_strong = c.overlay0,
        .fg = c.text,
        .fg_dim = c.subtext1,
        .muted = c.overlay1,
        .faint = c.overlay0,
        .on_accent = c.base,
        .cursor = c.rosewater,
    }, .{
        .red = c.red,
        .orange = c.peach,
        .yellow = c.yellow,
        .green = c.green,
        .cyan = c.teal,
        .blue = c.blue,
        .purple = c.mauve,
    }, .purple, ansi);
}

pub const catppuccin_mocha = catppuccin("catppuccin-mocha", .dark, .{
    .rosewater = "#f5e0dc",
    .mauve = "#cba6f7",
    .red = "#f38ba8",
    .peach = "#fab387",
    .yellow = "#f9e2af",
    .green = "#a6e3a1",
    .teal = "#94e2d5",
    .blue = "#89b4fa",
    .text = "#cdd6f4",
    .subtext1 = "#bac2de",
    .overlay1 = "#7f849c",
    .overlay0 = "#6c7086",
    .surface1 = "#45475a",
    .base = "#1e1e2e",
    .mantle = "#181825",
    .crust = "#11111b",
}, .{
    "#45475a", "#f38ba8", "#a6e3a1", "#f9e2af", "#89b4fa", "#f5c2e7", "#94e2d5", "#a6adc8",
    "#585b70", "#f37799", "#89d88b", "#ebd391", "#74a8fc", "#f2aede", "#6bd7ca", "#bac2de",
});

pub const catppuccin_macchiato = catppuccin("catppuccin-macchiato", .dark, .{
    .rosewater = "#f4dbd6",
    .mauve = "#c6a0f6",
    .red = "#ed8796",
    .peach = "#f5a97f",
    .yellow = "#eed49f",
    .green = "#a6da95",
    .teal = "#8bd5ca",
    .blue = "#8aadf4",
    .text = "#cad3f5",
    .subtext1 = "#b8c0e0",
    .overlay1 = "#8087a2",
    .overlay0 = "#6e738d",
    .surface1 = "#494d64",
    .base = "#24273a",
    .mantle = "#1e2030",
    .crust = "#181926",
}, .{
    "#494d64", "#ed8796", "#a6da95", "#eed49f", "#8aadf4", "#f5bde6", "#8bd5ca", "#a5adcb",
    "#5b6078", "#ec7486", "#8ccf7f", "#e1c682", "#78a1f6", "#f2a9dd", "#63cbc0", "#b8c0e0",
});

pub const catppuccin_frappe = catppuccin("catppuccin-frappe", .dark, .{
    .rosewater = "#f2d5cf",
    .mauve = "#ca9ee6",
    .red = "#e78284",
    .peach = "#ef9f76",
    .yellow = "#e5c890",
    .green = "#a6d189",
    .teal = "#81c8be",
    .blue = "#8caaee",
    .text = "#c6d0f5",
    .subtext1 = "#b5bfe2",
    .overlay1 = "#838ba7",
    .overlay0 = "#737994",
    .surface1 = "#51576d",
    .base = "#303446",
    .mantle = "#292c3c",
    .crust = "#232634",
}, .{
    "#51576d", "#e78284", "#a6d189", "#e5c890", "#8caaee", "#f4b8e4", "#81c8be", "#a5adce",
    "#626880", "#e67172", "#8ec772", "#d9ba73", "#7b9ef0", "#f2a4db", "#5abfb5", "#b5bfe2",
});

pub const catppuccin_latte = catppuccin("catppuccin-latte", .light, .{
    .rosewater = "#dc8a78",
    .mauve = "#8839ef",
    .red = "#d20f39",
    .peach = "#fe640b",
    .yellow = "#df8e1d",
    .green = "#40a02b",
    .teal = "#179299",
    .blue = "#1e66f5",
    .text = "#4c4f69",
    .subtext1 = "#5c5f77",
    .overlay1 = "#8c8fa1",
    .overlay0 = "#9ca0b0",
    .surface1 = "#bcc0cc",
    .base = "#eff1f5",
    .mantle = "#e6e9ef",
    .crust = "#dce0e8",
}, .{
    "#5c5f77", "#d20f39", "#40a02b", "#df8e1d", "#1e66f5", "#ea76cb", "#179299", "#acb0be",
    "#6c6f85", "#de293e", "#49af3d", "#eea02d", "#456eff", "#fe85d8", "#2d9fa8", "#bcc0cc",
});

// ----------------------------------------------------------- Tokyo Night
//
// Tokyo Night, https://github.com/folke/tokyonight.nvim
// Author: Folke Lemaitre. Apache License 2.0 (the repository's LICENSE,
// which carries no copyright line); its terminal ports are marked MIT.
// Palette: extras/lua/tokyonight_<style>.lua. ANSI: extras/kitty.
// Roles follow its Neovim highlights: bg inside frames, bg_dark outside them
// and for floats and sidebars, bg_highlight for the status bar (bg_dark would
// be the gaps' own colour) and the inactive border, bg_visual selection,
// comment and fg_gutter for subtle text, fg cursor, bg_dark on accents (its
// kitty active tab). Accent: blue. Purple: magenta, the ANSI magenta.

fn tokyonight(
    comptime name: []const u8,
    comptime kind: Kind,
    comptime c: anytype,
    comptime ansi: [16][]const u8,
) Theme {
    return theme.ported(name, kind, .{
        .bg = c.bg_dark,
        .bg_pane = c.bg,
        .bg_raised = c.bg_dark,
        .bg_bar = c.bg_highlight,
        .selection = c.bg_visual,
        .border = c.bg_highlight,
        .border_strong = c.dark3,
        .fg = c.fg,
        .fg_dim = c.fg_dark,
        .muted = c.comment,
        .faint = c.fg_gutter,
        .on_accent = c.bg_dark,
        .cursor = c.fg,
    }, .{
        .red = c.red,
        .orange = c.orange,
        .yellow = c.yellow,
        .green = c.green,
        .cyan = c.cyan,
        .blue = c.blue,
        .purple = c.magenta,
    }, .blue, ansi);
}

pub const tokyonight_night = tokyonight("tokyonight-night", .dark, .{
    .bg = "#1a1b26",
    .bg_dark = "#16161e",
    .bg_highlight = "#292e42",
    .bg_visual = "#283457",
    .dark3 = "#545c7e",
    .fg = "#c0caf5",
    .fg_dark = "#a9b1d6",
    .comment = "#565f89",
    .fg_gutter = "#3b4261",
    .red = "#f7768e",
    .orange = "#ff9e64",
    .yellow = "#e0af68",
    .green = "#9ece6a",
    .cyan = "#7dcfff",
    .blue = "#7aa2f7",
    .magenta = "#bb9af7",
}, .{
    "#15161e", "#f7768e", "#9ece6a", "#e0af68", "#7aa2f7", "#bb9af7", "#7dcfff", "#a9b1d6",
    "#414868", "#ff899d", "#9fe044", "#faba4a", "#8db0ff", "#c7a9ff", "#a4daff", "#c0caf5",
});

pub const tokyonight_storm = tokyonight("tokyonight-storm", .dark, .{
    .bg = "#24283b",
    .bg_dark = "#1f2335",
    .bg_highlight = "#292e42",
    .bg_visual = "#2e3c64",
    .dark3 = "#545c7e",
    .fg = "#c0caf5",
    .fg_dark = "#a9b1d6",
    .comment = "#565f89",
    .fg_gutter = "#3b4261",
    .red = "#f7768e",
    .orange = "#ff9e64",
    .yellow = "#e0af68",
    .green = "#9ece6a",
    .cyan = "#7dcfff",
    .blue = "#7aa2f7",
    .magenta = "#bb9af7",
}, .{
    "#1d202f", "#f7768e", "#9ece6a", "#e0af68", "#7aa2f7", "#bb9af7", "#7dcfff", "#a9b1d6",
    "#414868", "#ff899d", "#9fe044", "#faba4a", "#8db0ff", "#c7a9ff", "#a4daff", "#c0caf5",
});

pub const tokyonight_moon = tokyonight("tokyonight-moon", .dark, .{
    .bg = "#222436",
    .bg_dark = "#1e2030",
    .bg_highlight = "#2f334d",
    .bg_visual = "#2d3f76",
    .dark3 = "#545c7e",
    .fg = "#c8d3f5",
    .fg_dark = "#828bb8",
    .comment = "#636da6",
    .fg_gutter = "#3b4261",
    .red = "#ff757f",
    .orange = "#ff966c",
    .yellow = "#ffc777",
    .green = "#c3e88d",
    .cyan = "#86e1fc",
    .blue = "#82aaff",
    .magenta = "#c099ff",
}, .{
    "#1b1d2b", "#ff757f", "#c3e88d", "#ffc777", "#82aaff", "#c099ff", "#86e1fc", "#828bb8",
    "#444a73", "#ff8d94", "#c7fb6d", "#ffd8ab", "#9ab8ff", "#caabff", "#b2ebff", "#c8d3f5",
});

pub const tokyonight_day = tokyonight("tokyonight-day", .light, .{
    .bg = "#e1e2e7",
    .bg_dark = "#d0d5e3",
    .bg_highlight = "#c4c8da",
    .bg_visual = "#b7c1e3",
    .dark3 = "#8990b3",
    .fg = "#3760bf",
    .fg_dark = "#6172b0",
    .comment = "#848cb5",
    .fg_gutter = "#a8aecb",
    .red = "#f52a65",
    .orange = "#b15c00",
    .yellow = "#8c6c3e",
    .green = "#587539",
    .cyan = "#007197",
    .blue = "#2e7de9",
    .magenta = "#9854f1",
}, .{
    "#b4b5b9", "#f52a65", "#587539", "#8c6c3e", "#2e7de9", "#9854f1", "#007197", "#6172b0",
    "#a1a6c5", "#ff4774", "#5c8524", "#a27629", "#358aff", "#a463ff", "#007ea8", "#3760bf",
});

// --------------------------------------------------------------- gruvbox
//
// gruvbox, https://github.com/morhetz/gruvbox
// Author: morhetz. MIT/X11 licence (its README; no copyright line upstream).
// Palette and ANSI: colors/gruvbox.vim, medium contrast, with its Neovim
// terminal colours. Colour names are the relative ones it gives each
// background (bg0..bg4, fg1..fg4, gray, bright or faded hues).
// Roles follow its highlights: bg0 inside frames, bg0_h (its hard contrast
// ground) in the gaps, bg1 cursor line, bg2 status line, bg3
// selection and window separator, bg4 line numbers, gray comments, fg1
// text and cursor. Accent: orange.

fn gruvbox(
    comptime name: []const u8,
    comptime kind: Kind,
    comptime c: anytype,
    comptime ansi: [16][]const u8,
) Theme {
    return theme.ported(name, kind, .{
        .bg = c.bg0_h,
        .bg_pane = c.bg0,
        .bg_raised = c.bg1,
        .bg_bar = c.bg2,
        .selection = c.bg3,
        .border = c.bg3,
        .border_strong = c.bg4,
        .fg = c.fg1,
        .fg_dim = c.fg3,
        .muted = c.gray,
        .faint = c.bg4,
        .on_accent = c.bg0,
        .cursor = c.fg1,
    }, .{
        .red = c.red,
        .orange = c.orange,
        .yellow = c.yellow,
        .green = c.green,
        .cyan = c.aqua,
        .blue = c.blue,
        .purple = c.purple,
    }, .orange, ansi);
}

pub const gruvbox_dark = gruvbox("gruvbox-dark", .dark, .{
    .bg0_h = "#1d2021",
    .bg0 = "#282828",
    .bg1 = "#3c3836",
    .bg2 = "#504945",
    .bg3 = "#665c54",
    .bg4 = "#7c6f64",
    .gray = "#928374",
    .fg1 = "#ebdbb2",
    .fg3 = "#bdae93",
    .red = "#fb4934",
    .orange = "#fe8019",
    .yellow = "#fabd2f",
    .green = "#b8bb26",
    .aqua = "#8ec07c",
    .blue = "#83a598",
    .purple = "#d3869b",
}, .{
    "#282828", "#cc241d", "#98971a", "#d79921", "#458588", "#b16286", "#689d6a", "#a89984",
    "#928374", "#fb4934", "#b8bb26", "#fabd2f", "#83a598", "#d3869b", "#8ec07c", "#ebdbb2",
});

pub const gruvbox_light = gruvbox("gruvbox-light", .light, .{
    .bg0_h = "#f9f5d7",
    .bg0 = "#fbf1c7",
    .bg1 = "#ebdbb2",
    .bg2 = "#d5c4a1",
    .bg3 = "#bdae93",
    .bg4 = "#a89984",
    .gray = "#928374",
    .fg1 = "#3c3836",
    .fg3 = "#665c54",
    .red = "#9d0006",
    .orange = "#af3a03",
    .yellow = "#b57614",
    .green = "#79740e",
    .aqua = "#427b58",
    .blue = "#076678",
    .purple = "#8f3f71",
}, .{
    "#fbf1c7", "#cc241d", "#98971a", "#d79921", "#458588", "#b16286", "#689d6a", "#7c6f64",
    "#928374", "#9d0006", "#79740e", "#b57614", "#076678", "#8f3f71", "#427b58", "#3c3836",
});

// -------------------------------------------------------------- Rosé Pine
//
// Rosé Pine, https://github.com/rose-pine
// MIT License, Copyright (c) mvllow (palette); Copyright (c) Rosé Pine
// (kitty port). Palette: github.com/rose-pine/rose-pine-palette
// (source/index.ts). ANSI: github.com/rose-pine/kitty (dist/*.conf).
// Roles follow its palette guide (rosepinetheme.com/palette): surface for
// floating panels and status bars, highlight med for selection, highlight
// high for borders, subtle for secondary text, muted for comments and
// dimmed labels, base on accents; the cursor is highlight high, as in its
// terminal ports. Flat on purpose: bg and bg_pane are both base, its darkest
// official ground. Accent: iris. Hues by colour: rose is the orange, pine
// the green, foam both cyan and blue.

fn rosePine(
    comptime name: []const u8,
    comptime kind: Kind,
    comptime c: anytype,
    comptime ansi: [16][]const u8,
) Theme {
    return theme.ported(name, kind, .{
        .bg = c.base,
        .bg_pane = c.base,
        .bg_raised = c.surface,
        .bg_bar = c.surface,
        .selection = c.highlight_med,
        .border = c.highlight_med,
        .border_strong = c.highlight_high,
        .fg = c.text,
        .fg_dim = c.subtle,
        .muted = c.muted,
        .faint = c.highlight_high,
        .on_accent = c.base,
        .cursor = c.highlight_high,
    }, .{
        .red = c.love,
        .orange = c.rose,
        .yellow = c.gold,
        .green = c.pine,
        .cyan = c.foam,
        .blue = c.foam,
        .purple = c.iris,
    }, .purple, ansi);
}

pub const rose_pine = rosePine("rose-pine", .dark, .{
    .base = "#191724",
    .surface = "#1f1d2e",
    .muted = "#6e6a86",
    .subtle = "#908caa",
    .text = "#e0def4",
    .love = "#eb6f92",
    .gold = "#f6c177",
    .rose = "#ebbcba",
    .pine = "#31748f",
    .foam = "#9ccfd8",
    .iris = "#c4a7e7",
    .highlight_med = "#403d52",
    .highlight_high = "#524f67",
}, .{
    "#26233a", "#eb6f92", "#31748f", "#f6c177", "#9ccfd8", "#c4a7e7", "#ebbcba", "#e0def4",
    "#6e6a86", "#eb6f92", "#31748f", "#f6c177", "#9ccfd8", "#c4a7e7", "#ebbcba", "#e0def4",
});

pub const rose_pine_moon = rosePine("rose-pine-moon", .dark, .{
    .base = "#232136",
    .surface = "#2a273f",
    .muted = "#6e6a86",
    .subtle = "#908caa",
    .text = "#e0def4",
    .love = "#eb6f92",
    .gold = "#f6c177",
    .rose = "#ea9a97",
    .pine = "#3e8fb0",
    .foam = "#9ccfd8",
    .iris = "#c4a7e7",
    .highlight_med = "#44415a",
    .highlight_high = "#56526e",
}, .{
    "#393552", "#eb6f92", "#3e8fb0", "#f6c177", "#9ccfd8", "#c4a7e7", "#ea9a97", "#e0def4",
    "#6e6a86", "#eb6f92", "#3e8fb0", "#f6c177", "#9ccfd8", "#c4a7e7", "#ea9a97", "#e0def4",
});

pub const rose_pine_dawn = rosePine("rose-pine-dawn", .light, .{
    .base = "#faf4ed",
    .surface = "#fffaf3",
    .muted = "#9893a5",
    .subtle = "#797593",
    .text = "#575279",
    .love = "#b4637a",
    .gold = "#ea9d34",
    .rose = "#d7827e",
    .pine = "#286983",
    .foam = "#56949f",
    .iris = "#907aa9",
    .highlight_med = "#dfdad9",
    .highlight_high = "#cecacd",
}, .{
    "#f2e9e1", "#b4637a", "#286983", "#ea9d34", "#56949f", "#907aa9", "#d7827e", "#575279",
    "#9893a5", "#b4637a", "#286983", "#ea9d34", "#56949f", "#907aa9", "#d7827e", "#575279",
});
