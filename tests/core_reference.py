"""Optional Helix test adapters for the core differential suites.

Each adapter only invokes the reference crate and serializes its public
results. It runs in a temporary directory, using pre-built dependencies.
"""

import json
import os
import subprocess

CORE = r"""
use helix_core::{
    doc_formatter::TextFormat, movement::*, regex::RegexBuilder,
    text_annotations::TextAnnotations, wrap::reflow_hard_wrap, Range, RopeSlice,
};
use std::io::{self, Read, Write};
use helix_core::{Selection, selection::split_on_newline, textobject::*};
use helix_core::{Rope, auto_pairs::*, comment::*, syntax::config::BlockCommentToken};
use helix_core::{increment, case_conversion::*, indent::{auto_detect_indent_style, IndentStyle}};

fn movement(op: usize, code: &str, text: &str) -> (usize,usize) {
    let input = RopeSlice::from(text);
    let params: Vec<usize> = code.split(',').map(|s| s.parse().unwrap()).collect();
    let r = Range::new(input.byte_to_char(params[0]), input.byte_to_char(params[1]));
    let count = params[2];
    let words = [
        move_next_word_start, move_next_word_end, move_prev_word_start, move_prev_word_end,
        move_next_long_word_start, move_next_long_word_end,
        move_prev_long_word_start, move_prev_long_word_end,
        move_next_sub_word_start, move_next_sub_word_end,
        move_prev_sub_word_start, move_prev_sub_word_end,
    ];
    let dir = if op % 4 < 2 { Direction::Forward } else { Direction::Backward };
    let behavior = if op % 2 == 1 { Movement::Extend } else { Movement::Move };
    let fmt = TextFormat { tab_width: 4, ..Default::default() };
    let mut ann = TextAnnotations::default();
    let res = match op {
        0..=11 => words[op](input,r,count),
        12..=15 => move_horizontally(input,r,dir,count,behavior,&fmt,&mut ann),
        16..=19 => move_vertically(input,r,dir,count,behavior,&fmt,&mut ann),
        20..=21 => move_next_paragraph(input,r,count,behavior),
        _ => move_prev_paragraph(input,r,count,behavior),
    };
    (input.char_to_byte(res.anchor), input.char_to_byte(res.head))
}

fn object(op: usize, code: &str, text: &str) -> (usize,usize) {
    let input = RopeSlice::from(text);
    let params: Vec<usize> = code.split(',').map(|s| s.parse().unwrap()).collect();
    let r = Range::new(input.byte_to_char(params[0]), input.byte_to_char(params[1]));
    let t = if op % 2 == 1 { TextObject::Around } else { TextObject::Inside };
    let count = params[2];
    let pairs = ['(','[','{','<','«','"','\'','|'];
    let res = match op {
        0..=3 => textobject_word(input,r,t,count,op >= 2),
        4..=5 => textobject_paragraph(input,r,t,count),
        6..=21 => textobject_pair_surround(None,input,r,t,pairs[op/2-3],count),
        _ => textobject_pair_surround_closest(None,input,r,t,count),
    };
    (input.char_to_byte(res.anchor), input.char_to_byte(res.head))
}

fn selection(op: usize, code: &str, text: &str) -> Selection {
    let input = RopeSlice::from(text);
    let (primary,ranges) = code.split_once(',').unwrap();
    let sel = Selection::new(ranges.split(';').map(|pair| {
        let (a,b) = pair.split_once(',').unwrap();
        Range::new(input.byte_to_char(a.parse().unwrap()), input.byte_to_char(b.parse().unwrap()))
    }).collect(),primary.parse().unwrap());
    match op {
        1 => sel.merge_ranges(),
        2 => sel.merge_consecutive_ranges(),
        3 => sel.ensure_invariants(input),
        4 => split_on_newline(input,&sel),
        _ => sel,
    }
}

fn edit_list(doc: &Rope, changes: &helix_core::ChangeSet, out: &mut impl Write) -> io::Result<()> {
    for (from,to,insert) in changes.changes_iter() {
        write!(out,"{}:{}:{};",doc.char_to_byte(from),doc.char_to_byte(to),insert.as_deref().unwrap_or(""))?;
    }
    Ok(())
}

fn edits(code: &str, text: &str, out: &mut impl Write) -> io::Result<()> {
    use helix_core::{Assoc::*, Tendril, Transaction};
    let mut parts = text.split('\x01');
    let original = parts.next().unwrap();
    let doc = Rope::from_str(original);
    let at = |s: &str| doc.byte_to_char(s.parse().unwrap());
    let mut fields = code.split('|');
    let mut list: Vec<_> = fields.next().unwrap().split(';').map(|edit| {
        let (a,b) = edit.split_once(':').unwrap();
        let insert = parts.next().unwrap();
        (at(a),at(b),(!insert.is_empty()).then(|| Tendril::from(insert)))
    }).collect();
    // helix-lsp sorts the edits of a server in the same way.
    list.sort_by_key(|edit| edit.0);
    let tx = Transaction::change(&doc,list.into_iter());
    let mut buffer = doc.clone();
    assert!(tx.apply(&mut buffer));
    edit_list(&doc,tx.changes(),out)?;
    let places: Vec<_> = fields.next().unwrap().split(',').map(at).collect();
    for assoc in [Before,After,AfterSticky,BeforeSticky,BeforeWord,AfterWord] {
        let mut mapped = places.clone();
        tx.changes().update_positions(mapped.iter_mut().map(|pos| (pos,assoc)));
        write!(out,"/")?;
        for pos in mapped { write!(out,"{},",buffer.char_to_byte(pos))?; }
    }
    let ranges = selection(3,fields.next().unwrap(),original);
    let ranges = ranges.map(tx.changes()).ensure_invariants(buffer.slice(..));
    write!(out,"/{}",ranges.primary_index())?;
    for r in &ranges { write!(out,";{},{}",buffer.char_to_byte(r.anchor),buffer.char_to_byte(r.head))?; }
    write!(out,"/{buffer}/")?;
    edit_list(&buffer,tx.invert(&doc).changes(),out)
}

// An operation applies to the document and the selections left by the
// previous one, as SelectionDidChange and DocumentDidChange see them.
fn sessions(starts: &str, text: &str, out: &mut impl Write) -> io::Result<()> {
    use helix_core::{movement::Direction, snippets::*, Transaction};
    let mut ops = text.split('\x01');
    let mut doc = Rope::from_str(ops.next().unwrap());
    let starts = starts.split(',').map(|start| Range::point(start.parse().unwrap()));
    let mut sel = Selection::new(starts.collect(),0);
    let mut active: Option<ActiveSnippet> = None;
    for op in ops {
        let (kind,arg) = op.split_at(1);
        let mut inserted = None;
        let mut tx = Transaction::new(&doc);
        match kind {
            "I" => {
                let mut ctx = SnippetRenderCtx {
                    resolve_var: Box::new(|_| None), tab_width: 4,
                    indent_style: IndentStyle::Spaces(4), line_ending: "\n",
                };
                let parsed = Snippet::parse(arg).unwrap();
                let result = parsed.render(&doc,&sel,|r| (r.from(),r.to()),&mut ctx);
                tx = result.0;
                inserted = Some((result.2.first_selection(Direction::Forward,sel.primary_index()),result.2));
            }
            _ if active.is_none() => break,
            "N" => {
                let (ranges,last) = active.as_mut().unwrap().next_tabstop(&sel);
                sel = ranges;
                if last { active = None; }
            }
            "P" => match active.as_mut().unwrap().prev_tabstop(&sel) {
                Some(ranges) => sel = ranges,
                None => active = None,
            },
            "T" => tx = Transaction::insert(&doc,&sel,arg.into()),
            "D" => tx = active.as_ref().unwrap().delete_placeholder(&doc),
            _ => {
                let mut fields = arg.splitn(3,',');
                let start = fields.next().unwrap().parse::<usize>().unwrap() % (doc.len_chars()+1);
                let size: usize = fields.next().unwrap().parse().unwrap();
                let insert = fields.next().unwrap();
                let insert = (!insert.is_empty()).then(|| insert.into());
                tx = Transaction::change(&doc,std::iter::once((start,doc.len_chars().min(start+size),insert)));
            }
        }
        if !tx.changes().is_empty() {
            if active.as_mut().is_some_and(|snippet| snippet.map(tx.changes())) { active = None; }
            sel = sel.map(tx.changes());
            assert!(tx.apply(&mut doc));
        }
        if let Some((ranges,snippet)) = inserted {
            sel = ranges;
            active = match active.take() {
                Some(outer) => outer.insert_subsnippet(snippet),
                None => ActiveSnippet::new(snippet),
            };
        }
        write!(out,"{}",sel.primary_index())?;
        for r in &sel { write!(out,";{},{}",r.from(),r.to())?; }
        write!(out,"/")?;
        if active.as_ref().is_some_and(|snippet| !snippet.is_valid(&sel)) { active = None; }
        if active.is_none() { write!(out,"!")?; }
    }
    write!(out,"{doc}")
}

#[allow(deprecated)]
fn positions(op: usize, code: &str, text: &str, out: &mut impl Write) -> io::Result<()> {
    use helix_core::{coords_at_pos, graphemes::*, line_ending::*, pos_at_coords, pos_at_visual_coords};
    use helix_core::{visual_coords_at_pos, GraphemePositionCache, Position};
    use helix_stdx::rope::RopeSliceExt;
    let doc = Rope::from_str(text);
    let input = doc.slice(..);
    let (a,b) = code.split_once(',').unwrap();
    let (a,b): (usize,usize) = (a.parse().unwrap(),b.parse().unwrap());
    let pos = Position::new(a,b);
    match op {
        0 => {
            let (mut p, mut col) = (0,0);
            for g in input.graphemes() {
                let g = g.to_string();
                let width = Grapheme::new(g.as_str().into(),col,4).width();
                write!(out,"{p}:{width},")?;
                p += g.len();
                col += width;
            }
        }
        1 => {
            let at = input.byte_to_char(a);
            let pos = coords_at_pos(input,at);
            let visual = visual_coords_at_pos(input,at,4);
            assert_eq!(pos,GraphemePositionCache::default().coords_at_pos(input,at));
            write!(out,"{},{},{},{}",pos.row,pos.col,visual.row,visual.col)?;
        }
        2 | 3 => write!(out,"{}",input.char_to_byte(pos_at_coords(input,pos,op == 3)))?,
        4 => write!(out,"{}",input.char_to_byte(pos_at_visual_coords(input,pos,4)))?,
        _ => {
            let pos = pos.traverse(&text.into());
            let end = input.char_to_byte(rope_end_without_line_ending(&input));
            let eol = auto_detect_line_ending(&doc).unwrap_or(NATIVE_LINE_ENDING);
            write!(out,"{},{},{end},{}",pos.row,pos.col,eol.as_str().len())?;
        }
    }
    Ok(())
}

fn batches(op: usize, code: &str, text: &str, out: &mut impl Write) -> io::Result<()> {
    let input = RopeSlice::from(text);
    let (count,rest) = code.split_once(',').unwrap();
    let n: usize = count.parse().unwrap();
    let sel = selection(3,rest,text);
    let chars = ['(','[','{','<','«','"','\'','|'];
    let params = |r: &Range| format!("{},{},{n}",input.char_to_byte(r.anchor),input.char_to_byte(r.head));
    let show = |r: Range| (input.char_to_byte(r.anchor),input.char_to_byte(r.head));
    if op >= 40 && (op-40) % 3 == 2 {
        let ch = chars.get((op-40)/3).copied();
        match helix_core::surround::get_surround_pos(None,input,&sel,ch,n) {
            Ok(list) => for pos in list { write!(out,";{}",input.char_to_byte(pos))?; },
            Err(e) => write!(out,"{e}")?,
        }
        return Ok(());
    }
    for r in &sel {
        let (anchor,head) = match op {
            0..=11 => movement(op,&params(r),text),
            12..=23 => {
                let word = movement(op-12,&params(r),text);
                let word = Range::new(input.byte_to_char(word.0),input.byte_to_char(word.1));
                show(r.put_cursor(input,word.cursor(input),true))
            }
            24..=27 => movement(op-12,&params(r),text),
            28..=31 => movement(op-8,&params(r),text),
            32..=35 => object(op-32,&params(r),text),
            36..=37 => object(op-32,&params(r),text),
            38..=39 => {
                let pos = helix_core::match_brackets::find_matching_bracket_plaintext(input,r.cursor(input));
                show(pos.map_or(*r,|at| r.put_cursor(input,at,op == 39)))
            }
            _ => object(6+(op-40)/3*2+(op-40)%3,&params(r),text),
        };
        write!(out,";{anchor},{head}")?;
    }
    Ok(())
}

fn comments(op: usize, code: &str, text: &str, out: &mut impl Write) -> io::Result<()> {
    let mut doc = Rope::from_str(text);
    let sel = selection(3,code,text);
    if op == 0 {
        for range in &split_lines_of_selection(doc.slice(..),&sel) {
            write!(out,";{},{}",doc.char_to_byte(range.anchor),doc.char_to_byte(range.head))?;
        }
        return Ok(());
    }
    let tokens = [
        BlockCommentToken::default(),
        BlockCommentToken { start: "/**".into(), end: "*/".into() },
        BlockCommentToken { start: "<!--".into(), end: "-->".into() },
    ];
    let tx = match op {
        1 => toggle_line_comments(&doc,&sel,Some("//")),
        2 => toggle_line_comments(&doc,&sel,Some("§")),
        _ => toggle_block_comments(&doc,&sel,&tokens),
    };
    assert!(tx.apply(&mut doc));
    if let Some(result) = tx.selection() {
        for range in result {
            write!(out,";{},{}",doc.char_to_byte(range.anchor),doc.char_to_byte(range.head))?;
        }
    }
    write!(out,":{doc}")
}

fn pairs(n: usize, code: &str, text: &str, out: &mut impl Write) -> io::Result<()> {
    let mut doc = Rope::from_str(text);
    let (a,b) = code.split_once(',').unwrap();
    let r = Range::new(doc.byte_to_char(a.parse().unwrap()),doc.byte_to_char(b.parse().unwrap()));
    let pairs = AutoPairs::default();
    let result = if n == 0 {
        let Some(((a,b),res)) = hook_delete(&doc,&r,&pairs) else { return Ok(()) };
        doc.remove(a..b);
        res
    } else {
        let ch = char::from_u32(n as u32).unwrap();
        let Some(((at,_,insert),res)) = hook_insert(&doc,&r,ch,&pairs) else { return Ok(()) };
        if let Some(s) = insert { doc.insert(at,&s); }
        res
    };
    let sel = Selection::single(result.anchor,result.head).ensure_invariants(doc.slice(..));
    let r = sel.primary();
    write!(out,"{},{}:{doc}",doc.char_to_byte(r.anchor),doc.char_to_byte(r.head))
}

fn main() -> io::Result<()> {
    let mut buf = String::new();
    io::stdin().read_to_string(&mut buf)?;
    let mut out = io::BufWriter::new(io::stdout());
    for line in buf.split_terminator('\0') {
        let (kind,rest) = line.split_once('\t').unwrap();
        let (num,rest) = rest.split_once('\t').unwrap();
        if kind == "I" {
            let amount: i64 = num.parse().unwrap();
            let result = increment::integer(rest,amount).or_else(|| increment::date_time(rest,amount));
            write!(out,"{}\0",result.unwrap_or_default())?;
            continue;
        }
        let n: usize = num.parse().unwrap();
        if kind == "W" {
            write!(out,"{}",reflow_hard_wrap(rest,n))?;
        } else if kind == "C" {
            let (params,text) = rest.split_once('\t').unwrap();
            comments(n,params,text,&mut out)?;
        } else if kind == "Q" {
            let (params,text) = rest.split_once('\t').unwrap();
            positions(n,params,text,&mut out)?;
        } else if kind == "T" {
            let (params,text) = rest.split_once('\t').unwrap();
            edits(params,text,&mut out)?;
        } else if kind == "N" {
            let (params,text) = rest.split_once('\t').unwrap();
            sessions(params,text,&mut out)?;
        } else if kind == "B" {
            let (params,text) = rest.split_once('\t').unwrap();
            batches(n,params,text,&mut out)?;
        } else if kind == "P" {
            let (params,text) = rest.split_once('\t').unwrap();
            pairs(n,params,text,&mut out)?;
        } else if kind == "D" {
            let style = match auto_detect_indent_style(&Rope::from_str(rest)) {
                Some(IndentStyle::Tabs) => 0,
                Some(IndentStyle::Spaces(n)) => n as i32,
                _ => -1,
            };
            write!(out,"{style}")?;
        } else if kind == "K" {
            let s = match n {
                0 => to_pascal_case(rest.chars()).to_string(),
                1 => to_camel_case(rest.chars()).to_string(),
                2 => rest.to_lowercase(),
                _ => rest.to_uppercase(),
            };
            write!(out,"{s}")?;
        } else if kind == "O" {
            let (params,text) = rest.split_once('\t').unwrap();
            let (anchor,head) = object(n,params,text);
            write!(out,"{anchor},{head}")?;
        } else if kind == "S" {
            let (params,text) = rest.split_once('\t').unwrap();
            let sel = selection(n,params,text);
            let input = RopeSlice::from(text);
            write!(out,"{}",sel.primary_index())?;
            for range in &sel {
                write!(out,";{},{}",input.char_to_byte(range.anchor),input.char_to_byte(range.head))?;
            }
        } else if kind == "M" {
            let (params,text) = rest.split_once('\t').unwrap();
            let (anchor,head) = movement(n,params,text);
            write!(out,"{anchor},{head}")?;
        } else {
            let (pattern,text) = rest.split_once('\t').unwrap();
            let re = RegexBuilder::new(pattern).multi_line(true).crlf(n != 0).build();
            if let Ok(re) = re {
                for hit in re.captures_iter(text) {
                    for (i,c) in hit.iter().enumerate() {
                        if i > 0 { write!(out,":")?; }
                        if let Some(c) = c { write!(out,"{},{}",c.start(),c.end())?; }
                        else { write!(out,"-1,-1")?; }
                    }
                    write!(out,";")?;
                }
            } else {
                write!(out,"!")?;
            }
        }
        write!(out,"\0")?;
    }
    out.flush()
}
"""

