// Menu::refresh_metrics uses every option from each language server,
// including options hidden by the current fuzzy filter. This keeps the
// documentation pane stationary when the list narrows.
namespace tui;
import lsp.filter;
import tui.text;

var measured_options: i64 = -1;
var option_widths: i64[2] = [0;2];

fn completion_columns() -> i64[2] {
    if svc::completion_queues.len == 0 || !svc::filter_active() { return [0;2]; }
    if measured_options != svc::completion_options_revision {
        measured_options = svc::completion_options_revision;
        var columns: i64[2] = [0;2];
        svc::each_completion_option() { label,kind,style =>
            // Only a label longer in bytes than the widest displayed
            // label can extend the first column. Kinds are ASCII.
            if label.len > columns[0] && columns[0] < 120 {
                columns[0] = max(columns[0],text_width(label));
            }
            columns[1] = max(columns[1],if style >= 0 { 7 } else { kind.len });
        };
        option_widths = columns;
    }
    option_widths
}
