// What the editor configuration asks of the servers and of completion.
namespace svc;

struct Preferences {
    servers: bool = true,
    inlay_hints: bool = false,
    inlay_limit: i64 = 0,
    declarations: bool = true,
    highlights: bool = false,
    messages: bool = true,
    progress: bool = false,
    colors: bool = true,
    action_hints: bool = false,
    signature_docs: bool = true,
    words: bool = true,
    background: bool = false,
    paths: bool = true,
    word_minimum: i64 = 7,
    replace: bool = false,
    preview: bool = true,
}
var preferences = Preferences {};
