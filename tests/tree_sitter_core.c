/* The reference for src/test_parser_core.goose: runs the same scripts with
 * the C library and prints the same lines. tests/tree_sitter_core.py builds
 * it, only to record or to compare. It includes the library, because it also
 * hashes the subtrees that the API hides.
 *
 *   reference GRAMMAR.so SYMBOL SCRIPT
 */
#define _GNU_SOURCE
/* The library reads the repeat depth of a leaf too, where the bytes belong to
 * the state of an external scanner. They can even be part of a pointer. It is
 * zero here and in the port. */
#define ts_subtree_repeat_depth unchecked_repeat_depth
#include "subtree.h"
#undef ts_subtree_repeat_depth
static inline uint32_t ts_subtree_repeat_depth(Subtree t) {
  return ts_subtree_child_count(t) ? t.ptr->repeat_depth : 0;
}
#include "lib.c"
#include <dlfcn.h>
#include <time.h>

typedef uint32_t u32;
typedef uint64_t u64;

#define BASIS 0xcbf29ce484222325ull
#define PRIME 0x100000001b3ull

static u64 digest;
static bool verbose;
static bool edited;  /* whether the tree comes from an old one */
static const TSLanguage *lang;
static char *text;
static u32 len;
static u32 seed;

static void w(u32 x) {
  digest = (digest ^ x) * PRIME;
  if (verbose) printf(" %u", x);
}

static void line(void) {
  if (verbose) puts("");
}

static void length(Length at) {
  w(at.bytes);
  w(at.extent.row);
  w(at.extent.column);
}

/* ---- dumps ---- */

static u32 subtree_flags(Subtree t) {
  u32 flags = ts_subtree_visible(t) << 1 | ts_subtree_named(t) << 2 | ts_subtree_extra(t) << 3 |
              ts_subtree_has_changes(t) << 4 | ts_subtree_missing(t) << 5 | ts_subtree_is_keyword(t) << 6 |
              ts_subtree_fragile_left(t) << 7 | ts_subtree_fragile_right(t) << 8 |
              ts_subtree_has_external_tokens(t) << 9 | ts_subtree_depends_on_column(t) << 11;
  /* The library does not initialize this flag in a leaf that an edit has
   * moved out of its parent. */
  bool moved = ts_subtree_has_changes(t) && !t.data.is_inline && !t.ptr->child_count && !t.ptr->has_external_tokens;
  if (!moved) flags |= ts_subtree_has_external_scanner_state_change(t) << 10;
  return edited ? flags & ~(3u << 7 | 3u << 10) : flags;
}

static void scanner_state(const ExternalScannerState *state) {
  const char *data = ts_external_scanner_state_data(state);
  u64 hash = BASIS;
  for (u32 i = 0; i < state->length; i++) hash = (hash ^ (unsigned char)data[i]) * PRIME;
  w(state->length);
  w((u32)hash);
}

/* The state in which a token or a comment was read, or how far. After an edit,
   C reads some in each repeated item again in another state. The port does so
   only near the edit. */
static void history_fact(u32 x) { if (!edited) w(x); }

/* The parts of a repetition are in a tree of hidden nodes. After an edit its
   shape does not matter either, so print them as if they had one parent. */
static bool is_part(Subtree t, Subtree child) {
  return ts_subtree_child_count(child) && !ts_subtree_visible(t) && ts_subtree_symbol(t) == ts_subtree_symbol(child);
}

static u32 count_parts(Subtree t) {
  u32 count = 0;
  for (u32 i = 0; i < ts_subtree_child_count(t); i++) {
    Subtree child = ts_subtree_children(t)[i];
    count += is_part(t, child) ? count_parts(child) : 1;
  }
  return count;
}

static void raw(Subtree t, u32 depth);

static void raw_parts(Subtree t, u32 depth) {
  for (u32 i = 0; i < ts_subtree_child_count(t); i++) {
    Subtree child = ts_subtree_children(t)[i];
    if (is_part(t, child)) raw_parts(child, depth);
    else raw(child, depth);
  }
}

static void raw(Subtree t, u32 depth) {
  u32 count = ts_subtree_child_count(t);
  w(depth);
  w(t.data.is_inline);
  w(ts_subtree_symbol(t));
  w(subtree_flags(t));
  history_fact(ts_subtree_parse_state(t));
  length(ts_subtree_padding(t));
  length(ts_subtree_size(t));
  history_fact(ts_subtree_lookahead_bytes(t));
  w(ts_subtree_error_cost(t));
  w(edited ? count_parts(t) : count);
  if (count) {
    w(t.ptr->visible_child_count);
    w(t.ptr->named_child_count);
    w(t.ptr->visible_descendant_count);
    w(t.ptr->dynamic_precedence);
    w(edited ? 0 : t.ptr->repeat_depth);
    w(t.ptr->production_id);
    w(t.ptr->first_leaf.symbol);
    history_fact(t.ptr->first_leaf.parse_state);
  } else if (ts_subtree_has_external_tokens(t)) {
    scanner_state(ts_subtree_external_scanner_state(t));
  }
  line();
  if (edited) { raw_parts(t, depth + 1); return; }
  for (u32 i = 0; i < count; i++) raw(ts_subtree_children(t)[i], depth + 1);
}

