/*
 * Native Tree-sitter ABI for the wtime host, which cannot dlopen. This
 * child owns a single TSLanguage, TSParser, incremental tree and query
 * handles. No native address crosses the boundary. All editor policy,
 * query interpretation, predicates and styling live in Goose.
 *
 * Wire format: little-endian uint32_t's (Linux x64 / arm64) and byte
 * strings prefixed by a uint32_t length. A request sends the query slot,
 * byte range, source length, query length, included range count, then
 * source bytes, range pairs and query bytes.
 * UINT32_MAX reuses the previous tree, zero query bytes reuse its slot.
 * In slot zero, bit 31 of the byte-range end requests a single branch
 * at the start byte. The low bits are the sibling limit (zero for all).
 * Responses contain status, byte count and node or query records.
 * Version 3 appends subtree size to each slot 1 (highlights) capture.
 * Version 4 adds subtree size, parent start and parent subtree size to
 * slot 7 (rainbows). A missing parent has subtree size zero.
 * Version 5 uses bit 31 of the range count for an embedded source
 * slice. Three uint32_t values after the text give the original byte,
 * row and column. The payload and all byte ranges remain slice-relative.
 * Version 6 walks slot 1 in capture order. The high half of each
 * count locates the current capture within the predicate operands.
 * A pattern word with bit 31 set reuses an earlier operand group.
 * Its remaining bits are the zero-based group number, excluding links.
 * Version 7 marks a replacement with bit 31 of the source length. The
 * low bits give the replacement size. The previous length, retained
 * prefix and suffix lengths, starting row and byte column precede the
 * replacement. Only complete document trees accept replacements.
 * Version 8 accepts source lengths and offsets up to 1 GiB. Queries,
 * range storage and replies keep the separate 32 MiB limit.
 */
#include <tree_sitter/api.h>
#include "tree_cursor.h"
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

enum { MAX_SOURCE = 1u << 30, MAX_BYTES = 32 * 1024 * 1024, SLOTS = 16 };
static char *buffer;
static uint32_t size, capacity;
static bool full;
static uint32_t origin; /* Absolute byte at the start of the supplied text. */

static void put(const void *src, uint32_t len) {
    if (full || len > MAX_BYTES - size) { full = true; return; }
    if (!len) return;
    if (size + len > capacity) {
        capacity = (size + len) * 2;
        if (capacity > MAX_BYTES) capacity = MAX_BYTES;
        buffer = realloc(buffer, capacity);
        if (!buffer) exit(3);
    }
    memcpy(buffer + size, src, len);
    size += len;
}
static void number(uint32_t n) { put(&n, 4); }
static void string(const char *s, uint32_t n) { number(n); put(s, n); }
static void name(const char *s) { string(s, s ? strlen(s) : 0); }

/* A hidden empty production can precede a visible child at the same
 * byte. A point lookup stops at that production and returns its visible
 * ancestor. The public cursor skips it. Check the preceding subtree in
 * the cursor stack supplied by our pinned tree-house-bindings source.
 * Do not restart a scan from the root for every nonempty token. */
static bool follows_empty(const TSTreeCursor *cursor) {
    TreeCursor state;
    _Static_assert(sizeof state == sizeof *cursor, "unexpected Tree-sitter cursor layout");
    memcpy(&state, cursor, sizeof state);
    for (uint32_t n = state.stack.size; n > 1; --n) {
        const TreeCursorEntry *entry = &state.stack.contents[n - 1];
        const Subtree parent = *state.stack.contents[n - 2].subtree;
        if (entry->child_index) {
            if (ts_subtree_padding(*entry->subtree).bytes != 0) return false;
            const Subtree prev = ts_subtree_children(parent)[entry->child_index - 1];
            return ts_subtree_size(prev).bytes == 0;
        }
        if (ts_subtree_visible(parent)) break;
    }
    return false;
}

/* A hidden production ending at the cursor may contain a visible empty
 * child. The flat node stream cannot tell whether a zero-length lookup
 * descends into it. Ask the parser only at empty nodes. Older readers
 * ignore the extra flag and older helpers leave this bit clear. */