FUZZY = r"""
use nucleo_matcher::{pattern::{CaseMatching,Normalization,Pattern}, Matcher, Utf32Str};
use unicode_segmentation::UnicodeSegmentation;
use std::io::{BufRead,stdin};

fn ranking() {
    let mut matcher = nucleo::Nucleo::new(
        nucleo::Config::DEFAULT.match_paths(), std::sync::Arc::new(|| {}), Some(1), 1,
    );
    let injector = matcher.injector();
    let mut previous = String::new();
    for line in stdin().lock().lines().map(Result::unwrap) {
        let mut fields = line.split('\t');
        let query = fields.next().unwrap();
        for label in fields.filter(|s| !s.is_empty()) {
            injector.push(injector.injected_items(), |_, cols| cols[0] = label.into());
        }
        if previous != query {
            matcher.pattern.reparse(0, query, CaseMatching::Smart, Normalization::Smart,
                                    query.starts_with(&previous));
            previous = query.to_string();
        }
        while matcher.tick(100).running {}
        let result: Vec<_> = matcher.snapshot().matched_items(..)
            .map(|item| item.data.to_string()).collect();
        println!("{}", result.join(","));
    }
}

fn mappings() {
    for ch in (0..=0x10ffff).filter_map(char::from_u32) {
        let folded = nucleo_matcher::chars::to_lower_case(ch);
        let normalized = nucleo_matcher::chars::normalize(ch);
        if folded != ch || normalized != ch {
            println!("{}\t{}\t{}",ch as u32,folded as u32,normalized as u32);
        }
    }
}

fn main() {
    if std::env::args().nth(1).as_deref() == Some("--mappings") { return mappings(); }
    if std::env::args().nth(1).as_deref() == Some("--ranking") { return ranking(); }
    let mut matcher = Matcher::default();
    let paths = std::env::args().nth(1).as_deref() == Some("--path-indices");
    let completion = std::env::args().nth(1).as_deref() == Some("--completion");
    if completion {
        // Forward debug assertions as explicit rows. The caller checks
        // their exact positions and a separate release output digest.
        std::panic::set_hook(Box::new(|_| {}));
    }
    matcher.config.prefer_prefix = completion || std::env::args().nth(1).as_deref() == Some("--prefix-indices");
    let mut display = Matcher::default();
    if paths {
        matcher.config = nucleo_matcher::Config::DEFAULT.match_paths();
        display.config.set_match_paths();
    }
    let mut buf = Vec::new();
    for line in stdin().lock().lines().map(Result::unwrap) {
        let (query,word) = line.split_once('\t').unwrap();
        if completion {
            use nucleo_matcher::pattern::{Atom,AtomKind};
            let atom = Atom::new(query,CaseMatching::Ignore,Normalization::Smart,AtomKind::Fuzzy,false);
            let label = Utf32Str::new(word,&mut buf);
            let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(
                || atom.score(label,&mut matcher)
            ));
            match result {
                Ok(score) => println!("{}",score.map_or(-1,i64::from)),
                Err(_) => {
                    println!("panic");
                    matcher = Matcher::default();
                    matcher.config.prefer_prefix = true;
                }
            }
            continue;
        }
        let p = Pattern::parse(query,CaseMatching::Smart,Normalization::Smart);
        let mut indices = Vec::new();
        let label = Utf32Str::new(word,&mut buf);
        let score = if paths {
            let _ = p.indices(label,&mut display,&mut indices);
            p.score(label,&mut matcher)
        } else {
            p.indices(label,&mut matcher,&mut indices)
        };
        indices.sort();
        indices.dedup();
        print!("{}",score.map_or(-1,i64::from));
        if score.is_some() {
            let offsets: Vec<_> = word.grapheme_indices(true).map(|p| p.0).collect();
            for i in indices {
                print!(",{}", offsets[i as usize]);
            }
        }
        println!();
    }
}
"""


