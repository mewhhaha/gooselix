// helix-lsp-types/src/progress.rs. ProgressToken is a NumberOrString.
// An empty ID, a decimal string and the corresponding i32 are distinct.
namespace lsp;

import lsp.jsonrpc;
import stdx.named;

struct ProgressToken {
    name: const u8[:] = "",
    number: i64 = 0,
    numeric: bool = false,
}

fn progress_token(params: json::WireNode?, create: bool) -> ProgressToken, bool {
    if !rpc::layout(params, if create { 1 } else { 2 }) { return ProgressToken {}, false; }
    let token .= rpc::field(params, "token", 0);
    let name, string = json::as_string(token);
    if string { return ProgressToken { name: name, .. }, true; }
    let id, numeric = json::as_i64(token);
    return ProgressToken { number: id, numeric: true, .. }, numeric && id >= -2147483648 && id <= 2147483647;
}

enum Stage { Begin, Report, End, Invalid }

let STAGES = [Named<Stage> {"begin", Stage.Begin}, Named<Stage> {"report", Stage.Report}, Named<Stage> {"end", Stage.End}];

// Internally tagged Serde enums also accept a numeric variant index.
fn progress_stage(value: json::WireNode?) -> Stage {
    let tag .= json::member(value, "kind");
    let number, numeric = json::as_i64(tag);
    if numeric { return if number >= 0 && number < STAGES.len { STAGES[number].value } else { Stage.Invalid }; }
    let stage, known = named(STAGES, rpc::text(tag));
    if known { stage } else { Stage.Invalid }
}

// Validate the whole tagged variant before mutating the progress map.
// An end notification only consumes the optional message. Extra fields are ignored.
fn progress_value(params: json::WireNode?) -> json::WireNode?, Stage {
    let value .= rpc::field(params, "value", 1);
    let stage = progress_stage(value);
    if !rpc::string_field(json::member(value, "message")) { return value, Stage.Invalid; }
    let valid = match stage {
        Begin => rpc::string_field(json::member(value, "title"), true) && progress_options(value),
        Report => progress_options(value),
        End => true,
        Invalid => false,
    };
    return value, if valid { stage } else { Stage.Invalid };
}

fn progress_options(value: json::WireNode?) -> bool {
    let percentage .= json::member(value, "percentage");
    let number, whole = json::as_i64(percentage);
    rpc::bool_field(json::member(value, "cancellable")) &&
        (!rpc::nonnull(percentage) || (whole && number >= 0 && number <= 4294967295))
}