static void emit_node(TSNode root, TSNode node, uint32_t parent, const char *field,
                      bool child_for_byte, const TSTreeCursor *cursor) {
    uint32_t start = ts_node_start_byte(node), end = ts_node_end_byte(node);
    uint32_t flags = ts_node_is_named(node) | ((uint32_t)child_for_byte << 1);
    /* A branch walk can omit all children of a named delimiter.
     * Surround distinguishes a leaf from a one-character wrapper. */
    if (ts_node_child_count(node)) flags |= 16;
    if (start == end) {
        TSNode point = ts_node_descendant_for_byte_range(root, start, start);
        if (!ts_node_is_null(point) && ts_node_start_byte(point) == start && ts_node_end_byte(point) == end)
            flags |= 4;
    } else if (cursor && follows_empty(cursor)) {
        flags |= 8;
    }
    number(start - origin);
    number(end - origin);
    number(parent); /* One-based, zero at the root. */
    number(flags);
    name(ts_node_type(node));
    name(field);
}

/* A branch request walks ancestors at one byte and emits their immediate
 * children in preorder. Seek down the cursor's path and skip whole sibling
 * subtrees. In bounded mode always keep both ends of a wide child list. */
static void branch(TSNode root, uint32_t at, uint32_t limit) {
    typedef struct {
        uint32_t parent, remaining;
        bool tail;
    } Window;
    Window *stack = NULL;
    TSTreeCursor cursor = ts_tree_cursor_new(root);
    uint32_t depth = 0, cap = 0, index = 0;
    bool eof = at == ts_node_end_byte(root);
    while (!full) {
        TSNode node = ts_tree_cursor_current_node(&cursor);
        uint32_t n = ts_node_child_count(node);
        bool inside = ts_node_start_byte(node) <= at &&
                      (at == ts_node_start_byte(node) || at < ts_node_end_byte(node) ||
                       (eof && at == ts_node_end_byte(node)));
        /* Hidden tokens can consume a gap before a visible sibling. The
         * exact seek result cannot be inferred from sibling extents. */
        bool found = false;
        if (n && inside) {
            TSTreeCursor probe = ts_tree_cursor_new(node);
            found = ts_tree_cursor_goto_first_child_for_byte(&probe, at) >= 0;
            ts_tree_cursor_delete(&probe);
        }
        emit_node(root, node, depth ? stack[depth-1].parent : 0,
                  ts_tree_cursor_current_field_name(&cursor), found, &cursor);
        if (++index > 300000) { full = true; break; }
        if (n && inside) {
            uint32_t parent = index;
            uint32_t first = 0, last = n-1;
            if (limit && n > 2*limit+3) {
                int64_t pivot = ts_tree_cursor_goto_first_child_for_byte(&cursor, at);
                if (pivot < 0) {
                    if (!ts_tree_cursor_goto_last_child(&cursor)) { full = true; break; }
                    pivot = n-1;
                }
                if ((uint32_t)pivot > limit+1) {
                    emit_node(root, ts_node_child(node,0), parent, ts_node_field_name_for_child(node,0), false, NULL);
                    ++index;
                    first = (uint32_t)pivot-limit;
                }
                if ((uint32_t)pivot+limit+2 < n) last = (uint32_t)pivot+limit;
                for (uint32_t i = pivot; i > first; --i) {
                    if (!ts_tree_cursor_goto_previous_sibling(&cursor)) { full = true; break; }
                }
            } else if (!ts_tree_cursor_goto_first_child(&cursor)) { full = true; break; }
            if (depth == cap) {
                cap = (cap + 16) * 2;
                stack = realloc(stack, cap * sizeof(*stack));
                if (!stack) exit(3);
            }
            stack[depth++] = (Window){parent, last-first, last+1 < n};
            continue;
        }
        while (depth) {
            Window *w = &stack[depth-1];
            if (w->remaining) {
                --w->remaining;
                if (!ts_tree_cursor_goto_next_sibling(&cursor)) full = true;
                break;
            }
            if (!ts_tree_cursor_goto_parent(&cursor)) { full = true; break; }
            if (w->tail) {
                w->tail = false;
                if (!ts_tree_cursor_goto_last_child(&cursor)) full = true;
                break;
            }
            --depth;
        }
        if (!depth) break;
    }
    free(stack);
    ts_tree_cursor_delete(&cursor);
}

