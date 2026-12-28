//! Plain values every venom-term module shares: colours, styles, cells,
//! regions, input events and cursor shapes. It imports nothing.
pub const Color = union(enum) { default, index: u8, rgb: [3]u8 };
pub const Style = struct {
    fg: Color = .default,
    bg: Color = .default,
    ul: Color = .default,
    underline: enum(u3) { off, single, double, curly, dotted, dashed } = .off,
    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    blink: bool = false,
    reverse: bool = false,
    invisible: bool = false,
    strikethrough: bool = false,
};
/// A borrowed grapheme; Surface.put copies it. width=0 is a wide-cell tail.
/// `link` is the cell's OSC 8 hyperlink URI, borrowed too; empty for none.
pub const Cell = struct {
    text: []const u8 = " ",
    width: u8 = 1,
    style: Style = .{},
    link: []const u8 = "",
    /// Set by a view: the cell shows a part of an image, whatever its text
    /// and style say. Keep it when restyling a cell.
    image: ?CellImage = null,
};
/// Which part of which image on the host a cell shows.
pub const CellImage = struct {
    id: u32,
    placement: u8,
    row: u16,
    col: u16,
    /// Shows through the image where it is transparent.
    bg: Color,
};
pub const Region = struct { x: u16 = 0, y: u16 = 0, width: u16, height: u16 };

/// Backend-independent input values shared by parser and headless encoder.
pub const Input = struct {
    pub const Modifiers = packed struct {
        shift: bool = false,
        alt: bool = false,
        ctrl: bool = false,
        super: bool = false,
        hyper: bool = false,
        meta: bool = false,
        caps_lock: bool = false,
        num_lock: bool = false,
    };
    pub const Key = struct {
        codepoint: u21,
        text: ?[]const u8,
        shifted: ?u21,
        base_layout: ?u21,
        mods: Modifiers,
        action: enum { press, release, repeat },
        /// Physical keypad identity, only when supplied by the frontend.
        keypad: ?Keypad = null,
    };
    // Named-key values, independent of backend representation.
    pub const NamedKey = enum(u21) {
        escape = 27,
        enter = 13,
        tab = 9,
        backspace = 127,
        up = 0x110000,
        down,
        left,
        right,
        home,
        end,
        insert,
        delete,
        page_up,
        page_down,
        f1,
        f2,
        f3,
        f4,
        f5,
        f6,
        f7,
        f8,
        f9,
        f10,
        f11,
        f12,
    };
    pub const Mouse = struct {
        x: i16,
        y: i16,
        button: enum {
            left,
            middle,
            right,
            none,
            wheel_up,
            wheel_down,
            wheel_right,
            wheel_left,
            extra,
        },
        action: enum { press, release, motion, drag },
        mods: Modifiers,
    };

    pub const Keypad = enum {
        zero,
        one,
        two,
        three,
        four,
        five,
        six,
        seven,
        eight,
        nine,
        enter,
        decimal,
        add,
        subtract,
        multiply,
        divide,
        equal,
    };
};

/// The cursor shape a program asked for with DECSCUSR (`CSI Ps SP q`).
pub const CursorShape = struct {
    kind: Kind = .default,
    blink: bool = false,
    /// `.default`: the program never set a shape, or reset it with `CSI 0 q`.
    /// A presenter then leaves the host terminal's own cursor.
    pub const Kind = enum { default, block, underline, bar };
};
