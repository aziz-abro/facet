#include "dom.h"
#include <chrono>
#include <deque>
#include <shared_mutex>
namespace facet {
namespace {
struct Table {
  mutable std::shared_mutex mx;
  std::unordered_map<sv, Atom> map;
  std::deque<Str> strs;
  Table() { strs.emplace_back(); map.emplace(sv(strs[0]), 0); map.reserve(16384);
    static const char* const names[] = {
#define X(n) #n,
FACET_ATOMS(X)
#undef X
#define X(n, s) s,
FACET_ATOMS2(X)
#undef X
    };
    for (auto* n : names) { strs.emplace_back(n); map.emplace(sv(strs.back()), (Atom)(strs.size() - 1)); } }
};
Table& table() { static Table* t = new Table; return *t; }
}
Atom intern(sv s) {
  auto& t = table();
  { std::shared_lock lk(t.mx); if (auto it = t.map.find(s); it != t.map.end()) return it->second; }
  std::unique_lock lk(t.mx);
  if (auto it = t.map.find(s); it != t.map.end()) return it->second;
  Atom a = (Atom)t.strs.size();
  t.strs.emplace_back(s);
  t.map.emplace(sv(t.strs.back()), a);
  return a;
}
const Str& atomStr(Atom a) {
  auto& t = table();
  std::shared_lock lk(t.mx);
  return t.strs[a];
}

sv trim(sv s) {
  while (!s.empty() && isSpace(s.front())) s.remove_prefix(1);
  while (!s.empty() && isSpace(s.back())) s.remove_suffix(1);
  return s;
}
Str toLower(sv s) { Str r(s); for (auto& c : r) c = lower(c); return r; }
bool ieq(sv a, sv b) {
  if (a.size() != b.size()) return false;
  for (size_t i = 0; i < a.size(); i++) if (lower(a[i]) != lower(b[i])) return false;
  return true;
}
bool startsWithI(sv s, sv p) { return s.size() >= p.size() && ieq(s.substr(0, p.size()), p); }

size_t parseNumber(sv s, float& out) {
  size_t i = 0;
  double sign = 1;
  if (i < s.size() && (s[i] == '+' || s[i] == '-')) { if (s[i] == '-') sign = -1; i++; }
  double v = 0; bool any = false;
  while (i < s.size() && isDigit(s[i])) { v = v * 10 + (s[i++] - '0'); any = true; }
  if (i + 1 < s.size() && s[i] == '.' && isDigit(s[i + 1])) {
    i++; double f = 0.1;
    while (i < s.size() && isDigit(s[i])) { v += (s[i++] - '0') * f; f *= 0.1; any = true; }
  } else if (any && i < s.size() && s[i] == '.') i++;
  if (!any) return 0;
  if (i + 1 < s.size() && lower(s[i]) == 'e' && (isDigit(s[i + 1]) || ((s[i + 1] == '-' || s[i + 1] == '+') && i + 2 < s.size() && isDigit(s[i + 2])))) {
    i++; int es = 1, e = 0;
    if (s[i] == '-') { es = -1; i++; } else if (s[i] == '+') i++;
    while (i < s.size() && isDigit(s[i])) e = std::min(e * 10 + (s[i++] - '0'), 400);
    v *= std::pow(10.0, es * e);
  }
  out = (float)std::clamp(sign * v, -3e38, 3e38);
  return i;
}
float toFloat(sv s, float d) { float f; return parseNumber(trim(s), f) ? f : d; }

uint32_t decodeUtf8(sv s, size_t& i) {
  unsigned char c = s[i++];
  if (c < 0x80) return c;
  int n = c >= 0xF0 ? 3 : c >= 0xE0 ? 2 : c >= 0xC0 ? 1 : 0;
  if (!n) return 0xFFFD;
  uint32_t cp = c & (0x3F >> n);
  while (n--) {
    if (i >= s.size() || ((unsigned char)s[i] & 0xC0) != 0x80) return 0xFFFD;
    cp = cp << 6 | (s[i++] & 0x3F);
  }
  return cp;
}
void appendUtf8(Str& o, uint32_t c) {
  if (c < 0x80) o += (char)c;
  else if (c < 0x800) { o += (char)(0xC0 | c >> 6); o += (char)(0x80 | (c & 63)); }
  else if (c < 0x10000) { o += (char)(0xE0 | c >> 12); o += (char)(0x80 | (c >> 6 & 63)); o += (char)(0x80 | (c & 63)); }
  else { o += (char)(0xF0 | c >> 18); o += (char)(0x80 | (c >> 12 & 63)); o += (char)(0x80 | (c >> 6 & 63)); o += (char)(0x80 | (c & 63)); }
}
static std::vector<sv> splitImpl(sv s, char sep) {
  std::vector<sv> r; int depth = 0; char q = 0; size_t st = 0;
  auto push = [&](size_t e) { sv p = trim(s.substr(st, e - st)); if (sep || !p.empty()) r.push_back(p); };
  for (size_t i = 0; i < s.size(); i++) {
    char c = s[i];
    if (q) { if (c == '\\') i++; else if (c == q) q = 0; continue; }
    if (c == '"' || c == '\'') q = c;
    else if (c == '(' || c == '[') depth++;
    else if (c == ')' || c == ']') depth--;
    else if (depth <= 0 && (sep ? c == sep : isSpace(c))) { push(i); st = i + 1; }
  }
  push(s.size());
  return r;
}
std::vector<sv> splitSpace(sv s) { return splitImpl(s, 0); }
std::vector<sv> splitTop(sv s, char sep) { return splitImpl(s, sep); }
double nowMs() {
  return std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now().time_since_epoch()).count();
}
}  // namespace facet
