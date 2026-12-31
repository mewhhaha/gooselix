#include "transcript.h"
#include "tree_sitter/alloc.h"
#include "tree_sitter/array.h"
#include <ctype.h>
#include <limits.h>
#include <stddef.h>
#include <wctype.h>

// ---- arithmetic and conversions ---

static void integers(void) {
  volatile int8_t a = 127, b = 1;
  int8_t wrapped = a + b;
  uint8_t byte = 250;
  byte += 10;
  int16_t s = -32768;
  uint32_t u = 3000000000u;
  int32_t negative = (int32_t)u;
  uint64_t big = 0xffffffffffffffffULL;
  say("%d %d %d %d %lu\n", wrapped, byte, (int16_t)(s - 1), negative, big);
  say("%d %d %d %d\n", -7 / 2, -7 % 2, 7 / -2, 7 % -2);
  say("%u %d %d\n", 0u - 1, -1 < 0u, (int8_t)-1 < (uint8_t)0);
  say("%d %u %ld\n", -16 >> 2, 0x80000000u >> 31, (int64_t)-1 >> 63);
  say("%d %d\n", (unsigned char)'\xff', (signed char)'\xff');
  say("%lu %lu %lu %lu\n", sizeof(char), sizeof(long), sizeof 'a', sizeof(int[7]));
  say("%d %d %d\n", 1 ? -1 : 1u > 0, 5 > 3 > 1, !!42);
  int x = 5;
  int y = x++ + ++x;
  x <<= 3;
  x ^= 0x0f;
  x |= 1 << 10;
  x %= 1000;
  say("%d %d %d\n", x, y, (x, y));
  say("%ld %lx %o\n", LONG_MIN, ~0UL, 0755);
}

static void reals(void) {
  double half = 1.0 / 2;
  float third = 1.0f / 3;
  int cut = (int)-2.75;
  unsigned up = (unsigned)3.99;
  say("%d %d %d %u %d\n", (int)(half * 100), (int)(third * 1000000), cut, up, half < third);
  double sum = 0;
  for (int i = 0; i < 10; i++) sum += 0.1;
  say("%d %d\n", sum == 1.0, (int)(sum * 1e6));
}

// ---- objects ---

typedef struct {
  unsigned kind : 3;
  int delta : 5;
  unsigned : 0;
  uint16_t rest;
  bool flag : 1;
} Bits;

typedef union {
  uint32_t word;
  uint8_t bytes[4];
  struct { uint16_t low, high; };
} Word;

typedef struct Node {
  struct Node *next;
  char name[8];
  struct { int x, y; } at;
  int items[];
} Node;

static Bits make_bits(int delta) { return (Bits){.kind = 9, .delta = delta, .flag = true}; }

static int moved(Bits bits) { bits.delta += 1; return bits.delta; }

static void records(void) {
  Bits bits = make_bits(-3);
  Bits copy = bits;
  copy.delta = 15;
  copy.delta++;
  say("%u %d %d %d %d %lu\n", bits.kind, bits.delta, copy.delta, bits.flag, moved(bits), sizeof(Bits));
  Word word = {.word = 0x01020304};
  word.bytes[3] = 0xff;
  say("%x %x %x %lu\n", word.word, word.low, word.high, sizeof(Word));
  Node *node = ts_calloc(1, sizeof(Node) + 3 * sizeof(int));
  *node = (Node){.name = "ab", .at = {.y = 4}};
  node->next = node;
  node->items[2] = 7;
  say("%s %d %d %d %lu %lu\n", node->next->next->name, node->at.x, node->at.y, node->items[2], sizeof(Node), offsetof(Node, at.y));
  ts_free(node);
}

static const struct { const char *name; int values[3]; } TABLE[] = {
  {"one", {1}},
  [2] = {"three", {3, 3, 3}},
  {.values[1] = 4, .name = "four"},
};
static const char LETTERS[] = {'a', [3] = 'd', 'e'};
static int counter(void) { static int count = 40; return ++count; }