NEWLINES = r"""
use helix_core::{
    indent::{indent_for_newline, IndentStyle},
    syntax::config::IndentationHeuristic, Rope, Syntax,
};
use std::io::{self, Read, Write};
fn main() -> io::Result<()> {
    let loader = helix_core::config::default_lang_loader();
    let mut buf = String::new();
    io::stdin().read_to_string(&mut buf)?;
    let mut out = io::BufWriter::new(io::stdout());
    for line in buf.split_terminator('\0') {
        let (lang,rest) = line.split_once('\t').unwrap();
        let (width,rest) = rest.split_once('\t').unwrap();
        let (points,content) = rest.split_once('\t').unwrap();
        let language = loader.language_for_name(lang).unwrap();
        let doc = Rope::from_str(content);
        let text = doc.slice(..);
        let style = match width {
            "0" => IndentStyle::Tabs,
            _ => IndentStyle::Spaces(width.parse().unwrap()),
        };
        let syntax = Syntax::new(text,language,&loader).unwrap();
        for p in points.split(',') {
            let at = text.byte_to_char(p.parse().unwrap());
            let row = text.char_to_line(at);
            for h in [IndentationHeuristic::TreeSitter,IndentationHeuristic::Hybrid] {
                let indent = indent_for_newline(&loader,Some(&syntax),&h,&style,4,text,row,at,row);
                write!(out,"{}\0",indent)?;
            }
        }
    }
    out.flush()
}
"""


