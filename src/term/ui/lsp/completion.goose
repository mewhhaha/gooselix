// Menu::refresh_metrics uses every option from each language server,
// including options hidden by the current fuzzy filter. This keeps the
// documentation pane stationary when the list narrows.
namespace tui;
import lsp.filter;

fn completion_columns() -> i64[2] {
    if !svc::filter_active() { return [0;2]; }
    // Local file and word matches can change while the provider lists
    // are unchanged. Only the matching local options affect the width.
    var columns = svc::local_columns;
    for &queue in svc::completion_queues {
        columns[0] = max(columns[0], queue.widths.columns[0]);
        columns[1] = max(columns[1], queue.widths.columns[1]);
    }
    columns
}