static void statics(void) {
  for (unsigned i = 0; i < sizeof TABLE / sizeof *TABLE; i++) {
    say("%s %d %d %d;", TABLE[i].name ? TABLE[i].name : "-", TABLE[i].values[0], TABLE[i].values[1], TABLE[i].values[2]);
  }
  counter();
  say(" %lu %d %d\n", sizeof LETTERS, LETTERS[4], counter() - counter());
  int grid[2][3] = {{1, 2, 3}, {4}};
  int (*row)[3] = grid + 1;
  int *last = &grid[1][2];
  say("%d %d %ld %lu\n", (*row)[0], row[-1][2], last - grid[0], sizeof *row);
}

// ---- control flow ---

static int classify(int c) {
  switch (c) {
    case 'a' ... 'f': return 1;
    case 'x':
      c++;
    case 'y': c++; break;
    case 1000: case -5: return 2;
    default:
      if (c > 100000) return 3;
  }
  return c;
}

static int duff(int count) {
  int steps = 0;
  switch (count % 4) {
    case 0: do { steps += 1;
    case 3:      steps += 10;
    case 2:      steps += 100;
    case 1:      steps += 1000;
            } while ((count -= 4) > 0);
  }
  return steps;
}

static void flow(void) {
  say("%d %d %d %d %d %d\n", classify('c'), classify('x'), classify('y'), classify(-5), classify(1 << 20), classify('z'));
  say("%d %d\n", duff(7), duff(8));
  int total = 0;
  for (int i = 0;; i++) {
    if (i % 2) continue;
    if (i > 10) break;
    total += i;
  }
  int tries = 0;
again:
  if (tries++ < 3) goto again;
  do { total++; } while (0);
  while (total > 20) { int i = total; total = i - 7; }
  say("%d %d\n", total, tries);
  int calls = 0;
  if (calls++ && calls++) calls += 100;
  if (calls++ || calls++) calls += 10;
  say("%d\n", calls);
}

// ---- functions ---

typedef int (*Operation)(int, int);
static int add(int a, int b) { return a + b; }
static int subtract(int a, int b) { return a - b; }
static Operation choose(char name) { return name == '+' ? add : &subtract; }
static int ackermann(int m, int n) { return m == 0 ? n + 1 : n == 0 ? ackermann(m - 1, 1) : ackermann(m - 1, ackermann(m, n - 1)); }
static int sum(int count, ...) {
  va_list list;
  va_start(list, count);
  int total = 0;
  while (count-- > 0) total += va_arg(list, int);
  va_end(list);
  return total;
}
static inline void swap(int *a, int *b) { int held = *a; *a = *b; *b = held; }

static void functions(void) {
  Operation both[] = {choose('+'), choose('-')};
  int a = 3, b = 9;
  swap(&a, &b);
  say("%d %d %d %d\n", both[0](a, b), (*both[1])(a, b), ackermann(2, 3), sum(4, 1, 2, 3, -10));
}

// ---- macros ---

#define TEXT(x) #x
#define EXPANDED(x) TEXT(x)
#define JOIN(a, b) a##b
#define COUNT(...) (sizeof((int[]){__VA_ARGS__}) / sizeof(int))
#define LOG(format, ...) say(format "|", ##__VA_ARGS__)
#define SELF SELF + 1
#define LEVEL 2
#if LEVEL > 1 && defined(LEVEL) && !defined(MISSING) && MISSING == 0
#define CHOSEN "yes"
#elif LEVEL
#define CHOSEN "no"
#endif

static void macros(void) {
  int JOIN(va, lue) = 6, SELF_1 = 1;
  LOG("plain");
  LOG("%d %d", value, SELF_1);
  say("%s %s %s %d %s\n", TEXT(a "b" 'c'), EXPANDED(LEVEL), CHOSEN, (int)COUNT(1, 2, 3), EXPANDED(SELF));
}

// ---- library ---