/* For a restricted node stream seek directly to the first overlapping
 * child. Retain the nearest predecessor's rightmost chain, and one
 * following sibling at each level. The ordinary full-document stream
 * still follows the cursor in preorder without seeking. */
static bool first_child(TSTreeCursor *cursor, TSNode node, uint32_t first, uint32_t past) {
    if (ts_node_start_byte(node) > past) return false;
    if (ts_node_end_byte(node) < first) return ts_tree_cursor_goto_last_child(cursor);
    if (ts_node_start_byte(node) >= first) return ts_tree_cursor_goto_first_child(cursor);
    if (ts_tree_cursor_goto_first_child_for_byte(cursor, first - 1) < 0) {
        if (!ts_tree_cursor_goto_last_child(cursor)) return false;
        if (ts_node_end_byte(ts_tree_cursor_current_node(cursor)) < first) return true;
        /* A hidden subtree may end with an invisible terminator. A seek
         * into that gap fails even when later visible siblings exist.
         * Back up to a visible predecessor before resuming preorder. */
        ts_tree_cursor_goto_parent(cursor);
        uint32_t start = ts_node_start_byte(node);
        for (uint32_t step = 2; step && step < first - start; step *= 2) {
            if (ts_tree_cursor_goto_first_child_for_byte(cursor, first - step) >= 0)
                return true;
        }
        return ts_tree_cursor_goto_first_child(cursor);
    }
    ts_tree_cursor_goto_previous_sibling(cursor);
    return true;
}

static void nodes(TSNode root, uint32_t first, uint32_t past) {
    TSTreeCursor cursor = ts_tree_cursor_new(root);
    uint32_t *parents = NULL;
    uint32_t depth = 0, cap = 0, index = 0;
    for (;;) {
        TSNode node = ts_tree_cursor_current_node(&cursor);
        emit_node(root, node, depth ? parents[depth - 1] : 0, ts_tree_cursor_current_field_name(&cursor), false, &cursor);
        if (full) break;
        ++index;
        if (first_child(&cursor, node, first, past)) {
            if (depth == cap) {
                cap = (cap + 16) * 2;
                parents = realloc(parents, cap * sizeof(*parents));
                if (!parents) exit(3);
            }
            parents[depth++] = index;
            continue;
        }
        while (ts_node_start_byte(ts_tree_cursor_current_node(&cursor)) > past ||
               !ts_tree_cursor_goto_next_sibling(&cursor)) {
            if (!ts_tree_cursor_goto_parent(&cursor)) goto done;
            --depth;
        }
    }
done:
    free(parents);
    ts_tree_cursor_delete(&cursor);
}

static void metadata(const TSQuery *query) {
    const uint32_t names = ts_query_capture_count(query);
    number(names);
    for (uint32_t i = 0; i < names; ++i) {
        uint32_t len;
        const char *s = ts_query_capture_name_for_id(query, i, &len);
        string(s, len);
    }
    const uint32_t patterns = ts_query_pattern_count(query);
    number(patterns);
    for (uint32_t i = 0; i < patterns; ++i) {
        uint32_t count;
        const TSQueryPredicateStep *steps = ts_query_predicates_for_pattern(query, i, &count);
        number(count);
        for (uint32_t j = 0; j < count; ++j) {
            number(steps[j].type);
            if (steps[j].type == TSQueryPredicateStepTypeString) {
                uint32_t len;
                const char *str = ts_query_string_value_for_id(query, steps[j].value_id, &len);
                string(str, len);
            } else if (steps[j].type == TSQueryPredicateStepTypeCapture) number(steps[j].value_id);
        }
    }
}