static void node(TSNode n) {
  if (ts_node_is_null(n)) {
    w(0xdead);
    line();
    return;
  }
  if (verbose) printf("  %s", ts_node_type(n));
  TSPoint start = ts_node_start_point(n), end = ts_node_end_point(n);
  u32 facts[] = {
    ts_node_symbol(n), ts_node_start_byte(n), ts_node_end_byte(n), start.row, start.column, end.row, end.column,
    ts_node_is_named(n), ts_node_is_extra(n), ts_node_is_missing(n), ts_node_has_changes(n), ts_node_has_error(n),
    ts_node_is_error(n), ts_node_descendant_count(n), ts_node_child_count(n),
    ts_node_named_child_count(n),
  };
  for (u32 i = 0; i < sizeof facts / sizeof *facts; i++) w(facts[i]);
  history_fact(ts_node_parse_state(n));
  line();
}

static void status(TSTreeCursor *c) {
  TSFieldId field;
  bool later, later_named, later_field;
  TSSymbol supertypes[8];
  unsigned count = 8;
  ts_tree_cursor_current_status(c, &field, &later, &later_named, &later_field, supertypes, &count);
  w(field);
  w(later);
  /* This can miss a sibling, depending on the shape of a repetition. */
  if (!edited) w(later_named);
  w(later_field);
  w(count);
  for (u32 i = 0; i < count; i++) w(supertypes[i]);
  line();
}

static void walk(TSNode root) {
  TSTreeCursor c = ts_tree_cursor_new(root);
  u32 count = 0;
  bool more = true;
  while (more) {
    node(ts_tree_cursor_current_node(&c));
    w(ts_tree_cursor_current_field_id(&c));
    w(ts_tree_cursor_current_depth(&c));
    w(ts_tree_cursor_current_descendant_index(&c));
    status(&c);
    count++;
    if (ts_tree_cursor_goto_first_child(&c)) continue;
    while (more && !ts_tree_cursor_goto_next_sibling(&c)) more = ts_tree_cursor_goto_parent(&c);
  }
  ts_tree_cursor_delete(&c);
  w(count);
}

static void report(TSTree *t) {
  if (!t) {
    puts("failed");
    return;
  }
  digest = BASIS;
  raw(t->root, 0);
  u64 stored = digest;
  digest = BASIS;
  walk(ts_tree_root_node(t));
  printf("raw %016lx api %016lx\n", stored, digest);
}

/* ---- probes ---- */

static u32 randomly(u32 n) {
  seed = seed * 1103515245u + 12345u;
  return n ? (seed >> 8) % n : 0;
}

static TSPoint random_point(u32 rows) {
  TSPoint p;
  p.row = randomly(rows);
  p.column = randomly(40);
  return p;
}

static void field(const char *name) { w(name ? ts_language_field_id_for_name(lang, name, strlen(name)) : 0); }

static void children(TSNode n) {
  u32 count = ts_node_child_count(n);
  for (u32 i = 0; i < count && i < 6; i++) {
    node(ts_node_child(n, i));
    field(ts_node_field_name_for_child(n, i));
  }
  node(ts_node_child(n, count));
}

static void named_children(TSNode n) {
  u32 count = ts_node_named_child_count(n);
  for (u32 i = 0; i < count && i < 6; i++) {
    node(ts_node_named_child(n, i));
    field(ts_node_field_name_for_named_child(n, i));
  }
}

static void probe_node(u32 op, TSTreeCursor *c, TSNode n, u32 x) {
  switch (op) {
    case 0: node(ts_node_parent(n)); break;
    case 1: node(ts_node_next_sibling(n)); node(ts_node_prev_sibling(n)); break;
    case 2: node(ts_node_next_named_sibling(n)); node(ts_node_prev_named_sibling(n)); break;
    case 3: children(n); break;
    case 4: named_children(n); break;
    case 5: for (u32 i = 1; i <= ts_language_field_count(lang); i++) node(ts_node_child_by_field_id(n, i)); break;
    case 6:
      node(ts_node_first_child_for_byte(n, x));
      node(ts_node_first_named_child_for_byte(n, ts_node_start_byte(n) + randomly(10)));
      break;
    default: node(ts_tree_cursor_parent_node(c)); status(c);
  }
}

