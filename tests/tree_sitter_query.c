/* The reference for src/test_query.goose: runs the same scripts with the C
 * library and prints the same lines. tests/tree_sitter_query.py builds it,
 * only to record or to compare. It includes the library, because it also
 * hashes tables that the API hides.
 *
 *   reference GRAMMAR.so SYMBOL SCRIPT
 */
#define _GNU_SOURCE
#include "lib.c"
#include <dlfcn.h>
#include <inttypes.h>

#define BASIS 0xcbf29ce484222325ull
#define PRIME 0x100000001b3ull

static uint64_t digest = BASIS;
static bool verbose;
static const TSLanguage *lang;
static TSParser *parser;
static TSTree *tree;
static TSQuery *query;
static TSQueryCursor *cursor;

static void w(uint32_t x) {
    digest = (digest ^ x) * PRIME;
    if (verbose) printf("%u\n", x);
}

static void text(const char *s, uint32_t len) {
    w(len);
    for (uint32_t i = 0; i < len; i++) digest = (digest ^ (unsigned char)s[i]) * PRIME;
    if (verbose) printf("%.*s\n", (int)len, s);
}

static void report(const char *label, uint32_t count) {
    printf("%s %u %016" PRIx64 "\n", label, count, digest);
    digest = BASIS;
}

/* ---- tables ---- */

static uint32_t step_flags(const QueryStep *s) {
    return s->is_named | s->is_immediate << 1 | s->is_last_child << 2 | s->is_pass_through << 3 |
           s->is_dead_end << 4 | s->is_inside_alternation << 5 | s->contains_captures << 6 |
           s->root_pattern_guaranteed << 7 | s->parent_pattern_guaranteed << 8 | s->is_missing << 9;
}

static void steps(const TSQuery *q) {
    w(q->wildcard_root_pattern_count);
    for (uint32_t i = 0; i < q->steps.size; i++) {
        const QueryStep *s = &q->steps.contents[i];
        w(s->symbol); w(s->supertype_symbol); w(s->field);
        for (int j = 0; j < MAX_STEP_CAPTURE_COUNT; j++) w(s->capture_ids[j]);
        w(s->depth); w(s->alternative_index); w(s->negated_field_list_id); w(step_flags(s));
    }
    for (uint32_t i = 0; i < q->pattern_map.size; i++) {
        const PatternEntry *entry = &q->pattern_map.contents[i];
        w(entry->step_index); w(entry->pattern_index); w(entry->is_rooted);
    }
}

static void tables(const TSQuery *q) {
    steps(q);
    for (uint32_t i = 0; i < q->patterns.size; i++) {
        const QueryPattern *p = &q->patterns.contents[i];
        w(p->steps.offset); w(p->steps.length);
        w(p->predicate_steps.offset); w(p->predicate_steps.length);
        w(p->start_byte); w(p->end_byte);
        w(p->is_non_local); w(ts_query_is_pattern_rooted(q, i));
        for (uint32_t j = 0; j < ts_query_capture_count(q); j++) w(ts_query_capture_quantifier_for_id(q, i, j));
    }
    for (uint32_t i = 0; i < q->predicate_steps.size; i++) {
        w(q->predicate_steps.contents[i].type); w(q->predicate_steps.contents[i].value_id);
    }
    for (uint32_t i = 0; i < q->step_offsets.size; i++) {
        const StepOffset *at = &q->step_offsets.contents[i];
        w(at->byte_offset); w(at->step_index); w(ts_query_is_pattern_guaranteed_at_step(q, at->byte_offset));
    }
    for (uint32_t i = 0; i < q->negated_fields.size; i++) w(q->negated_fields.contents[i]);
    for (uint32_t i = 0; i < q->repeat_symbols_with_rootless_patterns.size; i++)
        w(q->repeat_symbols_with_rootless_patterns.contents[i]);
    uint32_t len;
    for (uint32_t i = 0; i < ts_query_capture_count(q); i++) {
        const char *name = ts_query_capture_name_for_id(q, i, &len);
        text(name, len);
    }
    for (uint32_t i = 0; i < ts_query_string_count(q); i++) {
        const char *value = ts_query_string_value_for_id(q, i, &len);
        text(value, len);
    }
}

static char *slurp(const char *path, uint32_t *len) {
    FILE *f = fopen(path, "rb");
    if (!f) { perror(path); exit(1); }
    fseek(f, 0, SEEK_END);
    *len = ftell(f);
    rewind(f);
    char *bytes = malloc(*len + 1);
    if (fread(bytes, 1, *len, f) != *len) exit(1);
    bytes[*len] = 0;
    fclose(f);
    return bytes;
}

