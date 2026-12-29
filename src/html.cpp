#include "html.h"
namespace facet {
static const std::unordered_map<sv, sv>& entities() {
  static const std::unordered_map<sv, sv> m{{"amp","&"},{"lt","<"},{"gt",">"},{"quot","\""},{"apos","'"},{"nbsp","\u00A0"},{"copy","©"},{"reg","®"},
    {"trade","™"},{"hellip","…"},{"mdash","—"},{"ndash","–"},{"lsquo","‘"},{"rsquo","’"},{"ldquo","“"},{"rdquo","”"},{"bull","•"},{"middot","·"},
    {"laquo","«"},{"raquo","»"},{"times","×"},{"larr","←"},{"rarr","→"},{"uarr","↑"},{"darr","↓"},{"euro","€"},{"pound","£"},{"yen","¥"},{"cent","¢"},
    {"sect","§"},{"para","¶"},{"deg","°"},{"plusmn","±"},{"frac12","½"},{"frac14","¼"},{"frac34","¾"},{"eacute","é"},{"egrave","è"},{"agrave","à"},
    {"aacute","á"},{"ccedil","ç"},{"ntilde","ñ"},{"ouml","ö"},{"uuml","ü"},{"auml","ä"},{"szlig","ß"},{"iexcl","¡"},{"iquest","¿"},{"shy","\u00AD"},
    {"zwj","\u200D"},{"zwnj","\u200C"},{"lrm","\u200E"},{"rlm","\u200F"},{"ensp","\u2002"},{"emsp","\u2003"},{"thinsp","\u2009"},{"hearts","♥"},{"check","✓"},
    {"lsaquo","‹"},{"rsaquo","›"},{"minus","−"},{"infin","∞"},{"ne","≠"},{"le","≤"},{"ge","≥"}};
  return m;
}
Str decodeEntities(sv s) {
  if (s.find('&') == sv::npos) return Str(s);
  Str o; o.reserve(s.size());
  for (size_t i = 0; i < s.size();) {
    if (s[i] != '&') { o += s[i++]; continue; }
    size_t j = i + 1;
    if (j < s.size() && s[j] == '#') {
      j++;
      bool hex = j < s.size() && (s[j] | 32) == 'x';
      if (hex) j++;
      uint32_t cp = 0; size_t st = j;
      for (; j < s.size(); j++) {
        char c = lower(s[j]);
        int d = isDigit(c) ? c - '0' : hex && c >= 'a' && c <= 'f' ? c - 'a' + 10 : -1;
        if (d < 0) break;
        cp = std::min<uint32_t>(cp * (hex ? 16 : 10) + d, 0x110000);
      }
      if (j == st) { o += s[i++]; continue; }
      if (j < s.size() && s[j] == ';') j++;
      if (cp == 0 || cp > 0x10FFFF || (cp >= 0xD800 && cp < 0xE000)) cp = 0xFFFD;
      appendUtf8(o, cp); i = j; continue;
    }
    while (j < s.size() && (isAlpha(s[j]) || isDigit(s[j]))) j++;
    auto it = entities().find(s.substr(i + 1, j - i - 1));
    if (it != entities().end() && j < s.size() && s[j] == ';') { o += it->second; i = j + 1; }
    else o += s[i++];
  }
  return o;
}

static bool isBlockTag(Atom t) {
  static const std::unordered_set<Atom> b{T::address, T::article, T::aside, T::blockquote, T::center, T::details, T::dialog, T::dd, T::div, T::dl, T::dt,
    T::fieldset, T::figcaption, T::figure, T::footer, T::form, T::h1, T::h2, T::h3, T::h4, T::h5, T::h6, T::header, T::hr, T::li, T::main, T::nav, T::ol,
    T::p, T::pre, T::section, T::summary, T::table, T::ul, T::search};
  return b.count(t);
}
static bool isHeadTag(Atom t) {
  return t == T::meta || t == T::link || t == T::title || t == T::style || t == T::script || t == T::noscript || t == T::template_ || t == T::base;
}
static Atom svgTag(const Str& l) {
  static const std::unordered_map<Str, Atom> m = [] {
    std::unordered_map<Str, Atom> r;
    for (const char* s : {"linearGradient", "radialGradient", "clipPath", "foreignObject", "textPath", "animateTransform", "animateMotion", "feGaussianBlur",
         "feOffset", "feBlend", "feColorMatrix", "feComposite", "feFlood", "feMerge", "feMergeNode", "feDropShadow"}) r[toLower(s)] = intern(s);
    return r; }();
  auto it = m.find(l); return it == m.end() ? intern(l) : it->second;
}
static Atom svgAttr(const Str& l) {
  static const std::unordered_map<Str, Atom> m = [] {
    std::unordered_map<Str, Atom> r;
    for (const char* s : {"viewBox", "preserveAspectRatio", "gradientUnits", "gradientTransform", "clipPathUnits", "maskUnits", "maskContentUnits",
         "patternUnits", "patternTransform", "stdDeviation", "attributeName", "repeatCount", "pathLength", "spreadMethod", "refX", "refY", "markerWidth", "markerHeight"})
      r[toLower(s)] = intern(s);
    return r; }();
  auto it = m.find(l); return it == m.end() ? intern(l) : it->second;
}

HtmlParser::HtmlParser(Document* d, Str in) : doc_(d), in_(std::move(in)) { push(d); }

Node* HtmlParser::insertionParent() {
  Node* t = top();
  if (auto* e = t->asElement(); e && e->content) return e->content;
  return t;
}
void HtmlParser::pop() {
  Node* n = stack_.back(); stack_.pop_back();
  if (auto* e = n->asElement(); e && e->tag == T::textarea) { e->value = e->textContent(); if (!e->value.empty() && e->value[0] == '\n') e->value.erase(0, 1); }
  if (n != (Node*)doc_) n->deref();
}
void HtmlParser::popTo(size_t i) { while (stack_.size() > i) pop(); }

void HtmlParser::ensureBody(Atom t) {
  if (fragment_ || stack_.size() > 2) return;
  if (stack_.size() == 1) {
    Element* h = doc_->root();
    if (!h) { h = doc_->createElement("html"); doc_->insert(h, nullptr); }
    push(h);
  }
  Element* html = (Element*)stack_[1];
  bool headish = isHeadTag(t) && !doc_->body();
  Element* want = headish ? doc_->head() : doc_->body();
  if (!want) {
    if (!headish && !doc_->head()) html->insert(doc_->createElement("head"), nullptr);
    want = doc_->createElement(headish ? "head" : "body");
    html->insert(want, nullptr);
  }
  push(want);
}

void HtmlParser::flushText() {
  if (text_.empty()) return;
  Str t = std::move(text_); text_.clear();
  bool ws = std::all_of(t.begin(), t.end(), isSpace);
  if (!fragment_ && stack_.size() <= 2) { if (ws) return; ensureBody(0); }
  if (!fragment_ && !ws) if (auto* e = top()->asElement(); e && e->tag == T::head) { pop(); ensureBody(0); }
  Node* p = insertionParent();
  if (p->last && p->last->isText()) ((CharData*)p->last)->setData(((CharData*)p->last)->data + t);
  else p->insert(doc_->createText(t), nullptr);
}

bool HtmlParser::inScope(Atom t, bool button) {
  for (size_t i = stack_.size(); i-- > 1;) {
    auto* e = stack_[i]->asElement();
    if (!e) return false;
    if (e->tag == t) return true;
    if (e->tag == T::table || e->tag == T::td || e->tag == T::th || e->tag == T::html || e->tag == T::template_ || e->tag == T::foreignObject || (button && e->tag == T::button)) return false;
  }
  return false;
}
void HtmlParser::closeP() {
  if (!inScope(T::p, true)) return;
  for (size_t i = stack_.size(); i-- > 1;) if (((Element*)stack_[i])->tag == T::p) { popTo(i); return; }
}

void HtmlParser::rawText(Element* e, bool decode) {
  Str close = "</" + atomStr(e->tag);
  size_t p = pos_;
  while (true) {
    p = in_.find("</", p);
    if (p == Str::npos) { p = in_.size(); break; }
    size_t a = p + close.size();
    if (startsWithI(sv(in_).substr(p), close) && (a >= in_.size() || isSpace(in_[a]) || in_[a] == '>' || in_[a] == '/')) break;
    p += 2;
  }
  sv raw = sv(in_).substr(pos_, p - pos_);
  if (!raw.empty()) e->insert(doc_->createText(decode ? decodeEntities(raw) : Str(raw)), nullptr);
  size_t gt = in_.find('>', p);
  pos_ = gt == Str::npos ? in_.size() : gt + 1;
}

void HtmlParser::startTag(sv name, std::vector<Attr>& attrs, bool selfClose) {
  Element* cur = top()->asElement();
  bool foreign = cur && cur->ns != NS::HTML && cur->tag != T::foreignObject;
  Str ln = toLower(name);
  Atom t = intern(ln);
  NS ns = NS::HTML;
  if (t == T::svg) ns = NS::SVG;
  else if (t == T::math) ns = NS::Math;
  else if (foreign) {
    if (isBlockTag(t) || t == T::span || t == T::img || t == T::br) {  // breaks out of foreign content
      while (stack_.size() > 1 && top()->isElement() && ((Element*)top())->ns != NS::HTML) pop();
    } else ns = cur->ns;
  }
  if (ns == NS::SVG) t = svgTag(ln);

  if (ns == NS::HTML && !fragment_) {
    if (t == T::html || t == T::head || t == T::body) {
      Element* e = t == T::html ? doc_->root() : t == T::head ? doc_->head() : doc_->body();
      if (!e) {
        if (t != T::html) {
          if (t == T::body && stack_.size() > 2) popTo(2);
          if (stack_.size() == 1) ensureBody(t == T::head ? T::meta : 0);
          e = t == T::head ? doc_->head() : doc_->body();
        }
        if (!e) {
          e = doc_->createElement(ln);
          for (auto& a : attrs) e->setAttr(a.name, a.value, false);
          attrs.clear();
          if (t == T::html) doc_->insert(e, nullptr);
          else { if (t == T::body && !doc_->head()) stack_[1]->insert(doc_->createElement("head"), nullptr); stack_[1]->insert(e, nullptr); }
          push(e);
        }
      }
      for (auto& a : attrs) if (!e->hasAttr(a.name)) e->setAttr(a.name, a.value, false);
      return;
    }
    if (auto* e = top()->asElement(); e && e->tag == T::head && !isHeadTag(t)) pop();
    ensureBody(t);
  }
  if (ns == NS::HTML) {
    if (isBlockTag(t)) closeP();
    auto closeIf = [&](std::initializer_list<Atom> tags, std::initializer_list<Atom> stops) {
      for (size_t i = stack_.size(); i-- > 1;) {
        auto* e = stack_[i]->asElement();
        if (!e) return;
        if (std::find(tags.begin(), tags.end(), e->tag) != tags.end()) { popTo(i); return; }
        if (std::find(stops.begin(), stops.end(), e->tag) != stops.end()) return;
      }
    };
    if (t == T::li) closeIf({T::li}, {T::ul, T::ol, T::table});
    else if (t == T::dt || t == T::dd) closeIf({T::dt, T::dd}, {T::dl});
    else if (t == T::option) closeIf({T::option}, {T::select});
    else if (t == T::td || t == T::th) closeIf({T::td, T::th}, {T::tr, T::table});
    else if (t == T::tr) closeIf({T::tr}, {T::table});
    else if (t == T::tbody || t == T::thead || t == T::tfoot) closeIf({T::tbody, T::thead, T::tfoot}, {T::table});
    else if (t == T::a) closeIf({T::a}, {T::table, T::td, T::div, T::body});
    else if (t == T::button) closeIf({T::button}, {T::body, T::table});
    else if (t == T::image) t = T::img, ln = "img";
    if (auto* e = top()->asElement(); e && ((e->tag == T::table && t == T::tr) || (e->tag == T::tr && t == T::table))) {
      if (t == T::tr) { Element* tb = doc_->createElement("tbody"); e->insert(tb, nullptr); push(tb); }
    }
  }
  Element* e = doc_->createElement(ns == NS::HTML ? sv(ln) : sv(atomStr(t)), ns);
  for (auto& a : attrs) e->setAttr(ns == NS::SVG ? svgAttr(atomStr(a.name)) : a.name, a.value, false);
  e->ref();
  (stack_.size() > 512 ? stack_[511] : insertionParent())->insert(e, nullptr);  // nested absurdly deep: goes in as a sibling
  e->refs--;
  if (ns != NS::HTML) { if (!selfClose) push(e); return; }
  if (isVoidTag(t)) return;
  if (t == T::script) { rawText(e, false); if (!fragment_) pendingScript_ = e; return; }
  if (t == T::style || t == T::noscript || t == T::iframe) { rawText(e, false); return; }
  if (t == T::title) { rawText(e, true); return; }
  if (t == T::textarea) {
    if (pos_ < in_.size() && in_[pos_] == '\n') pos_++;
    rawText(e, true); e->value = e->textContent(); return;
  }
  push(e);
}

void HtmlParser::endTag(sv name) {
  Atom t = intern(toLower(name));
  if (t == T::body || t == T::html) return;  // trailing content still belongs to body
  if (t == T::br) { std::vector<Attr> a; startTag("br", a, false); return; }
  if (t == T::p && !inScope(T::p, true)) { std::vector<Attr> a; startTag("p", a, false); }
  Str ln = toLower(name);
  for (size_t i = stack_.size(); i-- > 1;) {
    auto* e = stack_[i]->asElement();
    if (!e) return;
    if (e->tag == t || (e->ns != NS::HTML && ieq(atomStr(e->tag), ln))) { popTo(i); return; }
    // An inline close tag may not tear down enclosing blocks.
    if (e->ns == NS::HTML && isBlockTag(e->tag) && !isBlockTag(t) && t != T::button && t != T::a && t != T::span && t != T::label && t != T::template_) return;
    if ((e->tag == T::td || e->tag == T::th) && t != T::tr && t != T::table && t != T::tbody && t != T::thead) return;
  }
}

Element* HtmlParser::run() {
  if (done_) return nullptr;
  while (pos_ < in_.size()) {
    size_t lt = in_.find('<', pos_);
    if (lt == Str::npos) lt = in_.size();
    if (lt > pos_) { text_ += decodeEntities(sv(in_).substr(pos_, lt - pos_)); pos_ = lt; }
    if (pos_ >= in_.size()) break;
    char c = pos_ + 1 < in_.size() ? in_[pos_ + 1] : 0;
    if (c == '!') {
      if (in_.compare(pos_, 4, "<!--") == 0) {
        flushText();
        size_t e = in_.find("-->", pos_ + 4);
        if (in_.compare(pos_ + 4, 1, ">") == 0) e = pos_ + 2;
        sv body = e == Str::npos ? sv(in_).substr(pos_ + 4) : e < pos_ + 4 ? sv() : sv(in_).substr(pos_ + 4, e - pos_ - 4);
        if (stack_.size() > 1 || fragment_) insertionParent()->insert(new CharData(NodeType::Comment, doc_, body), nullptr);
        pos_ = e == Str::npos ? in_.size() : e + 3;
      } else {
        size_t e = in_.find('>', pos_);
        if (startsWithI(sv(in_).substr(pos_), "<!doctype") && !fragment_ && !doc_->first) doc_->insert(new Node(NodeType::Doctype, doc_), nullptr);
        pos_ = e == Str::npos ? in_.size() : e + 1;
      }
      continue;
    }
    if (c == '?') { size_t e = in_.find('>', pos_); pos_ = e == Str::npos ? in_.size() : e + 1; continue; }
    bool end = c == '/';
    size_t p = pos_ + 1 + end;
    if (p >= in_.size() || !isAlpha(in_[p])) {
      if (end) { size_t e = in_.find('>', pos_); pos_ = e == Str::npos ? in_.size() : e + 1; }
      else { text_ += '<'; pos_++; }
      continue;
    }
    size_t ns = p;
    while (p < in_.size() && !isSpace(in_[p]) && in_[p] != '>' && in_[p] != '/') p++;
    Str name = in_.substr(ns, p - ns);
    std::vector<Attr> attrs;
    bool selfClose = false;
    while (p < in_.size() && in_[p] != '>') {
      if (isSpace(in_[p])) { p++; continue; }
      if (in_[p] == '/') { selfClose = p + 1 < in_.size() && in_[p + 1] == '>'; p++; continue; }
      size_t as = p;
      while (p < in_.size() && !isSpace(in_[p]) && in_[p] != '=' && in_[p] != '>' && (in_[p] != '/' || p == as)) p++;
      if (p == as) { p++; continue; }
      Atom an = intern(toLower(sv(in_).substr(as, p - as)));
      size_t q = p;
      while (q < in_.size() && isSpace(in_[q])) q++;
      Str val;
      if (q < in_.size() && in_[q] == '=') {
        p = q + 1;
        while (p < in_.size() && isSpace(in_[p])) p++;
        if (p < in_.size() && (in_[p] == '"' || in_[p] == '\'')) {
          size_t e = in_.find(in_[p], p + 1);
          if (e == Str::npos) e = in_.size();
          val = decodeEntities(sv(in_).substr(p + 1, e - p - 1));
          p = std::min(e + 1, in_.size());
        } else {
          size_t vs = p;
          while (p < in_.size() && !isSpace(in_[p]) && in_[p] != '>') p++;
          val = decodeEntities(sv(in_).substr(vs, p - vs));
        }
      }
      if (std::none_of(attrs.begin(), attrs.end(), [&](Attr& a) { return a.name == an; })) attrs.push_back({an, std::move(val)});
    }
    pos_ = std::min(p + 1, in_.size());
    flushText();
    if (end) endTag(name); else startTag(name, attrs, selfClose);
    if (pendingScript_) { Element* s = pendingScript_; pendingScript_ = nullptr; return s; }
  }
  flushText();
  if (!fragment_) ensureBody(0);
  popTo(1);
  done_ = true;
  return nullptr;
}

Node* HtmlParser::parseFragment(Document* doc, sv html, Element* ctx) {
  Node* frag = new Node(NodeType::Fragment, doc);
  frag->ref();
  HtmlParser p(doc, Str(html));
  p.fragment_ = true;
  p.popTo(0); p.push(frag);
  Element* holder = nullptr;
  if (ctx && ctx->ns != NS::HTML && ctx->tag != T::foreignObject) {  // keep SVG children in the SVG namespace
    holder = doc->createElement(atomStr(ctx->tag), ctx->ns);
    frag->insert(holder, nullptr);
    p.push(holder);
  }
  p.run();
  if (holder) {
    holder->ref(); p.popTo(1); holder->remove();
    while (Node* c = holder->first) frag->insert(c, nullptr);
    holder->deref();
  }
  p.popTo(0); frag->refs--;
  return frag;
}
}  // namespace facet
