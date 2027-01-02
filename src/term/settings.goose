// Runtime settings shared by configuration, commands and view rendering.
namespace editor;
import view.graphics;
import view.setting_names;
import view.clipboard;
import term.commands.command;

struct Mapping {
    mode: Mode,
    prefix: u8[..192] = "",
    key: u8[..64] = "",
    action: keys::Action,
    // In Config.steps.
    first: i64,
    end: i64,
    replaces: bool = false,
}

enum LineEnding { Native, Lf, Crlf }

// What an unknown workspace may run.
enum TrustLevel { None, Servers, Insecure }

// Exact setting values beyond the range used for document coordinates
// and timer arithmetic. Ordinary configurations leave this list empty.
struct LargeNumber { setting: tui::Setting, number: u64 }

root struct Config {
    view: tui::Options = tui::Options {},
    layout_bytes: u8[>..] = [],
    theme: u8[>..] = "default",
    config_file: u8[>..] = [],
    log_file: u8[>..] = [],
    bindings: Mapping[>..] = [],
    steps: keys::Step[>..] = [],
    commands: u8[>..] = [], // the text of typed commands and macros
    pairs: u8[>..] = "default",
    auto_pairs: bool = true,
    has_smart_tab: bool = true,
    tab_smart: bool = true,
    tab_supersede: bool = false,
    continue_comments: bool = true,
    indent_heuristic: hx::IndentHeuristic = hx::IndentHeuristic.Hybrid,
    wrap_search: bool = true,
    smart_case: bool = true,
    clipboard: clipboard::Options = clipboard::Options {},
    clipboard_data: u8[>..] = [],
    mouse: bool = true,
    mouse_yank: i64 = '*',
    idle_timeout: i64 = 250,
    workspace_roots: u8[>..] = [],
    wrap_set: i64 = 16,
    whitespace_specific: bool = false,
    whitespace_default: bool = false,
    preview_completion: bool = true,
    completion_replace: bool = false,
    middle_click_paste: bool = true,
    scroll_lines: i64 = 3,
    yank_register: i64 = '"',
    text_width: i64 = 80,
    auto_save: bool = false,
    save_after_delay: bool = false,
    save_timeout: i64 = 3000,
    auto_format: bool = true,
    atomic_save: bool = true,
    line_ending: LineEnding = LineEnding.Native,
    insert_final_newline: bool = true,
    trim_trailing: bool = false,
    trim_final: bool = false,
    editor_config: bool = true,
    buffer_previous: bool = false,
    explorer_hidden: bool = false,
    explorer_follow_symlinks: bool = false,
    explorer_parents: bool = false,
    explorer_ignore: bool = false,
    explorer_git_ignore: bool = false,
    explorer_git_global: bool = false,
    explorer_git_exclude: bool = false,
    explorer_flatten_dirs: bool = true,
    hidden: bool = true,
    git_ignore: bool = true,
    follow_symlinks: bool = true,
    deduplicate_links: bool = true,
    parents: bool = true,
    ignore: bool = true,
    git_global: bool = true,
    git_exclude: bool = true,
    max_depth: i64 = -1,
    auto_info: bool = true,
    trust_level: TrustLevel = TrustLevel.Servers,
    trust_prompt: bool = true,
    trusted: u8[>..] = [],
    display_hints: bool = false,
    snippets: bool = true,
    include_declaration: bool = true,
    auto_highlight: bool = false,
    display_messages: bool = true,
    display_progress: bool = false,
    hint_limit: i64 = 0,
    auto_signature_help: bool = true,
    display_signature_docs: bool = true,
    has_terminal: bool = false,
    terminal_command: u8[>..] = [],
    terminal_args: u8[>..] = [],
    lsp: bool = true,
    auto_completion: bool = true,
    path_completion: bool = true,
    completion_timeout: i64 = 250,
    trigger_len: i64 = 2,
    word_completion: bool = true,
    word_trigger: i64 = 7,
    shell_present: bool = true,
    shell: u8[>..] = "sh",
    shell_args: u8[>..] = "-c\0",
    labels: u8[>..] = "abcdefghijklmnopqrstuvwxyz",
    large_numbers: LargeNumber[>..] = [],
}
