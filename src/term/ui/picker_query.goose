// helix-term/src/ui/picker/query.rs. The dynamic global-search picker has
// a primary (hidden) contents column and a visible, fuzzy path column.
namespace pick;
import std;
import os;
import core.fuzzy;
import core.graphemes;
import term.ui.picker.table;
import term.ui.picker_match;
import term.ui.command_palette;

struct PatternPart { field: i64, start: i64, end: i64 }

root struct Columns {
    bytes: u8[>..] = [],
    offsets: i64[FIELD_COUNT+1] = [0;FIELD_COUNT+1],
    active: i64 = -1,
    // One bit for each column named in the query, even by an empty filter.
    present: i64 = 0,
}

fn primary_column(fields: const i64[:]) -> i64 {
    if fields.len == 1 { return fields[0]; }
    match fields[0] { KIND => NAME, SEVERITY => MESSAGE, ID => PATH, STAGED => PATH, PATH => CONTENTS, _ => fields[0] }
}

fn column_pattern(c: const Columns&, field: i64) -> const u8[:] {
    c.bytes[c.offsets[field]..c.offsets[field+1]]
}

fn dynamic_name(table: Table) -> bool {
    table == Table.WorkspaceSymbols || table == Table.SyntaxWorkspaceSymbols
}

fn local_pattern(c: const Columns&, table: Table, field: i64) -> const u8[:] {
    // Both the language server and the syntax regex search can return
    // names which do not contain the query as a literal subsequence.
    if dynamic_name(table) && field == NAME { return ""; }
    column_pattern(c, field)
}

// Consume one space before the next field, preserving extra spaces.
fn finish_field(parts: PatternPart[>..]&, values: u8[>..]&, text: u8[>..]&, field: i64&, primary: i64) {
    let begin = values.len;
    values.append(if ends_with(text, " ") { text[..text.len-1] } else { text[..] });
    parts.push(PatternPart { field: if field < 0 { primary } else { field }, start: begin, end: values.len });
    text.clear();
    field = -1;
}

fn parse_columns(table: Table, input: const u8[:], result: Columns&, cursor: i64 = -1) {
    result.bytes.clear();
    result.active = -1;
    result.present = 0;
    let fields = columns(table);
    let primary = primary_column(fields);
    var parts: PatternPart[>..] = [];
    var ranges: PatternPart[>..] = [];
    ranges.push(PatternPart { field: primary, start: 0, end: input.len });
    var open = true;
    var values: u8[>..] = [];
    // A field without any text keeps its name for a later nameless one.
    var field = -1;
    var escaped = false;
    var reading_field = false;
    var text: u8[>..] = [];
    for c, i in input {
        if escaped {
            if c != '%' { text.push('\\'); }
            text.push(c);
            escaped = false;
        } else if c == '\\' { escaped = true; }
        else if c == '%' {
            if text.len > 0 { finish_field(parts, values, text, field, primary); }
            ranges[ranges.len-1].end = i;
            open = false;
            reading_field = true;
        } else if reading_field && c == ' ' {
            text.clear();
            reading_field = false;
        } else {
            text.push(c);
            if !reading_field { continue; }
            field = -1;
            for id in fields {
                if starts_with(COLUMN_NAMES[id], text) &&
                    (field < 0 || COLUMN_NAMES[field].len > COLUMN_NAMES[id].len) { field = id; }
            }
            if open { ranges[ranges.len-1].field = field; }
            else { ranges.push(PatternPart { field: field, start: i, end: input.len }); }
            open = true;
        }
    }
    if text.len > 0 && !reading_field { finish_field(parts, values, text, field, primary); }
    let caret = if cursor < 0 { input.len } else { min(cursor, input.len) };
    for r in ranges {
        if caret > r.end { continue; }
        if caret >= r.start { result.active = r.field; }
        break;
    }
    // Group repeated filters in encounter order and retain byte ranges for
    // every column, including fields that were absent from the query.
    for id in FIELD_COUNT {
        result.offsets[id] = result.bytes.len;
        var seen = false;
        for part in parts {
            if part.field != id { continue; }
            if seen { result.bytes.push(' '); }
            result.bytes.append(values[part.start..part.end]);
            seen = true;
        }
        if seen { result.present |= 1 << id; }
    }
    result.offsets[FIELD_COUNT] = result.bytes.len;
}

fn global_query(input: const u8[:], contents: u8[>..]&, path: u8[>..]&,
                cursor: i64 = -1) -> bool {
    var c = Columns {};
    parse_columns(Table.Search, input, c, cursor);
    contents.clear(); contents.append(column_pattern(c, CONTENTS));
    path.clear(); path.append(column_pattern(c, PATH));
    c.active == PATH
}

// Even a one-column picker accepts named fields and escaped percent
// signs. Use the same parsed pattern for scoring and match highlights.
fn file_query(input: const u8[:], out: u8[>..]&) {
    if find(input, "%") < 0 && find(input, "\\") < 0 {
        out.clear();
        out.append(if ends_with(input, " ") { input[..input.len-1] } else { input });
        return;
    }
    service_query(Table.Files, input, out);
}

fn service_query(table: Table, input: const u8[:], primary: u8[>..]&) {
    var c = Columns {};
    parse_columns(table, input, c);
    primary.clear();
    primary.append(column_pattern(c, primary_column(columns(table))));
}