static void library(void) {
  char buffer[32] = "overlap";
  memmove(buffer + 2, buffer, 8);
  say("%s %d %d %lu\n", buffer, strcmp("abc", "abd") < 0, strncmp("abc", "abd", 2), strlen("a\0b"));
  say("%s %s %d\n", strchr("key=value", '='), strstr("haystack", "st"), memcmp("a\xff", "a\x01", 2) > 0);
  int bits = 0;
  for (int c = 0; c < 128; c++) {
    bits = bits * 31 + (isalpha(c) != 0) + 2 * (isdigit(c) != 0) + 4 * (isspace(c) != 0) + 8 * (ispunct(c) != 0) + 16 * (isxdigit(c) != 0);
  }
  say("%d %c%c %d\n", bits, toupper('q'), tolower('Q'), isalnum('_'));
  say("%d %d %d %x %x\n", iswalpha(L'e') != 0, iswspace(0x20) != 0, iswdigit('5') != 0, towupper(L'x'), towlower(L'X'));
  say("[%5d|%-5d|%05d|%x|%c|%.2s|%%|%u]\n", 42, 42, -42, 0xbeef, 'z', "abc", 4000000000u);
}

static void arrays(void) {
  Array(uint16_t) list = array_new();
  for (int i = 0; i < 100; i++) array_push(&list, i * i);
  uint16_t last = array_pop(&list), more = 77;
  array_erase(&list, 0);
  array_insert(&list, 1, more);
  say("%u %u %u %u %u\n", list.size, last, *array_get(&list, 1), *array_back(&list), *array_front(&list));
  array_delete(&list);
}

// Searches of arrays, which one instruction can do.
#define SEARCH(type, first, limit_type, limit, compare)                                                                \
  do {                                                                                                                 \
    static const type items[] = {3, 250, 7, 128, 255, 9, 0, 200, 1, 127, 6};                                           \
    type copied[11];                                                                                                   \
    limit_type end = limit;                                                                                            \
    int at = -1, times = 0;                                                                                            \
    memcpy(copied, items, sizeof(items));                                                                              \
    for (limit_type i = first; i < end; i++) if (items[i] compare) { at = (int)i; times++; if (times == 2) break; }    \
    say(" %d/%d", at, times);                                                                                          \
    at = -1;                                                                                                           \
    for (limit_type i = first; i < end; i++) { if (!(copied[i] compare)) continue; at = (int)i; break; }               \
    say("/%d", at);                                                                                                    \
  } while (0)
#define SEARCHES(type, wanted)                                                                                         \
  SEARCH(type, 0, int, 11, == wanted); SEARCH(type, 2, unsigned, 11, != (type)3); SEARCH(type, 0, size_t, 11, < wanted);  \
  SEARCH(type, 1, int64_t, 11, > wanted); SEARCH(type, 0, int, 5, <= 6); SEARCH(type, 0, unsigned, 9, >= wanted);      \
  SEARCH(type, 0, int, 0, == 3); SEARCH(type, 5, int, 2, != 0); say(";")

typedef struct { uint16_t low; int32_t high; } Range;

static bool in_ranges(const Range *ranges, unsigned count, int32_t c) {
  for (unsigned i = 0; i < count; i++) if (c >= ranges[i].low && c <= ranges[i].high) return true;
  return false;
}

static void search_all(int wanted) {
  SEARCHES(int8_t, wanted); SEARCHES(uint8_t, wanted); SEARCHES(int16_t, wanted); SEARCHES(uint16_t, wanted);
  SEARCHES(int32_t, wanted); SEARCHES(uint32_t, (uint32_t)wanted); SEARCHES(int64_t, wanted);
  const Range ranges[] = {{10, 20}, {30, 40}, {50, 100000}};
  for (int c = 5; c < 60; c += 5) say("%d", in_ranges(ranges, 3, c));
  say("\n");
}
static void searches(void) { search_all(127); }
static void low_searches(void) { search_all(-56); }

// Structures as results, which can be made in place.
typedef struct { int kind; struct { char *text; uint32_t size, capacity; } name; } Item;
typedef struct { Item *contents; uint32_t size; } Items;

static Item item_new(void) { Item item; item.kind = 127; item.name.text = NULL; item.name.size = item.name.capacity = 0; return item; }
static Item item_of(int kind) { return (Item){.kind = kind, .name = {.size = kind * 2}}; }
static Item item_either(int kind) { Item a = item_new(), b = item_of(kind); if (kind > 2) return a; return b; }
static Item item_next(const Item *item) { Item next = *item; next.kind++; next.name.size += item->name.size; return next; }
static Item item_again(int depth) {
  Item item = item_of(depth);
  if (depth > 0) { Item inner = item_again(depth - 1); item.name.size += inner.name.size; }
  return item;
}

