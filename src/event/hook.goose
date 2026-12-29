// helix-event/src/hook.rs. A Goose hook is a tag for the dispatcher's visitor,
// so registered listeners never retain references to editor state.
namespace event;

struct Hook { event_id: i64, listener: i64 }