SYNTAX = r"""
use helix_core::{
    match_brackets,
    movement::{self, Direction, Movement},
    object::*,
    textobject::{self, TextObject},
    Range, Rope, Selection, Syntax,
};
use std::io::{self, Read, Write};
fn main() -> io::Result<()> {
    let loader = helix_core::config::default_lang_loader();
    let mut buf = String::new();
    io::stdin().read_to_string(&mut buf)?;
    let mut out = io::BufWriter::new(io::stdout());
    for line in buf.split_terminator('\0') {
        let (lang, rest) = line.split_once('\t').unwrap();
        let (points, content) = rest.split_once('\t').unwrap();
        let language = loader.language_for_name(lang).unwrap();
        let doc = Rope::from_str(content);
        let text = doc.slice(..);
        let syntax = Syntax::new(text, language, &loader).unwrap();
        let to_byte = |c: usize| text.char_to_byte(c.min(text.len_chars()));
        for pair in points.split(';') {
            let (a, b) = pair.split_once(',').unwrap();
            let a = text.byte_to_char(a.parse().unwrap());
            let b = text.byte_to_char(b.parse().unwrap());
            let r = Range::new(a, b);
            for f in [
                expand_selection,
                shrink_selection,
                select_next_sibling,
                select_prev_sibling,
                select_all_children,
                select_all_siblings,
            ] {
                let sel = f(&syntax, text, Selection::single(a, b));
                for (idx, r) in sel.iter().enumerate() {
                    if idx > 0 {
                        write!(out, ";")?;
                    }
                    write!(out, "{},{}", to_byte(r.anchor), to_byte(r.head))?;
                }
                write!(out, "\t")?;
            }
            for d in [Direction::Forward, Direction::Backward] {
                for how in [Movement::Move, Movement::Extend] {
                    let s = movement::move_parent_node_end(
                        &syntax,
                        text,
                        Selection::single(a, b),
                        d,
                        how,
                    );
                    let rr = s.primary();
                    write!(out, "{},{}\t", to_byte(rr.anchor), to_byte(rr.head))?;
                }
            }
            for f in [
                match_brackets::find_matching_bracket,
                match_brackets::find_matching_bracket_fuzzy,
            ] {
                let pos = f(&syntax, text, r.cursor(text));
                write!(out, "{}\t", pos.map_or(-1, |c| to_byte(c) as i64))?;
            }
            for ch in ['\0', '(', '[', '{', '<', '"', '\'', '|', '\u{60}'] {
                for n in 1..=2 {
                    let rr = if ch == '\0' {
                        textobject::textobject_pair_surround_closest(
                            Some(&syntax),
                            text,
                            r,
                            TextObject::Around,
                            n,
                        )
                    } else {
                        textobject::textobject_pair_surround(
                            Some(&syntax),
                            text,
                            r,
                            TextObject::Around,
                            ch,
                            n,
                        )
                    };
                    write!(out, "{},{}\t", to_byte(rr.anchor), to_byte(rr.head))?;
                }
            }
            for obj in [
                "function",
                "class",
                "parameter",
                "comment",
                "test",
                "entry",
                "xml-element",
            ] {
                for kind in [TextObject::Inside, TextObject::Around] {
                    let rr =
                        textobject::textobject_treesitter(text, r, kind, obj, &syntax, &loader, 1);
                    write!(out, "{},{}\t", to_byte(rr.anchor), to_byte(rr.head))?;
                }
                for d in [Direction::Forward, Direction::Backward] {
                    let rr = movement::goto_treesitter_object(text, r, obj, d, &syntax, &loader, 1);
                    write!(out, "{},{}\t", to_byte(rr.anchor), to_byte(rr.head))?;
                }
            }
            writeln!(out)?;
        }
    }
    out.flush()
}
"""