/* The capture iterator can keep a match alive after returning its
 * first operand. A literal already known to fail must release its slot
 * before the next capture, or a later match can be lost at the cursor
 * limit. Leave non-literal predicates to Goose. */
static const char *read_document(void *, uint32_t, TSPoint, uint32_t *);

static bool literal_rejected(const TSQuery *query, const TSQueryMatch *match,
                             uint32_t selected, void *document) {
    uint32_t count;
    const TSQueryPredicateStep *steps =
        ts_query_predicates_for_pattern(query, match->pattern_index, &count);
    TSQueryCapture capture = match->captures[selected];
    if (count < 4 || steps[0].type != TSQueryPredicateStepTypeString ||
        steps[1].type != TSQueryPredicateStepTypeCapture ||
        steps[1].value_id != capture.index) return false;
    uint32_t len;
    const char *op = ts_query_string_value_for_id(query, steps[0].value_id, &len);
    if (!(len == 3 && !memcmp(op, "eq?", 3)) &&
        !(len == 7 && !memcmp(op, "any-of?", 7))) return false;
    uint32_t start = ts_node_start_byte(capture.node) - origin;
    uint32_t end = ts_node_end_byte(capture.node) - origin;
    for (uint32_t i = 2; i < count; ++i) {
        if (steps[i].type == TSQueryPredicateStepTypeDone) return i > 2;
        if (steps[i].type != TSQueryPredicateStepTypeString) return false;
        const char *s = ts_query_string_value_for_id(query, steps[i].value_id, &len);
        if (len != end - start) continue;
        uint32_t at = start;
        while (at < end) {
            uint32_t n;
            const char *part = read_document(document, at, (TSPoint){0}, &n);
            if (!n) return false;
            if (n > end - at) n = end - at;
            if (memcmp(part, s + (at - start), n)) break;
            at += n;
        }
        if (at == end) return false;
    }
    return false;
}

static void captures(const TSQuery *query, TSNode root, uint32_t first, uint32_t past, uint32_t slot, void *document) {
    metadata(query);
    TSQueryCursor *cursor = ts_query_cursor_new();
    /* tree_house::TREE_SITTER_MATCH_LIMIT bounds simultaneously
     * unfinished matches, including quantified captures in deep trees. */
    ts_query_cursor_set_match_limit(cursor, 256);
    ts_query_cursor_set_byte_range(cursor, first, past);
    ts_query_cursor_exec(cursor, query, root);
    TSQueryMatch match;
    /* next_capture can return the same match at nonadjacent steps.
     * Keep predicate operands once per match, even for long repetitions.
     * An unfinished match can grow between steps. Re-emit it if it does. */
    typedef struct { uint32_t group, count; } MatchRef;
    MatchRef *refs = NULL;
    uint32_t nrefs = 0, group = 0, selected = 0;
    while (!full && (slot == 1 ? ts_query_cursor_next_capture(cursor, &match, &selected)
                              : ts_query_cursor_next_match(cursor, &match))) {
        if (slot == 1 && literal_rejected(query, &match, selected, document)) {
            ts_query_cursor_remove_match(cursor, match.id);
            continue;
        }
        uint32_t offset = 0, count = match.capture_count;
        if (slot == 1 && count > 1) {
            uint32_t steps;
            ts_query_predicates_for_pattern(query, match.pattern_index, &steps);
            if (!steps) {
                /* No predicate can inspect siblings. */
                offset = selected;
                count = 1;
            } else {
                if (match.id >= 300000) { full = true; break; }
                if (match.id >= nrefs) {
                    uint32_t next = 2 * (match.id + 1);
                    refs = realloc(refs, next * sizeof(*refs));
                    if (!refs) exit(3);
                    memset(refs + nrefs, 0, (next - nrefs) * sizeof(*refs));
                    nrefs = next;
                }
                MatchRef *ref = &refs[match.id];
                if (ref->count == count) {
                    number(0x80000000u | ref->group);
                    number(selected << 16);
                    continue;
                }
                *ref = (MatchRef){group, count};
            }
        }
        number(match.pattern_index);
        number(count | ((selected - offset) << 16));
        ++group;
        for (uint32_t i = offset; i < offset + count; ++i) {
            TSNode node = match.captures[i].node;
            number(match.captures[i].index);
            number(ts_node_start_byte(node) - origin);
            number(ts_node_end_byte(node) - origin);
            number(ts_node_start_point(node).row);
            number(ts_node_end_point(node).row);
            name(ts_node_type(node));
            if (slot == 1 || slot == 7) number(ts_node_descendant_count(node));
            if (slot == 7) {
                TSNode parent = ts_node_parent(node);
                number(ts_node_is_null(parent) ? 0 : ts_node_start_byte(parent) - origin);
                number(ts_node_is_null(parent) ? 0 : ts_node_descendant_count(parent));
            }
            if (slot == 4) {
                uint32_t children = ts_node_child_count(node);
                number(children);
                if (children) {
                    TSTreeCursor child = ts_tree_cursor_new(node);
                    ts_tree_cursor_goto_first_child(&child);
                    do {
                        TSNode item = ts_tree_cursor_current_node(&child);
                        number(ts_node_start_byte(item) - origin);
                        number(ts_node_end_byte(item) - origin);
                        number(ts_node_is_named(item));
                    } while (!full && ts_tree_cursor_goto_next_sibling(&child));
                    ts_tree_cursor_delete(&child);
                }
            }
        }
    }
    free(refs);
    ts_query_cursor_delete(cursor);
}

