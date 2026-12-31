// Attribute and configuration values printed by the git command.
namespace vcs;

import std;
import view.encoding;

enum Text { Default, Auto, Enabled, Binary, Input }

fn text_attr(field: const u8[:]) -> Text {
    if field == "unset" { return Text.Binary; }
    if field == "set" { return Text.Enabled; }
    if field == "auto" { return Text.Auto; }
    if field == "input" { return Text.Input; }
    Text.Default
}

// gix_config::Boolean accepts case-insensitive names and any nonzero
// signed decimal integer. The separate "input" mode only cleans on check-in.
fn autocrlf_enabled(value: const u8[:]) -> bool {
    if value.len <= 4 {
        var name: u8[..4] = [];
        name.append(value);
        to_lower(name);
        if name == "true" || name == "yes" || name == "on" { return true; }
    }
    let number,valid = parse_int(value);
    return valid && number != 0;
}

fn unknown_encoding(label: const u8[:], err: u8[>..]&) {
    if label == "set" || label == "unset" {
        err.append("Encodings must be names, like UTF-16, and cannot be booleans.");
    } else {
        err.append("The encoding named '");
        let _ = encoding::append_lossy_checked(label[..min(label.len,128)], err);
        err.append("' isn't available");
    }
}