def linked_libraries(deps, lib, entries, parents):
    """Match the target dependency when Cargo also built a host copy."""
    def fingerprint(path):
        crate, suffix = path.stem[3:].rsplit("-", 1)
        for package in (crate, crate.replace("_", "-")):
            item = deps.parent / ".fingerprint" / f"{package}-{suffix}" / f"lib-{crate}"
            if item.is_file():
                return item

    for parent in parents:
        path = fingerprint(parent)
        if path is None or not path.with_suffix(".json").exists():
            continue
        metadata = json.loads(path.with_suffix(".json").read_bytes())
        for _, name, _, number in metadata.get("deps", []):
            if name != lib:
                continue
            tag = number.to_bytes(8, "little").hex()
            matched = [entry for entry in entries if (fp := fingerprint(entry)) and fp.read_text() == tag]
            if matched:
                return matched
    return entries


def compile_adapter(deps, tmp, name, source, libraries):
    path = tmp / f"{name}.rs"
    path.write_text(source)
    cmd = [
        os.environ.get("RUSTC", "rustc"),
        "--edition=2021",
        "-L",
        f"dependency={deps}",
    ]
    selected = []
    for lib in libraries:
        entries = list(deps.glob(f"lib{lib}-*.rlib"))
        if len(entries) > 1:
            entries = linked_libraries(deps, lib, entries, selected)
        if len(entries) != 1:
            raise ValueError(f"{deps} needs exactly one compiled {lib} library")
        selected.append(entries[0])
        cmd.extend(["--extern", f"{lib}={entries[0]}"])
    subprocess.run([*cmd, path, "-o", tmp / name], cwd=tmp, check=True)
    return tmp / name