static TSPoint point(TSPoint p, const char *text, uint32_t from, uint32_t to) {
    for (uint32_t i = from; i < to; ++i) {
        if (text[i] == '\n') { ++p.row; p.column = 0; } else ++p.column;
    }
    return p;
}

// Keep the coordinates Tree-sitter would see while parsing the whole
// document. Included ranges exclude the prefix, so no copy is needed.
typedef struct { const char *text; uint32_t len; } Source;
static const char *read_slice(void *payload, uint32_t byte, TSPoint pos, uint32_t *n) {
    (void)pos;
    Source *src = payload;
    uint32_t at = byte - origin;
    if (at >= src->len) { *n = 0; return ""; }
    *n = src->len - at;
    return src->text + at;
}

static void include_ranges(TSParser *parser, const char *text, uint32_t len, uint32_t n) {
    TSPoint p = {0};
    origin = 0;
    if (n >> 31) {
        uint32_t start[3];
        if (fread(start, sizeof(start), 1, stdin) != 1 || start[0] > MAX_SOURCE - len ||
            start[1] > start[0] || start[2] > start[0]) exit(4);
        origin = start[0];
        p = (TSPoint){start[1], start[2]};
        n &= 0x7fffffffu;
    }
    if (n > MAX_BYTES / sizeof(TSRange)) exit(4);
    TSRange *ranges = n ? calloc(n, sizeof(*ranges)) : NULL;
    if (n && !ranges) exit(3);
    uint32_t at = 0;
    for (uint32_t i = 0; i < n; ++i) {
        uint32_t pair[2];
        if (fread(pair, sizeof(pair), 1, stdin) != 1 ||
            pair[0] < at || pair[1] < pair[0] || pair[1] > len) exit(4);
        p = point(p, text, at, pair[0]);
        ranges[i].start_point = p;
        p = point(p, text, pair[0], pair[1]);
        ranges[i].end_point = p;
        ranges[i].start_byte = origin + pair[0];
        ranges[i].end_byte = origin + pair[1];
        at = pair[1];
    }
    if (!ts_parser_set_included_ranges(parser, ranges, n)) exit(4);
    free(ranges);
}

/* Match the monotonic deadline passed to tree-house by helix-core. */
typedef struct {
    TSInput source;
    struct timespec end;
    bool cancelled;
} Parse;

static bool expired(Parse *p) {
    if (p->cancelled) return true;
    struct timespec now;
    p->cancelled = clock_gettime(CLOCK_MONOTONIC, &now) ||
                   now.tv_sec > p->end.tv_sec ||
                   (now.tv_sec == p->end.tv_sec && now.tv_nsec >= p->end.tv_nsec);
    return p->cancelled;
}

