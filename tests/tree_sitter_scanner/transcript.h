// What both fixtures share: a transcript in the serialization buffer. The
// state that the test program restores is the number of a test.
#include "tree_sitter/parser.h"
#include <stdarg.h>
#include <stdio.h>
#include <string.h>

typedef struct { unsigned char test; } Payload;

static char *out;
static unsigned used;

static void say(const char *format, ...) {
  va_list list;
  va_start(list, format);
  int size = vsnprintf(out + used, TREE_SITTER_SERIALIZATION_BUFFER_SIZE - used, format, list);
  va_end(list);
  used += size;
}

static void run_test(int test);
static bool run_scan(int test, TSLexer *lexer, const bool *valid_symbols);

#ifdef __cplusplus
extern "C" {
#endif

void *tree_sitter_features_external_scanner_create(void) { return calloc(1, sizeof(Payload)); }
void tree_sitter_features_external_scanner_destroy(void *payload) { free(payload); }
void tree_sitter_features_external_scanner_deserialize(void *payload, const char *buffer, unsigned length) {
  ((Payload *)payload)->test = length > 0 ? buffer[0] : 0;
}
unsigned tree_sitter_features_external_scanner_serialize(void *payload, char *buffer) {
  out = buffer;
  used = 0;
  run_test(((Payload *)payload)->test);
  return used;
}
bool tree_sitter_features_external_scanner_scan(void *payload, TSLexer *lexer, const bool *valid_symbols) {
  return run_scan(((Payload *)payload)->test, lexer, valid_symbols);
}

#ifdef __cplusplus
}
#endif