def compile_adapters(deps, tmp):
    return (
        compile_adapter(deps, tmp, "core_cases", CORE, ["helix_core", "helix_stdx"]),
        compile_adapter(
            deps, tmp, "fuzzy_cases", FUZZY, ["nucleo", "nucleo_matcher", "unicode_segmentation"]
        ),
    )


def native_adapter(deps, tmp, env, name, source, extras=()):
    from pathlib import Path

    reference = compile_adapter(deps, tmp, name, source, ["helix_core", *extras])
    (tmp / "grammars").symlink_to(Path(env["GOOSE_HELIX_RUNTIME"]).resolve() / "grammars")
    (tmp / "queries").symlink_to(
        Path(__file__).resolve().parents[1] / "runtime/queries"
    )
    env["HELIX_RUNTIME"] = str(tmp)
    return reference


INSPECT = r"""
use helix_core::{indent, syntax, Range, Rope, Syntax};
use helix_view::theme::DEFAULT_THEME;
use std::io::{self, Read, Write};

fn main() -> io::Result<()> {
    let loader = helix_core::config::default_lang_loader();
    loader.set_scopes(DEFAULT_THEME.scopes().to_owned());
    let mut buf = String::new();
    io::stdin().read_to_string(&mut buf)?;
    let mut out = io::BufWriter::new(io::stdout());
    for line in buf.split_terminator('\0') {
        let (lang, rest) = line.split_once('\t').unwrap();
        let (points, content) = rest.split_once('\t').unwrap();
        let doc = Rope::from_str(content);
        let text = doc.slice(..);
        let syntax = loader.language_for_name(lang).and_then(|id| Syntax::new(text, id, &loader).ok());
        for pair in points.split(';') {
            let (a, b) = pair.split_once(',').unwrap();
            let a = a.parse::<usize>().unwrap();
            let b = b.parse::<usize>().unwrap();
            let cursor = Range::new(text.byte_to_char(a), text.byte_to_char(b)).cursor(text);
            let pos = text.char_to_byte(cursor) as u32;
            write!(out, "```json\n{:?}\n````\0", indent::get_scopes(syntax.as_ref(), text, cursor))?;
            let Some(syntax) = syntax.as_ref() else {
                write!(out, "'tree-sitter-layers': Syntax information is not available\0\0\0")?;
                continue;
            };
            for (idx, layer) in syntax.layers_for_byte_range(pos, pos).enumerate() {
                if idx > 0 { write!(out, ", ")?; }
                write!(out, "{}",loader.language(syntax.layer(layer).language).config().language_id)?;
            }
            write!(out, "\0")?;
            if let Some(node) = syntax.descendant_for_byte_range(a.min(b) as u32, a.max(b) as u32) {
                let mut tree = String::new();
                syntax::pretty_print_tree(&mut tree,node).unwrap();
                write!(out, "```tsq\n{tree}\n```")?;
            }
            write!(out, "\0")?;
            let mut query = syntax.highlighter(text, &loader, 0..text.len_bytes() as u32);
            let mut marks = Vec::new();
            while query.next_event_offset() <= pos {
                let (event, additions) = query.advance();
                if event == syntax::HighlightEvent::Refresh { marks.clear(); }
                marks.extend(additions);
            }
            for (idx, mark) in marks.into_iter().enumerate() {
                if idx > 0 { write!(out, ", ")?; }
                write!(out, "{}",DEFAULT_THEME.scope(mark))?;
            }
            write!(out, "\0")?;
        }
    }
    out.flush()
}
"""