static bool timed_out(TSParseState *state) {
    return expired(state->payload);
}

/* External scanners can read a long way between parser progress checks.
 * Give them bounded chunks and discard any tree produced after cancellation. */
static const char *read_input(void *payload, uint32_t byte, TSPoint pos, uint32_t *n) {
    Parse *p = payload;
    if (expired(p)) { *n = 0; return ""; }
    const char *data = p->source.read(p->source.payload, byte, pos, n);
    if (*n > 65536) *n = 65536;
    return data;
}

static TSTree *parse_input(TSParser *parser, TSTree *old, TSInput src) {
    Parse p = {.source = src};
    if (clock_gettime(CLOCK_MONOTONIC, &p.end)) return NULL;
    p.end.tv_nsec += 500000000L;
    if (p.end.tv_nsec >= 1000000000L) {
        ++p.end.tv_sec;
        p.end.tv_nsec -= 1000000000L;
    }
    TSParseOptions options = {&p, timed_out};
    TSInput input = {&p, read_input, TSInputEncodingUTF8, NULL};
    TSTree *tree = ts_parser_parse_with_options(parser, old, input, options);
    if (tree && p.cancelled) { ts_tree_delete(tree); tree = NULL; }
    /* A cancelled parser would otherwise resume this input on the next request. */
    if (!tree) ts_parser_reset(parser);
    return tree;
}

static TSTree *parse(TSParser *parser, TSTree *old, const char *before, uint32_t old_len,
                     const char *text, uint32_t len) {
    Source src = {text, len};
    TSInput input = {&src, read_slice, TSInputEncodingUTF8, NULL};
    if (old) {
        uint32_t a = 0, b = old_len, c = len;
        while (a < b && a < c && before[a] == text[a]) ++a;
        if (a == b && a == c) return old;
        while (b > a && c > a && before[b-1] == text[c-1]) { --b; --c; }
        TSPoint start = point((TSPoint){0}, text, 0, a);
        TSInputEdit edit = {a, b, c, start, point(start, before, a, b), point(start, text, a, c)};
        ts_tree_edit(old, &edit);
    }
    TSTree *tree = parse_input(parser, old, input);
    if (old) ts_tree_delete(old);
    return tree;
}

/* Keep the previous source around the edit position. A TSInput read
 * exposes one contiguous side of the gap. It never includes unused bytes. */
typedef struct {
    char *bytes;
    uint32_t len, capacity, gap;
} Document;

static void move_gap(Document *d, uint32_t at) {
    uint32_t free_bytes = d->capacity - d->len;
    if (free_bytes && at < d->gap)
        memmove(d->bytes + at + free_bytes, d->bytes + at, d->gap - at);
    else if (free_bytes && at > d->gap)
        memmove(d->bytes + d->gap, d->bytes + d->gap + free_bytes, at - d->gap);
    d->gap = at;
}

static const char *read_document(void *payload, uint32_t byte, TSPoint pos, uint32_t *n) {
    (void)pos;
    Document *d = payload;
    if (byte >= d->len) { *n = 0; return ""; }
    if (byte < d->gap) {
        *n = d->gap - byte;
        return d->bytes + byte;
    }
    *n = d->len - byte;
    return d->bytes + (d->capacity - d->len) + byte;
}