static void results(void) {
  static Item places[4];
  static int calls = 0;
  calls++;
  Item counted = {calls, {NULL, (uint32_t)places[0].kind + 1, 1}};
  Items items = {places, 0};
  for (int i = 0; i < 4; i++) {
    Item item = item_either(i);
    if (i == 1) item = item_next(&item);
    items.contents[items.size++] = item;
  }
  items.contents[3] = item_next(&items.contents[1]);
  places[1] = (Item){.kind = places[1].name.size, .name = {.size = places[1].kind}};
  places[2] = (Item){0};
  Item (*make)(int) = items.size > 3 ? item_again : item_of;
  Item last = make(5);
  for (int i = 0; i < 4; i++) say("%d:%u ", places[i].kind, places[i].name.size);
  say("%d:%u %d\n", last.kind, last.name.size, item_next(&last).kind);
  say("%d:%u\n", counted.kind, counted.name.size);
}

// Loops of which many iterations can be run at once, and some that only look
// like it.
static uint32_t checksum(const void *memory, size_t size) {
  uint32_t sum = 17;
  for (size_t i = 0; i < size; i++) sum = (sum ^ ((const uint8_t *)memory)[i]) * 16777619;
  return sum;
}

#define CONVERT(from, to, count)                                             \
  do {                                                                       \
    from source[300]; to target[300] = {0};                                  \
    for (int i = 0; i < count; i++) source[i] = (from)(i * 7 - 100);         \
    for (int i = 0; i < count; i++) target[i] = (to)source[i];               \
    say("%x ", checksum(target, sizeof(target)));                            \
  } while (0)
#define CONVERT_ALL(from, count)                                             \
  CONVERT(from, uint8_t, count); CONVERT(from, int16_t, count); CONVERT(from, uint32_t, count); CONVERT(from, int64_t, count)

typedef struct { Array(Item) items; uint32_t limit; } Holder;

// The lists that scanners write to their state and read back, with an item of
// another kind now and then.
static void keep_items(int count, int other) {
  Holder h = {array_new(), 0};
  char buffer[1024];
  for (int i = 0; i < count; i++) array_push(&h.items, (i % other == other - 1 ? item_of(9) : item_of(i % 5 + 20)));
  unsigned size = 4;
  uint16_t written = 0, total = (uint16_t)h.items.size;
  for (; written < total; written++) {
    Item item = h.items.contents[written];
    if (item.kind == 9) {
      if (size + 2 >= 200) break;
      buffer[size++] = (char)item.kind;
      buffer[size++] = (char)item.name.size;
    } else {
      if (size + 1 >= 200) break;
      buffer[size++] = (char)item.kind;
    }
  }
  say("%u %u %x;", written, size, checksum(buffer + 4, size - 4));
  array_clear(&h.items);
  unsigned at = 4, i = 0;
  for (; i < written; i++) {
    Item item = item_new();
    item.kind = buffer[at++];
    if (item.kind == 9) item.name.size = (uint8_t)buffer[at++];
    array_push(&h.items, item);
  }
  for (; i < total; i++) array_push(&h.items, item_new());
  uint32_t sum = h.items.size;
  for (i = 0; i < h.items.size; i++) sum = sum * 31 + h.items.contents[i].kind * 7 + h.items.contents[i].name.size;
  say("%u ", sum);
  array_delete(&h.items);
}

// What is written here is read by later iterations.
static void follow(int count) {
  uint8_t bytes[320];
  uint32_t words[320];
  for (int i = 0; i < 320; i++) { bytes[i] = (uint8_t)(i * 3); words[i] = i; }
  for (int i = 0; i < count; i++) bytes[i + 1] = bytes[i];
  say("%x ", checksum(bytes, 320));
  for (int i = 0; i < count; i++) words[i] = words[i + 1];
  for (int i = 0; i < count; i++) { words[i + 2] = i; words[i] = 5; }
  say("%x ", checksum(words, sizeof(words)));
  Holder h = {array_new(), (uint32_t)count};
  uint32_t *limit = &h.limit;
  for (uint32_t i = 0; i < *limit; i++) { h.limit--; words[i] = *limit; }
  uint32_t total[2] = {0, 1};
  for (int i = 0; i < count; i++) { total[0] += 3; total[1] += total[0]; }
  say("%x %u %u %u;", checksum(words, sizeof(words)), h.limit, total[0], total[1]);
}

