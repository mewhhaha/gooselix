import os;
import stdx.path;
import view.theme;
import term.ui.preview;
import term.ui.picker;

fn main() {
    var out: u8[>..] = [];
    assert(pick::load_preview("src/test_tui_preview.goose",out) == pick::PREVIEW_FILE);
    let total = out.len;
    assert(total > 0 && pick::preview_total == total);
    assert(pick::load_preview("src/test_tui_preview.goose",out) == pick::PREVIEW_FILE);
    assert(pick::preview_total == total && out.len == total);
    assert(pick::load_preview("src",out) == pick::PREVIEW_DIRECTORY && find(out,"term/") >= 0);
    assert(pick::load_preview("build/test_tui_preview",out) == pick::PREVIEW_PLACEHOLDER);
    assert(out == "<Binary file>");
    assert(pick::load_preview("build/missing-picker-preview-xyz",out) == pick::PREVIEW_PLACEHOLDER);
    assert(out == "<File not found>");
    render_preview();
    render_page();
    disk_themes();
    preview_files();
    print("Picker preview tests passed");
}

fn render_preview() {
    var f = tui::Frame {};
    var out: u8[>..] = [];
    let area = tui::rect(0,0,50,12);
    let opts = tui::Options {};
    let sample = "fn alpha() {\n    let x = 1;\n    x + 1\n}\n";
    tui::begin_frame(f,50,12,"default");
    // All annotations on the document underneath the popup must stay local
    // to that document. The preview has its own syntax and target row.
    tui::highlight_style(f,0,2,tui::Style { bg: 0x123456, .. });
    tui::inlay(f,0,"hidden");
    tui::breakpoint(f,0,true,true);
    tui::render_preview(f,area,"a.rs",sample,1,opts);
    let revision = f.preview_revision;
    assert(revision > 0);
    tui::snapshot(f,area,out);
    assert(find(out,"fn alpha()") >= 0 && find(out,"hidden") < 0);
    let keyword = tui::cell_at(f,2,1);
    assert(keyword.source == 0 && keyword.style != f.base && keyword.style.bg != 0x123456);
    assert(tui::cell_at(f,40,2).style.bg != f.base.bg);
    assert(tui::source_byte(f,2,3) == find(sample,"    x"));
    for i in 2 {
        tui::begin_frame(f,50,12,"default");
        tui::render_preview(f,area,"a.rs",if i == 0 { sample } else { "fn b() {}" },-1,opts);
        assert((f.preview_revision == revision) == (i == 0));
    }
    out.clear();
    tui::begin_frame(f,50,12,"default");
    tui::render_preview(f,area,"src","bin/\nmain.rs\n",pick::PREVIEW_DIRECTORY,opts);
    assert(tui::cell_at(f,2,1).style == tui::themed(f,"ui.text.directory"));
    assert(tui::cell_at(f,2,2).style == f.base);
    tui::render_preview(f,area,"binary","<Binary file>",pick::PREVIEW_PLACEHOLDER,opts);
    tui::snapshot(f,area,out);
    assert(find(out,"<Binary file>") >= 0 && find(out,"main.rs") < 0);
    out.clear();
    tui::render_preview(f,area,"a.rs",sample,40,opts);
    tui::snapshot(f,area,out);
    assert(find(out,"<Invalid file location>") >= 0);
    var long: u8[>..] = [];
    long.resize(1048577,'A');
    tui::render_preview(f,area,"long.txt",long,-1,opts);
    assert(tui::source_byte(f,47,1) == 45);
}

fn render_page() {
    var f = tui::Frame {};
    var out: u8[>..] = [];
    var list: u8[>..] = [];
    for i in 5000 { format(list,"src/a/b/c/d/e/f/g/h/i/j/k/l/m/n/o/p/q/r/猫",i,".rs\n"); }
    tui::begin_frame(f,88,16,"default");
    tui::picker(f,"Files","猫rs !test",list,4999,5400,-1,"fn example() {}","猫4999.rs",-1,tui::Options {},5000);
    tui::snapshot(f,f.bounds,out);
    assert(find(out,"5000/5400") >= 0 && find(out," > …") >= 0 && find(out,"猫4999.rs") >= 0);
    let y = f.list_area.y + 4999 - f.list_offset;
    assert(tui::item_at(f,4,y) == 4999 && tui::item_at(f,48,y) == -1);
    let edge = tui::right(f.list_area);
    assert((tui::cell_at(f,edge-1,y).style.add & tui::BOLD) != 0);
    assert((tui::cell_at(f,edge-2,y).style.add & tui::BOLD) != 0);
    assert((tui::cell_at(f,edge-9,y).style.add & tui::BOLD) != 0);
    assert(tui::cell_at(f,edge-8,y).width == 0);
}

