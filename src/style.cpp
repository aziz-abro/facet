#include "style.h"
#include "css.h"
namespace facet {
// ---------------------------------------------------------------- lengths
float Length::resolve(float base) const {
  if (k == Fixed) return pct == 0 ? px : px + pct * base;
  if (k != Expr) return kNaN;
  switch (e->op) {
    case MathExpr::Scale: return e->a[0].resolve(base) * e->f;
    case MathExpr::Sum: { float r = 0; for (auto& x : e->a) r += x.resolve(base); return r; }
    default: {
      float r = kNaN;
      for (auto& x : e->a) { float v = x.resolve(base); if (FACET_ISNAN(v)) return kNaN; r = FACET_ISNAN(r) ? v : e->op == MathExpr::Min ? std::min(r, v) : std::max(r, v); }
      return r;
    }
  }
}
namespace {
const MathExpr* makeExpr(MathExpr::Op op, std::vector<Length> a, float f = 1) {
  // Expressions are immutable and few; dedupe so a long session can't grow this without bound.
  static std::vector<std::unique_ptr<MathExpr>> pool;
  for (size_t i = pool.size(); i-- > 0 && i + 256 > pool.size();) if (pool[i]->op == op && pool[i]->f == f && pool[i]->a == a) return pool[i].get();
  pool.push_back(std::make_unique<MathExpr>(MathExpr{op, std::move(a), f}));
  return pool.back().get();
}
struct Val { bool num = false; float n = 0; Length l; };
struct Calc {
  sv s; size_t i = 0; const LengthCtx& c; bool ok = true;
  void ws() { while (i < s.size() && isSpace(s[i])) i++; }
  static Length scale(Length l, float f) {
    if (l.k == Length::Fixed) return Length::fixed(l.px * f, l.pct * f);
    return {Length::Expr, 0, 0, makeExpr(MathExpr::Scale, {l}, f)};
  }
  Val sum() {
    Val a = prod();
    while (ok) {
      ws();
      if (i >= s.size() || (s[i] != '+' && s[i] != '-')) break;
      float sg = s[i++] == '-' ? -1 : 1;
      Val b = prod();
      if (a.num && b.num) a.n += sg * b.n;
      else {
        if (a.num) a = {false, 0, Length::fixed(a.n)};
        if (b.num) b = {false, 0, Length::fixed(b.n)};
        if (a.l.k == Length::Fixed && b.l.k == Length::Fixed) a.l = Length::fixed(a.l.px + sg * b.l.px, a.l.pct + sg * b.l.pct);
        else a.l = {Length::Expr, 0, 0, makeExpr(MathExpr::Sum, {a.l, scale(b.l, sg)})};
      }
    }
    return a;
  }
  Val prod() {
    Val a = atom();
    while (ok) {
      ws();
      if (i >= s.size() || (s[i] != '*' && s[i] != '/')) break;
      char op = s[i++];
      Val b = atom();
      if (op == '/') { if (!b.num || b.n == 0) { ok = false; break; } b.n = 1 / b.n; }
      if (a.num && b.num) a.n *= b.n;
      else if (b.num) a.l = scale(a.l, b.n);
      else if (a.num) a = {false, 0, scale(b.l, a.n)};
      else ok = false;
    }
    return a;
  }
  Val atom() {
    ws();
    if (i >= s.size()) { ok = false; return {}; }
    if (s[i] == '(') { i++; Val v = sum(); ws(); if (i < s.size() && s[i] == ')') i++; return v; }
    if (s[i] == '-' && i + 1 < s.size() && (isAlpha(s[i + 1]) || s[i + 1] == '(')) { i++; Val v = atom(); if (v.num) v.n = -v.n; else v.l = scale(v.l, -1); return v; }
    if (isAlpha(s[i]) || (s[i] == '-' && i + 1 < s.size() && s[i + 1] == '-')) {
      size_t b = i;
      while (i < s.size() && (isAlpha(s[i]) || s[i] == '-')) i++;
      sv fn = s.substr(b, i - b);
      if (fn.starts_with("-webkit-")) fn.remove_prefix(8);
      if (i >= s.size() || s[i] != '(') { ok = false; return {}; }
      i++;
      std::vector<Val> args;
      while (ok) { args.push_back(sum()); ws(); if (i < s.size() && s[i] == ',') { i++; continue; } break; }
      if (i < s.size() && s[i] == ')') i++;
      if (fn == "calc") return args[0];
      bool mn = fn == "min", mx = fn == "max", cl = fn == "clamp" && args.size() == 3;
      if (!mn && !mx && !cl) { ok = false; return {}; }
      if (cl) return combine(false, {args[0], combine(true, {args[1], args[2]})});
      return combine(mn, args);
    }
    float f; size_t n = parseNumber(s.substr(i), f);
    if (!n) { ok = false; return {}; }
    i += n;
    size_t b = i;
    while (i < s.size() && (isAlpha(s[i]) || s[i] == '%')) i++;
    sv u = s.substr(b, i - b);
    if (u.empty()) return {true, f};
    float k = 0;
    if (u == "px") k = 1; else if (u == "%") return {false, 0, Length::fixed(0, f / 100)};
    else if (u == "em") k = c.em; else if (u == "rem") k = c.rem; else if (u == "ch" || u == "ex") k = c.em * .5f;
    else if (u == "vh" || u == "dvh" || u == "svh" || u == "lvh") k = c.vh / 100; else if (u == "vw" || u == "dvw" || u == "svw" || u == "lvw") k = c.vw / 100;
    else if (u == "vmin") k = std::min(c.vw, c.vh) / 100; else if (u == "vmax") k = std::max(c.vw, c.vh) / 100;
    else if (u == "pt") k = 4 / 3.f; else if (u == "in") k = 96; else if (u == "cm") k = 96 / 2.54f; else if (u == "mm") k = 96 / 25.4f;
    else if (u == "deg" || u == "s") return {true, f}; else if (u == "ms") return {true, f / 1000}; else if (u == "turn") return {true, f * 360}; else if (u == "rad") return {true, f * 57.29578f};
    else { ok = false; return {}; }
    return {false, 0, Length::fixed(f * k)};
  }
  static Val combine(bool mn, std::vector<Val> v) {
    bool nums = std::all_of(v.begin(), v.end(), [](Val& x) { return x.num; });
    bool plain = !nums && std::all_of(v.begin(), v.end(), [](Val& x) { return x.num || (x.l.k == Length::Fixed && x.l.pct == 0); });
    if (nums || plain) {
      float r = nums || v[0].num ? v[0].n : v[0].l.px;
      for (auto& x : v) { float q = x.num ? x.n : x.l.px; r = mn ? std::min(r, q) : std::max(r, q); }
      return nums ? Val{true, r} : Val{false, 0, Length::fixed(r)};
    }
    std::vector<Length> a; for (auto& x : v) a.push_back(x.num ? Length::fixed(x.n) : x.l);
    return {false, 0, {Length::Expr, 0, 0, makeExpr(mn ? MathExpr::Min : MathExpr::Max, std::move(a))}};
  }
};
}  // namespace
static bool parseVal(sv s, Val& out, const LengthCtx& c) {
  Calc k{trim(s), 0, c};
  out = k.sum(); k.ws();
  return k.ok && k.i >= k.s.size();
}
bool parseLength(sv s, Length& out, const LengthCtx& c) {
  s = trim(s);
  if (s.empty()) return false;
  if (isAlpha(s[0]) || s[0] == '-') {
    if (s == "auto") { out = {Length::Auto}; return true; }
    if (s == "none") { out = {Length::None}; return true; }
    sv t = s; for (sv p : {sv("-webkit-"), sv("-moz-")}) if (t.starts_with(p)) t.remove_prefix(p.size());
    if (t == "min-content") { out = {Length::MinContent}; return true; }
    if (t == "max-content" || t == "intrinsic") { out = {Length::MaxContent}; return true; }
    if (t.starts_with("fit-content")) { out = {Length::FitContent}; return true; }
    if (t == "fill-available" || t == "stretch") { out = Length::fixed(0, 1); return true; }
  }
  Val v;
  if (!parseVal(s, v, c)) return false;
  if (v.num) { out = Length::fixed(v.n); return v.n == 0 || contains(s, "("); }
  out = v.l;
  return true;
}
static float num(sv s, float d = 0) { static const LengthCtx c; Val v; if (parseVal(s, v, c)) return v.num ? v.n : v.l.k == Length::Fixed ? (v.l.pct ? v.l.pct : v.l.px) : d; return d; }

// ---------------------------------------------------------------- colors
static Color hsl(float h, float s, float l, float a) {
  h = std::fmod(std::fmod(h, 360) + 360, 360) / 360;
  auto f = [&](float n) { float k = std::fmod(n + h * 12, 12); return l - s * std::min(l, 1 - l) * std::max(-1.f, std::min({k - 3, 9 - k, 1.f})); };
  return Color::rgba(f(0) * 255, f(8) * 255, f(4) * 255, a);
}
bool parseColor(sv s, Color& out) {
  s = trim(s);
  if (s.empty()) return false;
  if (s[0] == '#') {
    uint32_t v = 0; size_t n = s.size() - 1;
    for (char c : s.substr(1)) { c = lower(c); int d = isDigit(c) ? c - '0' : c >= 'a' && c <= 'f' ? c - 'a' + 10 : -1; if (d < 0) return false; v = v << 4 | d; }
    if (n == 3) v = v << 4 | 15;
    if (n == 3 || n == 4) { uint32_t r = 0; for (int i = 3; i >= 0; i--) { uint32_t d = v >> (i * 4) & 15; r = r << 8 | d * 17; } out = {r}; return true; }
    if (n == 6) { out = {v << 8 | 255}; return true; }
    if (n == 8) { out = {v}; return true; }
    return false;
  }
  size_t p = s.find('(');
  if (p != sv::npos && s.back() == ')') {
    Str fn = toLower(s.substr(0, p)); sv in = s.substr(p + 1, s.size() - p - 2);
    // Relative colors: rgb(from <color> r g b / a). Channel names are replaced by their numbers, then the result is read normally.
    if (in.starts_with("from ")) {
      auto w = splitSpace(in.substr(5)); if (w.size() < 2) return false; Color b; if (!parseColor(w[0], b)) return false; if (b.current) { out = b; return true; }
      float R = b.r() / 255.f, Gc = b.g() / 255.f, B = b.b() / 255.f, hi = std::max({R, Gc, B}), lo = std::min({R, Gc, B}), d = hi - lo, L = (hi + lo) / 2, H = d == 0 ? 0 : hi == R ? 60 * std::fmod((Gc - B) / d + 6, 6.f) : hi == Gc ? 60 * ((B - R) / d + 2) : 60 * ((R - Gc) / d + 4), S = d == 0 ? 0 : d / (1 - std::fabs(2 * L - 1));
      bool h = fn.starts_with("hsl"); if (!h && !fn.starts_with("rgb") && fn != "color") { out = b; return true; }
      sv rest = trim(in.substr(w[0].data() + w[0].size() - in.data())); if (fn == "color") rest = trim(rest.substr(rest.find(' ') == sv::npos ? rest.size() : rest.find(' ')));
      Str t; for (size_t i = 0; i < rest.size();) {
        if (!isAlpha(rest[i])) { t += rest[i++]; continue; } size_t e = i; while (e < rest.size() && isAlpha(rest[e])) e++; sv k = rest.substr(i, e - i); bool word = i == 0 || (!isDigit(rest[i - 1]) && rest[i - 1] != '.' && rest[i - 1] != '%'); i = e; char x[32]; float v = NAN;
        if (word) { if (k == "alpha") v = b.a() / 255.f; else if (k.size() == 1) { if (h) v = k == "h" ? H : k == "s" ? S * 100 : k == "l" ? L * 100 : NAN; else { float m = fn == "color" ? 1 : 255; v = k == "r" ? R * m : k == "g" ? Gc * m : k == "b" ? B * m : NAN; } } }
        if (std::isnan(v)) t += k; else { snprintf(x, sizeof x, "%.5g", v); t += x; }
      }
      std::vector<sv> ch; sv al; { auto parts = splitTop(t, '/'); ch = splitSpace(parts[0]); if (parts.size() > 1) al = trim(parts[1]); } if (ch.size() < 3) return false;
      float a = al.empty() ? b.a() / 255.f : num(al, 1);
      auto n = [&](int i, float full) { sv x = ch[i]; return x.back() == '%' ? num(x) * full : num(x); };
      if (h) out = hsl(n(0, 360), n(1, 100) / 100, n(2, 100) / 100, a); else { float m = fn == "color" ? 255 : 1; out = Color::rgba(std::lround(n(0, 255 / m) * m), std::lround(n(1, 255 / m) * m), std::lround(n(2, 255 / m) * m), a); }
      return true;
    }
    if (fn == "color-mix") {
      auto parts = splitTop(in, ',');
      if (parts.size() != 3) return false;
      Color c[2]; float w[2] = {-1, -1};
      for (int i = 0; i < 2; i++) {
        sv col;
        for (sv t : splitSpace(parts[i + 1])) if (t.back() == '%' && (isDigit(t[0]) || t[0] == '.')) w[i] = toFloat(t) / 100; else col = t;
        if (!parseColor(col, c[i])) return false;
      }
      if (w[0] < 0 && w[1] < 0) w[0] = w[1] = .5f; else if (w[0] < 0) w[0] = 1 - w[1]; else if (w[1] < 0) w[1] = 1 - w[0];
      float sum = w[0] + w[1]; if (sum <= 0) return false;
      float k = std::min(sum, 1.f); w[0] /= sum; w[1] /= sum;
      float a0 = c[0].a() / 255.f * w[0], a1 = c[1].a() / 255.f * w[1], a = a0 + a1;
      auto m = [&](int x, int y) { return a > 0 ? (x * a0 + y * a1) / a : 0; };
      out = Color::rgba(m(c[0].r(), c[1].r()), m(c[0].g(), c[1].g()), m(c[0].b(), c[1].b()), a * k);
      return true;
    }
    if (fn == "light-dark") return parseColor(splitTop(in, ',')[0], out);
    std::vector<sv> v;
    for (size_t i = 0, st = 0; i <= in.size(); i++) if (i == in.size() || in[i] == ',' || in[i] == '/' || isSpace(in[i])) { if (i > st) v.push_back(in.substr(st, i - st)); st = i + 1; }
    if (fn == "color" && v.size() >= 4) { out = Color::rgba(num(v[1]) * 255, num(v[2]) * 255, num(v[3]) * 255, v.size() > 4 ? num(v[4], 1) : 1); return true; }
    if (v.size() == 2 && (fn == "rgba" || fn == "rgb") && v[0][0] == '#') { if (!parseColor(v[0], out)) return false; out.v = (out.v & ~255u) | (uint32_t)std::lround(num(v[1], 1) * 255); return true; }
    if (v.size() < 3) return false;
    float a = v.size() > 3 ? num(v[3], 1) : 1;
    if (fn == "rgb" || fn == "rgba") { auto ch = [](sv x) { return x.back() == '%' ? num(x) * 255 : num(x); }; out = Color::rgba(std::lround(ch(v[0])), std::lround(ch(v[1])), std::lround(ch(v[2])), a); return true; }
    if (fn == "oklch" || fn == "oklab") {
      float L = num(v[0]), A, B; if (fn == "oklch") { float C = v[1].back() == '%' ? num(v[1]) * .4f : num(v[1]), h = num(v[2]) * (float)M_PI / 180; A = C * std::cos(h); B = C * std::sin(h); } else { A = v[1].back() == '%' ? num(v[1]) * .4f : num(v[1]); B = v[2].back() == '%' ? num(v[2]) * .4f : num(v[2]); }
      auto cube = [](float x) { return x * x * x; }; float l = cube(L + .3963377774f * A + .2158037573f * B), m = cube(L - .1055613458f * A - .0638541728f * B), q = cube(L - .0894841775f * A - 1.291485548f * B);
      auto g = [](float x) { x = std::clamp(x, 0.f, 1.f); return std::lround(255 * (x <= .0031308f ? 12.92f * x : 1.055f * std::pow(x, 1 / 2.4f) - .055f)); };
      out = Color::rgba(g(4.0767416621f * l - 3.3077115913f * m + .2309699292f * q), g(-1.2684380046f * l + 2.6097574011f * m - .3413193965f * q), g(-.0041960863f * l - .7034186147f * m + 1.707614701f * q), a); return true;
    }
    if (fn == "hsl" || fn == "hsla") { out = hsl(num(v[0]), num(v[1]), num(v[2]), a); return true; }
    return false;
  }
  static const std::unordered_map<Str, uint32_t> names{{"transparent", 0}, {"black", 0xff}, {"white", 0xffffffff}, {"red", 0xff0000ff}, {"green", 0x008000ff}, {"blue", 0x0000ffff},
    {"yellow", 0xffff00ff}, {"orange", 0xffa500ff}, {"gray", 0x808080ff}, {"grey", 0x808080ff}, {"silver", 0xc0c0c0ff}, {"lightgray", 0xd3d3d3ff}, {"lightgrey", 0xd3d3d3ff},
    {"darkgray", 0xa9a9a9ff}, {"darkgrey", 0xa9a9a9ff}, {"purple", 0x800080ff}, {"pink", 0xffc0cbff}, {"cyan", 0x00ffffff}, {"aqua", 0x00ffffff}, {"magenta", 0xff00ffff},
    {"navy", 0x000080ff}, {"teal", 0x008080ff}, {"maroon", 0x800000ff}, {"olive", 0x808000ff}, {"lime", 0x00ff00ff}, {"gold", 0xffd700ff}, {"brown", 0xa52a2aff},
    {"whitesmoke", 0xf5f5f5ff}, {"gainsboro", 0xdcdcdcff}, {"dimgray", 0x696969ff}, {"crimson", 0xdc143cff}, {"tomato", 0xff6347ff}, {"coral", 0xff7f50ff}, {"indigo", 0x4b0082ff},
    {"violet", 0xee82eeff}, {"beige", 0xf5f5dcff}, {"ivory", 0xfffff0ff}, {"lightblue", 0xadd8e6ff}, {"skyblue", 0x87ceebff}, {"dodgerblue", 0x1e90ffff}, {"royalblue", 0x4169e1ff},
    {"steelblue", 0x4682b4ff}, {"rebeccapurple", 0x663399ff}, {"lightgreen", 0x90ee90ff}, {"darkgreen", 0x006400ff}, {"darkblue", 0x00008bff}, {"darkred", 0x8b0000ff},
    {"canvas", 0xffffffff}, {"canvastext", 0xff}, {"highlight", 0xb3d7ffff}, {"field", 0xffffffff}, {"fieldtext", 0xff}, {"buttonface", 0xefefefff}, {"buttontext", 0xff}, {"linktext", 0x0000eeff}, {"graytext", 0x808080ff}};
  Str l = toLower(s);
  if (l == "currentcolor") { out = {0, true}; return true; }
  auto it = names.find(l);
  if (it == names.end()) return false;
  out = {it->second};
  return true;
}
Str colorToCss(Color c) {
  char b[64];
  if (c.a() == 255) snprintf(b, sizeof b, "rgb(%d, %d, %d)", c.r(), c.g(), c.b());
  else snprintf(b, sizeof b, "rgba(%d, %d, %d, %.3g)", c.r(), c.g(), c.b(), c.a() / 255.0);
  return b;
}

// ---------------------------------------------------------------- variables
static bool substitute(StyleEngine& se, sv in, const Style& s, VarMap* scope, Str& out, int depth);
static bool lookupVar(StyleEngine& se, Atom name, const Style& s, VarMap* scope, Str& out, int depth) {
  bool noInherit = se.nonInherited.count(name);
  for (VarMap* m = scope; m; m = m->parent.get()) {
    if (noInherit && !(s.ownVars && m == s.vars.get())) break;
    auto it = m->map.find(name);
    if (it == m->map.end()) continue;
    auto& e = it->second;
    if (e.state == 1 || e.state == 3) return false;
    if (e.state == 0) {
      if (contains(e.raw, "var(") || contains(e.raw, "env(")) {
        e.state = 1;
        Str r; bool ok = substitute(se, e.raw, s, m, r, depth + 1);
        e.state = ok ? 2 : 3; e.resolved = std::move(r);
        if (!ok) return false;
      } else { e.resolved = e.raw; e.state = 2; }
    }
    if (e.resolved == "initial") break;
    out += e.resolved;
    return true;
  }
  if (noInherit) { sv init = se.nonInherited[name]; if (!init.empty()) { out += init; return true; } }
  return false;
}
static bool substitute(StyleEngine& se, sv in, const Style& s, VarMap* scope, Str& out, int depth) {
  if (depth > 24) return false;
  size_t i = 0;
  while (i < in.size()) {
    size_t p = in.find("var(", i), q = in.find("env(", i);
    bool env = q < p;
    if (env) p = q;
    if (p == sv::npos) { out += in.substr(i); break; }
    out += in.substr(i, p - i);
    int d = 0; size_t e = p + 3;
    for (; e < in.size(); e++) { if (in[e] == '(') d++; else if (in[e] == ')' && --d == 0) break; }
    sv body = in.substr(p + 4, std::min(e, in.size()) - p - 4);
    size_t c = body.find(',');
    sv name = trim(body.substr(0, c));
    Str tmp;
    bool ok = !env && lookupVar(se, intern(name), s, scope, tmp, depth);
    if (!ok) {
      tmp.clear();
      if (c == sv::npos) { if (env) tmp = "0px"; else return false; }
      else if (!substitute(se, trim(body.substr(c + 1)), s, scope, tmp, depth + 1)) return false;
    }
    out += tmp; if (out.size() > 1 << 20) return false;
    i = std::min(e + 1, in.size());
  }
  return true;
}

// ---------------------------------------------------------------- applying declarations
void Style::inheritFrom(const Style& p) {
  vars = p.vars; color = p.color; fontSize = p.fontSize; lineHeight = p.lineHeight; lhKind = p.lhKind; fontWeight = p.fontWeight; italic = p.italic;
  visible = p.visible; rtl = p.rtl; pointerEvents = p.pointerEvents; userSelect = p.userSelect; family = p.family; letterSpacing = p.letterSpacing;
  textAlign = p.textAlign; white = p.white; breakAll = p.breakAll; breakWord = p.breakWord; transformText = p.transformText; cursor = p.cursor; listStyle = p.listStyle;
  fill = p.fill; stroke = p.stroke; strokeWidth = p.strokeWidth; fillOpacity = p.fillOpacity; strokeOpacity = p.strokeOpacity; dashOffset = p.dashOffset; dash = p.dash;
  lineCap = p.lineCap; lineJoin = p.lineJoin; evenOdd = p.evenOdd; clipEvenOdd = p.clipEvenOdd; textShadow = p.textShadow;
}

static Align parseAlign(sv v) {
  if (v.starts_with("safe ")) v.remove_prefix(5);
  static const std::unordered_map<sv, Align> m{{"auto", Align::Auto}, {"normal", Align::Normal}, {"stretch", Align::Stretch}, {"start", Align::Start}, {"flex-start", Align::Start}, {"self-start", Align::Start},
    {"left", Align::Start}, {"end", Align::End}, {"flex-end", Align::End}, {"self-end", Align::End}, {"right", Align::End}, {"center", Align::Center}, {"baseline", Align::Baseline},
    {"space-between", Align::Between}, {"space-around", Align::Around}, {"space-evenly", Align::Evenly}};
  auto it = m.find(v); return it == m.end() ? Align::Normal : it->second;
}
static uint8_t borderStyle(sv v) { return v == "none" || v == "hidden" ? 0 : v == "dashed" ? 2 : v == "dotted" ? 3 : 1; }
static bool isBorderStyle(sv v) { return v == "none" || v == "hidden" || v == "solid" || v == "dashed" || v == "dotted" || v == "double" || v == "inset" || v == "outset" || v == "groove" || v == "ridge"; }
static Str urlOf(sv v) {
  size_t p = v.find("url(");
  if (p == sv::npos) return "";
  size_t e; sv in = v.substr(p + 4);
  while (!in.empty() && isSpace(in[0])) in.remove_prefix(1);
  if (!in.empty() && (in[0] == '"' || in[0] == '\'')) { e = in.find(in[0], 1); in = in.substr(1, e == sv::npos ? sv::npos : e - 1); }
  else in = trim(in.substr(0, in.find(')')));
  return cssUnescape(in);
}
static sv fnArgs(sv v) { size_t p = v.find('('); size_t e = v.rfind(')'); return p == sv::npos || e == sv::npos || e < p ? sv() : v.substr(p + 1, e - p - 1); }

static std::shared_ptr<Gradient> parseGradient(sv v, const LengthCtx& c) {
  auto g = std::make_shared<Gradient>();
  sv name = v.substr(0, v.find('('));
  if (name.starts_with("-webkit-")) name.remove_prefix(8);
  if (name.starts_with("repeating-")) { g->repeating = true; name.remove_prefix(10); }
  if (name != "linear-gradient" && name != "radial-gradient") return nullptr;
  g->radial = name[0] == 'r';
  auto parts = splitTop(fnArgs(v), ',');
  size_t i = 0;
  if (parts.empty()) return nullptr;
  Color tmp;
  sv f = parts[0];
  auto first = splitSpace(f);
  if (!first.empty() && !parseColor(first[0], tmp)) {
    i = 1;
    if (!g->radial) {
      if (f.starts_with("to ")) {
        bool t = contains(f, "top"), b = contains(f, "bottom"), l = contains(f, "left"), r = contains(f, "right");
        g->corner = (t || b) && (l || r);
        g->angle = t ? (r ? 45 : l ? 315 : 0) : b ? (r ? 135 : l ? 225 : 180) : r ? 90 : 270;
      } else g->angle = num(f, 180);
    } else if (size_t at = f.find("at "); at != sv::npos) {
      auto p = splitSpace(f.substr(at + 3));
      auto pos = [](sv x, float d) { return x == "center" ? .5f : x == "left" || x == "top" ? 0.f : x == "right" || x == "bottom" ? 1.f : x.back() == '%' ? toFloat(x) / 100 : d; };
      if (p.size() > 0) g->cx = pos(p[0], .5f);
      if (p.size() > 1) g->cy = pos(p[1], .5f);
    }
  }
  for (; i < parts.size(); i++) {
    auto w = splitSpace(parts[i]);
    if (w.empty()) continue;
    ColorStop st;
    if (!parseColor(w[0], st.c)) continue;
    if (w.size() == 1) g->stops.push_back(st);
    for (size_t k = 1; k < w.size(); k++) { Length l; if (parseLength(w[k], l, c) && l.k == Length::Fixed) { st.px = l.pct == 0 && l.px != 0; st.pos = st.px ? l.px : l.pct; } g->stops.push_back(st); }
  }
  return g->stops.size() < 1 ? nullptr : g;
}
static void parsePos(sv v, Length& x, Length& y, const LengthCtx& c) {
  auto w = splitSpace(v);
  auto one = [&](sv t, Length& o) { if (t == "center") o = Length::fixed(0, .5f); else if (t == "left" || t == "top") o = Length::fixed(0); else if (t == "right" || t == "bottom") o = Length::fixed(0, 1); else parseLength(t, o, c); };
  if (w.size() == 1) { if (w[0] == "top" || w[0] == "bottom") { x = Length::fixed(0, .5f); one(w[0], y); } else { one(w[0], x); y = Length::fixed(0, .5f); } }
  else if (w.size() == 2) { bool sw = w[0] == "top" || w[0] == "bottom" || w[1] == "left" || w[1] == "right"; one(w[sw], x); one(w[!sw], y); }
  else if (w.size() == 4) for (int i = 0; i < 4; i += 2) {
    Length o; parseLength(w[i + 1], o, c);
    if (w[i] == "right" || w[i] == "bottom") o = Length::fixed(-o.px, 1 - o.pct);
    (w[i] == "left" || w[i] == "right" ? x : y) = o;
  }
}
static void parseBgSize(sv v, BgLayer& l, const LengthCtx& c) {
  l.w = l.h = {}; l.size = v == "cover" ? 1 : v == "contain" ? 2 : 0;
  if (l.size) return;
  auto w = splitSpace(v);
  if (w.size() > 0) parseLength(w[0], l.w, c);
  if (w.size() > 1) parseLength(w[1], l.h, c);
}
static void parseRepeat(sv v, BgLayer& l) { l.repX = !(contains(v, "no-repeat") || v == "repeat-y"); l.repY = !(contains(v, "no-repeat") || v == "repeat-x"); }
static void bgImage(sv v, BgLayer& l, const LengthCtx& c) { l.url.clear(); l.grad = nullptr; if (contains(v, "url(") && !contains(v, "gradient(")) l.url = urlOf(v); else if (contains(v, "gradient(")) l.grad = parseGradient(v, c); }

static std::vector<Shadow> parseShadows(sv v, const LengthCtx& c) {
  std::vector<Shadow> r;
  if (v == "none") return r;
  for (sv p : splitTop(v, ',')) {
    Shadow s; s.c.current = true; int n = 0; bool ok = false;
    for (sv w : splitSpace(p)) {
      if (w == "inset") { s.inset = true; continue; }
      Length l;
      if (parseLength(w, l, c)) { (n == 0 ? s.x : n == 1 ? s.y : n == 2 ? s.blur : s.spread) = l.px; n++; ok = true; }
      else parseColor(w, s.c);
    }
    if (ok) r.push_back(s);
  }
  return r;
}
std::vector<TOp> parseTransform(sv v, const LengthCtx& c) {
  std::vector<TOp> r;
  if (v == "none") return r;
  for (sv w : splitSpace(v)) {
    Str fn = toLower(w.substr(0, w.find('(')));
    auto a = splitTop(fnArgs(w), ',');
    if (a.empty()) continue;
    TOp o{TOp::Translate};
    if (fn == "translate" || fn == "translate3d") { parseLength(a[0], o.x, c); if (a.size() > 1) parseLength(a[1], o.y, c); }
    else if (fn == "translatex") parseLength(a[0], o.x, c);
    else if (fn == "translatey") parseLength(a[0], o.y, c);
    else if (fn == "scale" || fn == "scale3d") { o.t = TOp::Scale; o.a = num(a[0], 1); o.b = a.size() > 1 ? num(a[1], 1) : o.a; }
    else if (fn == "scalex") { o.t = TOp::Scale; o.a = num(a[0], 1); }
    else if (fn == "scaley") { o.t = TOp::Scale; o.b = num(a[0], 1); }
    else if (fn == "rotate" || fn == "rotatez") { o.t = TOp::Rotate; o.a = num(a[0]); }
    else if (fn == "skewx") { o.t = TOp::Skew; o.a = num(a[0]); o.b = 0; }
    else if (fn == "matrix" && a.size() == 6) { o.t = TOp::Matrix; for (int i = 0; i < 6; i++) o.m[i] = num(a[i]); }
    else continue;
    r.push_back(o);
  }
  return r;
}
static std::vector<FilterOp> parseFilter(sv v, const LengthCtx& c) {
  std::vector<FilterOp> r;
  if (v == "none") return r;
  static const std::unordered_map<sv, FilterOp::T> m{{"blur", FilterOp::Blur}, {"brightness", FilterOp::Brightness}, {"contrast", FilterOp::Contrast}, {"grayscale", FilterOp::Grayscale},
    {"invert", FilterOp::Invert}, {"opacity", FilterOp::Opacity}, {"saturate", FilterOp::Saturate}, {"sepia", FilterOp::Sepia}, {"hue-rotate", FilterOp::HueRotate}, {"drop-shadow", FilterOp::DropShadow}};
  for (sv w : splitSpace(v)) {
    auto it = m.find(w.substr(0, w.find('(')));
    if (it == m.end()) continue;
    FilterOp f{it->second};
    if (f.t == FilterOp::DropShadow) { auto s = parseShadows(fnArgs(w), c); if (s.empty()) continue; f.sh = s[0]; }
    else if (f.t == FilterOp::Blur) { Length l; if (parseLength(fnArgs(w), l, c)) f.v = l.px; }
    else f.v = num(fnArgs(w), 1);
    r.push_back(f);
  }
  return r;
}
static Track parseTrack(sv v, const LengthCtx& c) {
  Track t;
  if (v.starts_with("minmax(")) {
    auto a = splitTop(fnArgs(v), ',');
    if (a.size() == 2) { t = parseTrack(a[1], c); Track m = parseTrack(a[0], c); if (m.t == Track::Len) { t.hasMin = true; t.min = m.l; } }
    return t;
  }
  if (v.ends_with("fr")) { t.t = Track::Fr; t.fr = toFloat(v, 1); return t; }
  if (v == "min-content") { t.t = Track::MinC; return t; }
  if (v == "max-content") { t.t = Track::MaxC; return t; }
  Length l;
  if (parseLength(v, l, c) && l.numeric()) { t.t = Track::Len; t.l = l; }
  return t;
}
static std::shared_ptr<GridTemplate> parseTemplate(sv v, const LengthCtx& c) {
  if (v == "none" || v.empty()) return nullptr;
  auto g = std::make_shared<GridTemplate>();
  Str spaced; if (contains(v, "[")) { for (char ch : v) { if (ch == '[') spaced += ' '; spaced += ch; if (ch == ']') spaced += ' '; } v = spaced; }
  for (sv w : splitSpace(v)) {
    if (w[0] == '[') { for (sv n : splitSpace(w.substr(1, w.size() - 2))) g->names.push_back({Str(n), (int)g->tracks.size()}); continue; }
    if (w.starts_with("repeat(")) {
      sv in = fnArgs(w); size_t k = in.find(',');
      if (k == sv::npos) continue;
      sv n = trim(in.substr(0, k)); std::vector<Track> ts; std::vector<std::pair<Str, int>> rn;
      for (sv t : splitSpace(in.substr(k + 1))) if (t[0] != '[') ts.push_back(parseTrack(t, c)); else rn.push_back({Str(t.substr(1, t.size() - 2)), (int)ts.size()});
      if (n == "auto-fill" || n == "auto-fit") { g->autoRepeatAt = (int)g->tracks.size(); g->autoFit = n == "auto-fit"; g->autoTracks = ts; }
      else for (int i = 0, m = std::clamp(atoi(Str(n).c_str()), 0, 200); i < m; i++) { for (auto& [q, at] : rn) g->names.push_back({q, (int)g->tracks.size() + at}); g->tracks.insert(g->tracks.end(), ts.begin(), ts.end()); }
    } else g->tracks.push_back(parseTrack(w, c));
  }
  return g;
}
static std::shared_ptr<GridAreas> parseAreas(sv v) {
  auto g = std::make_shared<GridAreas>(); size_t i = 0;
  while ((i = v.find_first_of("\"'", i)) != sv::npos) {
    size_t e = v.find(v[i], i + 1); if (e == sv::npos) break; int c = 0;
    for (sv n : splitSpace(v.substr(i + 1, e - i - 1))) { if (n[0] != '.') { bool hit = false; for (auto& a : g->list) if (a.name == n) { a.c0 = std::min(a.c0, c); a.c1 = std::max(a.c1, c + 1); a.r1 = g->rows + 1; hit = true; } if (!hit) g->list.push_back({Str(n), c, g->rows, c + 1, g->rows + 1}); } c++; }
    g->cols = std::max(g->cols, c); g->rows++; i = e + 1;
  }
  return g->rows ? g : nullptr;
}
static void gridName(Style& s, int k, sv v) {
  v = trim(v); bool named = !v.empty() && v != "auto" && (isAlpha(v[0]) || v[0] == '_' || (v[0] == '-' && v.size() > 1 && !isDigit(v[1]))) && !v.starts_with("span");
  if (!named && !s.gridNames) return; auto n = s.gridNames ? std::make_shared<std::array<Str, 4>>(*s.gridNames) : std::make_shared<std::array<Str, 4>>(); (*n)[k] = named ? Str(v) : Str(); s.gridNames = n;
}
static int gridLine(sv v) {
  v = trim(v);
  if (v.starts_with("span")) return -1000 - std::clamp(atoi(Str(trim(v.substr(4))).c_str()), 1, 999);
  return std::clamp(atoi(Str(v).c_str()), -999, 999);
}
static std::vector<std::array<float, 4>> gCurves;
static uint8_t timingOf(sv v) {
  bool step = v.starts_with("step");  // kept as {-1, count, 1 if it jumps first, 0}
  if (step || v.starts_with("cubic-bezier(")) {
    std::array<float, 4> c{-1, 1, v == "step-start" ? 1.f : 0.f, 0};
    if (v.starts_with("steps(")) { auto w = splitTop(v.substr(6, v.size() - 7), ','); c[1] = std::max(1.f, std::floor(toFloat(trim(w[0]), 1))); if (w.size() > 1) c[2] = contains(w[1], "start"); }
    else if (!step) { auto w = splitTop(v.substr(13, v.size() - 14), ','); if (w.size() != 4) return 0; for (int i = 0; i < 4; i++) c[i] = toFloat(trim(w[i])); }
    for (size_t i = 0; i < gCurves.size(); i++) if (gCurves[i] == c) return (uint8_t)(16 + i); if (gCurves.size() >= 200) return 0; gCurves.push_back(c); return (uint8_t)(15 + gCurves.size());
  }
  return v == "linear" ? 1 : v == "ease-in" ? 2 : v == "ease-out" ? 3 : v == "ease-in-out" ? 4 : 0;
}
static float timeOf(sv v) { float f = 0; size_t n = parseNumber(v, f); return trim(v.substr(n)) == "ms" ? f / 1000 : f; }

static const Element* gStyled = nullptr;  // element being styled, for attr()
static void applyDecl(Style& s, const Style& parent, P p, sv v, const LengthCtx& c) {
  static const Style kInit;
  if (v.empty()) return;
  bool inh = v == "inherit", ini = v == "initial" || v == "unset" || v == "revert" || v == "revert-layer";
  const Style* from = inh || (ini && v != "initial" && isInherited(p)) ? &parent : ini ? &kInit : nullptr;
  Length l; Color col;
  if (!from) s.own |= p == P::color ? 1 : p == P::fill ? 2 : p == P::stroke ? 4 : p == P::stroke_width ? 8 : p == P::fill_opacity ? 16 : 0;
  auto len = [&](Length& dst, bool allowNeg = true) { if (parseLength(v, l, c)) dst = l; };
#define KW(field) if (from) { s.field = from->field; break; }
  auto four = [&](auto&& set) { auto w = splitSpace(v); if (w.empty()) return; sv t = w[0], r = w.size() > 1 ? w[1] : t, b = w.size() > 2 ? w[2] : t, lf = w.size() > 3 ? w[3] : r; set(0, t); set(1, r); set(2, b); set(3, lf); };
  auto two = [&](auto&& set, int a, int b) { auto w = splitSpace(v); if (w.empty()) return; set(a, w[0]); set(b, w.size() > 1 ? w[1] : w[0]); };
  auto setM = [&](int i, sv t) { if (parseLength(t, l, c)) s.margin[i] = l; };
  auto setP = [&](int i, sv t) { if (parseLength(t, l, c) && l.numeric()) s.padding[i] = l; };
  auto setI = [&](int i, sv t) { if (parseLength(t, l, c)) s.inset[i] = l; };
  auto bw = [&](int i, sv t) { if (t == "thin") s.borderW[i] = 1; else if (t == "medium") s.borderW[i] = 3; else if (t == "thick") s.borderW[i] = 5; else if (parseLength(t, l, c)) s.borderW[i] = std::max(0.f, l.px); };
  auto border1 = [&](int i) {
    s.borderW[i] = 3; s.borderS[i] = 0; s.borderC[i] = {0, true};
    if (from) { if (inh) { s.borderW[i] = parent.borderW[i]; s.borderS[i] = parent.borderS[i]; s.borderC[i] = parent.borderC[i]; } return; }
    for (sv w : splitSpace(v)) { if (isBorderStyle(w)) s.borderS[i] = borderStyle(w); else if (parseColor(w, col)) s.borderC[i] = col; else bw(i, w); }
  };
  auto corner = [&](int i) { if (from) { s.radius[i] = from->radius[i]; return; } auto w = splitSpace(v); if (!w.empty() && parseLength(w[0], l, c)) s.radius[i] = l; };
  auto layer0 = [&]() -> BgLayer& { if (s.bgLayers.empty()) s.bgLayers.emplace_back(); return s.bgLayers[0]; };
  auto perLayer = [&](auto&& fn) { auto parts = splitTop(v, ','); if (s.bgLayers.empty()) s.bgLayers.emplace_back(); for (size_t i = 0; i < std::max(parts.size(), s.bgLayers.size()); i++) { if (i >= s.bgLayers.size()) s.bgLayers.emplace_back(); fn(s.bgLayers[i], parts[i % parts.size()]); } };
  auto anim = [&](auto&& fn) { auto parts = splitTop(v, ','); while (s.anims.size() < parts.size()) s.anims.emplace_back(); for (size_t i = 0; i < s.anims.size(); i++) fn(s.anims[i], parts[i % parts.size()]); };
  auto pt = [&](Paint& d) { if (v == "none") d = {0}; else if (contains(v, "url(")) { d.k = 2; d.url = urlOf(v); } else if (parseColor(v, col)) { d = {1, col}; } };
  auto ovf = [](sv t) { return t == "hidden" ? Overflow::Hidden : t == "clip" ? Overflow::Clip : t == "auto" || t == "overlay" ? Overflow::Auto : t == "scroll" ? Overflow::Scroll : Overflow::Visible; };
  int is = s.rtl ? 1 : 3, ie = s.rtl ? 3 : 1;
  switch (p) {
    case P::color: KW(color) if (parseColor(v, col)) s.color = col.current ? parent.color : col; break;
    case P::font_size: {
      KW(fontSize)
      static const std::unordered_map<sv, float> kw{{"xx-small", 9}, {"x-small", 10}, {"small", 13}, {"medium", 16}, {"large", 18}, {"x-large", 24}, {"xx-large", 32}};
      if (auto it = kw.find(v); it != kw.end()) s.fontSize = it->second;
      else if (v == "smaller") s.fontSize = parent.fontSize / 1.2f; else if (v == "larger") s.fontSize = parent.fontSize * 1.2f;
      else { LengthCtx pc = c; pc.em = parent.fontSize; if (parseLength(v, l, pc)) { float f = l.resolve(parent.fontSize); if (f >= 0) s.fontSize = f; } }
      break;
    }
    case P::font_weight: KW(fontWeight) s.fontWeight = v == "bold" ? 700 : v == "normal" ? 400 : v == "bolder" ? std::min(900, parent.fontWeight + 300) : v == "lighter" ? 300 : (int)num(v, 400); break;
    case P::font_style: KW(italic) s.italic = v != "normal"; break;
    case P::font_family: KW(family) s.family = intern(v); break;
    case P::font: {
      if (from) { s.fontSize = from->fontSize; s.fontWeight = from->fontWeight; s.family = from->family; s.italic = from->italic; s.lineHeight = from->lineHeight; s.lhKind = from->lhKind; break; }
      auto w = splitSpace(v); size_t i = 0;
      s.fontWeight = 400; s.italic = false; s.lhKind = 0;
      for (; i < w.size(); i++) {
        if (w[i] == "bold") s.fontWeight = 700; else if (w[i] == "italic") s.italic = true; else if (w[i] == "normal") {}
        else if (float f; parseNumber(w[i], f) == w[i].size() && f >= 100) s.fontWeight = f;
        else break;
      }
      if (i < w.size()) {
        sv sz = w[i]; size_t sl = sz.find('/');
        applyDecl(s, parent, P::font_size, sz.substr(0, sl), c);
        if (sl != sv::npos) { LengthCtx lc = c; lc.em = s.fontSize; applyDecl(s, parent, P::line_height, sz.substr(sl + 1), lc); }
        if (i + 1 < w.size()) s.family = intern(v.substr(w[i + 1].data() - v.data()));
      }
      break;
    }
    case P::line_height: {
      if (from) { s.lineHeight = from->lineHeight; s.lhKind = from->lhKind; break; }
      if (v == "normal") { s.lhKind = 0; break; }
      Val x; if (!parseVal(v, x, c)) break;
      if (x.num) { s.lhKind = 1; s.lineHeight = x.n; } else { s.lhKind = 2; s.lineHeight = x.l.resolve(s.fontSize); }
      break;
    }
    case P::letter_spacing: KW(letterSpacing) if (v == "normal") s.letterSpacing = 0; else if (parseLength(v, l, c)) s.letterSpacing = l.resolve(s.fontSize); break;
    case P::text_align: KW(textAlign) s.textAlign = v == "center" || v == "-webkit-center" ? TextAlign::Center : v == "left" ? TextAlign::Left : v == "right" ? TextAlign::Right : v == "end" ? TextAlign::End : v == "justify" ? TextAlign::Justify : TextAlign::Start; break;
    case P::white_space: KW(white) s.white = v == "nowrap" ? White::Nowrap : v == "pre" ? White::Pre : v == "pre-wrap" ? White::PreWrap : v == "pre-line" ? White::PreLine : v == "break-spaces" ? White::BreakSpaces : White::Normal; break;
    case P::word_break: if (from) { s.breakAll = from->breakAll; break; } s.breakAll = v == "break-all"; if (v == "break-word") s.breakWord = true; break;
    case P::overflow_wrap: KW(breakWord) s.breakWord = v == "break-word" || v == "anywhere"; break;
    case P::text_transform: KW(transformText) s.transformText = v == "uppercase" ? 1 : v == "lowercase" ? 2 : v == "capitalize" ? 3 : 0; break;
    case P::visibility: KW(visible) s.visible = v == "visible"; break;
    case P::cursor: {
      KW(cursor)
      static const std::unordered_map<sv, Cursor> m{{"default", Cursor::Default}, {"pointer", Cursor::Pointer}, {"text", Cursor::Text}, {"not-allowed", Cursor::NotAllowed}, {"grab", Cursor::Grab},
        {"grabbing", Cursor::Grabbing}, {"move", Cursor::Move}, {"ew-resize", Cursor::ColResize}, {"col-resize", Cursor::ColResize}, {"ns-resize", Cursor::RowResize}, {"row-resize", Cursor::RowResize},
        {"none", Cursor::None}, {"crosshair", Cursor::Crosshair}, {"zoom-in", Cursor::ZoomIn}, {"wait", Cursor::Wait}};
      auto it = m.find(v); s.cursor = it == m.end() ? Cursor::Auto : it->second; break;
    }
    case P::pointer_events: KW(pointerEvents) s.pointerEvents = v != "none"; break;
    case P::user_select: KW(userSelect) s.userSelect = v != "none"; break;
    case P::list_style_type: case P::list_style: KW(listStyle) s.listStyle = contains(v, "none") ? 0 : contains(v, "decimal") ? 2 : 1; break;
    case P::direction: KW(rtl) s.rtl = v == "rtl"; break;
    case P::fill: KW(fill) pt(s.fill); break;
    case P::stroke: KW(stroke) pt(s.stroke); break;
    case P::stroke_width: KW(strokeWidth) { Val x; if (parseVal(v, x, c)) s.strokeWidth = x.num ? x.n : x.l.px; } break;
    case P::fill_opacity: KW(fillOpacity) s.fillOpacity = num(v, 1); break;
    case P::stroke_opacity: KW(strokeOpacity) s.strokeOpacity = num(v, 1); break;
    case P::stroke_linecap: KW(lineCap) s.lineCap = v == "round" ? 1 : v == "square" ? 2 : 0; break;
    case P::stroke_linejoin: KW(lineJoin) s.lineJoin = v == "round" ? 1 : v == "bevel" ? 2 : 0; break;
    case P::stroke_dasharray: KW(dash) s.dash.clear(); if (v != "none") { Str t(v); std::replace(t.begin(), t.end(), ',', ' '); for (sv w : splitSpace(t)) s.dash.push_back(toFloat(w)); } break;
    case P::stroke_dashoffset: KW(dashOffset) s.dashOffset = toFloat(v); break;
    case P::fill_rule: KW(evenOdd) s.evenOdd = v == "evenodd"; break;
    case P::clip_rule: KW(clipEvenOdd) s.clipEvenOdd = v == "evenodd"; break;
    case P::text_shadow: KW(textShadow) s.textShadow = parseShadows(v, c); break;
    case P::display: {
      KW(display)
      static const std::unordered_map<sv, Display> m{{"none", Display::None}, {"block", Display::Block}, {"inline", Display::Inline}, {"inline-block", Display::InlineBlock}, {"flex", Display::Flex},
        {"inline-flex", Display::InlineFlex}, {"-webkit-box", Display::Block}, {"-webkit-inline-box", Display::InlineBlock}, {"-webkit-flex", Display::Flex}, {"grid", Display::Grid}, {"inline-grid", Display::InlineGrid},
        {"table", Display::Table}, {"inline-table", Display::InlineTable}, {"table-row", Display::TableRow}, {"table-cell", Display::TableCell}, {"table-row-group", Display::TableRowGroup}, {"table-header-group", Display::TableRowGroup},
        {"table-footer-group", Display::TableRowGroup}, {"table-caption", Display::Block}, {"list-item", Display::ListItem}, {"contents", Display::Contents}, {"flow-root", Display::FlowRoot}};
      auto it = m.find(v); if (it != m.end()) s.display = it->second; break;
    }
    case P::float_: KW(floatK) s.floatK = v == "left" ? 1 : v == "right" ? 2 : v == "inline-start" ? (s.rtl ? 2 : 1) : v == "inline-end" ? (s.rtl ? 1 : 2) : 0; break;
    case P::position: KW(position) s.position = v == "relative" ? Position::Relative : v == "absolute" ? Position::Absolute : v == "fixed" ? Position::Fixed : contains(v, "sticky") ? Position::Sticky : Position::Static; break;
    case P::overflow: { if (from) { s.ox = from->ox; s.oy = from->oy; break; } auto w = splitSpace(v); s.ox = ovf(w[0]); s.oy = ovf(w.back()); break; }
    case P::overflow_x: KW(ox) s.ox = ovf(v); break;
    case P::overflow_y: KW(oy) s.oy = ovf(v); break;
    case P::box_sizing: KW(borderBox) s.borderBox = v == "border-box"; break;
    case P::width: KW(width) len(s.width); break;
    case P::height: KW(height) len(s.height); break;
    case P::min_width: if (from) { s.minW = from->minW; s.minWAuto = from->minWAuto; break; } if (parseLength(v, l, c)) { s.minWAuto = l.isAuto(); s.minW = l.isAuto() ? Length::fixed(0) : l; } break;
    case P::min_height: if (from) { s.minH = from->minH; s.minHAuto = from->minHAuto; break; } if (parseLength(v, l, c)) { s.minHAuto = l.isAuto(); s.minH = l.isAuto() ? Length::fixed(0) : l; } break;
    case P::max_width: KW(maxW) len(s.maxW); break;
    case P::max_height: KW(maxH) len(s.maxH); break;
    case P::aspect_ratio: { KW(aspect) if (contains(v, "auto")) { if (v == "auto") { s.aspect = 0; break; } } auto w = splitTop(v.starts_with("auto") ? trim(v.substr(4)) : v, '/'); float a = num(w[0]), b = w.size() > 1 ? num(w[1], 1) : 1; s.aspect = b > 0 ? a / b : 0; break; }
    case P::margin: if (from) { for (int i = 0; i < 4; i++) s.margin[i] = from->margin[i]; break; } four(setM); break;
    case P::margin_x: if (from) { s.margin[is] = from->margin[is]; s.margin[ie] = from->margin[ie]; break; } two(setM, is, ie); break;
    case P::margin_y: if (from) { s.margin[0] = from->margin[0]; s.margin[2] = from->margin[2]; break; } two(setM, 0, 2); break;
    case P::margin_top: KW(margin[0]) setM(0, v); break; case P::margin_right: KW(margin[1]) setM(1, v); break;
    case P::margin_bottom: KW(margin[2]) setM(2, v); break; case P::margin_left: KW(margin[3]) setM(3, v); break;
    case P::margin_inline_start: KW(margin[is]) setM(is, v); break; case P::margin_inline_end: KW(margin[ie]) setM(ie, v); break;
    case P::padding: if (from) { for (int i = 0; i < 4; i++) s.padding[i] = from->padding[i]; break; } four(setP); break;
    case P::padding_x: if (from) { s.padding[is] = from->padding[is]; s.padding[ie] = from->padding[ie]; break; } two(setP, is, ie); break;
    case P::padding_y: if (from) { s.padding[0] = from->padding[0]; s.padding[2] = from->padding[2]; break; } two(setP, 0, 2); break;
    case P::padding_top: KW(padding[0]) setP(0, v); break; case P::padding_right: KW(padding[1]) setP(1, v); break;
    case P::padding_bottom: KW(padding[2]) setP(2, v); break; case P::padding_left: KW(padding[3]) setP(3, v); break;
    case P::padding_inline_start: KW(padding[is]) setP(is, v); break; case P::padding_inline_end: KW(padding[ie]) setP(ie, v); break;
    case P::inset: if (from) { for (int i = 0; i < 4; i++) s.inset[i] = from->inset[i]; break; } four(setI); break;
    case P::inset_x: if (from) { s.inset[is] = from->inset[is]; s.inset[ie] = from->inset[ie]; break; } two(setI, is, ie); break;
    case P::inset_y: if (from) { s.inset[0] = from->inset[0]; s.inset[2] = from->inset[2]; break; } two(setI, 0, 2); break;
    case P::top: KW(inset[0]) setI(0, v); break; case P::right: KW(inset[1]) setI(1, v); break;
    case P::bottom: KW(inset[2]) setI(2, v); break; case P::left: KW(inset[3]) setI(3, v); break;
    case P::inset_inline_start: KW(inset[is]) setI(is, v); break; case P::inset_inline_end: KW(inset[ie]) setI(ie, v); break;
    case P::border: for (int i = 0; i < 4; i++) border1(i); break;
    case P::border_top: border1(0); break; case P::border_right: border1(1); break; case P::border_bottom: border1(2); break; case P::border_left: border1(3); break;
    case P::border_inline_start: border1(is); break; case P::border_inline_end: border1(ie); break;
    case P::border_width: if (from) { for (int i = 0; i < 4; i++) s.borderW[i] = from->borderW[i]; break; } four(bw); break;
    case P::border_style: if (from) { for (int i = 0; i < 4; i++) s.borderS[i] = from->borderS[i]; break; } four([&](int i, sv t) { s.borderS[i] = borderStyle(t); }); break;
    case P::border_color: if (from) { for (int i = 0; i < 4; i++) s.borderC[i] = from->borderC[i]; break; } four([&](int i, sv t) { if (parseColor(t, col)) s.borderC[i] = col; }); break;
    case P::border_top_width: case P::border_right_width: case P::border_bottom_width: case P::border_left_width: { int i = (int)p - (int)P::border_top_width; KW(borderW[i]) bw(i, v); break; }
    case P::border_inline_start_width: KW(borderW[is]) bw(is, v); break; case P::border_inline_end_width: KW(borderW[ie]) bw(ie, v); break;
    case P::border_top_style: case P::border_right_style: case P::border_bottom_style: case P::border_left_style: { int i = (int)p - (int)P::border_top_style; KW(borderS[i]) s.borderS[i] = borderStyle(v); break; }
    case P::border_inline_start_style: KW(borderS[is]) s.borderS[is] = borderStyle(v); break; case P::border_inline_end_style: KW(borderS[ie]) s.borderS[ie] = borderStyle(v); break;
    case P::border_top_color: case P::border_right_color: case P::border_bottom_color: case P::border_left_color: { int i = (int)p - (int)P::border_top_color; KW(borderC[i]) if (parseColor(v, col)) s.borderC[i] = col; break; }
    case P::border_inline_start_color: KW(borderC[is]) if (parseColor(v, col)) s.borderC[is] = col; break; case P::border_inline_end_color: KW(borderC[ie]) if (parseColor(v, col)) s.borderC[ie] = col; break;
    case P::border_radius: { if (from) { for (int i = 0; i < 4; i++) s.radius[i] = from->radius[i]; break; } sv keep = v; v = trim(v.substr(0, v.find('/'))); four([&](int i, sv t) { if (parseLength(t, l, c)) s.radius[i] = l; }); v = keep; break; }
    case P::border_top_left_radius: corner(0); break; case P::border_top_right_radius: corner(1); break;
    case P::border_bottom_right_radius: corner(2); break; case P::border_bottom_left_radius: corner(3); break;
    case P::border_start_start_radius: corner(s.rtl ? 1 : 0); break; case P::border_start_end_radius: corner(s.rtl ? 0 : 1); break;
    case P::border_end_start_radius: corner(s.rtl ? 2 : 3); break; case P::border_end_end_radius: corner(s.rtl ? 3 : 2); break;
    case P::flex: {
      if (from) { s.grow = from->grow; s.shrink = from->shrink; s.basis = from->basis; s.basisPct = from->basisPct; break; }
      if (v == "none") { s.grow = s.shrink = 0; s.basis = {}; break; }
      if (v == "auto") { s.grow = s.shrink = 1; s.basis = {}; break; }
      s.grow = 1; s.shrink = 1; s.basis = Length::fixed(0); s.basisPct = true; int n = 0;
      for (sv w : splitSpace(v)) { float f; if (n < 2 && parseNumber(w, f) == w.size()) { (n++ ? s.shrink : s.grow) = f; } else if (parseLength(w, l, c)) { s.basis = l; s.basisPct = w.back() == '%'; } else if (w == "content") s.basis = {Length::MaxContent}; }
      break;
    }
    case P::flex_grow: KW(grow) s.grow = num(v); break;
    case P::flex_shrink: KW(shrink) s.shrink = num(v, 1); break;
    case P::flex_basis: KW(basis) s.basisPct = v.back() == '%'; if (v == "content") s.basis = {Length::MaxContent}; else len(s.basis); break;
    case P::flex_direction: case P::flex_flow: case P::flex_wrap: {
      if (from) { if (p != P::flex_wrap) { s.column = from->column; s.reverse = from->reverse; } if (p != P::flex_direction) { s.wrap = from->wrap; s.wrapReverse = from->wrapReverse; } break; }
      if (p != P::flex_wrap) { s.column = contains(v, "column"); s.reverse = contains(v, "row-reverse") || contains(v, "column-reverse"); }
      if (p != P::flex_direction) { s.wrap = contains(v, "wrap") && !contains(v, "nowrap"); s.wrapReverse = contains(v, "wrap-reverse"); }
      break;
    }
    case P::order: KW(order) s.order = (int)num(v); break;
    case P::justify_content: KW(justify) s.justify = parseAlign(v); break;
    case P::align_items: KW(items) s.items = parseAlign(v); break;
    case P::align_self: KW(self) s.self = parseAlign(v); break;
    case P::align_content: KW(content) s.content = parseAlign(v); break;
    case P::justify_items: KW(justifyItems) s.justifyItems = parseAlign(v); break;
    case P::justify_self: KW(justifySelf) s.justifySelf = parseAlign(v); break;
    case P::place_items: { if (from) break; auto w = splitSpace(v); s.items = parseAlign(w[0]); s.justifyItems = parseAlign(w.back()); break; }
    case P::place_content: { if (from) break; auto w = splitSpace(v); s.content = parseAlign(w[0]); s.justify = parseAlign(w.back()); break; }
    case P::place_self: { if (from) break; auto w = splitSpace(v); s.self = parseAlign(w[0]); s.justifySelf = parseAlign(w.back()); break; }
    case P::gap: { if (from) { s.rowGap = from->rowGap; s.colGap = from->colGap; break; } auto w = splitSpace(v); if (parseLength(w[0], l, c)) s.rowGap = l; if (parseLength(w.back(), l, c)) s.colGap = l; break; }
    case P::row_gap: KW(rowGap) if (v == "normal") s.rowGap = Length::fixed(0); else len(s.rowGap); break;
    case P::column_gap: KW(colGap) if (v == "normal") s.colGap = Length::fixed(0); else len(s.colGap); break;
    case P::z_index: if (from) { s.z = from->z; s.zAuto = from->zAuto; break; } s.zAuto = v == "auto"; s.z = s.zAuto ? 0 : (int)num(v); break;
    case P::opacity: KW(opacity) s.opacity = std::clamp(num(v, 1), 0.f, 1.f); break;
    case P::background_color: KW(bg) if (parseColor(v, col)) s.bg = col; break;
    case P::background: {
      s.bgLayers.clear(); s.bg = {0}; if (from) { s.bgLayers = from->bgLayers; s.bg = from->bg; break; }
      for (sv part : splitTop(v, ',')) {
        BgLayer L; bool any = false; Str pos; bool slash = false; Str size;
        for (sv w : splitSpace(part)) {
          if (contains(w, "url(") || contains(w, "gradient(")) { bgImage(w, L, c); any = true; }
          else if (contains(w, "repeat")) parseRepeat(w, L);
          else if (w == "fixed") L.fixed = true; else if (w == "none" || w == "scroll" || w == "local" || w.ends_with("-box")) {}
          else if (w == "/") slash = true;
          else if (parseColor(w, col)) s.bg = col;
          else if (size_t sl = w.find('/'); sl != sv::npos) { pos += Str(" ") + Str(w.substr(0, sl)); size = Str(w.substr(sl + 1)); slash = true; }
          else (slash ? size : pos) += " " + Str(w);
        }
        if (!pos.empty()) parsePos(trim(pos), L.px, L.py, c);
        if (!size.empty()) parseBgSize(trim(size), L, c);
        if (any) s.bgLayers.push_back(L);
      }
      break;
    }
    case P::background_image: {
      if (from) { for (auto& L : s.bgLayers) { L.url.clear(); L.grad = nullptr; } if (inh) s.bgLayers = parent.bgLayers; break; }
      perLayer([&](BgLayer& L, sv t) { bgImage(t, L, c); }); break;
    }
    case P::background_position: if (from) { for (auto& L : s.bgLayers) L.px = L.py = Length::fixed(0); break; } perLayer([&](BgLayer& L, sv t) { parsePos(t, L.px, L.py, c); }); break;
    case P::background_position_x: { Length y; parsePos(v, layer0().px, y, c); break; }
    case P::background_position_y: { if (parseLength(v, l, c)) layer0().py = l; break; }
    case P::background_size: if (from) { for (auto& L : s.bgLayers) { L.w = L.h = {}; L.size = 0; } break; } perLayer([&](BgLayer& L, sv t) { parseBgSize(t, L, c); }); break;
    case P::background_repeat: if (from) break; perLayer([&](BgLayer& L, sv t) { parseRepeat(t, L); }); break;
    case P::background_attachment: if (from) { for (auto& L : s.bgLayers) L.fixed = false; break; } perLayer([&](BgLayer& L, sv t) { L.fixed = t == "fixed"; }); break;
    case P::background_clip: s.bgClipText = v == "text"; break;
    case P::box_shadow: KW(shadows) s.shadows = parseShadows(v, c); break;
    case P::transform: KW(transform) s.transform = parseTransform(v, c); break;
    case P::transform_origin: if (from) { s.originX = from->originX; s.originY = from->originY; break; } { auto w = splitSpace(v); Str t(w[0]); if (w.size() > 1) t += " " + Str(w[1]); parsePos(t, s.originX, s.originY, c); } break;
    case P::translate: { if (from || v == "none") { s.hasTranslate = false; break; } auto w = splitSpace(v); s.translate = {TOp::Translate}; parseLength(w[0], s.translate.x, c); if (w.size() > 1) parseLength(w[1], s.translate.y, c); s.hasTranslate = true; break; }
    case P::scale: { if (from || v == "none") { s.hasScale = false; break; } auto w = splitSpace(v); s.scale = {TOp::Scale}; s.scale.a = num(w[0], 1); s.scale.b = w.size() > 1 ? num(w[1], 1) : s.scale.a; s.hasScale = true; break; }
    case P::rotate: if (from || v == "none") { s.hasRotate = false; break; } s.rotate = {TOp::Rotate}; s.rotate.a = num(v); s.hasRotate = true; break;
    case P::filter: KW(filter) s.filter = parseFilter(v, c); break;
    case P::backdrop_filter: s.backdrop = !from && v != "none"; break;
    case P::scrollbar_width: s.noBar = from ? from->noBar : v == "none"; break;
    case P::scroll_snap_type: s.snapAxis = 0; s.snapMust = false; if (!from) for (sv w : splitSpace(v)) { if (w == "x" || w == "inline") s.snapAxis = 1; else if (w == "y" || w == "block") s.snapAxis = 2; else if (w == "both") s.snapAxis = 3; else if (w == "mandatory") s.snapMust = true; } break;
    case P::scroll_snap_align: { s.snapAlign = 0; if (from) break; sv w = splitSpace(v)[0]; s.snapAlign = w == "start" ? 1 : w == "center" ? 2 : w == "end" ? 3 : 0; break; }
    case P::scroll_snap_stop: s.snapStop = !from && v == "always"; break;
    case P::overscroll_behavior: { if (from) { s.holdX = s.holdY = false; break; } auto w = splitSpace(v); s.holdX = w[0] != "auto"; s.holdY = w.back() != "auto"; break; }
    case P::overscroll_behavior_x: s.holdX = !from && v != "auto"; break;
    case P::overscroll_behavior_y: s.holdY = !from && v != "auto"; break;
    case P::object_fit: KW(fit) s.fit = v == "contain" ? Fit::Contain : v == "cover" ? Fit::Cover : v == "none" ? Fit::None : v == "scale-down" ? Fit::ScaleDown : Fit::Fill; break;
    case P::object_position: if (from) { s.posX = from->posX; s.posY = from->posY; break; } parsePos(v, s.posX, s.posY, c); break;
    case P::outline: s.outlineW = 3; s.outlineS = 0; s.outlineC = {0, true}; if (from) break; for (sv w : splitSpace(v)) { if (w == "auto") s.outlineS = 1; else if (isBorderStyle(w)) s.outlineS = borderStyle(w); else if (parseColor(w, col)) s.outlineC = col; else if (parseLength(w, l, c)) s.outlineW = l.px; } break;
    case P::outline_width: KW(outlineW) if (parseLength(v, l, c)) s.outlineW = l.px; break;
    case P::outline_style: KW(outlineS) s.outlineS = v == "auto" ? 1 : borderStyle(v); break;
    case P::outline_color: KW(outlineC) if (parseColor(v, col)) s.outlineC = col; break;
    case P::outline_offset: KW(outlineOff) if (parseLength(v, l, c)) s.outlineOff = l.px; break;
    case P::text_decoration: case P::text_decoration_line: s.underline = contains(v, "underline"); s.lineThrough = contains(v, "line-through"); break;
    case P::text_overflow: KW(ellipsis) s.ellipsis = v == "ellipsis"; break;
    case P::line_clamp: KW(lineClamp) s.lineClamp = v == "none" ? 0 : (int)num(v); break;
    case P::vertical_align: {
      KW(valign)
      static const std::unordered_map<sv, VAlign> m{{"baseline", VAlign::Baseline}, {"top", VAlign::Top}, {"middle", VAlign::Middle}, {"bottom", VAlign::Bottom}, {"text-top", VAlign::TextTop}, {"text-bottom", VAlign::TextBottom}, {"sub", VAlign::Sub}, {"super", VAlign::Super}};
      if (auto it = m.find(v); it != m.end()) s.valign = it->second; else if (parseLength(v, l, c)) { s.valign = VAlign::Length; s.valignPx = l.resolve(s.fontSize * 1.2f); }
      break;
    }
    case P::content: {
      s.hasContent = !(from || v == "none" || v == "normal"); s.contentText.clear(); s.contentUrl.clear(); s.contentAttr = false;
      if (!s.hasContent) break;
      if (contains(v, "url(")) { s.contentUrl = urlOf(v); break; }
      for (sv w : splitSpace(v)) if (w.size() >= 2 && (w[0] == '"' || w[0] == '\'')) s.contentText += cssUnescape(w.substr(1, w.size() - 2));
        else if (w.starts_with("attr(") && gStyled) { sv n = fnArgs(w); n = trim(n.substr(0, n.find(','))); s.contentAttr = true; s.contentText += gStyled->attrOr(intern(toLower(splitSpace(n).empty() ? n : splitSpace(n)[0]))); }
      break;
    }
    case P::clip_path: {
      s.clipShape = 0; s.clipPathUrl.clear(); if (from || v == "none") break;
      if (contains(v, "url(")) { s.clipPathUrl = urlOf(v); break; }
      sv a = fnArgs(v); a = trim(a.substr(0, a.find("round")));
      if (v.starts_with("inset(")) { s.clipShape = 1; auto w = splitSpace(a); if (w.empty()) { s.clipShape = 0; break; } sv t = w[0], r = w.size() > 1 ? w[1] : t, b = w.size() > 2 ? w[2] : t, lf = w.size() > 3 ? w[3] : r; int i = 0; for (sv x : {t, r, b, lf}) parseLength(x, s.clipArgs[i++], c); }
      else if (v.starts_with("circle(")) { s.clipShape = 2; s.clipArgs[0] = {}; s.clipArgs[1] = s.clipArgs[2] = Length::fixed(0, .5f); auto w = splitSpace(a); if (!w.empty() && w[0] != "at") { if (w[0] == "farthest-side") s.clipArgs[0].k = Length::None; else if (w[0] != "closest-side") parseLength(w[0], s.clipArgs[0], c); } if (size_t at = a.find("at "); at != sv::npos) parsePos(a.substr(at + 3), s.clipArgs[1], s.clipArgs[2], c); }
      break;
    }
    case P::mask_image: {
      if (from || v == "none") { if (!s.maskLayers.empty()) { s.maskLayers[0].url.clear(); s.maskLayers[0].grad = nullptr; } break; }
      if (s.maskLayers.empty()) { s.maskLayers.emplace_back(); s.maskLayers[0].repX = s.maskLayers[0].repY = false; } BgLayer& L = s.maskLayers[0]; Str pos, size; bool slash = false;
      for (sv w : splitSpace(splitTop(v, ',')[0])) { if (contains(w, "url(") || contains(w, "gradient(")) { bgImage(w, L, c); continue; } if (w == "/") { slash = true; continue; } size_t cut = w.find('/'); sv a = cut == sv::npos ? w : w.substr(0, cut); auto put = [&](sv x) { if (x.empty()) return; Str& o = slash ? size : pos; if (contains(x, "repeat") || x == "space" || x == "round" || x == "alpha" || x == "luminance" || x == "match-source" || x.ends_with("-box") || x == "add") return; if (!o.empty()) o += ' '; o += x; }; put(a); if (cut != sv::npos) { slash = true; put(w.substr(cut + 1)); } }
      if (!pos.empty()) parsePos(pos, L.px, L.py, c); if (!size.empty()) parseBgSize(size, L, c);
    } break;
    case P::mask_size: if (s.maskLayers.empty() && !from) { s.maskLayers.emplace_back(); s.maskLayers[0].repX = s.maskLayers[0].repY = false; } if (!from) parseBgSize(v, s.maskLayers[0], c); break;
    case P::mask_position: if (s.maskLayers.empty() && !from) { s.maskLayers.emplace_back(); s.maskLayers[0].repX = s.maskLayers[0].repY = false; } if (!from) parsePos(v, s.maskLayers[0].px, s.maskLayers[0].py, c); break;
    case P::grid_template_columns: KW(gridCols) s.gridCols = parseTemplate(v, c); break;
    case P::grid_template_rows: KW(gridRows) s.gridRows = parseTemplate(v, c); break;
    case P::grid_auto_rows: KW(gridAutoRow) s.gridAutoRow = parseTrack(v, c); break;
    case P::grid_auto_columns: KW(gridAutoCol) s.gridAutoCol = parseTrack(v, c); break;
    case P::grid_template_areas: KW(gridAreas) s.gridAreas = v == "none" ? nullptr : parseAreas(v); break;
    case P::grid_template: {
      s.gridCols = s.gridRows = nullptr; s.gridAreas = nullptr; if (from || v == "none") break; auto w = splitTop(v, '/'); if (w.size() > 1) s.gridCols = parseTemplate(trim(w[1]), c);
      if (contains(w[0], "\"") || contains(w[0], "'")) { s.gridAreas = parseAreas(w[0]); Str rows; bool open = false, need = false; char q = 0; for (char ch : w[0]) { if (open) { if (ch == q) { open = false; need = true; } continue; } if (ch == '"' || ch == '\'') { if (need) rows += " auto "; need = false; open = true; q = ch; continue; } if (!isSpace(ch) && ch != '[') need = false; rows += ch; } if (need) rows += " auto"; s.gridRows = parseTemplate(trim(rows), c); }
      else s.gridRows = parseTemplate(trim(w[0]), c);
    } break;
    case P::grid_column_start: KW(gcs) s.gcs = gridLine(v); gridName(s, 0, v); break; case P::grid_column_end: KW(gce) s.gce = gridLine(v); gridName(s, 1, v); break;
    case P::grid_row_start: KW(grs) s.grs = gridLine(v); gridName(s, 2, v); break; case P::grid_row_end: KW(gre) s.gre = gridLine(v); gridName(s, 3, v); break;
    case P::grid_column: { if (from) { s.gcs = s.gce = 0; break; } auto w = splitTop(v, '/'); s.gcs = gridLine(w[0]); s.gce = w.size() > 1 ? gridLine(w[1]) : 0; gridName(s, 0, w[0]); gridName(s, 1, w.size() > 1 ? w[1] : gridLine(w[0]) == 0 ? w[0] : sv()); break; }
    case P::grid_row: { if (from) { s.grs = s.gre = 0; break; } auto w = splitTop(v, '/'); s.grs = gridLine(w[0]); s.gre = w.size() > 1 ? gridLine(w[1]) : 0; gridName(s, 2, w[0]); gridName(s, 3, w.size() > 1 ? w[1] : gridLine(w[0]) == 0 ? w[0] : sv()); break; }
    case P::grid_area: { s.gcs = s.gce = s.grs = s.gre = 0; s.gridNames = nullptr; if (from) break; auto w = splitTop(v, '/'); static const int slot[] = {2, 0, 3, 1}; for (int i = 0; i < 4; i++) gridName(s, slot[i], (int)w.size() > i ? w[i] : (int)w.size() > i - 2 && i > 1 ? w[i - 2] : w[0]); if (w.size() > 1) { s.grs = gridLine(w[0]); s.gcs = gridLine(w[1]); if (w.size() > 2) s.gre = gridLine(w[2]); if (w.size() > 3) s.gce = gridLine(w[3]); } break; }
    case P::transition: {
      if (from || v == "none" || v == "all 0s ease 0s") { s.trans = nullptr; break; } auto n = std::make_shared<TransSpec>();
      for (sv part : splitTop(v, ',')) {
        static const Atom kAll = intern("all"); Atom prop = kAll; float d[2] = {0, 0}; int k = 0; uint8_t tm = 0;
        for (sv w : splitSpace(trim(part))) { if ((isDigit(w[0]) || w[0] == '.' || w[0] == '-') && w.back() == 's') { if (k < 2) d[k++] = timeOf(w); } else if (w == "linear" || w.starts_with("ease") || w.starts_with("steps") || w.starts_with("step-") || w.starts_with("cubic")) tm = timingOf(w); else if (w != "allow-discrete" && w != "normal") prop = intern(w); }
        n->props.push_back(prop); n->dur.push_back(d[0]); n->delay.push_back(d[1]); n->timing.push_back(tm);
      }
      s.trans = n; break;
    }
    case P::transition_property: case P::transition_duration: case P::transition_delay: case P::transition_timing_function: {
      auto n = s.trans ? std::make_shared<TransSpec>(*s.trans) : std::make_shared<TransSpec>(); auto w = splitTop(v, ','); if (from) w.clear();
      if (p == P::transition_property) { n->props.clear(); for (sv x : w) n->props.push_back(intern(trim(x))); } else if (p == P::transition_timing_function) { n->timing.clear(); for (sv x : w) n->timing.push_back(timingOf(trim(x))); }
      else { auto& l = p == P::transition_duration ? n->dur : n->delay; l.clear(); for (sv x : w) l.push_back(timeOf(trim(x))); }
      s.trans = n; break;
    }
    case P::animation: {
      s.anims.clear(); if (from || v == "none") break;
      for (sv part : splitTop(v, ',')) {
        AnimSpec a; int t = 0;
        for (sv w : splitSpace(part)) {
          if ((isDigit(w[0]) || w[0] == '.' || w[0] == '-') && w.back() == 's') (t++ ? a.delay : a.dur) = timeOf(w);
          else if (w == "infinite") a.iter = INFINITY; else if (float f; parseNumber(w, f) == w.size()) a.iter = f;
          else if (w == "forwards") a.fillF = true; else if (w == "backwards") a.fillB = true; else if (w == "both") a.fillF = a.fillB = true;
          else if (w == "alternate") a.alternate = true; else if (w == "reverse") a.reverse = true; else if (w == "alternate-reverse") a.alternate = a.reverse = true;
          else if (w == "linear" || w.starts_with("ease") || w.starts_with("steps") || w.starts_with("cubic")) a.timing = timingOf(w);
          else if (w == "paused") a.paused = true; else if (w != "none" && w != "normal" && w != "running") a.name = intern(w);
        }
        s.anims.push_back(a);
      }
      break;
    }
    case P::animation_name: if (from || v == "none") { for (auto& a : s.anims) a.name = 0; break; } anim([](AnimSpec& a, sv t) { a.name = t == "none" ? 0 : intern(t); }); break;
    case P::animation_duration: if (!from) anim([](AnimSpec& a, sv t) { a.dur = timeOf(t); }); break;
    case P::animation_delay: if (!from) anim([](AnimSpec& a, sv t) { a.delay = timeOf(t); }); break;
    case P::animation_iteration_count: if (!from) anim([](AnimSpec& a, sv t) { a.iter = t == "infinite" ? INFINITY : toFloat(t, 1); }); break;
    case P::animation_fill_mode: if (!from) anim([](AnimSpec& a, sv t) { a.fillF = t == "forwards" || t == "both"; a.fillB = t == "backwards" || t == "both"; }); break;
    case P::animation_direction: if (!from) anim([](AnimSpec& a, sv t) { a.alternate = t.starts_with("alternate"); a.reverse = contains(t, "reverse"); }); break;
    case P::animation_timing_function: if (!from) anim([](AnimSpec& a, sv t) { a.timing = timingOf(t); }); break;
    case P::animation_play_state: if (!from) anim([](AnimSpec& a, sv t) { a.paused = trim(t) == "paused"; }); break;
    case P::will_change: s.willChange = !from && (contains(v, "transform") || contains(v, "opacity")); break;
    case P::isolation: s.isolate = v == "isolate"; break;
    case P::stop_color: KW(stopColor) if (parseColor(v, col)) s.stopColor = col; break;
    case P::stop_opacity: KW(stopOpacity) s.stopOpacity = num(v, 1); break;
    default: break;
  }
#undef KW
}

// ---------------------------------------------------------------- cascade
struct StyleEngine::Cache {
  struct Key { const Style* parent; std::vector<DeclBlock*> blocks; bool operator==(const Key&) const = default; };
  struct Hash { size_t operator()(const Key& k) const { size_t h = (size_t)k.parent * 31; for (auto* b : k.blocks) h = (h ^ (size_t)b) * 0x9E3779B97F4A7C15ull; return h ^ h >> 32; } };
  struct Val { StyleRef style, parent; };  // the parent is kept so that its address stays unique
  std::unordered_map<Key, Val, Hash> map; size_t limit = 1200;
  uint32_t gen = 0;
  struct Anim { Atom name; double start; bool ended; double held = -1; size_t lo = 0, hi = 0; float f = -2; };  // held: when it was paused; lo, hi, f: what it last showed
  struct Trans { uint8_t group, timing; Atom name; StyleRef from; double start; float dur, delay; };
  struct Active { std::vector<Anim> anims; std::vector<Trans> trans; StyleRef base, parent; bool run = false, endless = false, later = false; StyleRef mixed, mixedFrom, mixedParent; };  // base: the style without any motion applied
  std::unordered_map<Element*, Active> active;
  float rem = 16;
};
StyleEngine::StyleEngine() : cache_(new Cache) { addSheet(kUASheet, nullptr, 0, true); }
StyleEngine::~StyleEngine() = default;
void StyleEngine::forgetElement(Element* e) { cache_->active.erase(e); }

struct Applier {
  static void run(StyleEngine& se, Style& s, const Style& parent, const std::vector<Match>& ms, DeclBlock* inl, float rem) {
    // 1. custom properties
    std::shared_ptr<VarMap> own;
    auto vars = [&](DeclBlock* b, bool imp) {
      b->get();
      if (!b->hasCustom) return;
      for (auto& d : b->decls) if (d.prop == P::Custom && d.important == imp) {
        if (!own) { own = std::make_shared<VarMap>(); own->parent = parent.vars; own->depth = parent.vars ? parent.vars->depth + 1 : 0; }
        if (d.value == "inherit" || d.value == "unset") own->map.erase(d.custom); else own->map[d.custom] = {Str(d.value)};
      }
    };
    for (int imp = 0; imp < 2; imp++) { for (auto& m : ms) vars(m.block, imp); if (inl) vars(inl, imp); }
    if (own) { s.vars = own; s.ownVars = true; }
    LengthCtx c{parent.fontSize, rem, se.env.w, se.env.h};
    Str buf;
    auto each = [&](DeclBlock* b, bool imp, bool fontPass) {
      for (auto& d : b->get()) {
        if (d.prop == P::Custom || d.important != imp) continue;
        bool isEarly = d.prop == P::font_size || d.prop == P::font || d.prop == P::direction;
        if (isEarly != fontPass && !(d.prop == P::font && !fontPass)) continue;
        sv v = d.value;
        if (d.hasVar) { buf.clear(); if (!substitute(se, d.value, s, s.vars.get(), buf, 0)) { if (!isInherited(d.prop)) applyDecl(s, parent, d.prop, "initial", c); else applyDecl(s, parent, d.prop, "inherit", c); continue; } v = trim(buf); }
        if (d.prop == P::font && !fontPass) { LengthCtx pc = c; pc.em = parent.fontSize; float keep = s.fontSize; applyDecl(s, parent, P::font, v, pc); s.fontSize = keep; continue; }  // again in cascade order, so it also beats earlier font-weight, line-height and so on
        applyDecl(s, parent, d.prop, v, c);
      }
    };
    // 2. font-size first (em units depend on it), 3. everything else
    for (bool font : {true, false}) {
      for (int imp = 0; imp < 2; imp++) { for (auto& m : ms) each(m.block, imp, font); if (inl) each(inl, imp, font); }
      c.em = s.fontSize;
    }
  }
};

bool resolveVars(StyleEngine& se, sv in, const Style& s, Str& out) { return substitute(se, in, s, s.vars.get(), out, 0); }
static void svgPresentation(StyleEngine& se, Element* e, Style& s, const Style& parent, const LengthCtx& c) {
  for (auto& a : e->attrs) {
    if (a.name == T::class_ || a.name == T::style_ || a.name == T::d || a.name == T::id || a.name == T::x || a.name == T::y) continue;
    P p = propFromName(atomStr(a.name));
    if (p == P::None) continue;
    bool dim = p == P::width || p == P::height;
    if (dim && e->tag != T::svg) continue;
    if (p == P::transform && e->tag != T::svg) continue;  // geometry transform handled by the SVG painter
    Str v = a.value; if (contains(v, "var(")) { Str r; if (!resolveVars(se, v, s, r)) continue; v = r; }
    if (dim) { float f; if (parseNumber(v, f) == v.size()) v += "px"; }
    applyDecl(s, parent, p, trim(v), c);
  }
}

StyleRef StyleEngine::compute(Element* e, PseudoElt pe, const Style* parent, double now) {
  static const Style kRoot;
  const Style& ps = parent ? *parent : kRoot;
  std::vector<Match> ms;
  collect(e, pe, ms);
  if (pe != PseudoElt::None && ms.empty()) return {};
  DeclBlock* inl = pe == PseudoElt::None ? e->inlineStyle.get() : nullptr;
  bool attrs = pe == PseudoElt::None && (e->ns == NS::SVG || e->hasAttr(T::width) || e->hasAttr(T::height) || e->hasAttr(T::dir) || e->hasAttr(T::hidden));
  bool top = pe == PseudoElt::None && e->doc->fullscreen == e, cacheable = !inl && !attrs && !top;
  Cache::Key key;
  if (cacheable) {
    if (cache_->gen != generation) { cache_->map.clear(); cache_->gen = generation; cache_->limit = 1200; }
    if (cache_->map.size() > cache_->limit) { for (int i = 0; i < 3; i++) std::erase_if(cache_->map, [](auto& x) { return x.second.style->refs == 1; }); cache_->limit = std::max<size_t>(1200, cache_->map.size() * 2); }  // drop what no element uses
    key.parent = parent;
    for (auto& m : ms) key.blocks.push_back(m.block);
    if (auto it = cache_->map.find(key); it != cache_->map.end()) return it->second.style;
  }
  Style* s = new Style;
  StyleRef ref(s);
  s->inheritFrom(ps);
  s->ownVars = false;
  if (attrs) {
    LengthCtx c{ps.fontSize, cache_->rem, env.w, env.h};
    if (e->ns == NS::SVG) svgPresentation(*this, e, *s, ps, c);
    else {
      if (e->tag == T::img || e->tag == T::video || e->tag == T::canvas || e->tag == T::iframe || e->tag == T::td || e->tag == T::table)
        for (Atom a : {T::width, T::height}) if (auto* v = e->attr(a)) { float f; size_t n = parseNumber(*v, f); if (n) (a == T::width ? s->width : s->height) = n < v->size() && (*v)[n] == '%' ? Length::fixed(0, f / 100) : Length::fixed(f); }
      if (auto* d = e->attr(T::dir); d && *d != "auto") s->rtl = *d == "rtl";
      if (e->hasAttr(T::hidden)) s->display = Display::None;
    }
    if ((e->tag == T::img || e->tag == T::video) && e->hasAttr(T::width) && e->hasAttr(T::height)) { float w = toFloat(e->attrOr(T::width)), h = toFloat(e->attrOr(T::height)); if (w > 0 && h > 0) s->aspect = 0; }
  }
  // Presentation hints sit below author rules; UA rules were matched too, so re-run hints for `hidden` is unnecessary.
  gStyled = e; Applier::run(*this, *s, ps, ms, inl, cache_->rem); gStyled = nullptr;
  if (!parent && pe == PseudoElt::None) cache_->rem = s->fontSize;
  // Fixups
  if (s->ox != s->oy) {
    auto unscrollable = [](Overflow o) { return o == Overflow::Visible || o == Overflow::Clip; };
    if (unscrollable(s->ox) != unscrollable(s->oy)) {
      auto computed = [](Overflow o) { return o == Overflow::Visible ? Overflow::Auto : o == Overflow::Clip ? Overflow::Hidden : o; };
      s->ox = computed(s->ox); s->oy = computed(s->oy);
    }
  }
  if (top) {  // full screen: whatever the page says, it covers the window
    s->position = Position::Fixed; s->floatK = 0; for (int i = 0; i < 4; i++) { s->inset[i] = Length::fixed(0); s->margin[i] = Length::fixed(0); } s->width = s->height = Length::fixed(0, 1); s->minW = s->minH = Length::fixed(0); s->maxW = s->maxH = Length{Length::None}; s->borderBox = true; if (s->fit == Fit::Fill) s->fit = Fit::Contain;
    s->z = 1 << 30; s->zAuto = false; s->opacity = 1; s->transform.clear(); s->hasTranslate = s->hasScale = s->hasRotate = false; s->filter.clear(); s->maskLayers.clear(); s->clipShape = 0; s->clipPathUrl.clear(); s->trans = nullptr;
  }
  bool blockify = s->outOfFlow() || !parent || ps.isFlex() || ps.isGrid();
  if (blockify) switch (s->display) {
    case Display::Inline: case Display::InlineBlock: s->display = Display::Block; break;
    case Display::InlineFlex: s->display = Display::Flex; break;
    case Display::InlineGrid: s->display = Display::Grid; break;
    case Display::InlineTable: s->display = Display::Table; break;
    default: break;
  }
  if (cacheable && !s->contentAttr) cache_->map.emplace(std::move(key), Cache::Val{ref, StyleRef(const_cast<Style*>(parent))});
  return ref;
}

static float ease(uint8_t t, float x) {
  if (t == 1) return x;
  float x1, y1, x2, y2;
  if (t >= 16 && t - 16u < gCurves.size()) { auto& c = gCurves[t - 16]; if (c[0] == -1) return std::min(1.f, (std::floor(x * c[1] + 1e-4f) + c[2]) / c[1]); x1 = c[0]; y1 = c[1]; x2 = c[2]; y2 = c[3]; } else switch (t) { case 2: x1 = .42f; y1 = 0; x2 = 1; y2 = 1; break; case 3: x1 = 0; y1 = 0; x2 = .58f; y2 = 1; break; case 4: x1 = .42f; y1 = 0; x2 = .58f; y2 = 1; break; default: x1 = .25f; y1 = .1f; x2 = .25f; y2 = 1; }
  float lo = 0, hi = 1, u = x;
  auto bz = [](float a, float b, float q) { float r = 1 - q; return 3 * r * r * q * a + 3 * r * q * q * b + q * q * q; };
  for (int i = 0; i < 14; i++) { u = (lo + hi) / 2; (bz(x1, x2, u) < x ? lo : hi) = u; }
  return bz(y1, y2, u);
}
static Length mix(const Length& a, const Length& b, float t) { return a.k == Length::Fixed && b.k == Length::Fixed ? Length::fixed(a.px + (b.px - a.px) * t, a.pct + (b.pct - a.pct) * t) : t < .5f ? a : b; }

static std::vector<TOp> mixTransform(const std::vector<TOp>& A, const std::vector<TOp>& B, float f) {
  if (A.empty() && B.empty()) return {};
  if (A.empty() || B.empty()) {
    auto o = A.empty() ? B : A; float k = A.empty() ? f : 1 - f;
    for (auto& r : o) { r.x = mix(Length::fixed(0), r.x, k); r.y = mix(Length::fixed(0), r.y, k); if (r.t == TOp::Scale) { r.a = 1 + (r.a - 1) * k; r.b = 1 + (r.b - 1) * k; } else if (r.t == TOp::Rotate) r.a *= k; else if (r.t == TOp::Matrix) for (int i = 0; i < 6; i++) { float id = i == 0 || i == 3; r.m[i] = id + (r.m[i] - id) * k; } }
    return o;
  }
  if (A.size() != B.size()) return f < .5f ? A : B;
  auto o = f < .5f ? A : B;
  for (size_t i = 0; i < o.size(); i++) { auto &x = A[i], &y = B[i]; auto& r = o[i]; if (x.t != y.t) continue; r.x = mix(x.x, y.x, f); r.y = mix(x.y, y.y, f); r.a = x.a + (y.a - x.a) * f; r.b = x.b + (y.b - x.b) * f; for (int k = 0; k < 6; k++) r.m[k] = x.m[k] + (y.m[k] - x.m[k]) * f; }
  return o;
}
static Color mixColor(Color a, Color b, const Style& A, const Style& B, float f) {
  if (a == b && !a.current) return a; if (a.current) a = A.color; if (b.current) b = B.color; float p = a.a() / 255.f, q = b.a() / 255.f, o = std::clamp(p + (q - p) * f, 0.f, 1.f); if (o <= 0) return Color{0};
  auto c = [&](int x, int y) { return (int)std::lround((x * p + (y * q - x * p) * f) / o); }; return Color::rgba(c(a.r(), b.r()), c(a.g(), b.g()), c(a.b(), b.b()), o);
}
// ---- transitions: properties that move together form a group
enum : uint8_t { GOpacity, GTransform, GTranslate, GScale, GRotate, GBg, GColor, GBorder, GFill, GStroke, GShadow, GOutline, GWidth, GHeight, GMaxW, GMaxH, GTop, GRight, GBottom, GLeft, GVisible, GCount };
static uint32_t groupsOf(Atom name) {
  static const Atom kAll = intern("all"); if (name == kAll) return (1u << GCount) - 1;
  switch (propFromName(atomStr(name))) {
    case P::opacity: return 1u << GOpacity; case P::transform: return 1u << GTransform; case P::translate: return 1u << GTranslate; case P::scale: return 1u << GScale; case P::rotate: return 1u << GRotate;
    case P::background: case P::background_color: return 1u << GBg; case P::color: return 1u << GColor; case P::fill: return 1u << GFill; case P::stroke: return 1u << GStroke; case P::box_shadow: return 1u << GShadow;
    case P::border: case P::border_color: case P::border_top_color: case P::border_right_color: case P::border_bottom_color: case P::border_left_color: return 1u << GBorder; case P::outline: case P::outline_color: return 1u << GOutline;
    case P::width: return 1u << GWidth; case P::height: return 1u << GHeight; case P::max_width: return 1u << GMaxW; case P::max_height: return 1u << GMaxH;
    case P::top: return 1u << GTop; case P::right: return 1u << GRight; case P::bottom: return 1u << GBottom; case P::left: return 1u << GLeft; case P::inset: return 15u << GTop; case P::inset_x: return 1u << GLeft | 1u << GRight; case P::inset_y: return 1u << GTop | 1u << GBottom;
    case P::visibility: return 1u << GVisible; default: return 0;
  }
}
static bool sameOps(const std::vector<TOp>& a, const std::vector<TOp>& b) { return std::equal(a.begin(), a.end(), b.begin(), b.end(), [](const TOp& x, const TOp& y) { return x.t == y.t && x.x == y.x && x.y == y.y && x.a == y.a && x.b == y.b && std::equal(x.m, x.m + 6, y.m); }); }
static bool sameGroup(int g, const Style& a, const Style& b) {
  auto one = [](bool ha, const TOp& x, bool hb, const TOp& y) { return ha == hb && (!ha || sameOps({x}, {y})); }; auto col = [&](Color x, Color y) { return (x.current ? a.color : x) == (y.current ? b.color : y); };
  switch (g) {
    case GOpacity: return a.opacity == b.opacity; case GTransform: return sameOps(a.transform, b.transform); case GTranslate: return one(a.hasTranslate, a.translate, b.hasTranslate, b.translate); case GScale: return one(a.hasScale, a.scale, b.hasScale, b.scale); case GRotate: return one(a.hasRotate, a.rotate, b.hasRotate, b.rotate);
    case GBg: return col(a.bg, b.bg); case GColor: return a.color == b.color; case GBorder: return col(a.borderC[0], b.borderC[0]) && col(a.borderC[1], b.borderC[1]) && col(a.borderC[2], b.borderC[2]) && col(a.borderC[3], b.borderC[3]);
    case GFill: return a.fill == b.fill; case GStroke: return a.stroke == b.stroke; case GOutline: return col(a.outlineC, b.outlineC);
    case GShadow: return std::equal(a.shadows.begin(), a.shadows.end(), b.shadows.begin(), b.shadows.end(), [](const Shadow& x, const Shadow& y) { return x.x == y.x && x.y == y.y && x.blur == y.blur && x.spread == y.spread && x.c == y.c && x.inset == y.inset; });
    case GWidth: return a.width == b.width; case GHeight: return a.height == b.height; case GMaxW: return a.maxW == b.maxW; case GMaxH: return a.maxH == b.maxH;
    case GTop: case GRight: case GBottom: case GLeft: return a.inset[g - GTop] == b.inset[g - GTop]; case GVisible: return a.visible == b.visible; default: return true;
  }
}
static bool canMix(int g, const Style& a, const Style& b) {
  auto len = [](const Length& x, const Length& y) { return x.k == Length::Fixed && y.k == Length::Fixed; };
  switch (g) {
    case GWidth: return len(a.width, b.width); case GHeight: return len(a.height, b.height); case GMaxW: return len(a.maxW, b.maxW); case GMaxH: return len(a.maxH, b.maxH); case GTop: case GRight: case GBottom: case GLeft: return len(a.inset[g - GTop], b.inset[g - GTop]);
    case GFill: return a.fill.k == 1 && b.fill.k == 1; case GStroke: return a.stroke.k == 1 && b.stroke.k == 1; default: return true;
  }
}
static void mixGroup(int g, Style& o, const Style& a, const Style& b, float f) {
  auto one = [&](bool Style::* has, TOp Style::* op, TOp none) { TOp x = a.*has ? a.*op : none, y = b.*has ? b.*op : none; auto r = mixTransform({x}, {y}, f); o.*op = r[0]; o.*has = true; };
  switch (g) {
    case GOpacity: o.opacity = std::clamp(a.opacity + (b.opacity - a.opacity) * f, 0.f, 1.f); break; case GTransform: o.transform = mixTransform(a.transform, b.transform, f); break;
    case GTranslate: one(&Style::hasTranslate, &Style::translate, {TOp::Translate}); break; case GScale: one(&Style::hasScale, &Style::scale, {TOp::Scale}); break; case GRotate: one(&Style::hasRotate, &Style::rotate, {TOp::Rotate, Length::fixed(0), Length::fixed(0), 0}); break;
    case GBg: o.bg = mixColor(a.bg, b.bg, a, b, f); break; case GColor: o.color = mixColor(a.color, b.color, a, b, f); break; case GBorder: for (int i = 0; i < 4; i++) o.borderC[i] = mixColor(a.borderC[i], b.borderC[i], a, b, f); break; case GOutline: o.outlineC = mixColor(a.outlineC, b.outlineC, a, b, f); break;
    case GFill: o.fill.c = mixColor(a.fill.c, b.fill.c, a, b, f); break; case GStroke: o.stroke.c = mixColor(a.stroke.c, b.stroke.c, a, b, f); break;
    case GShadow: { auto x = a.shadows, y = b.shadows; auto pad = [](std::vector<Shadow>& v, const std::vector<Shadow>& like) { while (v.size() < like.size()) { Shadow z; z.inset = like[v.size()].inset; z.c = Color{0}; v.push_back(z); } }; pad(x, y); pad(y, x); for (size_t i = 0; i < x.size(); i++) { if (x[i].inset != y[i].inset) { o.shadows = f < .5f ? a.shadows : b.shadows; return; } x[i].x += (y[i].x - x[i].x) * f; x[i].y += (y[i].y - x[i].y) * f; x[i].blur = std::max(0.f, x[i].blur + (y[i].blur - x[i].blur) * f); x[i].spread += (y[i].spread - x[i].spread) * f; x[i].c = mixColor(x[i].c, y[i].c, a, b, f); } o.shadows = x; break; }
    case GWidth: o.width = mix(a.width, b.width, f); break; case GHeight: o.height = mix(a.height, b.height, f); break; case GMaxW: o.maxW = mix(a.maxW, b.maxW, f); break; case GMaxH: o.maxH = mix(a.maxH, b.maxH, f); break;
    case GTop: case GRight: case GBottom: case GLeft: o.inset[g - GTop] = mix(a.inset[g - GTop], b.inset[g - GTop], f); break; case GVisible: o.visible = true; break;  // stays visible until the end
  }
}
void StyleEngine::startTransitions(Element* e, const StyleRef& shown, const Style& before, const Style& after, double now) {
  auto it = cache_->active.find(e); const TransSpec* ts = still ? nullptr : after.trans.get(); bool any = false; if (ts) for (float d : ts->dur) any |= d > 0;
  if (!any && (it == cache_->active.end() || it->second.trans.empty())) return;
  for (int g = 0; g < GCount; g++) {
    if (sameGroup(g, before, after)) continue;  // same target: a running transition carries on
    if (it != cache_->active.end()) std::erase_if(it->second.trans, [&](auto& x) { return x.group == g; });
    if (!any || sameGroup(g, *shown.p, after) || !canMix(g, *shown.p, after)) continue;
    size_t n = ts->props.size(), at = n; static const Atom kAll = intern("all"); if (!n) at = 0; for (size_t i = n; i-- > 0;) if (groupsOf(ts->props[i]) >> g & 1) { at = i; break; } if (n && at == n) continue;
    auto pick = [&](auto& l, auto none) { return l.empty() ? none : l[at % l.size()]; }; float dur = pick(ts->dur, 0.f), delay = pick(ts->delay, 0.f); if (dur <= 0 || dur + delay <= 0) continue;
    cache_->active[e].trans.push_back({(uint8_t)g, pick(ts->timing, (uint8_t)0), n ? ts->props[at] : kAll, shown, now, dur, delay}); it = cache_->active.find(e); if (onAnimationEvent) onAnimationEvent(e, "transitionstart", n ? ts->props[at] : kAll);
  }
}

bool StyleEngine::animate(Element* e, StyleRef& ref, const Style* parent, double now) {
  static const Style kRoot;
  auto& act = cache_->active[e]; auto& list = act.anims; act.endless = act.trans.empty();
  bool moved = !act.trans.empty(); double wait = 1e9; moved |= 0 < std::erase_if(list, [&](auto& a) { return std::none_of(ref->anims.begin(), ref->anims.end(), [&](auto& s) { return s.name == a.name; }); });
  Style* s = nullptr;
  bool running = false;
  const StyleRef base = ref;  // ref is replaced inside the loop; keep the list being walked alive
  for (auto& spec : base->anims) {
    if (!spec.name || spec.dur <= 0) continue;
    Sheet* sh; const Keyframes* kf = findKeyframes(spec.name, sh);
    if (!kf || kf->frames.empty()) continue;
    auto it = std::find_if(list.begin(), list.end(), [&](auto& a) { return a.name == spec.name; });
    if (it == list.end()) { list.push_back({spec.name, now, false}); it = list.end() - 1; if (onAnimationEvent) onAnimationEvent(e, "animationstart", spec.name); }
    if (spec.paused) { if (it->held < 0) it->held = now; } else if (it->held >= 0) { it->start += now - it->held; it->held = -1; }
    double t = ((spec.paused ? it->held : now) - it->start) / 1000 - spec.delay; auto off = [&] { if (it->f != -1) { it->f = -1; moved = true; } };
    double total = spec.dur * (double)spec.iter; if (!std::isinf(spec.iter)) act.endless = false;
    float p;
    if (t < 0) { if (!spec.paused) { if (t > -.05) running = true; else wait = std::min(wait, -t); } if (!spec.fillB) { off(); continue; } p = 0; if (spec.reverse) p = 1; }
    else {
      bool end = t >= total;
      if (end && !it->ended) { it->ended = true; if (onAnimationEvent) onAnimationEvent(e, "animationend", spec.name); }
      if (end && !spec.fillF) { off(); continue; }
      double q = end ? spec.iter : t / spec.dur;
      double it2 = std::floor(q); float fr = (float)(q - it2);
      if (end && fr == 0) { fr = 1; it2 -= 1; }
      bool rev = spec.reverse; if (spec.alternate && ((long)it2 & 1)) rev = !rev;
      p = rev ? 1 - fr : fr;
      if (!end && !spec.paused) running = true;
    }
    if (!s) { s = new Style(*ref); s->refs = 0; ref = StyleRef(s); }
    size_t hi = 0;
    while (hi < kf->frames.size() && kf->frames[hi].first < p) hi++;
    hi = std::min(hi, kf->frames.size() - 1);
    size_t lo = hi && kf->frames[hi].first > p ? hi - 1 : hi && kf->frames[hi].first == p ? hi : hi;
    if (hi > 0 && kf->frames[hi].first >= p && lo == hi && kf->frames[hi].first != p) lo = hi - 1;
    float a = kf->frames[lo].first, b = kf->frames[hi].first;
    auto frame = [&](size_t i, Style& out) { std::vector<Match> m{{0, sh->block(kf->frames[i].second)}}; bool ov = out.ownVars; auto keep = out.vars; Applier::run(*this, out, parent ? *parent : kRoot, m, nullptr, cache_->rem); out.vars = keep; out.ownVars = ov; };
    Style A(*s), B(*s); A.refs = B.refs = 0; A.anims = base->anims; size_t at = &spec - base->anims.data();
    frame(lo, A); frame(hi, B); float f = b > a ? ease(at < A.anims.size() ? A.anims[at].timing : spec.timing, std::clamp((p - a) / (b - a), 0.f, 1.f)) : 1;  // a keyframe may set the pace up to the next one
    if (it->f != f || it->lo != lo || it->hi != hi) { it->f = f; it->lo = lo; it->hi = hi; moved = true; }
    int keep = s->refs;
    *s = f < .5f ? A : B; s->refs = keep;
    s->opacity = A.opacity + (B.opacity - A.opacity) * f;
    s->transform = mixTransform(A.transform, B.transform, f);
    s->dashOffset = A.dashOffset + (B.dashOffset - A.dashOffset) * f; if (A.dash.size() == B.dash.size()) for (size_t i = 0; i < A.dash.size(); i++) s->dash[i] = A.dash[i] + (B.dash[i] - A.dash[i]) * f;
    s->maxW = mix(A.maxW, B.maxW, f); s->maxH = mix(A.maxH, B.maxH, f); for (int i = 0; i < 4; i++) { s->inset[i] = mix(A.inset[i], B.inset[i], f); s->margin[i] = mix(A.margin[i], B.margin[i], f); s->radius[i] = mix(A.radius[i], B.radius[i], f); }
    if (A.bgLayers.size() == B.bgLayers.size()) for (size_t i = 0; i < A.bgLayers.size(); i++) { s->bgLayers[i].px = mix(A.bgLayers[i].px, B.bgLayers[i].px, f); s->bgLayers[i].py = mix(A.bgLayers[i].py, B.bgLayers[i].py, f); }
    s->width = mix(A.width, B.width, f); s->height = mix(A.height, B.height, f); s->bg = mixColor(A.bg, B.bg, A, B, f); s->color = mixColor(A.color, B.color, A, B, f);
  }
  for (size_t i = 0; i < act.trans.size();) {
    auto& x = act.trans[i]; double q = (now - x.start) / 1000 - x.delay;
    if (q >= x.dur) { if (onAnimationEvent) onAnimationEvent(e, "transitionend", x.name); act.trans.erase(act.trans.begin() + i); continue; }
    if (!s) { s = new Style(*ref); s->refs = 0; ref = StyleRef(s); }
    mixGroup(x.group, *s, *x.from, *base, q <= 0 ? 0 : ease(x.timing, (float)(q / x.dur))); running = true; i++;
  }
  if (wait < 1e9 && !act.later && onLater) { act.later = true; onLater(wait * 1000); }
  if (!moved && act.mixed && act.mixedFrom.p == base.p && act.mixedParent.p == parent) ref = act.mixed; else { act.mixed = ref; act.mixedFrom = base; act.mixedParent = StyleRef(const_cast<Style*>(parent)); }  // nothing changed: same style, no repaint
  return running;
}
bool StyleEngine::resume() { bool any = false; for (auto& [e, a] : cache_->active) if (a.later) { a.later = false; a.run = any = true; } return any; }
bool StyleEngine::moving() const { return !cache_->active.empty(); }
bool StyleEngine::tick(Document* doc, double now, const std::function<int(Element*)>& shown, bool& layout) {
  bool more = false; std::vector<Element*> l; for (auto& [e, a] : cache_->active) if (a.run) l.push_back(e);
  for (Element* e : l) {
    auto it = cache_->active.find(e); if (it == cache_->active.end()) continue; auto& a = it->second; if (!e->connected || !e->style || !a.base) { cache_->active.erase(it); continue; }
    int on = shown(e); if (on == 0 || (on == 1 && a.endless)) continue;
    StyleRef s = a.base, old = e->style; a.run = animate(e, s, a.parent.p, now); more |= a.run; if (s.p == old.p) continue;
    if (!layoutEqual(*old.p, *s.p)) layout = true;
    if (!inheritedEqual(*old.p, *s.p) && e->firstElementChild()) doc->markStyle(e, true);  // children inherit the moving value
    e->style = s; if (onRepaint) onRepaint(e, paintChange(*old, *s));
    if (!a.run && a.anims.empty() && a.trans.empty()) cache_->active.erase(e);
  }
  return more;
}

bool inheritedEqual(const Style& a, const Style& b) {
  return a.vars == b.vars && a.color == b.color && a.fontSize == b.fontSize && a.lineHeight == b.lineHeight && a.lhKind == b.lhKind && a.fontWeight == b.fontWeight && a.italic == b.italic && a.visible == b.visible && a.rtl == b.rtl && a.pointerEvents == b.pointerEvents && a.userSelect == b.userSelect &&
    a.family == b.family && a.letterSpacing == b.letterSpacing && a.textAlign == b.textAlign && a.white == b.white && a.breakAll == b.breakAll && a.breakWord == b.breakWord && a.transformText == b.transformText && a.cursor == b.cursor && a.listStyle == b.listStyle && a.fill == b.fill && a.stroke == b.stroke &&
    a.strokeWidth == b.strokeWidth && a.fillOpacity == b.fillOpacity && a.strokeOpacity == b.strokeOpacity && a.dashOffset == b.dashOffset && a.dash == b.dash && a.lineCap == b.lineCap && a.lineJoin == b.lineJoin && a.evenOdd == b.evenOdd && a.clipEvenOdd == b.clipEvenOdd && a.textShadow.size() == b.textShadow.size() && a.display == b.display;
}
bool layoutEqual(const Style& a, const Style& b) {
  auto arr = [](auto& x, auto& y) { return std::equal(std::begin(x), std::end(x), std::begin(y)); };
  auto track = [](const std::shared_ptr<GridTemplate>& x, const std::shared_ptr<GridTemplate>& y) { return x == y; };
  return a.floatK == b.floatK && a.fontSize == b.fontSize && a.lineHeight == b.lineHeight && a.lhKind == b.lhKind && a.fontWeight == b.fontWeight && a.italic == b.italic && a.family == b.family && a.letterSpacing == b.letterSpacing &&
    a.textAlign == b.textAlign && a.white == b.white && a.breakAll == b.breakAll && a.breakWord == b.breakWord && a.transformText == b.transformText && a.rtl == b.rtl && a.listStyle == b.listStyle &&
    a.display == b.display && a.position == b.position && a.ox == b.ox && a.oy == b.oy && a.borderBox == b.borderBox && a.width == b.width && a.height == b.height && a.minW == b.minW && a.minH == b.minH &&
    a.maxW == b.maxW && a.maxH == b.maxH && a.minWAuto == b.minWAuto && a.minHAuto == b.minHAuto && a.aspect == b.aspect && arr(a.margin, b.margin) && arr(a.padding, b.padding) && arr(a.inset, b.inset) &&
    a.border(0) == b.border(0) && a.border(1) == b.border(1) && a.border(2) == b.border(2) && a.border(3) == b.border(3) && a.column == b.column && a.reverse == b.reverse && a.wrap == b.wrap && a.wrapReverse == b.wrapReverse &&
    a.grow == b.grow && a.shrink == b.shrink && a.basis == b.basis && a.basisPct == b.basisPct && a.order == b.order && a.justify == b.justify && a.items == b.items && a.self == b.self && a.content == b.content && a.justifyItems == b.justifyItems &&
    a.justifySelf == b.justifySelf && a.rowGap == b.rowGap && a.colGap == b.colGap && a.z == b.z && a.zAuto == b.zAuto && a.stacking() == b.stacking() && a.hasTransform() == b.hasTransform() && a.ellipsis == b.ellipsis &&
    a.lineClamp == b.lineClamp && a.valign == b.valign && a.valignPx == b.valignPx && a.contentText == b.contentText && a.contentUrl == b.contentUrl && a.hasContent == b.hasContent && track(a.gridCols, b.gridCols) && track(a.gridRows, b.gridRows) &&
    a.gcs == b.gcs && a.gce == b.gce && a.grs == b.grs && a.gre == b.gre && (a.gridAreas == b.gridAreas || (a.gridAreas && b.gridAreas && *a.gridAreas == *b.gridAreas)) && (a.gridNames == b.gridNames || (a.gridNames && b.gridNames && *a.gridNames == *b.gridNames));
}

int paintChange(const Style& a, const Style& b) {
  Style t = b; auto keep = [&](auto... m) { ((t.*m = a.*m), ...); }; using S = Style; auto arr = [](auto& to, auto& from) { std::copy(std::begin(from), std::end(from), std::begin(to)); };
  // Seen by scripts and the pointer only, or a matter of places, which are compared after layout.
  keep(&S::vars, &S::ownVars, &S::pointerEvents, &S::userSelect, &S::cursor, &S::own, &S::snapAxis, &S::snapAlign, &S::snapMust, &S::snapStop, &S::holdX, &S::holdY, &S::anims, &S::trans, &S::willChange, &S::borderBox, &S::width, &S::height, &S::minW, &S::minH, &S::maxW, &S::maxH, &S::minWAuto, &S::minHAuto, &S::aspect, &S::floatK,
    &S::column, &S::reverse, &S::wrap, &S::wrapReverse, &S::grow, &S::shrink, &S::basis, &S::basisPct, &S::justify, &S::items, &S::self, &S::content, &S::justifyItems, &S::justifySelf, &S::rowGap, &S::colGap, &S::gridCols, &S::gridRows, &S::gridAutoRow, &S::gridAutoCol, &S::gridAreas, &S::gridNames, &S::gcs, &S::gce, &S::grs, &S::gre);
  if (a.display == Display::None || b.display == Display::None) return 0;  // its boxes come or go
  arr(t.margin, a.margin); arr(t.padding, a.padding); arr(t.inset, a.inset); if (!a.hasTransform() && !b.hasTransform()) keep(&S::originX, &S::originY); if (t == a) return 0;
  keep(&S::bg, &S::bgLayers, &S::shadows, &S::outlineW, &S::outlineOff, &S::outlineS, &S::outlineC); arr(t.borderC, a.borderC); arr(t.borderS, a.borderS); arr(t.borderW, a.borderW); if (!a.clips() && !b.clips()) arr(t.radius, a.radius); return t == a && !a.bgClipText ? 1 : 2;
}
bool sameStyle(const Style& a, Style& b) {
  auto share = [](auto& x, auto& y) { if (x != y && x && y && *x == *y) y = x; }; share(a.gridCols, b.gridCols); share(a.gridRows, b.gridRows); share(a.gridAreas, b.gridAreas); share(a.gridNames, b.gridNames); share(a.trans, b.trans);
  if (a.vars != b.vars && a.vars && b.vars && a.ownVars && b.ownVars && a.vars->parent == b.vars->parent && a.vars->map.size() == b.vars->map.size() && std::all_of(b.vars->map.begin(), b.vars->map.end(), [&](auto& v) { auto it = a.vars->map.find(v.first); return it != a.vars->map.end() && it->second.raw == v.second.raw; })) b.vars = a.vars;
  return a == b;
}
bool StyleEngine::restyleTree(Element* e, Style* parent, bool force, bool parentChanged, double now) {
  if (e->kidsMoved) {
    bool after = e->kidsMoved == 2; e->kidsMoved = 0; if (affects(e, Structural)) e->styleDirty = true; if (affectsDescendants(e, Structural)) e->subtreeDirty = true;
    for (Element* c = e->firstElementChild(); c; c = c->nextElement()) { if (after || affects(c, Structural)) c->styleDirty = e->childDirty = true; if (after || affectsDescendants(c, Structural)) c->subtreeDirty = c->childDirty = e->childDirty = true; if (affects(c, Sibling)) after = true; }
  }
  bool layout = false, self = e->styleDirty || force || parentChanged || !e->style, changed = false, kids = false;
  if (self) {
    float rem = cache_->rem; StyleRef old = e->style, s = compute(e, PseudoElt::None, parent, now); if (!parent && cache_->rem != rem) { cache_->map.clear(); force = true; }  // rem sizes reach everywhere
    if (!old || s->display == Display::None) cache_->active.erase(e); auto act = cache_->active.find(e); StyleRef was = act != cache_->active.end() && act->second.base ? act->second.base : old; if (was && was.p != s.p && sameStyle(*was, *s)) s = was; StyleRef base = s; bool moving = act != cache_->active.end();
    if (old && (s->trans || moving) && old->display != Display::None && s->display != Display::None) startTransitions(e, old, *was.p, *s.p, now);
    if (!s->anims.empty() || cache_->active.count(e)) {
      bool run = animate(e, s, parent, now); auto f = cache_->active.find(e); if (run) animating = true;
      if (!run && f->second.anims.empty() && f->second.trans.empty()) cache_->active.erase(f); else { f->second.base = base; f->second.parent = StyleRef(const_cast<Style*>(parent)); f->second.run = run; }
    }
    changed = !old || old.p != s.p; kids = changed && !(old && moving && was.p == base.p && inheritedEqual(*old.p, *s.p));
    if (changed && (!old || !layoutEqual(*old, *s))) layout = true;
    if (changed && onRepaint) onRepaint(e, old ? paintChange(*old, *s) : 2);
    e->style = s;
    auto pseudo = [&](PseudoElt pe, StyleRef& slot) {
      StyleRef n = s->display == Display::None ? StyleRef() : compute(e, pe, s.p, now);
      if (n && pe != PseudoElt::Placeholder && !n->hasContent) n = {}; if (n && slot && n.p != slot.p && sameStyle(*slot, *n)) n = slot;
      if ((bool)n != (bool)slot || (n && !layoutEqual(*n, *slot))) layout = true;
      if (n.p != slot.p && onRepaint) if (int k = n && slot ? paintChange(*slot, *n) : 2; k || !changed) onRepaint(e, k ? 2 : 0);
      slot = n;
    };
    pseudo(PseudoElt::Before, e->before); pseudo(PseudoElt::After, e->after);
    if (e->isTextControl()) pseudo(PseudoElt::Placeholder, e->placeholder);
    e->noBar = s->noBar; if (!e->noBar && (s->scrollsY() || e == e->doc->root() || e == e->doc->body())) if (StyleRef b = compute(e, PseudoElt::Scrollbar, s.p, now)) e->noBar = b->display == Display::None || (b->width.k == Length::Fixed && !b->width.px && !b->width.pct);
    e->styleDirty = false;
  }
  if (changed && e->style->display == Display::None && !cache_->active.empty()) std::erase_if(cache_->active, [&](auto& a) { for (Node* n = a.first; n; n = n->parent) if (n == e) return true; return false; });  // hidden: animations start over when shown again
  bool sub = force || e->subtreeDirty;
  if (e->style->display == Display::None && !changed) { e->childDirty = false; e->subtreeDirty = false; if (!e->styleDirty) return layout; }
  if (sub || kids || e->childDirty) {
    bool any = false;
    if (e->style->display != Display::None) for (Element* c = e->firstElementChild(); c; c = c->nextElement()) { layout |= restyleTree(c, e->style.p, sub, kids, now); any |= c->styleDirty || c->childDirty; }
    e->childDirty = any;
    e->subtreeDirty = false;
  }
  return layout;
}
bool StyleEngine::restyle(Document* doc, double now) {
  Element* r = doc->root();
  doc->needsStyle = false;
  if (!r) return false;
  bool force = lastGen_ != generation || lastDoc_ != doc;
  lastGen_ = generation; lastDoc_ = doc;
  return restyleTree(r, nullptr, force, false, now);
}

// ---------------------------------------------------------------- getComputedStyle
Str computedValue(const Style& s, const Element* e, P p) {
  auto px = [](float f) { char b[32]; snprintf(b, sizeof b, "%gpx", std::round(f * 1000) / 1000); return Str(b); };
  auto n = [](float f) { char b[32]; snprintf(b, sizeof b, "%g", f); return Str(b); };
  auto len = [&](const Length& l) { return l.k == Length::Auto ? Str("auto") : l.k == Length::None ? Str("none") : l.k == Length::Fixed ? (l.pct == 0 ? px(l.px) : l.px == 0 ? n(l.pct * 100) + "%" : "calc(" + n(l.pct * 100) + "% + " + px(l.px) + ")") : Str("auto"); };
  auto col = [&](Color c) { return colorToCss(c.current ? s.color : c); };
  auto al = [](Align a) { static const char* m[] = {"auto", "normal", "stretch", "flex-start", "flex-end", "center", "baseline", "space-between", "space-around", "space-evenly"}; return Str(m[(int)a]); };
  auto ov = [](Overflow o) { static const char* m[] = {"visible", "hidden", "clip", "auto", "scroll"}; return Str(m[(int)o]); };
  int is = s.rtl ? 1 : 3, ie = s.rtl ? 3 : 1;
  switch (p) {
    case P::content: { if (!s.hasContent) return e ? "normal" : "none"; if (!s.contentUrl.empty()) return "url(\"" + s.contentUrl + "\")"; Str o = "\""; for (char c : s.contentText) { if (c == '"' || c == '\\') o += '\\'; o += c; } return o + "\""; }
    case P::display: { static const char* m[] = {"none", "block", "inline", "inline-block", "flex", "inline-flex", "grid", "inline-grid", "table", "inline-table", "table-row", "table-cell", "table-row-group", "list-item", "contents", "flow-root"}; return m[(int)s.display]; }
    case P::float_: { static const char* m[] = {"none", "left", "right"}; return m[s.floatK]; }
    case P::position: { static const char* m[] = {"static", "relative", "absolute", "fixed", "sticky"}; return m[(int)s.position]; }
    case P::color: return colorToCss(s.color);
    case P::background_color: return col(s.bg);
    case P::font_size: return px(s.fontSize);
    case P::font_weight: return n(s.fontWeight);
    case P::font_family: return atomStr(s.family);
    case P::font_style: return s.italic ? "italic" : "normal";
    case P::line_height: return s.lhKind == 0 ? Str("normal") : px(s.lhKind == 1 ? s.lineHeight * s.fontSize : s.lineHeight);
    case P::opacity: return n(s.opacity);
    case P::visibility: return s.visible ? "visible" : "hidden";
    case P::overflow: return s.ox == s.oy ? ov(s.ox) : ov(s.ox) + " " + ov(s.oy);
    case P::overflow_x: return ov(s.ox); case P::overflow_y: return ov(s.oy);
    case P::margin_top: return len(s.margin[0]); case P::margin_right: return len(s.margin[1]); case P::margin_bottom: return len(s.margin[2]); case P::margin_left: return len(s.margin[3]);
    case P::margin_inline_start: return len(s.margin[is]); case P::margin_inline_end: return len(s.margin[ie]);
    case P::padding_top: return len(s.padding[0]); case P::padding_right: return len(s.padding[1]); case P::padding_bottom: return len(s.padding[2]); case P::padding_left: return len(s.padding[3]);
    case P::padding_inline_start: return len(s.padding[is]); case P::padding_inline_end: return len(s.padding[ie]);
    case P::top: return len(s.inset[0]); case P::right: return len(s.inset[1]); case P::bottom: return len(s.inset[2]); case P::left: return len(s.inset[3]);
    case P::inset_inline_start: return len(s.inset[is]); case P::inset_inline_end: return len(s.inset[ie]);
    case P::border_top_width: return px(s.border(0)); case P::border_right_width: return px(s.border(1)); case P::border_bottom_width: return px(s.border(2)); case P::border_left_width: return px(s.border(3));
    case P::border_inline_start_width: return px(s.border(is)); case P::border_inline_end_width: return px(s.border(ie));
    case P::border_top_color: return col(s.borderC[0]); case P::border_inline_start_color: return col(s.borderC[is]); case P::border_inline_end_color: return col(s.borderC[ie]);
    case P::border_top_left_radius: return len(s.radius[0]); case P::border_start_start_radius: return len(s.radius[s.rtl ? 1 : 0]); case P::border_start_end_radius: return len(s.radius[s.rtl ? 0 : 1]);
    case P::border_end_start_radius: return len(s.radius[s.rtl ? 2 : 3]); case P::border_end_end_radius: return len(s.radius[s.rtl ? 3 : 2]);
    case P::width: return len(s.width); case P::height: return len(s.height);
    case P::min_width: return len(s.minW); case P::min_height: return len(s.minH); case P::max_width: return len(s.maxW); case P::max_height: return len(s.maxH);
    case P::z_index: return s.zAuto ? Str("auto") : std::to_string(s.z);
    case P::direction: return s.rtl ? "rtl" : "ltr";
    case P::flex_direction: return Str(s.column ? "column" : "row") + (s.reverse ? "-reverse" : "");
    case P::align_items: return al(s.items); case P::justify_content: return al(s.justify);
    case P::row_gap: return len(s.rowGap); case P::column_gap: return len(s.colGap);
    case P::box_sizing: return s.borderBox ? "border-box" : "content-box";
    case P::text_align: { static const char* m[] = {"start", "end", "left", "right", "center", "justify"}; return m[(int)s.textAlign]; }
    case P::white_space: { static const char* m[] = {"normal", "nowrap", "pre", "pre-wrap", "pre-line", "break-spaces"}; return m[(int)s.white]; }
    case P::pointer_events: return s.pointerEvents ? "auto" : "none";
    case P::letter_spacing: return s.letterSpacing ? px(s.letterSpacing) : Str("normal");
    case P::transform: {
      if (s.transform.empty()) return "none";
      double m[6] = {1, 0, 0, 1, 0, 0};
      for (auto& t : s.transform) {
        double q[6] = {1, 0, 0, 1, 0, 0};
        if (t.t == TOp::Translate) { q[4] = t.x.orZero(0); q[5] = t.y.orZero(0); } else if (t.t == TOp::Scale) { q[0] = t.a; q[3] = t.b; }
        else if (t.t == TOp::Rotate) { double a = t.a * M_PI / 180; q[0] = cos(a); q[1] = sin(a); q[2] = -sin(a); q[3] = cos(a); } else if (t.t == TOp::Matrix) for (int i = 0; i < 6; i++) q[i] = t.m[i];
        double r[6] = {m[0] * q[0] + m[2] * q[1], m[1] * q[0] + m[3] * q[1], m[0] * q[2] + m[2] * q[3], m[1] * q[2] + m[3] * q[3], m[0] * q[4] + m[2] * q[5] + m[4], m[1] * q[4] + m[3] * q[5] + m[5]};
        std::copy(r, r + 6, m);
      }
      char b[160]; snprintf(b, sizeof b, "matrix(%g, %g, %g, %g, %g, %g)", m[0], m[1], m[2], m[3], m[4], m[5]); return b;
    }
    case P::animation_name: return s.anims.empty() || !s.anims[0].name ? Str("none") : atomStr(s.anims[0].name);
    case P::animation_duration: return s.anims.empty() ? Str("0s") : n(s.anims[0].dur) + "s";
    case P::transition_property: { if (!s.trans || s.trans->props.empty()) return "all"; Str o; for (Atom a : s.trans->props) o += (o.empty() ? "" : ", ") + atomStr(a); return o; }
    case P::transition_duration: case P::transition_delay: { const std::vector<float>* l = !s.trans ? nullptr : p == P::transition_duration ? &s.trans->dur : &s.trans->delay; if (!l || l->empty()) return "0s"; Str o; for (float f : *l) o += (o.empty() ? "" : ", ") + n(f) + "s"; return o; }
    case P::transition_timing_function: return "ease";
    case P::transition: { if (!s.trans) return "all 0s ease 0s"; Str o; auto& x = *s.trans; for (size_t i = 0; i < std::max<size_t>(1, x.props.size()); i++) o += (o.empty() ? "" : ", ") + (x.props.empty() ? Str("all") : atomStr(x.props[i])) + " " + n(x.dur.empty() ? 0 : x.dur[i % x.dur.size()]) + "s ease " + n(x.delay.empty() ? 0 : x.delay[i % x.delay.size()]) + "s"; return o; }
    default: return "";
  }
}

const char kUASheet[] = R"CSS(
html,body,div,p,ul,ol,dl,dt,dd,h1,h2,h3,h4,h5,h6,header,footer,main,nav,section,article,aside,address,blockquote,figure,figcaption,form,fieldset,legend,hr,pre,center,details,summary,search,optgroup,option{display:block}
head,script,style,link,meta,title,template,noscript,area,base,param,source,track,datalist,dialog:not([open]),audio:not([controls]){display:none}
body{margin:8px} li{display:list-item} p,dl,blockquote,figure,pre{margin:1em 0} ul,ol{margin:1em 0;padding-left:40px} ol{list-style-type:decimal}
h1{font-size:2em;margin:.67em 0;font-weight:700} h2{font-size:1.5em;margin:.83em 0;font-weight:700} h3{font-size:1.17em;margin:1em 0;font-weight:700} h4{margin:1.33em 0;font-weight:700} h5{font-size:.83em;margin:1.67em 0;font-weight:700} h6{font-size:.67em;margin:2.33em 0;font-weight:700}
b,strong{font-weight:700} i,em,cite,dfn,var,address{font-style:italic} u,ins{text-decoration:underline} s,strike,del{text-decoration:line-through} small{font-size:smaller}
sub{vertical-align:sub;font-size:smaller} sup{vertical-align:super;font-size:smaller} pre,code,kbd,samp,tt{font-family:monospace} pre{white-space:pre} mark{background-color:yellow}
a:link{color:#0000ee;text-decoration:underline;cursor:pointer} center{text-align:center} hr{border:1px inset gray;margin:.5em auto}
img,video,canvas,svg,iframe{display:inline-block} iframe{border:2px inset gray;width:300px;height:150px} iframe[width="0"],iframe[hidden]{display:none}
table{display:table;box-sizing:border-box} tr{display:table-row} td,th{display:table-cell;padding:1px;vertical-align:middle} th{font-weight:700;text-align:center} thead,tbody,tfoot{display:table-row-group}
input,textarea,select,button{display:inline-block;font-size:13.333px;font-weight:400;letter-spacing:normal;text-align:start;margin:0;color:black;box-sizing:border-box;line-height:normal;text-transform:none}
input,textarea,select{background-color:white;border:1px solid #767676;padding:1px 2px;cursor:text;white-space:pre} textarea{white-space:pre-wrap;font-family:monospace;padding:2px;overflow:auto}
button,input[type=submit],input[type=button],input[type=reset]{background-color:#efefef;border:1px solid #767676;padding:1px 6px;text-align:center;cursor:default;white-space:normal}
input[type=checkbox],input[type=radio]{width:13px;height:13px;margin:3px;padding:0;cursor:default} input[type=radio]{border-radius:50%} input[type=hidden],input[type=file]{display:none}
select{cursor:default;padding:0 18px 0 4px;border-radius:4px} select option,select optgroup{display:none}
video{object-fit:contain}
input::placeholder,textarea::placeholder{color:#757575} fieldset{border:2px groove silver;padding:.35em .75em;margin:0 2px} label{cursor:default}
svg:not(:root){overflow:hidden} :focus-visible{outline:2px auto #1877f2} [hidden]{display:none!important} noscript{display:none!important}
)CSS";
}  // namespace facet