static void copy_cursor(TSTreeCursor *c) {
  TSTreeCursor copy = ts_tree_cursor_copy(c);
  w(ts_tree_cursor_goto_next_sibling(&copy));
  node(ts_tree_cursor_current_node(&copy));
  ts_tree_cursor_reset_to(c, &copy);
  ts_tree_cursor_delete(&copy);
}

static void probe_cursor(u32 op, TSTreeCursor *c, TSNode root, u32 x, u32 y, u32 rows) {
  switch (op) {
    case 8:
      node(ts_node_descendant_for_byte_range(root, x, y));
      node(ts_node_named_descendant_for_byte_range(root, x, y));
      break;
    case 9: {
      TSPoint a = random_point(rows), b = {a.row, a.column + randomly(5)};
      node(ts_node_descendant_for_point_range(root, a, b));
      node(ts_node_named_descendant_for_point_range(root, a, b));
      break;
    }
    case 10: w(ts_tree_cursor_goto_parent(c)); break;
    case 11: w(ts_tree_cursor_goto_first_child(c)); break;
    case 12: w(ts_tree_cursor_goto_last_child(c)); break;
    case 13: w(ts_tree_cursor_goto_next_sibling(c)); break;
    case 14:
    case 15: w(ts_tree_cursor_goto_previous_sibling(c)); break;
    case 16: w((u32)ts_tree_cursor_goto_first_child_for_byte(c, x)); break;
    case 17: w((u32)ts_tree_cursor_goto_first_child_for_point(c, random_point(rows))); break;
    case 18: copy_cursor(c); break;
    default: ts_tree_cursor_reset(c, ts_tree_cursor_current_node(c));
  }
}

static void probe(TSNode root, u32 count) {
  TSTreeCursor c = ts_tree_cursor_new(root);
  u32 total = ts_node_descendant_count(root), rows = ts_node_end_point(root).row + 1;
  while (count--) {
    u32 op = randomly(20), x = randomly(len + 2), y = x + randomly(12), z = randomly(total);
    if (verbose) printf("op %u %u %u %u\n", op, x, y, z);
    if (op < 8) {
      ts_tree_cursor_reset(&c, root);
      ts_tree_cursor_goto_descendant(&c, z);
    }
    TSNode n = ts_tree_cursor_current_node(&c);
    node(n);
    if (op < 8) probe_node(op, &c, n, x);
    else probe_cursor(op, &c, root, x, y, rows);
    node(ts_tree_cursor_current_node(&c));
    w(ts_tree_cursor_current_field_id(&c));
    line();
  }
  ts_tree_cursor_delete(&c);
}

/* ---- scanners ---- */

static void (*scanner_deserialize)(void *, const char *, unsigned);

/* The scanner of rst writes into the state that it is given, which belongs to
 * a tree. Give it a copy, as the port does. */
static void deserialize_copy(void *scanner, const char *state, unsigned size) {
  char copy[TREE_SITTER_SERIALIZATION_BUFFER_SIZE];
  if (size) memcpy(copy, state, size);
  scanner_deserialize(scanner, size ? copy : NULL, size);
}

static const TSLanguage *with_safe_scanner(const TSLanguage *language) {
  static TSLanguage copy;
  copy = *language;
  scanner_deserialize = copy.external_scanner.deserialize;
  if (scanner_deserialize) copy.external_scanner.deserialize = deserialize_copy;
  return &copy;
}

/* ---- scripts ---- */

static TSPoint point(u32 byte) {
  TSPoint p = {0, 0};
  for (u32 i = 0; i < byte; i++) {
    if (text[i] == '\n') {
      p.row++;
      p.column = 0;
    } else p.column++;
  }
  return p;
}

static u32 number(char **rest) {
  u32 value = strtoul(*rest, rest, 10);
  while (**rest == ' ') ++*rest;
  return value;
}

static TSInputEdit replace(u32 start, u32 removed, const char *fresh, u32 count) {
  TSInputEdit edit = {start, start + removed, start + count, point(start), point(start + removed), {0, 0}};
  char *next = malloc(len - removed + count + 1);
  memcpy(next, text, start);
  memcpy(next + start, fresh, count);
  memcpy(next + start + count, text + start + removed, len - start - removed);
  free(text);
  text = next;
  len += count - removed;
  edit.new_end_point = point(start + count);
  return edit;
}

static u64 now(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return t.tv_sec * 1000000000ull + t.tv_nsec;
}

static void bench(TSParser *p, u32 count) {
  u64 best = -1;
  while (count--) {
    u64 start = now();
    TSTree *t = ts_parser_parse_string(p, NULL, text, len);
    u64 took = now() - start;
    if (took < best) best = took;
    ts_tree_delete(t);
  }
  printf("bench %lu us %u\n", best / 1000, len);
}

