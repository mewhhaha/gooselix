#include "transcript.h"
#include <algorithm>
#include <cassert>
#include <cwctype>
#include <map>
#include <set>
#include <stack>
#include <string>
#include <bitset>
#include <list>
#include <vector>

namespace {

using std::map;
using std::pair;
using std::string;
using std::vector;

// ---- lives of objects ---

struct Noise {
  static int alive;
  string name;
  explicit Noise(const string &name) : name(name) { alive++; say("+%s ", this->name.c_str()); }
  Noise(const Noise &other) : name(other.name + "'") { alive++; say("+%s ", name.c_str()); }
  ~Noise() { alive--; say("-%s ", name.c_str()); }
  Noise &operator=(const Noise &other) { name = other.name; say("=%s ", name.c_str()); return *this; }
};
int Noise::alive = 0;

static size_t measured(const Noise &noise) { return noise.name.size(); }

static int leaves(int way) {
  Noise outer("outer");
  for (int i = 0; i < 3; i++) {
    Noise inner(way == i ? "stop" : "go");
    if (way == 0) continue;
    if (way == 1) break;
    if (way == 2 && i == 1) return i;
    if (way == 3) goto end;
  }
end:
  return way * 10;
}

static void lives() {
  for (int way = 0; way < 4; way++) say("%d; ", leaves(way));
  {
    Noise first("a");
    Noise second = first;
    second = Noise("b");
    say("%d ", (int)measured(Noise("temporary")));
    const Noise &kept = Noise("kept");
    say("%s ", kept.name.c_str());
    bool both = Noise::alive > 100 && measured(Noise("never"));
    Noise *made = new Noise("heap");
    delete made;
    say("%d", both);
  }
  say("; %d\n", Noise::alive);
}

struct Base {
  int id = 7;
  int twice() const { return id * 2; }
};
struct Derived : Base {
  vector<Base> parts;
  enum class Mode : uint8_t { Off, On = 5 };
  Mode mode = Mode::On;
  static const int LIMIT = 12;
  Derived() { parts.push_back(*this); parts.push_back(Base()); }
  explicit Derived(int id) : Derived() { this->id = id; }
  int total() const;
};
int Derived::total() const {
  int all = twice();
  for (const Base &part : parts) all += part.twice();
  return all;
}

static void classes() {
  Derived one, two(4);
  Derived three = two;
  three.parts.clear();
  one = three;
  int (Derived::*method)() const = &Derived::total;
  Derived *pointer = &two;
  say("%d %d %d %d %d\n", one.total(), (two.*method)(), (pointer->*method)(), three.mode == Derived::Mode::On, Derived::LIMIT);
}

// ---- overloads and templates ---

static const char *kind(int) { return "int"; }
static const char *kind(double) { return "double"; }
static const char *kind(const char *) { return "text"; }
static const char *kind(const string &) { return "string"; }
static int scaled(int value, int factor = 3) { return value * factor; }

template <typename T> static T largest(const vector<T> &items, T least) {
  for (T item : items) if (least < item) least = item;
  return least;
}
template <typename T, int N> struct Ring {
  T items[N];
  int used;
  Ring() : used(0) {}
  void push(const T &item) { items[used++ % N] = item; }
  T &operator[](int index) { return items[index % N]; }
};
struct Point {
  int x, y;
  bool operator==(const Point &other) const { return x == other.x && y == other.y; }
  Point operator+(const Point &other) const { return Point{x + other.x, y + other.y}; }
  Point &operator+=(const Point &other) { x += other.x; y += other.y; return *this; }
  bool operator<(const Point &other) const { return x < other.x; }
};
static Point operator*(const Point &point, int factor) { return {point.x * factor, point.y * factor}; }

static void overloads() {
  string text = "s";
  say("%s %s %s %s %s ", kind('c'), kind(1.5f), kind("x"), kind(text), kind(text + "y"));
  say("%d %d %d ", scaled(4), scaled(4, 2), largest(vector<int>{3, 9, 2}, 5));
  Ring<Point, 3> ring;
  for (int i = 0; i < 5; i++) ring.push({i, i * i});
  Point sum = ring[0] + ring[1] * 2;
  sum += {1, 1};
  say("%d %d %d %d\n", sum.x, sum.y, sum == Point{12, 42}, ring[2] < ring[0]);
}

// ---- the library ---

static map<string, int> make_words() {
  map<string, int> words;
  words["if"] = 1;
  words["while"] = 2;
  words.insert(pair<string, int>("for", 3));
  words["if"] += 10;
  return words;
}
static const map<string, int> WORDS = make_words();
static const string NAMES[] = {"alpha", "beta", string(3, 'z')};

static void containers() {
  vector<uint16_t> list(3, 5);
  for (int i = 0; i < 6; i++) list.push_back(i * 1000);
  list.insert(list.begin() + 1, 42);
  list.erase(list.begin(), list.begin() + 1);
  list.pop_back();
  vector<uint16_t> copy = list;
  copy.resize(4);
  say("%d %d %d %d ", (int)list.size(), list.front(), list.back(), copy == list);
  for (vector<uint16_t>::iterator it = copy.begin(); it != copy.end(); ++it) say("%d,", *it);
  for (auto it = list.rbegin(); it != list.rend(); ++it) if (*it < 1000) { say(" %d", *it); break; }
  say(" %d\n", (int)(std::find(list.begin(), list.end(), 3000) - list.begin()));

  for (const auto &entry : WORDS) say("%s=%d ", entry.first.c_str(), entry.second);
  auto found = WORDS.find("while");
  say("%d %d %d %s\n", found != WORDS.end() ? found->second : -1, WORDS.find("until") == WORDS.end(), (int)WORDS.count("for"), NAMES[2].c_str());

  std::set<int> seen;
  for (int value : {5, 3, 5, 1}) seen.insert(value);
  std::stack<char> open;
  open.push('(');
  open.push('[');
  open.pop();
  string parts[] = {"one", "three"};
  size_t longest = 0;
  for (const string &part : parts) longest = std::max(longest, part.size());
  for (const auto &part : {string("eleven"), parts[0]}) longest += part.size();
  say("%d %d %c %d\n", (int)seen.size(), *seen.begin(), open.top(), (int)longest);

  vector<vector<string>> nested(2);
  nested[1].push_back("deep");
  nested.push_back(nested[1]);
  nested.erase(nested.begin());
  say("%d %s\n", (int)nested.size(), nested[1][0].c_str());
}

static void strings() {
  string text("tag");
  text += '-';
  text += "name";
  text.push_back('!');
  char buffer[4] = {0};
  text.copy(buffer, 3);
  const string &other = text.empty() ? "none" : "some";
  say("%s %d %s %s %d ", text.c_str(), (int)text.length(), buffer, other.c_str(), (int)text.find("name"));
  say("%s %d %d %d ", text.substr(4, 4).c_str(), text == "tag-name!", text < string("tab"), text != other);
  string longer;
  for (int i = 0; i < 40; i++) longer += "ab";
  std::swap(longer, text);
  say("%d %d %s %d\n", (int)text.size(), (int)longer.size(), string(text.begin(), text.begin() + 3).c_str(),
      (int)std::count(text.begin(), text.end(), 'a'));
}

// Declared in the class and defined after it, by overload.
struct Counter {
  int count_;
  string label_;
  Counter();
  Counter(int count, const string &label);
  int total(const vector<int> &items) const;
  void each(int times);
};
Counter::Counter() : count_(1), label_("default") {}
Counter::Counter(int count, const string &label) : count_(count), label_(label) {}
int Counter::total(const vector<int> &items) const {
  int sum = 0;
  auto add = [&](int item) { sum += item * count_; };
  for (int item : items) add(item);
  return sum;
}
void Counter::each(int times) {
  auto step = [this, times]() mutable { while (times-- > 0) label_ += '.'; return label_.size(); };
  say("%d ", (int)step());
  say("%d %s ", (int)step(), label_.c_str());
}

static void lambdas() {
  say("%d %d ", Counter().total({1, 2, 3}), Counter(3, "x").total({4, 5}));
  Counter counter(2, "dots");
  counter.each(2);
  int base = 10;
  string prefix = "p";
  auto copied = [=](int value) -> int { return base + value; };
  auto named = [&prefix, base](const char *text) { prefix += text; return prefix + (base > 5 ? "+" : "-"); };
  base = 1;
  say("%d %s ", copied(1), named("q").c_str());
  say("%s %s ", prefix.c_str(), named("r").c_str());
  vector<int> values = {4, 8, 15, 16};
  auto even = [](int value) { if (value % 2) return false; return true; };
  auto outer = [&] { auto inner = [&] { return ++base; }; return inner() * inner(); };
  say("%d ", (int)std::count_if(values.begin(), values.end(), even));
  say("%d ", std::any_of(values.begin(), values.end(), [&](int value) { return value > base * 10; }));
  say("%d ", outer());
  say("%d\n", base);
}

static void lists() {
  std::list<string> list;
  list.push_back("b");
  list.push_back("d");
  std::list<string>::iterator kept = list.begin();
  list.push_front("a");
  list.insert(list.end(), "e");
  auto position = kept;
  list.insert(++position, "c");
  for (int i = 0; i < 20; i++) list.push_back("x");
  while (list.size() > 5) list.pop_back();
  say("%s ", kept->c_str());
  std::list<string> copy(list);
  kept = list.erase(kept);
  say("%s %d %d ", kept->c_str(), (int)list.size(), (int)copy.size());
  for (const string &item : copy) say("%s", item.c_str());
  say(" ");
  for (std::list<string>::reverse_iterator it = list.rbegin(); it != list.rend(); it++) say("%s", it->c_str());
  std::bitset<12> bits;
  bits[3] = true;
  bits.set(7);
  bits.set(7, bits[2]);
  bits.set(11);
  say(" %d %d %d %d\n", (int)bits.to_ulong(), (int)bits.count(), bits.any(), bits.test(4));
}
}

static void run_test(int test) {
  static void (*const TESTS[])() = {lives, classes, overloads, containers, strings, lambdas, lists};
  TESTS[test]();
}

static bool run_scan(int test, TSLexer *lexer, const bool *valid_symbols) {
  string word;
  while (std::iswalpha(lexer->lookahead)) {
    word += static_cast<char>(lexer->lookahead);
    lexer->advance(lexer, false);
  }
  lexer->mark_end(lexer);
  lexer->result_symbol = 1;
  return WORDS.count(word) == 1;
}
