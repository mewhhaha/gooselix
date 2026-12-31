#include "transcript.h"
#include <assert.h>

typedef struct Link { struct Link *next; int value; } Link;

static int zero;
static char large[1 << 18];
static int depth(int n) { char space[256] = {0}; space[n % 256] = 1; return depth(n + 1) + space[0]; }

// Each of these is an error that ends a native scanner, or goes on forever.
// Test 0 is none.
static void run_test(int test) {
  char *text = malloc(8);
  switch (test) {
    case 0: strcpy(text, "fine"); say("%s", text); break;
    case 1: say("%d", *(volatile int *)NULL); break;
    case 2: ((Link *)NULL)->value = 1; break;
    case 3: *(volatile char *)0x7fffffff0000 = 1; break;
    case 4: ((volatile int *)text)[1 << 28] = 1; break;
    case 5: say("%d", 7 / zero); break;
    case 6: say("%d", 7 % zero); break;
    case 7: for (;;) zero += 2; break;
    case 8: say("%d", depth(0)); break;
    case 9: abort(); break;
    case 10: assert(zero == 1); break;
    case 11: { void (*wrong)(void) = (void (*)(void))(uintptr_t)12345; wrong(); break; }
    case 12: { void (*missing)(void) = NULL; missing(); break; }
    case 13: free(text); free(text); break;
    case 14: free(text + 3); break;
    case 15: memcpy(text, text + 1, (size_t)-1); break;
    case 16: memset(text, 0, 1 << 30); break;
    case 17: { Link *loop = malloc(sizeof(Link)); loop->next = loop; while (loop) loop = loop->next; break; }
    case 18: say("%d", (int)strlen((const char *)8)); break;
    case 19: for (;;) memset(large, zero++, sizeof(large)); break;
    case 20: memset(large, 1, sizeof(large) - 1); for (;;) zero += strlen(large) + strcmp(large, large); break;
    case 21: for (int i = 0; i < 1 << 28; i++) text[i] = 1; break;
    case 22: for (;; zero++) for (int i = 0; i < (int)sizeof(large); i++) large[i] = zero; break;
  }
}
// Does not notice the end of the text.
static bool run_scan(int test, TSLexer *lexer, const bool *valid_symbols) {
  while (lexer->lookahead != 1) lexer->advance(lexer, false);
  return true;
}