// Queries which differ only in separators or in an unfinished column name
// filter the same rows. Compare their fields before starting over.
fn query_fields(table: Table, input: const u8[:], out: u8[>..]&) {
    var c = Columns {};
    parse_columns(table, input, c);
    out.clear();
    for id in FIELD_COUNT {
        if (c.present >> id) & 1 == 0 { continue; }
        out.push(id as u8);
        out.append(column_pattern(c, id));
        out.push(0);
    }
}

fn column_end(row: const u8[:], start: i64, last: bool) -> i64 {
    if last { return row.len; }
    var end = start;
    while end < row.len && row[end] != '\t' { end += 1; }
    end
}

fn column_value(row: const u8[:], column: i64, count: i64) -> const u8[:] {
    var start = 0;
    for _ in column { start = min(row.len, column_end(row, start, false)+1); }
    row[start..column_end(row, start, column == count-1)]
}

// A matcher owns the query for one column at a time. Compact the
// surviving rows in place so subsequent fields never rescore rejects.
struct ColumnProgress {
    field: i64 = 0,
    at: i64 = 0,
    kept: i64 = 0,
    scored: bool[MAX_COLUMNS] = [false;MAX_COLUMNS],
    any: bool = false,
}
var column_progress = ColumnProgress {};
var column_patterns = Columns {};

fn column_pass(table: Table, choices: const u8[:], patterns: const Columns&,
               s: ColumnProgress&, rows: RankedRows&, matcher: fuzzy::Matcher&,
               candidates: i64[>..]&, filtered: u8[>..]&, deadline_ns: i64, selected: i64) -> bool {
    if rows.publishing { return publish_step(rows, choices, candidates, filtered, deadline_ns, selected); }
    if rows.next_byte < choices.len {
        var empty = fuzzy::Matcher {};
        let at, count = score_rows(empty, choices, rows.next_byte, rows.row, rows.matches, deadline_ns);
        rows.next_byte = at;
        rows.row = count;
        if at < choices.len { return true; }
    }
    let fields = columns(table);
    while s.field < fields.len {
        let i = s.field;
        if !s.scored[i] {
            let pattern = local_pattern(patterns, table, fields[i]);
            if pattern.len == 0 { s.field += 1; continue; }
            fuzzy::parse(matcher, pattern, column_paths(table));
            if matcher.atoms.len == 0 { s.field += 1; continue; }
            s.scored[i] = true;
            s.any = true;
        }
        while s.at < rows.matches.len {
            var m = rows.matches[s.at];
            let value = column_value(choices[m.start..m.end], i, fields.len);
            let hit = fuzzy::score(matcher, value, false, true);
            if hit >= 0 {
                m.score += hit;
                m.length += matcher.length;
                rows.matches[s.kept] = m;
                s.kept += 1;
            }
            s.at += 1;
            if deadline_ns > 0 && (s.at&63) == 0 && clock_ns() >= deadline_ns { return true; }
        }
        rows.matches.pop_n(rows.matches.len-s.kept);
        s.field += 1;
        s.at = 0;
        s.kept = 0;
    }
    if s.any {
        // Nucleo breaks equal scores by summed grapheme length including
        // unqueried fields, omitting columns with filtering disabled.
        while s.at < rows.matches.len {
            let m .= rows.matches[s.at];
            var pos = m.start;
            for field, i in fields {
                let end = column_end(choices[..m.end], pos, i == fields.len-1);
                if !s.scored[i] && (field != NAME || !dynamic_name(table)) {
                    if fuzzy::plain(choices[pos..end], true) { m.length += end-pos; }
                    else {
                        while pos < end {
                            m.length += 1;
                            pos = hx::next_grapheme(choices, pos, true);
                        }
                    }
                }
                pos = min(m.end, end+1);
            }
            s.at += 1;
            if deadline_ns > 0 && (s.at&63) == 0 && clock_ns() >= deadline_ns { return true; }
        }
        if rank_step(rows.matches, rows.added, rows.ranker, deadline_ns) { return true; }
    }
    return publish_step(rows, choices, candidates, filtered, deadline_ns, selected);
}

// Like filter_step, the foreground picker owns the stream. Its snapshot
// must remain immutable until completion or reset. A service reply can
// replace all rows even if its new labels have exactly the old byte size.
fn filter_columns_step(table: Table, choices: const u8[:], query: const u8[:],
                       candidates: i64[>..]&, filtered: u8[>..]&, reset: bool,
                       deadline_ns: i64, selected: i64 = 0) -> bool {
    if reset || !streamed.pending || streamed.valid || streamed.size != choices.len || streamed.query != query {
        cancel_filter();
        column_progress = ColumnProgress {};
        parse_columns(table, query, column_patterns);
        streamed.query.clear();
        streamed.query.append(query);
        streamed.size = choices.len;
        candidates.clear();
        filtered.clear();
    }
    let pending = column_pass(table, choices, column_patterns, column_progress, streamed, streamed_matcher,
                              candidates, filtered, deadline_ns, selected);
    streamed.pending = pending;
    return pending;
}

fn filter_columns(table: Table, choices: const u8[:], query: const u8[:],
                  candidates: i64[>..]&, filtered: u8[>..]&) {
    var patterns = Columns {};
    parse_columns(table, query, patterns);
    var s = ColumnProgress {};
    var rows = RankedRows {};
    var matcher = fuzzy::Matcher {};
    candidates.clear();
    filtered.clear();
    let _ = column_pass(table, choices, patterns, s, rows, matcher, candidates, filtered, 0, 0);
}
