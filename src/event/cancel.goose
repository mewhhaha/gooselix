// helix-event/src/cancel.rs. The editor loop owns both the controller and
// completions. A late reply can only finish the generation that started it.
namespace event;

struct TaskController {
    generation: i64 = 0,
    running: i64 = 0,
}

struct TaskHandle { generation: i64 = -1 }

fn is_running(t: TaskController) -> bool { t.running != 0 }
fn is_canceled(t: TaskController, h: TaskHandle) -> bool { h.generation != t.generation }

fn cancel(t: TaskController&) -> bool {
    if !is_running(t) { return false; }
    t.generation++;
    t.running = 0;
    true
}

fn restart(t: TaskController&) -> TaskHandle {
    t.generation++;
    t.running = 1;
    TaskHandle { generation: t.generation }
}

fn retain(t: TaskController&, h: TaskHandle) -> TaskHandle {
    if !is_canceled(t, h) && t.running > 0 { t.running++; }
    h
}

fn finish(t: TaskController&, h: TaskHandle) -> bool {
    if is_canceled(t, h) || !is_running(t) { return false; }
    t.running--;
    true
}
