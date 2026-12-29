// helix-event/src/status.rs
namespace event;

import std;

enum Severity { Hint, Info, Warning, Error }

struct Message { a: i64, b: i64, severity: Severity }

root struct Status {
    messages: Message[>..] = [],
    bytes: u8[>..] = [],
    cursor: i64 = 0,
}

fn pending(queue: const Status&) -> i64 { queue.messages.len - queue.cursor }

fn report(queue: Status&, message: const u8[:], severity: Severity = Severity.Info) -> bool {
    if pending(queue) >= 128 { return false; }
    if queue.cursor >= 128 {
        let start = queue.messages[queue.cursor].a;
        let n = pending(queue);
        for i in n {
            var msg = queue.messages[queue.cursor + i];
            msg.a -= start;
            msg.b -= start;
            queue.messages[i] = msg;
        }
        queue.messages.resize(n, Message { a: 0, b: 0, severity: Severity.Hint });
        for i in queue.bytes.len - start { queue.bytes[i] = queue.bytes[start + i]; }
        queue.bytes.resize(queue.bytes.len - start, 0);
        queue.cursor = 0;
    }
    let a = queue.bytes.len;
    queue.bytes.append(message);
    queue.messages.push(Message { a: a, b: queue.bytes.len, severity: severity });
    true
}

fn receive(queue: Status&, out: u8[>..]&) -> Severity, bool {
    if pending(queue) == 0 { return Severity.Hint, false; }
    let msg = queue.messages[queue.cursor];
    queue.cursor++;
    out.append(queue.bytes[msg.a..msg.b]);
    if pending(queue) == 0 {
        queue.messages.clear();
        queue.bytes.clear();
        queue.cursor = 0;
    }
    return msg.severity, true;
}