// Numbers that wrap around, or never reach the limit.
static void wrap(int count) {
  uint8_t bytes[600] = {0};
  uint8_t low = 200;
  uint16_t index = 65500;
  int32_t down = count;
  int64_t wide = -40;
  for (int i = 0; i < count; i++) { bytes[i] = low++; }
  for (int i = 0; i < count; i++) { bytes[300 + (uint16_t)(index - 65500)] = (uint8_t)(index >> 8); index++; }
  for (int i = 0; i < count; i++) { bytes[down] = (uint8_t)i; down--; }
  int signs = 0, equal = 0;
  for (int i = 0; i < count; i++) { if (wide < 0) signs++; if ((uint64_t)wide < 10) equal++; wide++; }
  say("%x %u %d %d %d;", checksum(bytes, sizeof(bytes)), index, down, signs, equal);
}

static const int COUNTS[] = {0, 1, 15, 16, 17, 40, 299};

static void conversions(void) {
  CONVERT_ALL(int8_t, 300); CONVERT_ALL(uint8_t, 90); CONVERT_ALL(int16_t, 300); CONVERT_ALL(uint16_t, 33);
  CONVERT_ALL(int32_t, 300); CONVERT_ALL(uint32_t, 300); CONVERT_ALL(int64_t, 16);
  say("\n");
}
static void lists(void) {
  for (int i = 0; i < 7; i++) keep_items(COUNTS[i], 1000);
  for (int i = 0; i < 7; i++) keep_items(COUNTS[i], 37);
  for (int i = 0; i < 7; i++) keep_items(COUNTS[i], 3);
  say("\n");
}
static void loops(void) {
  for (int i = 0; i < 7; i++) { follow(COUNTS[i]); wrap(COUNTS[i]); }
  say("\n");
}

static void run_test(int test) {
  void (*const TESTS[])(void) = {integers, reals, records, statics, flow, functions, macros, library, arrays, searches, low_searches,
                                 results, conversions, lists, loops};
  TESTS[test]();
}

// ---- the lexer ---

// 0: a word with mark_end after it, 1: columns, 2: the end of the text,
// 3: the methods through pointers, 4: characters above ASCII
static bool run_scan(int test, TSLexer *lexer, const bool *valid_symbols) {
  if (!valid_symbols[1]) return false;
  lexer->result_symbol = 1;
  while (iswspace(lexer->lookahead)) lexer->advance(lexer, true);
  switch (test) {
    case 0:
      while (iswalnum(lexer->lookahead)) lexer->advance(lexer, false);
      lexer->mark_end(lexer);
      while (!lexer->eof(lexer) && lexer->lookahead != '\n') lexer->advance(lexer, false);
      return true;
    case 1: {
      uint32_t column = lexer->get_column(lexer);
      lexer->advance(lexer, false);
      return lexer->get_column(lexer) == column + 1 && column > 0;
    }
    case 2:
      while (!lexer->eof(lexer)) lexer->advance(lexer, false);
      return lexer->lookahead == 0;
    case 3: {
      static void (*step)(TSLexer *, bool), (*mark)(TSLexer *);
      static uint32_t (*column)(TSLexer *);
      step = lexer->advance, mark = lexer->mark_end, column = lexer->get_column;
      for (int i = 0; lexer->lookahead != '\n' && !lexer->eof(lexer); i++) { step(lexer, false); if (i == 2) mark(lexer); }
      return column(lexer) > 3;
    }
    default: {
      int wide = 0;
      for (; !lexer->eof(lexer); lexer->advance(lexer, false)) wide += lexer->lookahead > 127;
      return wide == 2;
    }
  }
}
