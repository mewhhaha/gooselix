// What the editor asks of its services. Text that belongs to a command,
// such as a new name, travels beside it.
namespace svc;

import dap.command;

enum Place { Definition, Declaration, TypeDefinition, Implementation }
enum Step { First, Last, Next, Previous }

// Either asks the syntax tree if no server lists symbols.
enum SymbolSource { Server, Syntax, Either }

enum Command {
    Goto { place: Place },
    References,
    SelectReferences,
    Hover,
    SignatureHelp,
    Complete { auto: bool = false },
    CodeAction,
    Format,
    FormatSelection,
    PrepareRename,
    Rename,
    Symbols { workspace: bool, from: SymbolSource },
    Diagnostics { workspace: bool },
    GotoDiagnostic { step: Step },
    YankDiagnostic,
    GotoChange { step: Step },
    SelectChange,
    ResetChange,
    ChangedFiles,
    GotoTabstop { forward: bool },
    WorkspaceCommand,
    RestartServers,
    StopServers,
    Debug { command: dap::Command },
}
