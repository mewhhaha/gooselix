// The text of the active document. The services read it in place, and take
// note of every change before it happens (see svc::record_change).
namespace hx;

import core.transaction;

root struct LiveText { bytes: u8[>..] = [], window: TextWindow = TextWindow {} }
var live = LiveText {};

// The first logical byte can move inside the storage.
inline fn live_text() -> const u8[:] { return live.bytes[live.window.start..]; }
