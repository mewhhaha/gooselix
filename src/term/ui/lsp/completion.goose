// Menu::refresh_metrics uses every option from each language server,
// including options hidden by the current fuzzy filter. This keeps the
// documentation pane stationary when the list narrows.
namespace tui;
import lsp.filter;

var measured_options: i64 = -1;
var option_widths: i64[2] = [0;2];

fn completion_columns() -> i64[2] {
    if !svc::filter_active() { return [0;2]; }
    if svc::completion_queues.len == 0 { return svc::local_columns; }
    if measured_options != svc::completion_options_revision {
        measured_options = svc::completion_options_revision;
        var columns: i64[2] = [0;2];
        svc::each_completion_option() { cells,kind,style =>
            columns[0] = max(columns[0],cells);
            columns[1] = max(columns[1],if style >= 0 { 7 } else { kind.len });
        };
        option_widths = columns;
    }
    // Local file and word matches can change while the provider lists
    // are unchanged. Only the matching local options affect the width.
    [max(option_widths[0],svc::local_columns[0]),max(option_widths[1],svc::local_columns[1])]
}