fn disk_themes() {
    var dirs: tui::ThemeDirectory[>..] = [];
    assert(path::mkdir_all("build/tui_theme/override"));
    assert(path::mkdir_all("build/tui_theme/base"));
    tui::theme_directory(dirs,"build/tui_theme","/override");
    tui::theme_directory(dirs,"build/tui_theme","/base");
    assert(dirs.len == 2);
    assert(write_file_atomic("build/tui_theme/base/custom.toml",
        "inherits = 'default'\nkeyword = 'accent'\n[palette]\naccent = '#ff0000'"));
    assert(write_file_atomic("build/tui_theme/override/custom.toml",
        "inherits = 'custom'\n[palette]\naccent = '#ff00ff'"));
    assert(write_file_atomic("build/tui_theme/override/another.toml",
        "inherits = 'custom'\n'ui.menu'.fg = 'accent'\n'ui.menu'.bg = '#112233'"));
    var theme = tui::Theme {};
    assert(tui::resolve_theme(theme,"another","",false,dirs));
    assert(tui::get_style(theme,"ui.text").fg == 0xa4a0e8);
    assert(tui::get_style(theme,"keyword").fg == 0xff00ff);
    assert(tui::get_style(theme,"ui.menu").fg == 0xff00ff);
    assert(tui::get_style(theme,"ui.menu").bg == 0x112233);
    assert(write_file_atomic("build/tui_theme/override/bad.toml","inherits='cycle'"));
    assert(write_file_atomic("build/tui_theme/override/cycle.toml","inherits='bad'"));
    assert(!tui::resolve_theme(theme,"bad","",false,dirs));
    assert(!tui::resolve_theme(theme,"inline","inherits='../file'",true,dirs));
    assert(theme.name == "another");
}

fn preview_files() {
    assert(pick::is_binary("%PDF-1.6") && pick::is_binary("\x89PNG"));
    assert(pick::is_binary("ab\0cd"));
    var data: u8[>..] = [];
    data.resize(1024,'A');
    data.push(0);
    assert(!pick::is_binary(data));
    let dir = "build/tui_preview_cache";
    assert(path::mkdir_all(dir));
    let file = "build/tui_preview_cache/source";
    for sample in ["\xef\xbb\xbfabc", "\xff\xfea\0b\0c\0", "\xfe\xff\0a\0b\0c",
                   "\xff\xfe\0\0a\0\0\0b\0\0\0c\0\0\0","\0\0\xfe\xff\0\0\0a\0\0\0b\0\0\0c"] {
        assert(write_file_atomic(file,sample));
        assert(pick::load_preview(file,data) == pick::PREVIEW_FILE && data == "abc");
    }
    assert(write_file_atomic(file,"changed"));
    assert(pick::load_preview(file,data) == pick::PREVIEW_FILE && data == "changed");
    var name: u8[>..] = [];
    for i in pick::MAX_CACHED_PREVIEWS+1 {
        name.clear();
        format(name,dir,"/file-",i);
        assert(write_file_atomic(name,"replacement"));
        assert(pick::load_preview(name,data) == pick::PREVIEW_FILE && data == "replacement");
    }
    assert(pick::previews.len == pick::MAX_CACHED_PREVIEWS);
    assert(pick::preview_total == pick::MAX_CACHED_PREVIEWS*"replacement".len);
    for &entry in pick::previews {
        assert(entry.path != file && entry.path != "build/tui_preview_cache/file-0");
    }
    assert(delete_file(name));
    assert(pick::load_preview(name,data) == pick::PREVIEW_PLACEHOLDER && data == "<File not found>");
}
