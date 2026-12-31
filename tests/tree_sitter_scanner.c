/* Prints what src/test_scanner.goose prints for its `run` command, with a
 * scanner that a C compiler made. The first arguments are the numbers of
 * state tests and scans. */
#include "tree_sitter/parser.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

void *tree_sitter_features_external_scanner_create(void);
void tree_sitter_features_external_scanner_destroy(void *);
bool tree_sitter_features_external_scanner_scan(void *, TSLexer *, const bool *);
unsigned tree_sitter_features_external_scanner_serialize(void *, char *);
void tree_sitter_features_external_scanner_deserialize(void *, const char *, unsigned);

static const char TEXT[] = "  word42 and more\n\tif\nwhile é€ until";

typedef struct {
  TSLexer methods;
  int at, size, start, end;
} Lexer;

static void decode(Lexer *l) {
  const unsigned char *text = (const unsigned char *)TEXT + l->at;
  if (l->at >= (int)sizeof TEXT - 1) { l->methods.lookahead = 0; l->size = 0; return; }
  l->size = text[0] < 0x80 ? 1 : text[0] < 0xe0 ? 2 : 3;
  int c = l->size == 1 ? text[0] : text[0] & (0x3f >> (l->size - 1));
  for (int i = 1; i < l->size; i++) c = c << 6 | (text[i] & 63);
  l->methods.lookahead = c;
}
static void advance(TSLexer *lexer, bool skip) {
  Lexer *l = (Lexer *)lexer;
  l->at += l->size;
  if (skip) l->start = l->at;
  decode(l);
}
static void mark_end(TSLexer *lexer) { ((Lexer *)lexer)->end = ((Lexer *)lexer)->at; }
static uint32_t get_column(TSLexer *lexer) {
  uint32_t column = 0;
  for (int i = ((Lexer *)lexer)->at - 1; i >= 0 && TEXT[i] != '\n'; i--) column += (TEXT[i] & 0xc0) != 0x80;
  return column;
}
static bool at_range_start(const TSLexer *lexer) { return false; }
static bool at_eof(const TSLexer *lexer) { return ((const Lexer *)lexer)->at >= (int)sizeof TEXT - 1; }

int main(int argc, char **argv) {
  static char state[TREE_SITTER_SERIALIZATION_BUFFER_SIZE];
  for (int test = 0; test < atoi(argv[1]); test++) {
    void *scanner = tree_sitter_features_external_scanner_create();
    char number = test;
    tree_sitter_features_external_scanner_deserialize(scanner, &number, 1);
    unsigned size = tree_sitter_features_external_scanner_serialize(scanner, state);
    printf("test %d\n%.*s", test, size, state);
    tree_sitter_features_external_scanner_destroy(scanner);
  }
  for (int test = 0; test < atoi(argv[2]); test++) {
    void *scanner = tree_sitter_features_external_scanner_create();
    char number = test;
    tree_sitter_features_external_scanner_deserialize(scanner, &number, 1);
    printf("scanner %d\n", test);
    static const int STARTS[] = {0, 8, 19, 22, 33};
    static const bool VALID[] = {true, true};
    for (int i = 0; i < 5; i++) {
      Lexer l = {{0, 0, advance, mark_end, get_column, at_range_start, at_eof}, STARTS[i], 0, STARTS[i], -1};
      decode(&l);
      bool found = tree_sitter_features_external_scanner_scan(scanner, &l.methods, VALID);
      printf("scan %d: %s at %d from %d to %d\n", STARTS[i], found ? "true" : "false", l.at, l.start, l.end);
    }
    tree_sitter_features_external_scanner_destroy(scanner);
  }
}
