// The pickers of Helix and the columns of each.
namespace pick;

const ID = 0;
const FLAGS = 1;
const PATH = 2;
const CONTENTS = 3;
const KIND = 4;
const NAME = 5;
const CONTAINER = 6;
const SEVERITY = 7;
const SOURCE = 8;
const CODE = 9;
const MESSAGE = 10;
const STATE = 11;
const FRAME = 12;
const TEMPLATE = 13;
const COMMAND = 14;
const LOCATION = 15;
const BINDINGS = 16;
const DOC = 17;
const STAGED = 18;
const UNSTAGED = 19;
const FIELD_COUNT = 20;
const MAX_COLUMNS = 5;
let COLUMN_NAMES: const u8[:][FIELD_COUNT] = ["id", "flags", "path", "contents", "kind", "name", "container",
                                            "severity", "source", "code", "message", "state", "frame",
                                            "template", "command", "location", "bindings", "doc",
                                            "staged", "unstaged"];
let BUFFER_COLUMNS: i64[3] = [ID, FLAGS, PATH];
let JUMP_COLUMNS: i64[4] = [ID, PATH, FLAGS, CONTENTS];
let FILE_COLUMNS: i64[1] = [PATH];
let SEARCH_COLUMNS: i64[2] = [PATH, CONTENTS];
let SYMBOL_COLUMNS: i64[4] = [KIND, NAME, CONTAINER, PATH];
let PALETTE_COLUMNS: i64[3] = [NAME, BINDINGS, DOC];
let CHANGE_COLUMNS: i64[3] = [STAGED, UNSTAGED, PATH];
let THREAD_COLUMNS: i64[2] = [NAME, STATE];
let FRAME_COLUMNS: i64[1] = [FRAME];
let TEMPLATE_COLUMNS: i64[1] = [TEMPLATE];
let COMMAND_COLUMNS: i64[1] = [COMMAND];
let LOCATION_COLUMNS: i64[1] = [LOCATION];
let SYNTAX_COLUMNS: i64[3] = [KIND, NAME, PATH];
let DIAGNOSTIC_COLUMNS: i64[4] = [SEVERITY, SOURCE, CODE, MESSAGE];
let WORKSPACE_DIAGNOSTIC_COLUMNS: i64[5] = [SEVERITY, SOURCE, CODE, PATH, MESSAGE];

// What the rows of a picker hold.
enum Table {
    Files,
    Search,
    Buffers,
    Jumps,
    Palette,
    Symbols,
    WorkspaceSymbols,
    SyntaxSymbols,
    SyntaxWorkspaceSymbols,
    Diagnostics,
    WorkspaceDiagnostics,
    ChangedFiles,
    Threads,
    Frames,
    Templates,
    WorkspaceCommands,
    Locations,
    Menu, // code actions and completions, which are not pickers
}

fn columns(table: Table) -> const i64[:] {
    match table {
        Files => FILE_COLUMNS[..],
        Buffers => BUFFER_COLUMNS[..],
        Jumps => JUMP_COLUMNS[..],
        Palette => PALETTE_COLUMNS[..],
        Symbols => SYMBOL_COLUMNS[..3],
        WorkspaceSymbols => SYMBOL_COLUMNS[..],
        SyntaxSymbols => SYNTAX_COLUMNS[..2],
        SyntaxWorkspaceSymbols => SYNTAX_COLUMNS[..],
        Diagnostics => DIAGNOSTIC_COLUMNS[..],
        WorkspaceDiagnostics => WORKSPACE_DIAGNOSTIC_COLUMNS[..],
        ChangedFiles => CHANGE_COLUMNS[..],
        Threads => THREAD_COLUMNS[..],
        Frames => FRAME_COLUMNS[..],
        Templates => TEMPLATE_COLUMNS[..],
        WorkspaceCommands => COMMAND_COLUMNS[..],
        Locations => LOCATION_COLUMNS[..],
        Search, Menu => SEARCH_COLUMNS[..],
    }
}

fn service_columns(table: Table) -> bool {
    let first = columns(table)[0];
    first != ID && first != PATH
}

fn column_paths(table: Table) -> bool {
    match table { Templates, WorkspaceCommands, Palette => false, _ => true }
}