WORKSPACE = r"""
use grep_regex::{RegexMatcherBuilder, RegexMatcher};
use grep_searcher::{sinks, BinaryDetection, SearcherBuilder};
use helix_core::editor_config::EditorConfig;
use helix_core::syntax::config::{FileType,GlobSet};
use ignore::gitignore::{Gitignore, GitignoreBuilder};
use std::io::{self, Read, Write};
fn main() -> io::Result<()> {
    let mut buffer = String::new();
    io::stdin().read_to_string(&mut buffer)?;
    let mut out = io::BufWriter::new(io::stdout());
    let default_searcher = SearcherBuilder::new().binary_detection(BinaryDetection::quit(b'\x00')).multi_line(true).build();
    let mut searcher = default_searcher.clone();
    let mut expressions: [Option<(&str,Option<RegexMatcher>)>;2] = [None,None];
    let mut ignores: Option<(&str,Gitignore)> = None;
    let mut section: Option<&str> = None;
    let mut language: Option<(&str,Option<GlobSet>)> = None;
    let root = std::env::current_dir()?;
    for row in buffer.split_terminator('\0') {
        let (mode, rest) = row.split_once('\t').unwrap();
        let (pattern, text) = rest.split_once('\t').unwrap();
        if mode == "E" {
            if section != Some(pattern) {
                std::fs::write(root.join(".editorconfig"),format!("root = true\n[{pattern}]\ntrim_trailing_whitespace = true\n"))?;
                section = Some(pattern);
            }
            let cfg = EditorConfig::find(&root.join(text));
            write!(out,"{}",cfg.trim_trailing_whitespace.unwrap_or(false) as u8)?;
        } else if mode == "L" {
            if language.as_ref().map(|(p,_)| *p) != Some(pattern) {
                let t = serde_json::from_value::<FileType>(serde_json::json!({"glob":pattern}));
                let matcher = match t {
                    Ok(FileType::Glob(glob)) => serde_json::from_value(serde_json::json!([glob.glob()])).ok(),
                    _ => None,
                };
                language = Some((pattern,matcher));
            }
            let matched = language.as_ref().unwrap().1.as_ref().is_some_and(|g| g.is_match(text));
            write!(out,"{}",matched as u8)?;
        } else if mode == "G" || mode == "D" {
            if ignores.as_ref().map(|(p,_)| *p) != Some(pattern) {
                let mut builder = GitignoreBuilder::new("");
                for line in pattern.lines() { let _ = builder.add_line(None,line); }
                ignores = Some((pattern,builder.build().unwrap()));
            }
            let matched = ignores.as_ref().unwrap().1.matched(text,mode == "D");
            write!(out,"{}",matched.is_ignore() as u8)?;
        } else {
            let smart = mode == "1";
            let slot = &mut expressions[smart as usize];
            if slot.as_ref().map(|(p,_)| *p) != Some(pattern) {
                *slot = Some((pattern,RegexMatcherBuilder::new().case_smart(smart).multi_line(true).build(pattern).ok()));
            }
            if let Some((_,Some(matcher))) = slot {
                let sink = sinks::UTF8(|start, block| {
                    let first = start as usize - 1;
                    let last = first + block.lines().count() - 1;
                    write!(out,"{first},{last};")?;
                    Ok(true)
                });
                if mode == "B" || mode == "Z" {
                    let bytes = (0..text.len()).step_by(2).map(|p| u8::from_str_radix(&text[p..p+2],16).unwrap()).collect::<Vec<_>>();
                    if mode == "Z" {
                        // Each large file starts with a fresh 64 KiB buffer.
                        let _ = default_searcher.clone().search_reader(&*matcher, bytes.as_slice(), sink);
                    } else {
                        let _ = searcher.search_reader(&*matcher, bytes.as_slice(), sink);
                    }
                } else {
                    searcher.search_reader(&*matcher,text.as_bytes(),sink)?;
                }
            } else {
                write!(out,"!")?;
            }
        }
        write!(out,"\0")?;
    }
    out.flush()
}
"""


