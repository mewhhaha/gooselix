// The state of a scan: a list of threads for the general matcher, and the
// table that replaces it for most patterns. Both grow with the pattern and
// are kept between searches.
namespace hxre;

import core.search.program;

struct Thread { pc: i64, start: i64, trail: i64 = -1, until: i64 = -1 }
struct Capture { slot: i64, pos: i64, prev: i64 }
// A match, if it starts anywhere.
struct Hit { start: i64 = -1, end: i64 = -1, trail: i64 = -1 }

// The start of a hit if the clock ran out first. The same call goes on.
const PAUSED = -2;
fn found(hit: Hit) -> bool { hit.start >= 0 }
fn paused(hit: Hit) -> bool { hit.start == PAUSED }

// How the matcher goes through the text, and what it does when it resumes.
enum Phase { Fresh, Threads, Window, Forward, Backward, Captures }

// What a scan with the table does: find any match, see if one starts here, or
// go back from the end of a match to its start.
enum Task { Search, Try, Retrace }

struct Iter {
    at: i64 = 0,
    last_end: i64 = -1,
    phase: Phase = Phase.Fresh,
    // A suspended scan owns the machine. Keep the public match boundary
    // intact while the internal scan head moves.
    resume: i64 = -1,
    best: Hit = Hit {},
    // The state of the table, or the number of repetitions in the window.
    state: i64 = 0,
    sliding: bool = false,
    // The needle was chosen for this text. Otherwise it is the first one.
    measured: bool = false,
    needle: Needle = Needle {},
    // The needle is not before this place. It may be there if `sighted`.
    sought: i64 = -1,
    sighted: bool = false,
    // The table was tried up to here for a match that starts at a known place.
    tried: i64 = 0,
    // A match is found without captures. They are then collected between
    // its ends.
    span: Hit = Hit {},
}

// A set of threads at one place in the text. They are in order of priority,
// and the table below has a row for each set. `side` has what assertions
// need to know about the scalar that led here. `matched` says that a match
// ends before that scalar. A `searching` set also starts new threads. In a
// `backward` one the threads lead from the end of a match to its start.
struct State {
    first: i32 = 0, past: i32 = 0,
    side: u8 = 0,
    matched: bool = false, searching: bool = false, backward: bool = false,
}

root struct Machine {
    queue: Thread[>..] = [],
    pending: Thread[>..] = [],
    seen: i64[>..] = [],
    epoch: i64 = 0,
    saved: Capture[>..] = [],
    compact: Capture[>..] = [],
    reclaim_at: i64 = 32768,
    slots: i64[>..] = [],

    // The program that the rest belongs to, and how often it was used.
    program: i64 = -1,
    uses: i64 = 0,
    // Scalars that no instruction tells apart share a class. The classes
    // change at the cuts. Pages of 64 scalars are filled when they occur.
    classes: u16[256] = [0;256],
    cuts: i32[>..] = [],
    cut_classes: u16[>..] = [],
    samples: i32[>..] = [],
    sides: u8[>..] = [],
    pages: u16[>..] = [],
    page_classes: u16[>..] = [],
    // Instructions that lead to each instruction.
    sources: i32[>..] = [],
    source_starts: i32[>..] = [],
    // What assertions of the program look at.
    looks: u8 = 0,
    skips: bool = false,
    shift: i64 = 0,
    table: i32[>..] = [],
    states: State[>..] = [],
    members: i32[>..] = [],
    index: i32[>..] = [],
    initial: i32[192] = [0;192],
    // Bytes that tries may still read in vain.
    spare: i64 = 0,
    // Scratch for the next state.
    targets: i32[>..] = [],
    stack: i32[>..] = [],
    taken: i64[>..] = [],
    // Instructions followed since the last look at the clock.
    effort: i64 = 0,
    // Give up on a pattern that needs new states all the time.
    position: i64 = 0,
    cleared_at: i64 = 0,
    strikes: i64 = 0,
    failed: bool = false,
}