static void compile(const char *path) {
    uint32_t len, offset;
    TSQueryError error;
    char *source = slurp(path, &len);
    if (query) ts_query_delete(query);
    query = ts_query_new(lang, source, len, &offset, &error);
    free(source);
    if (!query) { printf("query error %d %u\n", error, offset); return; }
    tables(query);
    report("query", ts_query_pattern_count(query));
}

/* ---- results ---- */

static void result(const TSQueryMatch *m) {
    w(m->id);
    w(m->pattern_index);
    w(m->capture_count);
    for (uint32_t i = 0; i < m->capture_count; i++) {
        TSNode node = m->captures[i].node;
        w(m->captures[i].index);
        w(ts_node_symbol(node));
        w(ts_node_start_byte(node));
        w(ts_node_end_byte(node));
    }
}

static void matches(void) {
    ts_query_cursor_exec(cursor, query, ts_tree_root_node(tree));
    TSQueryMatch m;
    uint32_t count = 0;
    while (ts_query_cursor_next_match(cursor, &m)) { result(&m); count++; }
    w(ts_query_cursor_did_exceed_match_limit(cursor));
    report("matches", count);
}

static void captures(uint32_t every) {
    ts_query_cursor_exec(cursor, query, ts_tree_root_node(tree));
    TSQueryMatch m;
    uint32_t count = 0, selected;
    while (ts_query_cursor_next_capture(cursor, &m, &selected)) {
        result(&m);
        w(selected);
        count++;
        if (every && count % every == 0) ts_query_cursor_remove_match(cursor, m.id);
    }
    w(ts_query_cursor_did_exceed_match_limit(cursor));
    report("captures", count);
}

/* ---- scripts ---- */

static void reset(void) {
    if (cursor) ts_query_cursor_delete(cursor);
    cursor = ts_query_cursor_new();
}

static void open_file(const char *path) {
    uint32_t len;
    char *source = slurp(path, &len);
    if (tree) ts_tree_delete(tree);
    tree = ts_parser_parse_string(parser, NULL, source, len);
    free(source);
}

static void run(const char *name, const char *rest) {
    uint32_t n[4] = {0};
    sscanf(rest, "%u %u %u %u", &n[0], &n[1], &n[2], &n[3]);
    TSPoint a = {n[0], n[1]}, b = {n[2], n[3]};
    if (!strcmp(name, "open")) open_file(rest);
    else if (!strcmp(name, "query")) compile(rest);
    else if (!strcmp(name, "reset")) reset();
    else if (!strcmp(name, "verbose")) verbose = true;
    else if (!query) return;
    else if (!strcmp(name, "disable")) ts_query_disable_pattern(query, n[0]);
    else if (!strcmp(name, "hide")) ts_query_disable_capture(query, rest, strlen(rest));
    else if (!strcmp(name, "bytes")) ts_query_cursor_set_byte_range(cursor, n[0], n[1]);
    else if (!strcmp(name, "points")) ts_query_cursor_set_point_range(cursor, a, b);
    else if (!strcmp(name, "within")) ts_query_cursor_set_containing_byte_range(cursor, n[0], n[1]);
    else if (!strcmp(name, "within_points")) ts_query_cursor_set_containing_point_range(cursor, a, b);
    else if (!strcmp(name, "limit")) ts_query_cursor_set_match_limit(cursor, n[0]);
    else if (!strcmp(name, "depth")) ts_query_cursor_set_max_start_depth(cursor, n[0]);
    else if (!strcmp(name, "matches")) matches();
    else if (!strcmp(name, "captures")) captures(n[0]);
    else printf("unknown %s\n", name);
}

int main(int argc, char **argv) {
    if (argc != 4) return 2;
    void *library = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    const TSLanguage *(*language)(void) = library ? dlsym(library, argv[2]) : NULL;
    if (!language) { fprintf(stderr, "%s\n", dlerror()); return 1; }
    lang = language();
    parser = ts_parser_new();
    if (!ts_parser_set_language(parser, lang)) return 1;
    reset();
    uint32_t len;
    char *script = slurp(argv[3], &len), *state = NULL;
    for (char *line = strtok_r(script, "\n", &state); line; line = strtok_r(NULL, "\n", &state)) {
        char *rest = strchr(line, ' ');
        if (rest) *rest++ = 0;
        run(line, rest ? rest : "");
    }
    return 0;
}
