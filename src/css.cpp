#include "css.h"
#include "style.h"
namespace facet {
// ---------------------------------------------------------------- property names
P propFromName(sv n) {
  static const std::unordered_map<sv, P> map = [] {
    std::unordered_map<sv, P> m;
static const char* const names[] = {
#define X(p) #p,
    FACET_PROPS(X)
#undef X
    }; for (int i = 0; i < (int)std::size(names); i++) { Str s = names[i]; if (s.back() == '_') s.pop_back(); for (auto& c : s) if (c == '_') c = '-'; m[atomStr(intern(s))] = (P)((int)P::Custom + 1 + i); }
    for (auto& [a, b] : std::initializer_list<std::pair<const char*, P>>{
      {"margin-inline-start", P::margin_left}, {"margin-inline-end", P::margin_right}, {"margin-block-start", P::margin_top}, {"margin-block-end", P::margin_bottom},
      {"margin-inline", P::margin_x}, {"margin-block", P::margin_y}, {"padding-inline", P::padding_x}, {"padding-block", P::padding_y},
      {"padding-inline-start", P::padding_left}, {"padding-inline-end", P::padding_right}, {"padding-block-start", P::padding_top}, {"padding-block-end", P::padding_bottom},
      {"inset-inline-start", P::left}, {"inset-inline-end", P::right}, {"inset-block-start", P::top}, {"inset-block-end", P::bottom},
      {"inset-inline", P::inset_x}, {"inset-block", P::inset_y}, {"inline-size", P::width}, {"block-size", P::height},
      {"min-inline-size", P::min_width}, {"max-inline-size", P::max_width}, {"min-block-size", P::min_height}, {"max-block-size", P::max_height},
      {"border-inline-start", P::border_left}, {"border-inline-end", P::border_right}, {"border-block-start", P::border_top}, {"border-block-end", P::border_bottom},
      {"border-inline-start-width", P::border_left_width}, {"border-inline-end-width", P::border_right_width},
      {"border-inline-start-style", P::border_left_style}, {"border-inline-end-style", P::border_right_style},
      {"border-inline-start-color", P::border_left_color}, {"border-inline-end-color", P::border_right_color},
      {"border-start-start-radius", P::border_top_left_radius}, {"border-start-end-radius", P::border_top_right_radius},
      {"border-end-start-radius", P::border_bottom_left_radius}, {"border-end-end-radius", P::border_bottom_right_radius},
      {"word-wrap", P::overflow_wrap}, {"grid-gap", P::gap}, {"grid-row-gap", P::row_gap}, {"grid-column-gap", P::column_gap}, {"mask", P::mask_image}})
      m[a] = b;
    return m;
  }();
  auto it = map.find(n);
  if (it != map.end()) return it->second;
  if (n.starts_with("-webkit-")) return propFromName(n.substr(8));
  return P::None;
}
bool isInherited(P p) { return (p >= P::color && p <= P::tab_size) && p != P::user_select; }

// ---------------------------------------------------------------- declarations
static size_t skipComment(sv s, size_t i) {
  size_t e = s.find("*/", i + 2);
  return e == sv::npos ? s.size() : e + 2;
}
void DeclBlock::parse() {
  parsed = true;
  size_t i = 0, n = body.size();
  while (i < n) {
    while (i < n && (isSpace(body[i]) || body[i] == ';')) i++;
    if (i + 1 < n && body[i] == '/' && body[i + 1] == '*') { i = skipComment(body, i); continue; }
    size_t ns = i;
    while (i < n && body[i] != ':' && body[i] != ';') i++;
    if (i >= n) break;
    if (body[i] == ';') continue;
    sv name = trim(body.substr(ns, i - ns));
    size_t vs = ++i;
    int depth = 0; char q = 0;
    for (; i < n; i++) {
      char c = body[i];
      if (q) { if (c == '\\') i++; else if (c == q) q = 0; continue; }
      if (c == '"' || c == '\'') q = c;
      else if (c == '(' || c == '[' || c == '{') depth++;
      else if (c == ')' || c == ']' || c == '}') depth--;
      else if (c == ';' && depth <= 0) break;
    }
    sv val = trim(body.substr(vs, std::min(i, n) - vs));
    Decl d{P::None, false, false, 0, val};
    if (val.size() > 10 && val.back() == 't') {
      size_t b = val.rfind('!');
      if (b != sv::npos && ieq(trim(val.substr(b + 1)), "important")) { d.important = true; d.value = trim(val.substr(0, b)); }
    }
    if (name.starts_with("--")) { d.prop = P::Custom; d.custom = intern(name); hasCustom = true; }
    else {
      d.prop = propFromName(name);
      if (d.prop == P::None) { Str l = toLower(name); d.prop = propFromName(l); }
      if (d.prop == P::None) continue;
    }
    d.hasVar = contains(d.value, "var(") || contains(d.value, "env(");
    decls.push_back(d);
  }
}
DeclBlock DeclBlock::parseOwned(sv t) {
  DeclBlock b;
  b.owned = std::make_shared<const Str>(t);
  b.body = *b.owned;
  b.parse();
  return b;
}

// ---------------------------------------------------------------- selectors
static bool identChar(char c) { return isAlpha(c) || isDigit(c) || c == '-' || c == '_' || (c & 0x80) || c == '\\'; }
Str cssUnescape(sv s) {
  if (s.find('\\') == sv::npos) return Str(s);
  Str o;
  for (size_t i = 0; i < s.size(); i++) {
    if (s[i] != '\\' || i + 1 >= s.size()) { o += s[i]; continue; }
    i++;
    auto hex = [](char c) { c = lower(c); return isDigit(c) ? c - '0' : c >= 'a' && c <= 'f' ? c - 'a' + 10 : -1; };
    if (hex(s[i]) < 0) { o += s[i]; continue; }
    uint32_t cp = 0; int n = 0;
    while (i < s.size() && n < 6 && hex(s[i]) >= 0) { cp = cp * 16 + hex(s[i++]); n++; }
    if (i >= s.size() || !isSpace(s[i])) i--;
    appendUtf8(o, cp);
  }
  return o;
}
static sv readIdent(sv s, size_t& i) {
  size_t b = i;
  while (i < s.size() && identChar(s[i])) i += s[i] == '\\' ? 2 : 1;
  i = std::min(i, s.size());
  return s.substr(b, i - b);
}
static void parseNth(sv v, int& A, int& B) {
  Str s; for (char c : v) if (!isSpace(c)) s += lower(c);
  if (s == "odd") { A = 2; B = 1; return; }
  if (s == "even") { A = 2; B = 0; return; }
  size_t n = s.find('n');
  if (n == Str::npos) { A = 0; B = atoi(s.c_str()); return; }
  Str a = s.substr(0, n);
  A = a.empty() || a == "+" ? 1 : a == "-" ? -1 : atoi(a.c_str());
  B = n + 1 < s.size() ? atoi(s.c_str() + n + 1) : 0;
}
static bool parseOne(sv s, Selector& out, bool relative) {
  std::vector<Compound> comps;  // left to right; comb = relation to the previous compound
  size_t i = 0;
  s = trim(s);
  char comb = 0;
  if (relative && !s.empty() && (s[0] == '>' || s[0] == '+' || s[0] == '~')) { out.lead = s[0]; i = 1; while (i < s.size() && isSpace(s[i])) i++; }
  comps.push_back({});
  while (i < s.size()) {
    char c = s[i];
    if (isSpace(c) || c == '>' || c == '+' || c == '~') {
      comb = ' ';
      while (i < s.size() && (isSpace(s[i]) || s[i] == '>' || s[i] == '+' || s[i] == '~')) { if (!isSpace(s[i])) comb = s[i]; i++; }
      if (comps.back().parts.empty() || i >= s.size()) return false;
      comps.push_back({comb, {}});
      continue;
    }
    auto& parts = comps.back().parts;
    if (out.pe != PseudoElt::None && c != ':') return false;
    if (c == '*') { i++; parts.push_back({Simple::Any}); continue; }
    if (c == '.' || c == '#') {
      i++;
      sv id = readIdent(s, i);
      if (id.empty()) return false;
      Simple x{c == '.' ? Simple::Class : Simple::Id};
      x.a = intern(cssUnescape(id));
      out.spec += c == '.' ? 1 << 10 : 1 << 20;
      parts.push_back(std::move(x));
      continue;
    }
    if (c == '[') {
      size_t e = s.find(']', i);
      if (e == sv::npos) return false;
      sv body = trim(s.substr(i + 1, e - i - 1));
      i = e + 1;
      Simple x{Simple::Attr};
      size_t eq = body.find('=');
      if (eq == sv::npos) x.a = intern(toLower(body));
      else {
        x.op = '=';
        sv nm = body.substr(0, eq);
        if (!nm.empty() && strchr("~|^$*", nm.back())) { x.op = nm.back(); nm.remove_suffix(1); }
        x.a = intern(toLower(trim(nm)));
        sv v = trim(body.substr(eq + 1));
        if (v.size() > 2 && lower(v.back()) == 'i' && isSpace(v[v.size() - 2])) { x.ci = true; v = trim(v.substr(0, v.size() - 1)); }
        if (v.size() >= 2 && (v[0] == '"' || v[0] == '\'')) v = v.substr(1, v.size() - 2);
        x.val = cssUnescape(v);
      }
      out.spec += 1 << 10;
      parts.push_back(std::move(x));
      continue;
    }
    if (c == ':') {
      bool dbl = i + 1 < s.size() && s[i + 1] == ':';
      i += dbl ? 2 : 1;
      Str name = toLower(readIdent(s, i));
      sv arg; bool hasArg = false;
      if (i < s.size() && s[i] == '(') {
        int d = 0; size_t b = i + 1;
        for (; i < s.size(); i++) { if (s[i] == '(') d++; else if (s[i] == ')' && --d == 0) break; }
        if (i >= s.size()) return false;
        arg = s.substr(b, i - b); i++; hasArg = true;
      }
      if (dbl || name == "before" || name == "after" || name == "first-letter" || name == "first-line") {
        out.pe = name == "before" ? PseudoElt::Before : name == "after" ? PseudoElt::After
               : name == "placeholder" || name == "-webkit-input-placeholder" ? PseudoElt::Placeholder : name == "-webkit-scrollbar" ? PseudoElt::Scrollbar : PseudoElt::Unsupported;
        out.spec += 1;
        continue;
      }
      if (name == "not" || name == "is" || name == "where" || name == "has" || name == "-webkit-any" || name == "matches") {
        Simple x{name == "not" ? Simple::Not : name == "where" ? Simple::Where : name == "has" ? Simple::Has : Simple::Is};
        bool ok = true;
        x.subs = parseSelectorList(arg, &ok, name == "has");
        if (x.subs.empty() && x.k != Simple::Where && x.k != Simple::Is) return false;
        if (x.k != Simple::Where) { uint32_t m = 0; for (auto& q : x.subs) m = std::max(m, q.spec); out.spec += m; }
        parts.push_back(std::move(x));
        continue;
      }
      out.spec += 1 << 10;
      if (hasArg && (name == "nth-child" || name == "nth-last-child" || name == "nth-of-type")) {
        Simple x{name == "nth-child" ? Simple::NthChild : name == "nth-last-child" ? Simple::NthLast : Simple::NthType};
        parseNth(arg, x.A, x.B);
        parts.push_back(std::move(x));
        continue;
      }
      static const std::unordered_map<sv, Pseudo> ps{{"hover", Pseudo::Hover}, {"active", Pseudo::Active}, {"focus", Pseudo::Focus},
        {"focus-visible", Pseudo::FocusVisible}, {"focus-within", Pseudo::FocusWithin}, {"first-child", Pseudo::FirstChild}, {"last-child", Pseudo::LastChild},
        {"only-child", Pseudo::OnlyChild}, {"first-of-type", Pseudo::FirstOfType}, {"last-of-type", Pseudo::LastOfType}, {"empty", Pseudo::Empty},
        {"disabled", Pseudo::Disabled}, {"enabled", Pseudo::Enabled}, {"checked", Pseudo::Checked}, {"root", Pseudo::Root}, {"link", Pseudo::Link},
        {"any-link", Pseudo::Link}, {"placeholder-shown", Pseudo::PlaceholderShown}, {"read-only", Pseudo::ReadOnly}, {"visited", Pseudo::Never},
        {"invalid", Pseudo::Never}, {"target", Pseudo::Never}, {"fullscreen", Pseudo::Fullscreen}, {"-webkit-full-screen", Pseudo::Fullscreen}, {"autofill", Pseudo::Never}, {"-webkit-autofill", Pseudo::Never},
        {"popover-open", Pseudo::Never}, {"indeterminate", Pseudo::Never}, {"scope", Pseudo::Scope}, {"defined", Pseudo::Always}, {"valid", Pseudo::Always}, {"modal", Pseudo::Never}, {"open", Pseudo::Never}};
      Simple x{Simple::State};
      if (name == "dir") x.ps = trim(arg) == "rtl" ? Pseudo::Rtl : Pseudo::Ltr;
      else { auto it = ps.find(name); if (it == ps.end()) return false; x.ps = it->second; }
      parts.push_back(std::move(x));
      continue;
    }
    sv id = readIdent(s, i);
    if (id.empty()) return false;
    Simple x{Simple::Tag};
    x.a = intern(toLower(id));
    out.spec += 1;
    parts.push_back(std::move(x));
  }
  if (comps.back().parts.empty() && out.pe == PseudoElt::None) return false;
  for (size_t k = comps.size(); k-- > 0;) out.c.push_back(std::move(comps[k]));
  return true;
}
std::vector<Selector> parseSelectorList(sv s, bool* ok, bool relative) {
  std::vector<Selector> r;
  if (ok) *ok = true;
  for (sv p : splitTop(s, ',')) {
    Selector x;
    if (parseOne(p, x, relative)) r.push_back(std::move(x));
    else if (ok) *ok = false;
  }
  return r;
}

static int childIndex(const Element* e, bool fromEnd, bool ofType) {
  int n = 1;
  for (auto* s = fromEnd ? e->nextElement() : e->prevElement(); s; s = fromEnd ? s->nextElement() : s->prevElement()) if (!ofType || s->tag == e->tag) n++;
  return n;
}
static bool nthOk(int A, int B, int i) { return A == 0 ? i == B : (i - B) % A == 0 && (i - B) / A >= 0; }
static bool matchCompounds(const Selector& s, size_t ci, const Element* e, const Element* scope);

static bool matchSimple(const Simple& x, const Element* e) {
  switch (x.k) {
    case Simple::Any: return true;
    case Simple::Tag: return e->tag == x.a || (e->ns == NS::SVG && ieq(atomStr(e->tag), atomStr(x.a)));
    case Simple::Id: return e->id == x.a;
    case Simple::Class: return e->hasClass(x.a);
    case Simple::Attr: {
      const Str* v = e->attr(x.a);
      if (!v) return false;
      if (x.ci && x.op == '=') return ieq(*v, x.val);
      switch (x.op) {
        case 0: return true;
        case '=': return *v == x.val;
        case '^': return !x.val.empty() && v->starts_with(x.val);
        case '$': return !x.val.empty() && v->ends_with(x.val);
        case '*': return !x.val.empty() && contains(*v, x.val);
        case '|': return *v == x.val || v->starts_with(x.val + "-");
        case '~': for (sv w : splitSpace(*v)) if (w == x.val) return true; return false;
      }
      return false;
    }
    case Simple::Not: for (auto& q : x.subs) if (matches(q, e)) return false; return true;
    case Simple::Is: case Simple::Where: for (auto& q : x.subs) if (matches(q, e)) return true; return false;
    case Simple::Has:
      for (auto& q : x.subs) {
        if (q.lead == '+' || q.lead == '~') { for (auto* n = e->nextElement(); n; n = q.lead == '~' ? n->nextElement() : nullptr) if (matches(q, n)) return true; continue; }
        for (Node* n = e->first; n; n = n->nextInTree(e)) if (n->isElement() && (q.lead != '>' || n->parent == e) && matches(q, (Element*)n)) return true;
      }
      return false;
    case Simple::NthChild: return nthOk(x.A, x.B, childIndex(e, false, false));
    case Simple::NthLast: return nthOk(x.A, x.B, childIndex(e, true, false));
    case Simple::NthType: return nthOk(x.A, x.B, childIndex(e, false, true));
    case Simple::State: break;
  }
  switch (x.ps) {
    case Pseudo::Fullscreen: return e->doc->fullscreen == e;
    case Pseudo::Hover: return e->hovered;
    case Pseudo::Active: return e->active;
    case Pseudo::Focus: return e->doc->focused == e;
    case Pseudo::FocusVisible: return e->doc->focused == e && (e->doc->focusVisible || e->isTextControl());
    case Pseudo::FocusWithin: return e->containsNode(e->doc->focused);
    case Pseudo::FirstChild: return !e->prevElement();
    case Pseudo::LastChild: return !e->nextElement();
    case Pseudo::OnlyChild: return !e->prevElement() && !e->nextElement();
    case Pseudo::FirstOfType: return childIndex(e, false, true) == 1;
    case Pseudo::LastOfType: return childIndex(e, true, true) == 1;
    case Pseudo::Empty: for (Node* n = e->first; n; n = n->next) if (n->isElement() || (n->isText() && !((CharData*)n)->data.empty())) return false; return true;
    case Pseudo::Disabled: return e->isDisabled();
    case Pseudo::Enabled: return !e->isDisabled() && (e->tag == T::input || e->tag == T::button || e->tag == T::textarea || e->tag == T::select);
    case Pseudo::Checked: return e->checked;
    case Pseudo::Root: return e->parent == e->doc; case Pseudo::Always: return true;
    case Pseudo::Link: return e->tag == T::a && e->hasAttr(T::href);
    case Pseudo::PlaceholderShown: return e->isTextControl() && e->value.empty() && e->hasAttr(T::placeholder);
    case Pseudo::ReadOnly: return !e->isTextControl() || e->hasAttr(T::readonly);
    case Pseudo::Rtl: case Pseudo::Ltr: {
      for (const Element* p = e; p; p = p->parentElement()) if (auto* d = p->attr(T::dir); d && *d != "auto") return (*d == "rtl") == (x.ps == Pseudo::Rtl);
      return x.ps == Pseudo::Ltr;
    }
    default: return false;
  }
}
static bool matchCompounds(const Selector& s, size_t ci, const Element* e, const Element* scope) {
  for (auto& x : s.c[ci].parts) if (x.k == Simple::State && x.ps == Pseudo::Scope ? !(scope ? e == scope : e->parent == e->doc) : !matchSimple(x, e)) return false;
  if (ci + 1 >= s.c.size()) return true;
  switch (s.c[ci].comb) {
    case '>': { auto* p = e->parentElement(); return p && matchCompounds(s, ci + 1, p, scope); }
    case '+': { auto* p = e->prevElement(); return p && matchCompounds(s, ci + 1, p, scope); }
    case '~': for (auto* p = e->prevElement(); p; p = p->prevElement()) if (matchCompounds(s, ci + 1, p, scope)) return true; return false;
    default: for (auto* p = e->parentElement(); p; p = p->parentElement()) if (matchCompounds(s, ci + 1, p, scope)) return true; return false;
  }
}
bool matches(const Selector& s, const Element* e, const Element* scope) { return !s.c.empty() && matchCompounds(s, 0, e, scope); }

// ---------------------------------------------------------------- @media / @supports
template <class Leaf> static bool evalBool(sv q, const Leaf& leaf) {
  q = trim(q);
  if (startsWithI(q, "not ") || startsWithI(q, "not(")) return !evalBool(q.substr(3), leaf);
  // Split on top-level " and " / " or ".
  int depth = 0; size_t st = 0; std::vector<sv> parts; int mode = 0;
  for (size_t i = 0; i < q.size(); i++) {
    if (q[i] == '(') depth++;
    else if (q[i] == ')') depth--;
    else if (depth == 0 && i > 0 && (isSpace(q[i - 1]) || q[i - 1] == ')')) {
      if (startsWithI(q.substr(i), "and ") || startsWithI(q.substr(i), "and(")) { parts.push_back(q.substr(st, i - st)); st = i + 3; mode = 1; }
      else if (startsWithI(q.substr(i), "or ") || startsWithI(q.substr(i), "or(")) { parts.push_back(q.substr(st, i - st)); st = i + 2; mode = 2; }
    }
  }
  if (mode) {
    parts.push_back(q.substr(st));
    for (sv p : parts) { bool v = evalBool(p, leaf); if (mode == 1 && !v) return false; if (mode == 2 && v) return true; }
    return mode == 1;
  }
  if (q.size() > 1 && q[0] == '(' && q.back() == ')') {
    sv in = trim(q.substr(1, q.size() - 2));
    if (!in.empty() && (in[0] == '(' || startsWithI(in, "not "))) return evalBool(in, leaf);
    return leaf(in);
  }
  return leaf(q);
}
static float mediaLen(sv v) {
  float f = 0; size_t n = parseNumber(v, f);
  sv u = trim(v.substr(n));
  return u == "em" || u == "rem" ? f * 16 : f;
}
static bool mediaLeaf(sv q, const MediaEnv& env) {
  q = trim(q);
  if (startsWithI(q, "only ")) q = trim(q.substr(5));
  if (ieq(q, "screen") || ieq(q, "all") || q.empty()) return true;
  if (ieq(q, "print") || ieq(q, "speech")) return false;
  for (sv op : {sv("<="), sv(">="), sv("<"), sv(">")}) {  // range syntax
    size_t p = q.find(op);
    if (p == sv::npos) continue;
    sv l = trim(q.substr(0, p)), r = trim(q.substr(p + op.size()));
    size_t p2 = r.find_first_of("<>");
    if (p2 != sv::npos) { sv mid = trim(r.substr(0, p2)); return mediaLeaf(Str(l) + Str(op) + Str(mid), env) && mediaLeaf(r, env); }
    auto val = [&](sv x) { return x == "width" ? env.w : x == "height" ? env.h : mediaLen(x); };
    float a = val(l), b = val(r);
    return op == "<=" ? a <= b : op == ">=" ? a >= b : op == "<" ? a < b : a > b;
  }
  size_t c = q.find(':');
  Str name = toLower(trim(q.substr(0, c)));
  sv v = c == sv::npos ? sv() : trim(q.substr(c + 1));
  if (name == "min-width") return env.w >= mediaLen(v);
  if (name == "max-width") return env.w <= mediaLen(v);
  if (name == "min-height") return env.h >= mediaLen(v);
  if (name == "max-height") return env.h <= mediaLen(v);
  if (name == "width") return env.w == mediaLen(v);
  if (name == "orientation") return (v == "landscape") == (env.w >= env.h);
  if (name == "prefers-color-scheme") return (v == "dark") == env.dark;
  if (name == "prefers-reduced-motion") return v.empty() ? env.still : (v == "reduce") == env.still;
  if (name == "hover" || name == "any-hover") return v.empty() || v == "hover";
  if (name == "pointer" || name == "any-pointer") return v.empty() || v == "fine";
  if (name == "-webkit-min-device-pixel-ratio" || name == "min-resolution") return env.dpr >= toFloat(v, 1);
  if (name == "display-mode") return v == "browser";
  if (name == "forced-colors" || name == "prefers-contrast" || name == "inverted-colors") return v == "none" || v == "no-preference";
  if (name == "color" || name == "-webkit-transform-3d") return true;
  return false;
}
bool evalMedia(sv q, const MediaEnv& env) {
  for (sv p : splitTop(q, ',')) if (evalBool(p, [&](sv l) { return mediaLeaf(l, env); })) return true;
  return trim(q).empty();
}
bool evalSupports(sv q) {
  return evalBool(q, [](sv l) {
    if (startsWithI(l, "selector")) return true;
    size_t c = l.find(':');
    if (c == sv::npos) return false;
    sv v = trim(l.substr(c + 1));
    if (contains(v, "-apple-system") || contains(v, "lab(") || contains(v, "p3")) return false;
    return l.starts_with("--") || propFromName(trim(l.substr(0, c))) != P::None;
  });
}

// ---------------------------------------------------------------- stylesheet parsing
void StyleEngine::noteInvalidation(const Selector& s, bool nested, bool subject) {
  for (size_t ci = 0; ci < s.c.size(); ci++) {
    auto& c = s.c[ci];
    bool isSubject = subject && ci == 0;
    std::vector<Atom> own;  // keys that identify this compound
    for (auto& x : c.parts) if (x.k == Simple::Class || x.k == Simple::Tag) own.push_back(x.a);
    bool sibling = ci > 0 && (s.c[ci - 1].comb == '+' || s.c[ci - 1].comb == '~');
    if (!isSubject) for (Atom a : own) (sibling ? siblingKeys : ancestorKeys).insert(a);
    if (own.empty()) own.push_back(0);
    for (auto& x : c.parts) {
      if (x.k == Simple::Attr) attrKeys.insert(x.a);
      int k = -1;
      if (x.k == Simple::State) switch (x.ps) {
        case Pseudo::Hover: k = Hover; break;
        case Pseudo::Active: k = Active; break;
        case Pseudo::Focus: case Pseudo::FocusVisible: case Pseudo::FocusWithin: k = Focus; break;
        case Pseudo::FirstChild: case Pseudo::LastChild: case Pseudo::OnlyChild: case Pseudo::FirstOfType: case Pseudo::LastOfType: case Pseudo::Empty: k = Structural; break;
        default: break;
      }
      if (x.k == Simple::NthChild || x.k == Simple::NthLast || x.k == Simple::NthType) k = Structural; if (x.k == Simple::Has) k = Has;
      if (k >= 0) for (Atom a : own) (isSubject ? keys : ancKeys)[k].insert(a);
      for (auto& q : x.subs) noteInvalidation(q, true, isSubject && x.k != Simple::Has);
      if (x.k == Simple::Not || x.k == Simple::Is || x.k == Simple::Where)  // state inside :not()/:is() applies to this compound
        for (auto& q : x.subs) if (!q.c.empty()) for (auto& y : q.c[0].parts) if (y.k == Simple::State) {
          int kk = y.ps == Pseudo::Hover ? Hover : y.ps == Pseudo::Active ? Active : y.ps == Pseudo::Focus || y.ps == Pseudo::FocusVisible || y.ps == Pseudo::FocusWithin ? Focus : y.ps == Pseudo::Root || y.ps == Pseudo::Link || y.ps == Pseudo::Disabled || y.ps == Pseudo::Enabled || y.ps == Pseudo::Rtl || y.ps == Pseudo::Ltr || y.ps == Pseudo::Never || y.ps == Pseudo::Always || y.ps == Pseudo::Fullscreen || y.ps == Pseudo::Scope || y.ps == Pseudo::ReadOnly ? -1 : Structural; if (kk < 0) continue;
          for (Atom a : own) (isSubject ? keys : ancKeys)[kk].insert(a);
        }
      if (x.k == Simple::Has) for (auto& q : x.subs) for (auto& y : q.c) for (auto& z : y.parts) {
        if (z.k == Simple::Attr) attrKeys.insert(z.a); if (z.k == Simple::State || z.k == Simple::Not || z.k == Simple::Is || z.k == Simple::Where) hasState = true; if (q.lead == '+' || q.lead == '~') hasSibling = true;
      }
    }
    if (sibling && !isSubject) for (Atom a : own) keys[Sibling].insert(a);
  }
}

void StyleEngine::noteHas(Element* at, bool state) {
  if ((keys[Has].empty() && ancKeys[Has].empty()) || (state && !hasState)) return;
  auto look = [&](Element* p) { bool d = affectsDescendants(p, Has); if (d || affects(p, Has)) p->doc->markStyle(p, d); };
  for (Element* p = at; p; p = p->parentElement()) { look(p); if (hasSibling) for (Element* q = p->prevElement(); q; q = q->prevElement()) look(q); }
}

void StyleEngine::addRule(Sheet& s, sv prelude, uint32_t block, int cond) {
  prelude = trim(prelude);
  // Fast path: one plain class.
  if (prelude.size() > 1 && prelude[0] == '.') {
    size_t i = 1;
    while (i < prelude.size() && (isAlpha(prelude[i]) || isDigit(prelude[i]) || prelude[i] == '-' || prelude[i] == '_')) i++;
    if (i == prelude.size()) {
      s.rules.push_back({intern(prelude.substr(1)), -1, 1 << 10, (uint32_t)s.rules.size(), cond, block});
      return;
    }
  }
  bool ok;
  for (auto& sel : parseSelectorList(prelude, &ok)) {
    if (sel.pe == PseudoElt::Unsupported) continue;
    noteInvalidation(sel, false, true);
    s.rules.push_back({0, (int32_t)s.selectors.size(), sel.spec, (uint32_t)s.rules.size(), cond, block});
    s.selectors.push_back(std::move(sel));
  }
}

void StyleEngine::parseRules(Sheet& s, sv t, int cond) {
  size_t i = 0, n = t.size();
  auto findBlockEnd = [&](size_t open) {  // `open` points at '{'
    int d = 0; char q = 0;
    for (size_t k = open; k < n; k++) {
      char c = t[k];
      if (q) { if (c == '\\') k++; else if (c == q) q = 0; continue; }
      if (c == '"' || c == '\'') q = c;
      else if (c == '{') d++;
      else if (c == '}' && --d == 0) return k;
      else if (c == '/' && k + 1 < n && t[k + 1] == '*') k = skipComment(t, k) - 1;
    }
    return n;
  };
  while (i < n) {
    while (i < n && (isSpace(t[i]) || t[i] == ';' || t[i] == '}')) i++;
    if (i >= n) break;
    if (t[i] == '/' && i + 1 < n && t[i + 1] == '*') { i = skipComment(t, i); continue; }
    if (t.substr(i, 4) == "<!--") { i += 4; continue; }
    size_t st = i; char q = 0;
    while (i < n) {
      char c = t[i];
      if (q) { if (c == '\\') i++; else if (c == q) q = 0; }
      else if (c == '"' || c == '\'') q = c;
      else if (c == '\\') i++;
      else if (c == '{' || c == ';') break;
      i++;
    }
    if (i >= n) break;
    if (t[i] == ';') { i++; continue; }  // @import, @charset
    sv prelude = trim(t.substr(st, i - st));
    size_t end = findBlockEnd(i);
    sv body = t.substr(i + 1, end - i - 1);
    i = end + 1;
    if (prelude[0] != '@') {
      if (trim(body).empty()) continue;
      s.addBlock(body);
      addRule(s, prelude, (uint32_t)s.blocks.size() - 1, cond);
      continue;
    }
    size_t sp = 1;
    while (sp < prelude.size() && (isAlpha(prelude[sp]) || prelude[sp] == '-')) sp++;
    sv at = prelude.substr(1, sp - 1), arg = trim(prelude.substr(sp));
    if (at.starts_with("-webkit-")) at.remove_prefix(8);
    if (at == "media" || at == "supports") {
      conds_.push_back({cond, at == "media" ? 'm' : 's', Str(arg), -1});
      parseRules(s, body, (int)conds_.size() - 1);
    } else if (at == "layer") parseRules(s, body, cond);
    else if (at == "keyframes") {
      Keyframes kf;
      size_t k = 0;
      while (k < body.size()) {
        size_t o = body.find('{', k);
        if (o == sv::npos) break;
        size_t c = body.find('}', o);
        if (c == sv::npos) c = body.size();
        s.addBlock(body.substr(o + 1, c - o - 1));
        for (sv p : splitTop(trim(body.substr(k, o - k)), ',')) kf.frames.push_back({p == "from" ? 0 : p == "to" ? 1 : toFloat(p) / 100, (uint32_t)s.blocks.size() - 1});
        k = c + 1;
      }
      std::stable_sort(kf.frames.begin(), kf.frames.end(), [](auto& a, auto& b) { return a.first < b.first; });
      s.keyframes[intern(arg)] = std::move(kf);
    } else if (at == "property") {
      if (contains(body, "inherits:false") || contains(body, "inherits: false")) {
        DeclBlock d; d.body = body;
        sv init; size_t p = body.find("initial-value:");
        if (p != sv::npos) { init = body.substr(p + 14); init = trim(init.substr(0, init.find(';'))); }
        s.nonInherited.push_back({intern(arg), init});
      }
    } else if (at == "font-face") s.fontFaces.push_back(body);
    // @container and @starting-style: not supported yet
  }
}

bool StyleEngine::condOk(int c) {
  if (c < 0) return true;
  auto& k = conds_[c];
  if (k.cached < 0) k.cached = condOk(k.parent) && (k.kind == 'm' ? evalMedia(k.text, env) : evalSupports(k.text));
  return k.cached;
}
void StyleEngine::setEnv(const MediaEnv& e) {
  env = e;
  for (auto& c : conds_) if (c.kind == 'm' || c.parent >= 0) c.cached = -1;
  generation++;
}
void StyleEngine::index(Sheet* s, uint32_t r) {
  Rule& R = s->rules[r];
  if (R.sel < 0) { byClass_[R.key].push_back({s, r}); return; }
  auto& sel = s->selectors[R.sel];
  Atom cls = 0, id = 0, tag = 0;
  for (auto& x : sel.c[0].parts) { if (x.k == Simple::Class) cls = x.a; else if (x.k == Simple::Id) id = x.a; else if (x.k == Simple::Tag) tag = x.a; }
  if (id) byId_[id].push_back({s, r});
  else if (cls) byClass_[cls].push_back({s, r});
  else if (tag) byTag_[tag].push_back({s, r});
  else universal_.push_back({s, r});
}
void StyleEngine::addSheet(Str text, Node* owner, uint32_t ordinal, bool ua) {
  auto s = std::make_unique<Sheet>();
  s->text = std::move(text); s->owner = owner; s->ordinal = ordinal; s->ua = ua;
  s->rules.reserve(s->text.size() / 80);
  parseRules(*s, s->text, -1);
  for (uint32_t i = 0; i < s->rules.size(); i++) index(s.get(), i);
  for (auto& [a, v] : s->nonInherited) nonInherited[a] = v;
  sheets.push_back(std::move(s));
  generation++;
}
void StyleEngine::removeSheet(Node* owner) {
  auto it = std::find_if(sheets.begin(), sheets.end(), [&](auto& s) { return s->owner == owner && !s->ua; });
  if (it == sheets.end()) return;
  generation++;
  auto dead = std::move(*it);
  sheets.erase(it);
  byClass_.clear(); byId_.clear(); byTag_.clear(); universal_.clear(); nonInherited.clear();
  for (auto& s : sheets) {
    for (uint32_t i = 0; i < s->rules.size(); i++) index(s.get(), i);
    for (auto& [a, v] : s->nonInherited) nonInherited[a] = v;
  }
}
size_t StyleEngine::ruleCount() const { size_t n = 0; for (auto& s : sheets) n += s->rules.size(); return n; }
const Keyframes* StyleEngine::findKeyframes(Atom name, Sheet*& sh) {
  for (size_t i = sheets.size(); i-- > 0;) { auto it = sheets[i]->keyframes.find(name); if (it != sheets[i]->keyframes.end()) { sh = sheets[i].get(); return &it->second; } }
  return nullptr;
}

void StyleEngine::collect(const Element* e, PseudoElt pe, std::vector<Match>& out) {
  auto consider = [&](const std::vector<Ref>& l) {
    for (auto& f : l) {
      Rule& R = f.s->rules[f.r];
      if (R.sel < 0) { if (pe != PseudoElt::None) continue; }
      else if (f.s->selectors[R.sel].pe != pe) continue;
      if (R.cond >= 0 && !condOk(R.cond)) continue;
      if (R.sel >= 0 && !matches(f.s->selectors[R.sel], e)) continue;
      // Sort key: origin | specificity | sheet order | rule order.
      uint64_t key = (uint64_t)(f.s->ua ? 0 : 1) << 63 | (uint64_t)std::min(R.spec, (1u << 23) - 1) << 40 | (uint64_t)(f.s->ordinal & 0xFFFF) << 24 | (R.idx & 0xFFFFFF);
      out.push_back({key, f.s->block(R.block)});
    }
  };
  for (Atom c : e->classes) if (auto it = byClass_.find(c); it != byClass_.end()) consider(it->second);
  if (e->id) if (auto it = byId_.find(e->id); it != byId_.end()) consider(it->second);
  if (auto it = byTag_.find(e->tag); it != byTag_.end()) consider(it->second);
  consider(universal_);
  std::sort(out.begin(), out.end(), [](const Match& a, const Match& b) { return a.key < b.key; });
}
}  // namespace facet