WALK = r"""
use ignore::{types::TypesBuilder, WalkBuilder};
use std::env;
use std::path::PathBuf;
fn main() {
    let args = env::args().collect::<Vec<_>>();
    let root = PathBuf::from(&args[1]);
    let mode = args[2].as_str();
    let raw = args.get(3).is_some_and(|s| s == "raw");
    let mut emitted = false;
    let mut show = |path: &std::path::Path, dir: bool| {
        if raw {
            use std::io::Write;
            let mut out = std::io::stdout().lock();
            if emitted { out.write_all(b"\0").unwrap(); }
            out.write_all(path.as_os_str().as_encoded_bytes()).unwrap();
            if dir { out.write_all(b"/").unwrap(); }
            emitted = true;
        } else {
            println!("{}{}", path.to_string_lossy(), if dir { "/" } else { "" });
        }
    };
    let explorer = mode == "entries";
    let search = mode == "search";
    let hidden = !explorer && mode != "noignore" && mode != "show";
    let parents = !explorer && mode != "parents";
    let ignore = !explorer && mode != "noignore" && mode != "gitonly";
    let git_ignore = !explorer && mode != "noignore" && mode != "globalonly";
    let git_global = !explorer && mode != "gitonly";
    let git_exclude = !explorer && mode != "gitonly" && mode != "globalonly";
    let depth = if explorer || mode == "depth" {
        Some(1)
    } else {
        None
    };
    let follow = !explorer && mode != "nofollow";
    let dedup = !explorer && mode != "links";
    let config = PathBuf::from(env::var_os("XDG_CONFIG_HOME").unwrap()).join("helix/ignore");
    let mut walk = WalkBuilder::new(&root);
    walk.hidden(hidden)
        .parents(parents)
        .ignore(ignore)
        .follow_links(follow)
        .git_ignore(git_ignore)
        .git_global(git_global)
        .git_exclude(git_exclude)
        .sort_by_file_name(|a, b| a.cmp(b))
        .max_depth(depth)
        .add_custom_ignore_filename(config)
        .add_custom_ignore_filename(".helix/ignore");
    if !search {
        let mut types = TypesBuilder::new();
        types
            .add(
                "compressed",
                "*.{zip,gz,bz2,zst,lzo,sz,tgz,tbz2,lz,lz4,lzma,lzo,z,Z,xz,7z,rar,cab}",
            )
            .unwrap();
        types.negate("all");
        walk.types(types.build().unwrap());
    }
    if !explorer {
        let absolute = root.canonicalize().unwrap_or_else(|_| root.clone());
        walk.filter_entry(move |e| {
            if matches!(
                e.file_name().to_str(),
                Some(".git" | ".pijul" | ".jj" | ".hg" | ".svn")
            ) {
                return false;
            }
            if dedup && e.path_is_symlink() {
                return e
                    .path()
                    .canonicalize()
                    .ok()
                    .is_some_and(|p| !p.starts_with(&absolute));
            }
            true
        });
    }
    let mut rows = vec![];
    for e in walk.build().flatten() {
        let path = e.path();
        if path == root {
            continue;
        }
        if explorer {
            let dir = path.is_dir();
            let mut item = path.to_path_buf();
            while dir {
                let Some(mut entries) = item.read_dir().ok() else {
                    break;
                };
                let Some(child) = entries.next().and_then(Result::ok) else {
                    break;
                };
                if entries.next().is_some() || !child.path().is_dir() {
                    break;
                }
                item = child.path();
            }
            rows.push((!dir, item));
        } else if e.file_type().is_some_and(|k| k.is_file())
            || (e.path_is_symlink() && path.is_file())
        {
            show(path.strip_prefix(&root).unwrap(), false);
        }
    }
    if explorer {
        rows.sort();
        show(std::path::Path::new(".."), true);
        for (file, p) in rows {
            show(p.strip_prefix(&root).unwrap(), !file);
        }
    }
}
"""
