// Unicode line symbols from helix-tui/src/symbols.rs.
namespace tui;

struct Lines {
    horizontal: const u8[:],
    vertical: const u8[:],
    top_left: const u8[:],
    top_right: const u8[:],
    bottom_left: const u8[:],
    bottom_right: const u8[:],
}

let PLAIN = Lines {
    horizontal: "─", vertical: "│", top_left: "┌", top_right: "┐", bottom_left: "└", bottom_right: "┘"
};
let ROUNDED = Lines {
    horizontal: "─", vertical: "│", top_left: "╭", top_right: "╮", bottom_left: "╰", bottom_right: "╯"
};
let DOUBLE = Lines {
    horizontal: "═", vertical: "║", top_left: "╔", top_right: "╗", bottom_left: "╚", bottom_right: "╝"
};
let THICK = Lines {
    horizontal: "━", vertical: "┃", top_left: "┏", top_right: "┓", bottom_left: "┗", bottom_right: "┛"
};