static TSTree *apply_change(TSParser *parser, TSTree *tree, Document *d, uint32_t inserted) {
    uint32_t update[5];
    if (fread(update, sizeof(update), 1, stdin) != 1) exit(4);
    uint32_t first = update[1], tail = update[2];
    if (!tree || update[0] != d->len || first > d->len || tail > d->len - first ||
        inserted > MAX_SOURCE - first - tail || update[3] > first || update[4] > first) exit(4);

    move_gap(d, first);
    TSPoint start = {update[3], update[4]};
    TSPoint before = point(start, d->bytes, first + d->capacity - d->len, d->capacity - tail);
    uint32_t length = first + inserted + tail;
    if (length > d->capacity) {
        uint32_t cap = length > MAX_SOURCE - 8192 ? MAX_SOURCE : length + 8192;
        char *next = realloc(d->bytes, (size_t)cap + 1);
        if (!next) exit(3);
        memmove(next + cap - tail, next + d->capacity - tail, tail);
        d->bytes = next;
        d->capacity = cap;
        d->bytes[cap] = 0;
    }
    if (fread(d->bytes + first, 1, inserted, stdin) != inserted) exit(4);
    d->gap = first + inserted;
    TSInputEdit edit = {first, d->len - tail, d->gap, start, before,
                        point(start, d->bytes, first, d->gap)};
    d->len = length;
    ts_tree_edit(tree, &edit);
    TSInput input = {d, read_document, TSInputEncodingUTF8, NULL};
    TSTree *result = parse_input(parser, tree, input);
    ts_tree_delete(tree);
    return result;
}

static char *read_bytes(uint32_t n, uint32_t limit) {
    if (n > limit) exit(4);
    char *bytes = malloc(n + 1);
    if (!bytes || fread(bytes, 1, n, stdin) != n) exit(4);
    bytes[n] = 0;
    return bytes;
}

int main(int argc, char **argv) {
    if (argc != 3 || argv[1][0] != '/') return 1;
    void *lib = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    if (!lib) return 1;
    const TSLanguage *(*language)(void) = dlsym(lib, argv[2]);
    TSParser *parser = ts_parser_new();
    if (!language || !ts_parser_set_language(parser, language())) return 1;

    TSQuery *queries[SLOTS] = {0};
    TSTree *tree = NULL;
    Document document = {0};
    uint32_t msg[6];
    bool layered = false;
    while (fread(msg, sizeof(msg), 1, stdin) == 1) {
        uint32_t slot = msg[0], status = 0;
        if (slot >= SLOTS) return 2;
        size = 0;
        full = false;
        if (msg[3] != UINT32_MAX && (msg[3] >> 31)) {
            if (layered || msg[5]) return 4;
            tree = apply_change(parser, tree, &document, msg[3] & 0x7fffffffu);
        } else if (msg[3] != UINT32_MAX) {
            char *current = read_bytes(msg[3], MAX_SOURCE);
            if (layered || msg[5]) {
                if (tree) ts_tree_delete(tree);
                tree = NULL;
                include_ranges(parser, current, msg[3], msg[5]);
                layered = msg[5] != 0;
            }
            if (tree) move_gap(&document, document.len);
            tree = parse(parser, tree, document.bytes, document.len, current, msg[3]);
            free(document.bytes);
            document = (Document){current, msg[3], msg[3], msg[3]};
        }
        if (msg[4]) {
            uint32_t offset;
            TSQueryError error;
            char *src = read_bytes(msg[4], MAX_BYTES);
            if (queries[slot]) ts_query_delete(queries[slot]);
            queries[slot] = ts_query_new(language(), src, msg[4], &offset, &error);
            free(src);
            if (!queries[slot]) { status = 2; number(error); number(offset); }
        }
        if (!tree) status = 1;
        if (!status) {
            if (!slot && (msg[2] >> 31))
                branch(ts_tree_root_node(tree), msg[1] + origin, msg[2] & 0x7fffffffu);
            else if (!slot) nodes(ts_tree_root_node(tree), msg[1] + origin, msg[2] + origin);
            else if (!queries[slot]) status = 2;
            else captures(queries[slot], ts_tree_root_node(tree), msg[1] + origin, msg[2] + origin, slot, &document);
        }
        if (full) { status = 3; size = 0; }
        if (fwrite(&status, 4, 1, stdout) != 1 || fwrite(&size, 4, 1, stdout) != 1 ||
            (size && fwrite(buffer, 1, size, stdout) != size) || fflush(stdout)) break;
    }
    for (int i = 0; i < SLOTS; ++i) if (queries[i]) ts_query_delete(queries[i]);
    if (tree) ts_tree_delete(tree);
    ts_parser_delete(parser);
    dlclose(lib);
    free(document.bytes);
    free(buffer);
    return 0;
}