static void typing(TSParser *p, u32 count) {
  u32 middle = len / 2;
  TSTree *t = ts_parser_parse_string(p, NULL, text, len);
  u64 start = now();
  for (u32 i = 0; i < 2 * count; i++) {
    TSInputEdit edit = replace(middle, i & 1, "a", !(i & 1));
    ts_tree_edit(t, &edit);
    TSTree *next = ts_parser_parse_string(p, t, text, len);
    ts_tree_delete(t);
    t = next;
  }
  printf("ebench %lu us\n", (now() - start) / 2000 / count);
  ts_tree_delete(t);
}

static void edit_tree(TSTree *t, char *rest) {
  u32 start = number(&rest), removed = number(&rest), count = strlen(rest) / 2;
  char *fresh = malloc(count + 1);
  for (u32 i = 0; i < count; i++) sscanf(rest + 2 * i, "%2hhx", (unsigned char *)&fresh[i]);
  TSInputEdit edit = replace(start, removed, fresh, count);
  free(fresh);
  ts_tree_edit(t, &edit);
}

static TSTree *reparse(TSParser *p, TSTree *old) {
  if (verbose) {
    puts("old");
    edited = true;
    raw(old->root, 0);
    puts("new");
  }
  TSTree *t = ts_parser_parse_string(p, old, text, len);
  u32 count;
  TSRange *changed = ts_tree_get_changed_ranges(old, t, &count);
  printf("changed");
  for (u32 i = 0; i < count; i++) {
    TSRange *r = &changed[i];
    printf(" %u %u %u %u %u %u", r->start_byte, r->end_byte, r->start_point.row, r->start_point.column,
           r->end_point.row, r->end_point.column);
  }
  puts("");
  free(changed);
  ts_tree_delete(old);
  edited = true;
  report(t);
  return t;
}

static void include_ranges(TSParser *p, char *rest) {
  TSRange ranges[64];
  u32 count = 0;
  while (*rest && count < 64) {
    u32 start = number(&rest), end = number(&rest);
    ranges[count++] = (TSRange){point(start), point(end), start, end};
  }
  if (!ts_parser_set_included_ranges(p, ranges, count)) puts("bad ranges");
}

static void open_file(const char *path) {
  FILE *f = fopen(path, "r");
  if (!f) {
    printf("no file %s\n", path);
    exit(1);
  }
  fseek(f, 0, SEEK_END);
  len = ftell(f);
  rewind(f);
  text = realloc(text, len + 1);
  if (fread(text, 1, len, f) != len) exit(1);
  fclose(f);
}

static TSTree *run(TSParser *p, TSTree *t, const char *name, char *rest) {
  if (!strcmp(name, "open")) {
    if (t) ts_tree_delete(t);
    open_file(rest);
    ts_parser_set_included_ranges(p, NULL, 0);
    return NULL;
  }
  if (!strcmp(name, "parse")) {
    if (t) ts_tree_delete(t);
    t = ts_parser_parse_string(p, NULL, text, len);
    edited = false;
    report(t);
  } else if (!strcmp(name, "reparse")) t = reparse(p, t);
  else if (!strcmp(name, "edit")) edit_tree(t, rest);
  else if (!strcmp(name, "ranges")) include_ranges(p, rest);
  else if (!strcmp(name, "probe")) {
    seed = number(&rest);
    digest = BASIS;
    probe(ts_tree_root_node(t), number(&rest));
    printf("probe %016lx\n", digest);
  } else if (!strcmp(name, "bench")) bench(p, number(&rest));
  else if (!strcmp(name, "ebench")) typing(p, number(&rest));
  else if (!strcmp(name, "verbose")) verbose = true;
  else printf("unknown %s\n", name);
  return t;
}

int main(int count, char **args) {
  if (count != 4) return 2;
  void *library = dlopen(args[1], RTLD_NOW | RTLD_LOCAL);
  const TSLanguage *(*language)(void) = library ? dlsym(library, args[2]) : NULL;
  FILE *script = fopen(args[3], "r");
  if (!language || !script) {
    fprintf(stderr, "%s\n", library ? "no such grammar or script" : dlerror());
    return 1;
  }
  lang = with_safe_scanner(language());
  TSParser *p = ts_parser_new();
  if (!ts_parser_set_language(p, lang)) return 1;
  TSTree *t = NULL;
  char *command = NULL;
  size_t room = 0;
  ssize_t n;
  while ((n = getline(&command, &room, script)) > 0) {
    if (command[n - 1] == '\n') command[--n] = 0;
    char *rest = strchr(command, ' ');
    if (rest) *rest++ = 0;
    t = run(p, t, command, rest ? rest : command + n);
  }
  if (t) ts_tree_delete(t);
  ts_parser_delete(p);
  return 0;
}
