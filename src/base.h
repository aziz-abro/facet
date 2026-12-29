// Facet: core utilities. Interned strings ("atoms"), UTF-8 helpers, number parsing.
#pragma once
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <functional>
#include <memory>
#include <string>
#include <string_view>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace facet {
using sv = std::string_view;
using Str = std::string;

// An Atom is an index into a global string table: O(1) compare and hash.
// StyleX pages repeat a few thousand class names tens of thousands of times.
using Atom = uint32_t;
Atom intern(sv s);
const Str& atomStr(Atom a);

inline bool isSpace(char c) { return c == ' ' || c == '\n' || c == '\t' || c == '\r' || c == '\f'; }
inline bool isDigit(char c) { return c >= '0' && c <= '9'; }
inline bool isAlpha(char c) { return (c | 32) >= 'a' && (c | 32) <= 'z'; }
inline char lower(char c) { return c >= 'A' && c <= 'Z' ? c + 32 : c; }
sv trim(sv s);
Str toLower(sv s);
bool ieq(sv a, sv b);
bool startsWithI(sv s, sv prefix);
inline bool contains(sv s, sv n) { return s.find(n) != sv::npos; }

// Parses a CSS-style number at the front of `s`; returns chars consumed (0 = none).
size_t parseNumber(sv s, float& out);
float toFloat(sv s, float dflt = 0);

uint32_t decodeUtf8(sv s, size_t& i);  // advances i
void appendUtf8(Str& out, uint32_t cp);

// Splits on whitespace, or on a separator at paren depth 0 (quotes respected).
std::vector<sv> splitSpace(sv s);
std::vector<sv> splitTop(sv s, char sep);

inline constexpr float kNaN = __builtin_nanf("");
#define FACET_ISNAN(x) __builtin_isnan(x)
double nowMs();
}  // namespace facet
