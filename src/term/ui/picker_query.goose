// helix-term/src/ui/picker/query.rs. The dynamic global-search picker has
// a primary (hidden) contents column and a visible, fuzzy path column.
namespace pick;
import std;
import core.fuzzy;
import core.graphemes;
import term.ui.picker_match;

const ID = 0;
const FLAGS = 1;
const PATH = 2;
const CONTENTS = 3;
let COLUMN_NAMES: const u8[:][4] = ["id","flags","path","contents"];
let BUFFER_COLUMNS: i64[3] = [ID,FLAGS,PATH];
let JUMP_COLUMNS: i64[4] = [ID,PATH,FLAGS,CONTENTS];
let SEARCH_COLUMNS: i64[2] = [PATH,CONTENTS];

root struct Columns {
    id: u8[>..] = [],
    flags: u8[>..] = [],
    path: u8[>..] = [],
    contents: u8[>..] = [],
    seen: bool[4] = [false;4],
    active: i64 = -1,
}

fn columns(title: const u8[:]) -> const i64[:] {
    if title == "Buffers" { return BUFFER_COLUMNS[..]; }
    if title == "Jumps" { return JUMP_COLUMNS[..]; }
    SEARCH_COLUMNS[..]
}

fn column_pattern(c: const Columns&, field: i64) -> const u8[:] {
    if field == PATH { return c.path[..]; }
    if field == ID { return c.id[..]; }
    if field == FLAGS { return c.flags[..]; }
    c.contents[..]
}

fn add_field(out: u8[>..]&, text: const u8[:], seen: bool&) {
    if seen { out.push(' '); }
    // Consume a single space as the separator. Extra spaces still belong
    // to the pattern, including leading space after the field name.
    out.append(if ends_with(text," ") { text[..text.len-1] } else { text });
    seen = true;
}

fn finish_field(c: Columns&, field: i64, text: const u8[:]) {
    if field == PATH { add_field(c.path,text,c.seen[PATH]); }
    else if field == ID { add_field(c.id,text,c.seen[ID]); }
    else if field == FLAGS { add_field(c.flags,text,c.seen[FLAGS]); }
    else { add_field(c.contents,text,c.seen[CONTENTS]); }
}

fn parse_columns(title: const u8[:], input: const u8[:], result: Columns&, cursor: i64 = -1) {
    result.id.clear();
    result.path.clear();
    result.flags.clear();
    result.contents.clear();
    result.seen = [false;4];
    result.active = -1;
    let fields = columns(title);
    let primary = if fields.len == 2 { CONTENTS } else { PATH };
    var field = primary;
    var escaped = false;
    var reading_field = false;
    var first = 0;
    let caret = if cursor < 0 { input.len } else { min(cursor,input.len) };
    var text: u8[>..] = [];
    for i in input.len+1 {
        let c = if i < input.len { input[i] } else { 0 };
        if i < input.len && escaped {
            if c != '%' { text.push('\\'); }
            text.push(c);
            escaped = false;
        } else if c == '\\' { escaped = true; }
        else if i == input.len || c == '%' {
            if caret >= first && caret <= i { result.active = field; }
            if text.len > 0 && (i < input.len || !reading_field) {
                finish_field(result,if field < 0 { primary } else { field },text);
                text.clear();
            }
            first = i+1;
            field = -1;
            reading_field = true;
        } else if reading_field && c == ' ' {
            text.clear();
            reading_field = false;
        } else {
            text.push(c);
            if reading_field {
                field = -1;
                for id in fields {
                    if starts_with(COLUMN_NAMES[id],text) &&
                        (field < 0 || COLUMN_NAMES[field].len > COLUMN_NAMES[id].len) { field = id; }
                }
            }
        }
    }
}

fn global_query(input: const u8[:], contents: u8[>..]&, path: u8[>..]&,
                cursor: i64 = -1) -> bool {
    var c = Columns {};
    parse_columns("Search",input,c,cursor);
    contents.clear(); contents.append(c.contents);
    path.clear(); path.append(c.path);
    c.active == PATH
}

fn column_end(row: const u8[:], start: i64, last: bool) -> i64 {
    if last { return row.len; }
    var end = start;
    while end < row.len && row[end] != '\t' { end += 1; }
    end
}

fn row_score(id: fuzzy::Matcher&, flags: fuzzy::Matcher&, path: fuzzy::Matcher&,
             contents: fuzzy::Matcher&, fields: const i64[:], row: const u8[:]) -> i64, i64 {
    var score = 0;
    var length = 0;
    var start = 0;
    for field,i in fields {
        let end = column_end(row,start,i == fields.len-1);
        let value = row[start..end];
        let hit = if field == ID { fuzzy::score(id,value) }
                  else if field == FLAGS { fuzzy::score(flags,value) }
                  else if field == PATH { fuzzy::score(path,value) }
                  else { fuzzy::score(contents,value) };
        if hit < 0 { return -1,0; }
        score += hit;
        // Nucleo breaks equal scores by summed grapheme length, including
        // visible columns without a query and excluding the separators.
        while start < end {
            length += 1;
            start = hx::next_grapheme(row,start,true);
        }
        start = min(row.len,end+1);
    }
    return score,length;
}

fn filter_columns(title: const u8[:], choices: const u8[:], query: const u8[:],
                  candidates: i64[>..]&, filtered: u8[>..]&) {
    var c = Columns {};
    parse_columns(title,query,c);
    var ids = fuzzy::Matcher {};
    var flags = fuzzy::Matcher {};
    var path = fuzzy::Matcher {};
    var contents = fuzzy::Matcher {};
    fuzzy::parse(ids,c.id,true);
    fuzzy::parse(flags,c.flags,true);
    fuzzy::parse(path,c.path,true);
    fuzzy::parse(contents,c.contents,true);
    let fields = columns(title);
    let any = ids.atoms.len + flags.atoms.len + path.atoms.len + contents.atoms.len > 0;
    var matches: Match[>..] = [];
    var start = 0;
    var idx = 0;
    while start < choices.len {
        var end = start;
        while end < choices.len && choices[end] != '\n' { end += 1; }
        if any {
            let score,length = row_score(ids,flags,path,contents,fields,choices[start..end]);
            if score >= 0 { matches.push(Match { idx: idx, start: start, end: end, score: score, length: length }); }
        } else { matches.push(Match { idx: idx, start: start, end: end, score: 0, length: 0 }); }
        start = end+1;
        idx += 1;
    }
    if any { rank(matches); }
    candidates.clear();
    filtered.clear();
    for hit in matches {
        if candidates.len > 0 { filtered.push('\n'); }
        candidates.push(hit.idx);
        filtered.append(choices[hit.start..hit.end]);
    }
}
