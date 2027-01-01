// What keys and macros can run, grouped by the function that carries it out.
// COMMANDS in static.goose gives each one its name in the configuration.
namespace keys;
import core.case_conversion;
import core.comment;
import term.commands.static;
import view.editor;
import view.tree;
import lsp.command;
import dap.command;
import loader.workspace_trust;

enum Words { Word, Long, Sub }

enum Motion {
    Char { forward: bool, extend: bool = false },
    Line { forward: bool, extend: bool = false },
    VisualLine { forward: bool, extend: bool = false },
    Word { words: Words, forward: bool, end: bool, extend: bool = false },
    Paragraph { forward: bool },
    LineNumber,
    FileStart { extend: bool = false },
    FileEnd { extend: bool = false },
    LastLine { extend: bool = false },
    LastModification,
    LineStart { extend: bool = false },
    LineEnd { extend: bool = false },
    LineBreak { extend: bool = false },
    FirstNonwhitespace { extend: bool = false },
    Column { extend: bool = false },
    WindowTop,
    WindowCenter,
    WindowBottom,
}

enum Scroll {
    AlignTop,
    AlignCenter,
    AlignBottom,
    AlignMiddle, // of the columns
    Rows { down: bool },
    Page { down: bool, cursor: bool = false },
    HalfPage { down: bool, cursor: bool = false },
}

enum Selection {
    SelectMode,
    ExitSelectMode,
    All,
    KeepPrimary,
    RemovePrimary,
    Rotate { forward: bool },
    First,
    Last,
    Flip,
    Forward,
    Collapse,
    Trim,
    SplitLines,
    Merge,
    MergeConsecutive,
    Copy { down: bool },
    ExtendLine, // in the direction of the primary selection
    ExtendLines { down: bool },
    SelectLines { down: bool },
    LineBounds,
    ShrinkToLineBounds,
}

enum Syntax {
    MatchBrackets,
    ParentNode { end: bool, extend: bool = false },
    Expand,
    Shrink,
    Sibling { forward: bool },
    Siblings,
    Children,
    // The key that selects the same text object after `m a`.
    Object { key: u8, forward: bool },
}

// Commands that take the next key.
enum Waiting {
    None,
    Find { forward: bool, till: bool = false, extend: bool = false },
    Replace,
    Surround,
    ReplaceSurround,
    DeleteSurround,
    Textobject { around: bool },
    SelectRegister,
    InsertRegister,
    CopyRegister,
    InsertChar { append: bool },
}

enum Deletion { NextChar, PreviousWord, NextWord, LineStart, LineEnd }

enum Insert {
    NormalMode,
    Before,
    After,
    LineStart,
    LineEnd,
    OpenBelow,
    OpenAbove,
    Newline { below: bool },
    Checkpoint,
    Backspace,
    Delete { target: Deletion },
    LineBreak,
    Tab,
    SmartTab,
}

enum Clip { Register, Clipboard, Primary }
enum Yanked { All, Main, Joined }

enum Edit {
    Delete { yank: bool },
    Change { yank: bool },
    Yank { what: Yanked, to: Clip },
    Paste { place: editor::Paste, from: Clip },
    Case { case: hx::LetterCase },
    Comments { style: hx::CommentKind },
    Join { select_space: bool },
    Align,
    Indent,
    Unindent,
    RotateContents { forward: bool },
    ReverseContents,
    Undo,
    Redo,
    Earlier,
    Later,
    Jump { forward: bool },
    SaveSelection,
    Increment,
    Decrement,
}

enum Search {
    Next { forward: bool, extend: bool = false },
    Selection { word_boundaries: bool },
    WordBounded,
}

// What a key or a macro does. Text refers to the arena that holds the steps.
enum Step {
    Command { command: Command },
    Typed { first: i64, end: i64 },
    Macro { first: i64, end: i64 },
}

// Prefixes wait for another key.
enum Action { Prefix, Single, Sequence }

enum Root { Workspace, Buffer, WorkingDirectory }

enum Picker {
    Files { root: Root },
    Explorer { root: Root },
    Search,
    Buffers,
    Jumps,
    Commands,
    Last,
}

enum Window {
    Split { layout: tui::Split },
    SplitNew { layout: tui::Split },
    Close,
    Only,
    Transpose,
    Next,
    Previous,
    Jump { toward: tui::Direction },
    Swap { toward: tui::Direction },
    LastAccessedFile,
    LastModifiedFile,
    NextBuffer,
    PreviousBuffer,
    OpenSelection { layout: tui::Split },
}

enum Command {
    NoOp,
    Move { motion: Motion },
    Scroll { scroll: Scroll },
    Select { selection: Selection },
    Syntax { motion: Syntax },
    Wait { waiting: Waiting },
    Insert { insert: Insert },
    Edit { edit: Edit },
    Search { search: Search },
    Prompt { prompt: editor::Prompt },
    Pick { picker: Picker },
    Window { window: Window },
    Ask { command: svc::Command },
    JumpToWord { extend: bool },
    RepeatLastMotion,
    RecordMacro,
    ReplayMacro,
    Suspend,
}

fn command_name(command: Command) -> const u8[:] {
    for &c in COMMANDS { if c.command == command { return c.name; } }
    ""
}

fn command_doc(command: Command) -> const u8[:] {
    for &c in COMMANDS { if c.command == command { return c.doc; } }
    ""
}

enum Buffers { Named, Others, All }
enum Inspection { Scopes, HighlightName, Layers, Subtree }

// What a typed command does. TYPABLE in registry.goose has their names.
enum Typed {
    Open,
    Split { split: tui::Split },
    New { split: tui::Split },
    Read,
    Move { force: bool },
    Write { force: bool },
    WriteQuit { force: bool },
    WriteCloseBuffer { force: bool },
    WriteAll { force: bool },
    WriteQuitAll { force: bool },
    Exit { force: bool },
    Update,
    Reload,
    ReloadAll,
    Quit { force: bool },
    QuitAll { force: bool },
    QuitWithCode { force: bool },
    CloseBuffers { which: Buffers, force: bool },
    NextBuffer,
    PreviousBuffer,
    ChangeDirectory,
    PushDirectory,
    PopDirectory,
    ShowDirectory,
    ShowDirectoryStack,
    OpenConfig,
    OpenWorkspaceConfig,
    OpenLog,
    Tutor,
    Encoding,
    Goto,
    Language,
    IndentStyle,
    LineEnding,
    CharacterInfo,
    Earlier,
    Later,
    Sort,
    Reflow,
    Format,
    Yank { what: Yanked, to: Clip },
    Paste { place: editor::Paste, from: Clip },
    ShowClipboardProvider,
    SetRegister,
    ClearRegister,
    Shell { action: editor::ShellAction },
    RunShell,
    GetOption,
    SetOption,
    ToggleOption,
    Theme,
    ReloadConfig,
    Trust { change: trust::Change },
    Inspect { what: Inspection },
    WorkspaceCommand,
    RestartServers,
    StopServers,
    YankDiagnostic,
    ResetChange,
    StartDebugger,
    ConnectDebugger,
    Evaluate,
    Redraw,
    Echo,
    NoOp,
}

// What completes an argument of a typed command.
enum Completer {
    None, Filename, RepeatingFilenames, Directory, Program, Buffer, Language, Theme, Setting, Register,
    WorkspaceCommand, ConfiguredServers, ActiveServers,
}
