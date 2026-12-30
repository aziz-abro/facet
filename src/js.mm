// Facet script bindings: the small native surface (`N`) that prelude.js builds the web platform on.
#include "page.h"
#include "media.h"
#include "mse.h"
#include <zlib.h>
#include <CommonCrypto/CommonSymmetricKeywrap.h>
#include <array>
#include <compression.h>
#import <AppKit/AppKit.h>
#include <CommonCrypto/CommonCrypto.h>
#include <CommonCrypto/CommonKeyDerivation.h>
#include <dlfcn.h>
#include <mutex>
namespace facet {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wc23-extensions"
static const unsigned char kScripts[] = {
#embed "scripts.z"
};
static Str builtin() { Str o(1 << 20, 0); o.resize(compression_decode_buffer((uint8_t*)o.data(), o.size(), kScripts, sizeof kScripts, nullptr, COMPRESSION_LZFSE)); return o; }  // prelude.js and platform.js
#pragma clang diagnostic pop
static std::mutex gDeadMx; static std::vector<WrapRec*> gDead;
static std::mutex gClassMx; static JSClassRef gNodeClass; static std::unordered_map<Str, JSClassRef> gKind;
static std::mutex gPagesMx; static std::unordered_map<JSContextRef, Page*> gPages;
static thread_local JSContextRef tLc; static thread_local Page* tLp;
static Page* PG(JSContextRef c) {
  JSContextRef g = JSContextGetGlobalContext(c);
  if (g == tLc && tLp) return tLp;
  std::lock_guard lk(gPagesMx);
  auto it = gPages.find(g);
  tLc = g; return tLp = (it == gPages.end() ? nullptr : it->second);
}
void uninstallBindings(JSGlobalContextRef c) {
  if (tLc == c) { tLc = nullptr; tLp = nullptr; }
  std::lock_guard lk(gPagesMx);
  gPages.erase(c);
}
Page* pageOf(JSContextRef c) { return PG(c); }
JSValueRef jsStr(JSContextRef c, sv s) { JSStringRef j; if (memchr(s.data(), 0, s.size())) { NSString* n = ns(s); j = JSStringCreateWithCFString((__bridge CFStringRef)n); } else { char b[256]; if (s.size() < 256) { memcpy(b, s.data(), s.size()); b[s.size()] = 0; j = JSStringCreateWithUTF8CString(b); } else j = JSStringCreateWithUTF8CString(Str(s).c_str()); } JSValueRef v = JSValueMakeString(c, j); JSStringRelease(j); return v; }
Str toStr(JSContextRef c, JSValueRef v) { if (!v) return ""; JSStringRef s = JSValueToStringCopy(c, v, nullptr); if (!s) return ""; size_t n = JSStringGetMaximumUTF8CStringSize(s); Str o; if (n < 512) { char b[512]; size_t k = JSStringGetUTF8CString(s, b, 512); o.assign(b, k ? k - 1 : 0); } else { o.resize(n); size_t k = JSStringGetUTF8CString(s, o.data(), n); o.resize(k ? k - 1 : 0); } JSStringRelease(s); return o; }
uint32_t u8to16(sv s, uint32_t off) { uint32_t n = 0; off = std::min<uint32_t>(off, (uint32_t)s.size()); for (uint32_t i = 0; i < off; i++) { unsigned char c = s[i]; if ((c & 0xC0) != 0x80) n += c >= 0xF0 ? 2 : 1; } return n; }
uint32_t u16to8(sv s, uint32_t off) { uint32_t i = 0, n = 0; while (i < s.size() && n < off) { unsigned char c = s[i]; n += c >= 0xF0 ? 2 : 1; i += c >= 0xF0 ? 4 : c >= 0xE0 ? 3 : c >= 0xC0 ? 2 : 1; } return std::min<uint32_t>(i, (uint32_t)s.size()); }
static JSObjectRef weakGet(WrapRec* r) {
  if (!r || !r->weak) return nullptr;
  @autoreleasepool {
    JSValue* v = [(__bridge JSManagedValue*)r->weak value];
    return v ? (JSObjectRef)v.JSValueRef : nullptr;
  }
}
// Each script heap releases only its own records.
void drainFinalizers(JSContextGroupRef g, bool heapGone) {
  std::vector<WrapRec*> l;
  { std::lock_guard k(gDeadMx); auto m = std::partition(gDead.begin(), gDead.end(), [&](WrapRec* r) { return r->group != g; }); l.assign(m, gDead.end()); gDead.erase(m, gDead.end()); }
  for (auto* r : l) {
    if (r->page) r->page->wraps.erase(r);
    if (r->n->wrapper == r) r->n->wrapper = nullptr;
    if (r->weak) { @autoreleasepool { CFBridgingRelease(r->weak); } r->weak = nullptr; }
    r->n->deref();
    delete r;
  }
}

bool wrapAlive(Node* n) { auto* r = (WrapRec*)n->wrapper; if (!r) return false; if (r->prot || weakGet(r)) return true; n->wrapper = nullptr; return false; }
JSValueRef Page::wrap(Node* n) {
  if (!n) return JSValueMakeNull(js); if (auto* r = (WrapRec*)n->wrapper) { if (r->prot) return r->obj; if (JSObjectRef o = weakGet(r)) return o; n->wrapper = nullptr; }
  auto* r = new WrapRec{n, nullptr, nullptr, false, group, this}; n->ref(); JSClassRef k = gNodeClass;
  JSObjectRef o; {
    Str key = n->type == NodeType::Text ? "text" : n->type == NodeType::Comment ? "comment" : n->type == NodeType::Doctype ? "doctype" : n->type == NodeType::Fragment ? "fragment" : "document";
    if (Element* e = n->asElement()) { auto it = tagKinds.find(e->tag); k = e->ns != NS::HTML ? kinds["svg"] : it != tagKinds.end() ? it->second : kinds["element"]; } else k = kinds[key];
    o = JSObjectMake(js, k ? k : gNodeClass, r);
  }
  r->obj = o;
  @autoreleasepool { r->weak = (void*)CFBridgingRetain([[JSManagedValue alloc] initWithValue:[JSValue valueWithJSValueRef:o inContext:moduleCtx_]]); }
  wraps.insert(r);
  n->wrapper = r; JSObjectRef p = nullptr;
  if (Element* e = n->asElement()) { if (e->ns != NS::HTML) p = protos["svg"]; else { auto it = tagProtos.find(e->tag); p = it != tagProtos.end() ? it->second : contains(atomStr(e->tag), "-") || (e->tag >= T::section && e->tag <= T::main) || true ? protos["element"] : protos["unknown"]; } }
  else p = protos[n->type == NodeType::Text ? "text" : n->type == NodeType::Comment ? "comment" : n->type == NodeType::Doctype ? "doctype" : n->type == NodeType::Fragment ? "fragment" : "document"];
  if (p) JSObjectSetPrototype(js, o, p); if (n->connected || n == doc) { r->prot = true; JSValueProtect(js, o); } return o;
}
using Args = const JSValueRef*;
#define FN(x) static JSValueRef f_##x(JSContextRef c, JSObjectRef, JSObjectRef, size_t n, Args a, JSValueRef* ex)
#define UNDEF JSValueMakeUndefined(c)
#define NUL JSValueMakeNull(c)
#define NUM(x) JSValueMakeNumber(c, x)
#define BOOL_(x) JSValueMakeBoolean(c, x)
static Node* node(JSContextRef c, size_t n, Args a, size_t i) { if (i >= n || !JSValueIsObjectOfClass(c, a[i], gNodeClass)) return nullptr; auto* r = (WrapRec*)JSObjectGetPrivate((JSObjectRef)a[i]); return r ? r->n : nullptr; }
static Element* elem(JSContextRef c, size_t n, Args a, size_t i) { Node* k = node(c, n, a, i); return k ? k->asElement() : nullptr; }
static double num(JSContextRef c, size_t n, Args a, size_t i, double d = 0) { if (i >= n) return d; double v = JSValueToNumber(c, a[i], nullptr); return isfinite(v) ? v : d; }
static bool truthy(JSContextRef c, size_t n, Args a, size_t i) { return i < n && JSValueToBoolean(c, a[i]); }
static Str S(JSContextRef c, size_t n, Args a, size_t i) { return i < n ? toStr(c, a[i]) : Str(); }
static JSValueRef arr(JSContextRef c, const Vals& v) { return JSObjectMakeArray(c, v.size(), v.data(), nullptr); }
static JSValueRef nums(JSContextRef c, std::initializer_list<double> l) { JSValueRef v[16]; size_t k = 0; for (double d : l) v[k++] = NUM(d); return JSObjectMakeArray(c, k, v, nullptr); }
static JSObjectRef fnArg(JSContextRef c, size_t n, Args a, size_t i) { return i < n && JSValueIsObject(c, a[i]) && JSObjectIsFunction(c, (JSObjectRef)a[i]) ? (JSObjectRef)a[i] : nullptr; }
static JSValueRef buffer(JSContextRef c, const void* d, size_t n) { void* m = malloc(n ?: 1); memcpy(m, d, n); return JSObjectMakeArrayBufferWithBytesNoCopy(c, m, n, [](void* p, void*) { free(p); }, nullptr, nullptr); }
static sv bytes(JSContextRef c, size_t n, Args a, size_t i) { if (i >= n || !JSValueIsObject(c, a[i])) return {}; JSObjectRef o = (JSObjectRef)a[i]; auto* p = (const char*)JSObjectGetArrayBufferBytesPtr(c, o, nullptr); size_t l = p ? JSObjectGetArrayBufferByteLength(c, o, nullptr) : 0; return {p, l}; }
#define W(x) PG(c)->wrap(x)
#define E0 Element* e = elem(c, n, a, 0); if (!e) return NUL;
#define N0 Node* e = node(c, n, a, 0); if (!e) return NUL;

// ---- tree
FN(type) { N0 return NUM((int)e->type); }
FN(name) { N0 switch (e->type) { case NodeType::Element: { Element* x = (Element*)e; if (x->ns != NS::HTML) return jsStr(c, atomStr(x->tag)); Str s = atomStr(x->tag); for (char& k : s) k = (char)toupper(k); return jsStr(c, s); } case NodeType::Text: return jsStr(c, "#text"); case NodeType::Comment: return jsStr(c, "#comment"); case NodeType::Document: return jsStr(c, "#document"); case NodeType::Doctype: return jsStr(c, "html"); default: return jsStr(c, "#document-fragment"); } }
FN(local) { E0 return jsStr(c, atomStr(e->tag)); }
FN(svg) { Element* e = elem(c, n, a, 0); return BOOL_(e && e->ns == NS::SVG); }
FN(parent) { N0 return W(e->parent); } FN(first) { N0 return W(e->first); } FN(last) { N0 return W(e->last); } FN(next) { N0 return W(e->next); } FN(prev) { N0 return W(e->prev); }
FN(kids) { N0 bool el = truthy(c, n, a, 1); Vals v(c); for (Node* k = e->first; k; k = k->next) if (!el || k->isElement()) v.push_back(W(k)); return arr(c, v); }
FN(firstEl) { N0 for (Node* k = e->first; k; k = k->next) if (k->isElement()) return W(k); return NUL; }
FN(nextEl) { N0 for (Node* k = e->next; k; k = k->next) if (k->isElement()) return W(k); return NUL; } FN(prevEl) { N0 for (Node* k = e->prev; k; k = k->prev) if (k->isElement()) return W(k); return NUL; }
FN(connected) { N0 return BOOL_(e->connected || e == PG(c)->doc); }
FN(text) { N0 return jsStr(c, e->isText() || e->type == NodeType::Comment ? ((CharData*)e)->data : e->textContent()); }
FN(setText) { N0 e->ref(); Str s = S(c, n, a, 1); if (e->isText() || e->type == NodeType::Comment) ((CharData*)e)->setData(s); else e->setText(s); e->deref(); PG(c)->runInserted(); return UNDEF; }
FN(insert) { N0 Node* k = node(c, n, a, 1); if (!k) return BOOL_(false); Node* b = node(c, n, a, 2); if (b && b->parent != e) return BOOL_(false); if (b == k) b = k->next; e->ref(); k->ref(); bool ok = e->insert(k, b); k->deref(); e->deref(); PG(c)->runInserted(); return BOOL_(ok); }
FN(remove) { N0 if (e->parent) { e->ref(); e->remove(); e->deref(); } return UNDEF; }
FN(contains) { N0 Node* k = node(c, n, a, 1); return BOOL_(k && e->containsNode(k)); }
static Node* cloneNode(Node* s, Document* d, bool deep) {
  Node* r; if (Element* e = s->asElement()) { Element* x = d->createElement(atomStr(e->tag), e->ns); for (auto& t : e->attrs) x->setAttr(t.name, t.value, false); x->value = e->value; x->valueDirty = e->valueDirty; x->checked = e->checked; if (e->content && deep) { x->content = cloneNode(e->content, d, true); x->content->ref(); } r = x; } else if (s->type == NodeType::Fragment) r = new Node(NodeType::Fragment, d); else r = new CharData(s->type, d, s->type == NodeType::Doctype ? "" : sv(((CharData*)s)->data));
  if (deep) for (Node* k = s->first; k; k = k->next) r->insert(cloneNode(k, d, true), nullptr); return r;
}
FN(clone) { N0 if (e->type == NodeType::Document) return NUL; Node* k = cloneNode(e, PG(c)->doc, truthy(c, n, a, 1)); PG(c)->inert(e, k); return W(k); }
FN(compare) { N0 Node* b = node(c, n, a, 1); if (!b || e == b) return NUM(0); if (e->containsNode(b)) return NUM(16 | 4); if (b->containsNode(e)) return NUM(8 | 2); std::vector<Node*> x, y; for (Node* k = e; k; k = k->parent) x.push_back(k); for (Node* k = b; k; k = k->parent) y.push_back(k); if (x.back() != y.back()) return NUM(1 | 32 | (e < b ? 4 : 2)); while (x.back() == y.back()) { x.pop_back(); y.pop_back(); } for (Node* k = x.back(); k; k = k->next) if (k == y.back()) return NUM(4); return NUM(2); }
static const std::vector<Selector>* selCache(const Str& s) { static thread_local std::unordered_map<Str, std::pair<bool, std::vector<Selector>>> m; auto it = m.find(s); if (it == m.end()) { if (m.size() > 4000) m.clear(); bool ok = true; auto l = parseSelectorList(s, &ok); it = m.emplace(s, std::pair{ok && !l.empty(), std::move(l)}).first; } return it->second.first ? &it->second.second : nullptr; }
static bool any(const std::vector<Selector>& l, Element* e, const Element* sc) { for (auto& s : l) if (s.pe == PseudoElt::None && matches(s, e, sc)) return true; return false; }
FN(query) { N0 Str s = S(c, n, a, 1); auto* l = selCache(s); if (!l) return UNDEF; bool one = truthy(c, n, a, 2); Element* sc = e->asElement(); Vals v(c); if (e->type == NodeType::Document && l->size() == 1 && l->front().c.size() == 1 && l->front().c[0].parts.size() == 1 && l->front().c[0].parts[0].k == Simple::Id && one) { auto it = PG(c)->doc->ids.find(l->front().c[0].parts[0].a); return it == PG(c)->doc->ids.end() || it->second.empty() ? NUL : W(it->second[0]); } for (Node* k = e->nextInTree(e); k; k = k->nextInTree(e)) if (Element* x = k->asElement(); x && any(*l, x, sc)) { if (one) return W(x); v.push_back(W(x)); } return one ? NUL : arr(c, v); }
FN(byTag) { N0 Str t = S(c, n, a, 1); Atom L = intern(toLower(t)), R = intern(t); bool all = t == "*"; Vals v(c); for (Node* k = e->nextInTree(e); k; k = k->nextInTree(e)) if (Element* x = k->asElement(); x && (all || x->tag == L || x->tag == R)) v.push_back(W(x)); return arr(c, v); }
FN(matches) { E0 auto* l = selCache(S(c, n, a, 1)); return l ? BOOL_(any(*l, e, e)) : UNDEF; } FN(closest) { E0 auto* l = selCache(S(c, n, a, 1)); if (!l) return UNDEF; for (Element* x = e; x; x = x->parentElement()) if (any(*l, x, e)) return W(x); return NUL; }
FN(attr) { E0 auto* v = e->attr(intern(S(c, n, a, 1))); return v ? jsStr(c, *v) : NUL; } FN(setAttr) { E0 e->ref(); e->setAttr(intern(S(c, n, a, 1)), S(c, n, a, 2)); e->deref(); PG(c)->runInserted(); return UNDEF; }
FN(delAttr) { E0 Atom x = intern(S(c, n, a, 1)); if (e->hasAttr(x)) e->removeAttr(x); return UNDEF; } FN(attrNames) { E0 Vals v(c); for (auto& t : e->attrs) v.push_back(jsStr(c, atomStr(t.name))); return arr(c, v); }
FN(html) { N0 return jsStr(c, truthy(c, n, a, 1) ? serializeOuter(e) : serializeInner(e->asElement() && ((Element*)e)->content ? ((Element*)e)->content : e)); }
FN(setHtml) { E0 Page* p = PG(c); Node* f = HtmlParser::parseFragment(p->doc, S(c, n, a, 1), e); f->ref(); if (!truthy(c, n, a, 2)) p->inert(f); e->ref(); if (e->tag == T::template_) { if (e->content) e->content->deref(); e->content = f; f->ref(); } else { e->removeAllChildren(); e->insert(f, nullptr); } f->deref(); e->deref(); p->runInserted(); return UNDEF; }
FN(content) { E0 if (!e->content) { e->content = new Node(NodeType::Fragment, PG(c)->doc); e->content->ref(); } return W(e->content); }
FN(create) { return W(PG(c)->doc->createElement(truthy(c, n, a, 1) ? S(c, n, a, 0) : toLower(S(c, n, a, 0)), truthy(c, n, a, 1) ? NS::SVG : NS::HTML)); } FN(createText) { return W(PG(c)->doc->createText(S(c, n, a, 0))); } FN(createComment) { return W(new CharData(NodeType::Comment, PG(c)->doc, S(c, n, a, 0))); } FN(createFragment) { return W(new Node(NodeType::Fragment, PG(c)->doc)); }
FN(byId) { auto& m = PG(c)->doc->ids; auto it = m.find(intern(S(c, n, a, 0))); if (it == m.end() || it->second.empty()) return NUL; Element* b = it->second[0]; return W(b); }
FN(document) { return W(PG(c)->doc); } FN(root) { return W(PG(c)->doc->root()); } FN(body) { return W(PG(c)->doc->body()); } FN(head) { return W(PG(c)->doc->head()); }

// ---- style and geometry
FN(styleGet) { E0 Str p = S(c, n, a, 1); if (!e->inlineStyle) return jsStr(c, ""); Atom cu = sv(p).starts_with("--") ? intern(p) : 0; facet::P k = cu ? facet::P{} : propFromName(p); Str r; for (auto& d : e->inlineStyle->get()) if (cu ? d.custom == cu : !d.custom && d.prop == k) r = Str(d.value); if (r.empty() && !cu) { Atom st = T::style_; if (auto* s = e->attr(st)) for (sv q : splitTop(*s, ';')) { size_t i = q.find(':'); if (i != sv::npos && ieq(trim(q.substr(0, i)), p)) r = Str(trim(q.substr(i + 1))); } } return jsStr(c, r); }
FN(stylePrio) { return jsStr(c, ""); }
static std::vector<std::pair<Str, Str>> decls(Element* e) { std::vector<std::pair<Str, Str>> v; if (auto* s = e->attr(T::style_)) for (sv q : splitTop(*s, ';')) { size_t i = q.find(':'); if (i != sv::npos) v.push_back({Str(trim(q.substr(0, i))), Str(trim(q.substr(i + 1)))}); } return v; }
FN(styleSet) { E0 Str p = S(c, n, a, 1), v = S(c, n, a, 2); auto d = decls(e); bool had = false, ch = false; if (truthy(c, n, a, 3) && !v.empty()) v += " !important"; for (auto it = d.begin(); it != d.end();) { if (it->first == p) { had = true; if (v.empty()) { it = d.erase(it); ch = true; continue; } if (it->second != v) { it->second = v; ch = true; } } ++it; } if (!had && !v.empty()) { d.push_back({p, v}); ch = true; } if (ch) { Str o; for (auto& [k, x] : d) o += (o.empty() ? "" : " ") + k + ": " + x + ";"; e->setAttr(T::style_, o); } return UNDEF; }
FN(styleNames) { E0 Vals v(c); for (auto& [k, x] : decls(e)) v.push_back(jsStr(c, k)); return arr(c, v); }
FN(knownProp) { Str p = S(c, n, a, 0); static const std::unordered_set<Str> extra = {"overflow-anchor", "content-visibility", "contain", "user-select", "-webkit-user-select", "will-change", "scroll-behavior", "touch-action", "resize", "outline"}; return BOOL_(evalSupports("(" + p + ": inherit)") || extra.count(p)); }
// Style properties computedValue has no case for: what Style holds, else what a page that sets nothing reads. Blank where neither is known.
static Str usual(const Style& s, const Element* e, const Str& k) {
  auto n = [](float f, const char* u = "") { char b[32]; snprintf(b, sizeof b, "%g%s", std::round(f * 1000) / 1000, u); return Str(b); }; auto len = [&](const Length& l) { return l.k != Length::Fixed ? Str("auto") : l.pct && !l.px ? n(l.pct * 100, "%") : n(l.px, "px"); };
  if (k == "cursor") { static const char* m[] = {"auto", "default", "pointer", "text", "not-allowed", "grab", "grabbing", "move", "col-resize", "row-resize", "none", "crosshair", "zoom-in", "wait"}; return m[(int)s.cursor]; }
  if (k == "user-select" || k == "-webkit-user-select") return s.userSelect ? "auto" : "none"; if (k == "flex-grow") return n(s.grow); if (k == "flex-shrink") return n(s.shrink); if (k == "flex-basis") return len(s.basis); if (k == "flex-wrap") return s.wrap ? s.wrapReverse ? "wrap-reverse" : "wrap" : "nowrap"; if (k == "order") return n(s.order);
  if (k == "border-radius") return len(s.radius[0]); if (k == "border-top-right-radius") return len(s.radius[1]); if (k == "border-bottom-right-radius") return len(s.radius[2]); if (k == "border-bottom-left-radius") return len(s.radius[3]);
  if (k == "text-overflow") return s.ellipsis ? "ellipsis" : "clip"; if (k == "text-decoration-line") return s.underline ? "underline" : s.lineThrough ? "line-through" : "none"; if (k == "word-break") return s.breakAll ? "break-all" : "normal"; if (k == "overflow-wrap") return s.breakWord ? "break-word" : "normal"; if (k == "isolation") return s.isolate ? "isolate" : "auto"; if (k == "scrollbar-width") return s.noBar ? "none" : "auto"; if (k == "-webkit-line-clamp") return s.lineClamp ? n(s.lineClamp) : Str("none");
  if (k == "background-image" && !s.bgLayers.empty()) return s.bgLayers[0].url.empty() ? Str() : "url(\"" + s.bgLayers[0].url + "\")"; if (k == "transform-origin") return e->box ? n(s.originX.px + s.originX.pct * e->box->w, "px") + " " + n(s.originY.px + s.originY.pct * e->box->h, "px") : Str("50% 50%");
  if ((k == "box-shadow" && !s.shadows.empty()) || (k == "text-shadow" && !s.textShadow.empty()) || (k == "filter" && !s.filter.empty()) || (k == "backdrop-filter" && s.backdrop) || (k == "clip-path" && (s.clipShape || !s.clipPathUrl.empty())) || (k == "mask-image" && s.masked()) || (k == "translate" && s.hasTranslate) || (k == "scale" && s.hasScale) || (k == "rotate" && s.hasRotate) || (k == "object-fit" && s.fit != Fit::Fill) || (k == "vertical-align" && s.valign != VAlign::Baseline) || (k == "will-change" && s.willChange)) return "";
  if (k == "animation-play-state" && !s.anims.empty() && s.anims[0].paused) return "paused";
  static const std::unordered_map<Str, const char*> first = {{"zoom", "1"}, {"background-image", "none"}, {"box-shadow", "none"}, {"text-shadow", "none"}, {"filter", "none"}, {"backdrop-filter", "none"}, {"clip-path", "none"}, {"mask-image", "none"}, {"translate", "none"}, {"scale", "none"}, {"rotate", "none"}, {"object-fit", "fill"}, {"object-position", "50% 50%"}, {"vertical-align", "baseline"}, {"will-change", "auto"}, {"resize", "none"}, {"scroll-behavior", "auto"}, {"overflow-anchor", "auto"}, {"contain", "none"}, {"content-visibility", "visible"}, {"touch-action", "auto"}, {"mix-blend-mode", "normal"}, {"animation-play-state", "running"}, {"animation-delay", "0s"}, {"animation-iteration-count", "1"}, {"animation-fill-mode", "none"}, {"animation-direction", "normal"}, {"animation-timing-function", "ease"}, {"writing-mode", "horizontal-tb"}, {"unicode-bidi", "normal"}, {"caret-color", "auto"}, {"clear", "none"}, {"clip", "auto"}, {"text-indent", "0px"}, {"word-spacing", "0px"}, {"perspective", "none"}, {"transform-style", "flat"}, {"backface-visibility", "visible"}};
  auto it = first.find(k); return it == first.end() ? Str() : Str(it->second);
}
FN(computed) { E0 Page* p = PG(c); p->flush(); Str k = S(c, n, a, 1), ps = S(c, n, a, 2); StyleRef s = contains(ps, "before") ? e->before : contains(ps, "after") ? e->after : e->style; if (!s) return jsStr(c, ""); if (sv(k).starts_with("--")) { Atom x = intern(k); for (VarMap* m = s->vars.get(); m; m = m->parent.get()) if (auto it = m->map.find(x); it != m->map.end()) return jsStr(c, trim(it->second.resolved.empty() ? it->second.raw : it->second.resolved)); return jsStr(c, ""); } if (k == "width" || k == "height") if (Box* b = e->box; b && ps.empty() && b->kind != Box::Inline) { char t[40]; float v = k == "width" ? b->w - (s->borderBox ? 0 : b->edgeW()) : b->h - (s->borderBox ? 0 : b->edgeH()); snprintf(t, 40, "%gpx", v); return jsStr(c, t); } Str v = computedValue(*s, e, propFromName(k)); return jsStr(c, v.empty() ? usual(*s, e, k) : v); }
FN(rect) { N0 PG(c)->flush(); Rect r = Layout::boundingRect(e); return nums(c, {r.x, r.y, r.w, r.h}); }
FN(rects) { N0 PG(c)->flush(); Vals v(c); for (Rect r : Layout::clientRects(e)) v.push_back(nums(c, {r.x, r.y, r.w, r.h})); return arr(c, v); }
static Element* offParent(Element* e, Document* d) { if (!e->box || e == d->body() || e == d->root() || e->style->position == Position::Fixed) return nullptr; for (Element* p = e->parentElement(); p; p = p->parentElement()) if (p == d->body() || (p->style && (p->style->positioned() || p->style->hasTransform())) || p->tag == T::td || p->tag == T::th || p->tag == T::table) return p; return nullptr; }
FN(offsetParent) { E0 PG(c)->flush(); return W(offParent(e, PG(c)->doc)); }
FN(metrics) { E0 Page* p = PG(c); p->flush(); Layout& l = *p->layout; if (e == p->doc->root()) return nums(c, {l.vw, l.vh, std::max(l.docW(), l.vw), std::max(l.docH(), l.vh), e->box ? e->box->w : 0, e->box ? e->box->h : 0, 0, 0, l.scrollX, l.scrollY, 0, 0}); Box* b = e->box; if (!b) return nums(c, {0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0}); Rect r = b->kind == Box::Inline ? Layout::boundingRect(e) : b->rect(), q = b->padRect(); if (b->kind == Box::Inline) q = {}; Element* o = offParent(e, p->doc); Rect z{0, -l.scrollY, 0, 0}; if (o && o != p->doc->body() && o->box) { z = o->box->padRect(); z.x -= o->scrollX; z.y -= o->scrollY; } return nums(c, {q.w, q.h, std::max(q.w, b->cw), std::max(q.h, e->tag == T::textarea && e->ns == NS::HTML ? textHeight(e) : b->ch), r.w, r.h, r.x - z.x, r.y - z.y, e->scrollX, e->scrollY, b->b[3], b->b[0]}); }
FN(clientBox) { E0 PG(c)->flush(); Box* b = e->box; if (!b) return nums(c, {0, 0, 0, 0}); if (e == PG(c)->doc->root()) return nums(c, {0, 0, PG(c)->vw, PG(c)->vh}); Rect r = b->s->clips() ? b->padRect() : b->rect(); return nums(c, {r.x, r.y, r.w, r.h}); }
FN(contentBox) { E0 PG(c)->flush(); Box* b = e->box; if (!b || b->kind == Box::Inline) return nums(c, {0, 0, 0, 0, 0, 0}); return nums(c, {b->w - b->edgeW(), b->h - b->edgeH(), b->w, b->h, b->p[3], b->p[0]}); }
FN(intersect) { E0 Page* p = PG(c); p->flush(); Rect t = Layout::boundingRect(e), v = t; bool has = e->box != nullptr && e->connected; Element* root = elem(c, n, a, 1); Rect rb{(float)num(c, n, a, 2), (float)num(c, n, a, 3), (float)num(c, n, a, 4), (float)num(c, n, a, 5)}; float sm[4] = {}; if (n > 6 && JSValueIsObject(c, a[6])) for (unsigned i = 0; i < 4; i++) sm[i] = (float)JSValueToNumber(c, JSObjectGetPropertyAtIndex(c, (JSObjectRef)a[6], i, nullptr), nullptr);
  auto cut = [&](Rect r) { float l = std::max(v.x, r.x), u = std::max(v.y, r.y), q = std::min(v.x + v.w, r.x + r.w), b = std::min(v.y + v.h, r.y + r.h); if (q < l || b < u) has = false; v = {l, u, std::max(0.f, q - l), std::max(0.f, b - u)}; };
  if (has) { bool found = !root; for (Box* b = e->box->clip; b && has; b = b->clip) { if (root && b->el() == root) { found = true; break; } if (b->el() && b->el() != p->doc->root() && b->s->clips()) { Rect r = b->padRect(); if (b->scroller()) r = {r.x - sm[3], r.y - sm[0], r.w + sm[1] + sm[3], r.h + sm[0] + sm[2]}; cut(r); } } if (!found && !root->containsNode(e)) has = false; if (has) cut(rb); }
  if (!has) v = {}; return nums(c, {has ? 1. : 0, t.x, t.y, t.w, t.h, v.x, v.y, v.w, v.h}); }
FN(scroll) { E0 if (!truthy(c, n, a, 3)) PG(c)->halt(e); PG(c)->scrollTo(e, num(c, n, a, 1), num(c, n, a, 2), truthy(c, n, a, 3)); return UNDEF; } FN(winScroll) { if (!truthy(c, n, a, 2)) PG(c)->halt(nullptr); PG(c)->scrollWindow(num(c, n, a, 0), num(c, n, a, 1), truthy(c, n, a, 2)); return UNDEF; } FN(intoView) { E0 PG(c)->scrollIntoView(e, S(c, n, a, 1), truthy(c, n, a, 2)); return UNDEF; }
FN(win) { Page* p = PG(c); switch ((int)num(c, n, a, 0)) { case 0: return NUM(p->vw); case 1: return NUM(p->vh); case 2: p->flush(); return NUM(p->layout->scrollX); case 3: p->flush(); return NUM(p->layout->scrollY); case 4: return NUM(p->dpr); case 6: case 7: { float w, h; p->client->screenSize(w, h); return NUM(num(c, n, a, 0) == 6 ? w : h); } } return NUM(0); }
FN(media_) { return BOOL_(evalMedia(S(c, n, a, 0), PG(c)->styles->env)); } FN(supports) { return BOOL_(evalSupports(S(c, n, a, 0))); }
FN(fromPoint) { Page* p = PG(c); p->flush(); float x = num(c, n, a, 0), y = num(c, n, a, 1); if (x < 0 || y < 0 || x >= p->vw || y >= p->vh) return NUL; Node* k = p->layout->hitTest(x, y).node; if (k && !k->isElement()) k = k->parent; return W(k); }
FN(caretFrom) { Node* k; uint32_t o; if (!PG(c)->caretFrom(num(c, n, a, 0), num(c, n, a, 1), k, o)) return NUL; JSValueRef v[2] = {W(k), NUM(o)}; return JSObjectMakeArray(c, 2, v, nullptr); }
FN(innerText) { N0 Page* p = PG(c); p->flush(); Str o; int nl = 0; std::function<void(Node*)> f = [&](Node* k) { if (k->isText()) { if (!k->box) { if (!e->connected) o += ((CharData*)k)->data; return; } Str t(textOf(k->box)); if (k->box->s->white == White::Normal || k->box->s->white == White::Nowrap) { Str u; for (char x : t) if (isSpace(x)) { if (u.empty() ? !o.empty() && !isSpace(o.back()) : u.back() != ' ') u += ' '; } else u += x; t = u; } if (!t.empty()) { if (nl && t != " ") { while (!o.empty() && o.back() == ' ') o.pop_back(); if (!o.empty()) o += Str(nl, '\n'); nl = 0; } if (nl && t == " ") return; o += t; } return; } Element* x = k->asElement(); if (x) { if (x->tag == T::br) { o += "\n"; return; } if (e->connected && !x->box && !(x->style && x->style->display == Display::Contents)) return; } bool blk = x && x != e && x->box && x->box->blockLevel(); if (blk) nl = std::max(nl, 1); for (Node* q = k->first; q; q = q->next) f(q); if (blk) nl = std::max(nl, 1); }; f(e); return jsStr(c, trim(o)); }
static Element* blockOf(Node* n) { Element* p = n->parentElement(); while (p && !(p->box && p->box->blockLevel())) p = p->parentElement(); return p; }
// What a selection reads as: only what can be seen and selected, with the line breaks the page shows. args: [[text node, from, to]...], whether pictures such as emoji count as their description
FN(look) { PG(c)->look(); return UNDEF; }
FN(rangeText) {
  Page* p = PG(c); p->flush(); if (!n || !JSValueIsObject(c, a[0])) return jsStr(c, ""); bool alt = truthy(c, n, a, 1), br = false; Str o; Node *prev = nullptr, *last = nullptr; Element* blk = nullptr; int nl = 0;
  auto item = [&](Node* k, bool isBr) { Element* b = blockOf(k); if (prev) nl += b != blk ? ((b && b->tag == T::p) || (blk && blk->tag == T::p) ? 2 : 1) : br; prev = k; blk = b; br = isBr; };
  auto put = [&](sv t, bool fold, uint32_t from) { if (nl) { while (!o.empty() && o.back() == ' ') o.pop_back(); if (!o.empty()) o.append(nl, '\n'); nl = 0; } for (char x : t) if (!fold || !isSpace(x)) o += x; else if (o.empty() ? from > 0 : !isSpace(o.back())) o += ' '; };
  JSObjectRef l = (JSObjectRef)a[0]; JSStringRef ls = JSStringCreateWithUTF8CString("length"); int L = (int)JSValueToNumber(c, JSObjectGetProperty(c, l, ls, nullptr), nullptr); JSStringRelease(ls);
  for (int i = 0; i < L; i++) {
    JSObjectRef t = (JSObjectRef)JSObjectGetPropertyAtIndex(c, l, i, nullptr); JSValueRef q[3]; for (unsigned k = 0; k < 3; k++) q[k] = JSObjectGetPropertyAtIndex(c, t, k, nullptr); Node* x = node(c, 3, q, 0); if (!x || !x->isText()) continue;
    if (last) for (Node* k = last->nextInTree(p->doc); k && k != x; k = k->nextInTree(p->doc)) if (Element* w = k->asElement(); w && w->ns == NS::HTML) { if (w->tag == T::br && w->parentElement() && w->parentElement()->box) item(w, true); else if (alt && w->tag == T::img && w->box) if (Str d(w->attrOr(intern("alt"))); !d.empty()) { item(w, false); put(d, false, 1); } }
    last = x; if (!x->box || !x->box->s->userSelect || !x->box->s->visible) continue; const Str& d = ((CharData*)x)->data; uint32_t s8 = u16to8(d, num(c, 3, q, 1)), e8 = u16to8(d, num(c, 3, q, 2)); if (e8 <= s8) continue; sv u = sv(d).substr(s8, e8 - s8); bool fold = x->box->s->white == White::Normal || x->box->s->white == White::Nowrap;
    if (fold && std::all_of(u.begin(), u.end(), [](char h) { return isSpace(h); })) { if (!nl && !br && prev && blockOf(x) == blk && !o.empty() && !isSpace(o.back())) o += ' '; continue; }
    item(x, false); put(u, fold, s8);
  }
  return jsStr(c, o);
}
FN(rangeRects) { PG(c)->flush(); Vals v(c); if (n && JSValueIsObject(c, a[0])) { JSObjectRef l = (JSObjectRef)a[0]; JSStringRef ls = JSStringCreateWithUTF8CString("length"); int L = (int)JSValueToNumber(c, JSObjectGetProperty(c, l, ls, nullptr), nullptr); JSStringRelease(ls); for (int i = 0; i < L; i++) { JSObjectRef t = (JSObjectRef)JSObjectGetPropertyAtIndex(c, l, i, nullptr); JSValueRef q[3]; for (unsigned k = 0; k < 3; k++) q[k] = JSObjectGetPropertyAtIndex(c, t, k, nullptr); Node* x = node(c, 3, q, 0); if (!x || !x->box) continue; Str& d = ((CharData*)x)->data; uint32_t s8 = u16to8(d, num(c, 3, q, 1)), e8 = u16to8(d, num(c, 3, q, 2)); Box* ctx = x->box->parent; while (ctx && ctx->frags.empty()) ctx = ctx->parent; if (!ctx) continue; for (auto& f : ctx->frags) if (f.box == x->box && f.k == Frag::Text && f.start < e8 + (s8 == e8) && f.start + f.len > s8) { sv t2 = sv(d).substr(std::min<size_t>(f.start, d.size()), f.len); const Font* fn = fontFor(*x->box->s); float A = s8 > f.start ? caretX(fn, t2, s8 - f.start, x->box->s->letterSpacing) : 0, B = e8 < f.start + f.len ? caretX(fn, t2, e8 - f.start, x->box->s->letterSpacing) : f.w; v.push_back(nums(c, {ctx->ax + f.x + std::min(A, B), ctx->ay + f.y, std::fabs(B - A), f.h})); } } } return arr(c, v); }
FN(caretRect) { N0 PG(c)->flush(); uint32_t o = num(c, n, a, 1); if (e->isText()) o = u16to8(((CharData*)e)->data, o); Rect r; if (!Painter::caretRect(e, o, r)) return NUL; return nums(c, {r.x, r.y, 0, r.h}); }
FN(setSelection) { PaintSelection s; Node* f = node(c, n, a, 1); uint32_t o = num(c, n, a, 2); if (f && f->isText()) o = u16to8(((CharData*)f)->data, o); if (JSValueIsObject(c, a[0])) { JSObjectRef l = (JSObjectRef)a[0]; JSStringRef ls = JSStringCreateWithUTF8CString("length"); int L = (int)JSValueToNumber(c, JSObjectGetProperty(c, l, ls, nullptr), nullptr); JSStringRelease(ls); for (int i = 0; i < L; i++) { JSObjectRef t = (JSObjectRef)JSObjectGetPropertyAtIndex(c, l, i, nullptr); JSValueRef q[3]; for (unsigned k = 0; k < 3; k++) q[k] = JSObjectGetPropertyAtIndex(c, t, k, nullptr); if (Node* x = node(c, 3, q, 0)) { Str& d = ((CharData*)x)->data; uint32_t A = u16to8(d, num(c, 3, q, 1)), B = u16to8(d, num(c, 3, q, 2)); if (A < B) s.text[x] = {A, B}; } } } if (f && truthy(c, n, a, 3) && PG(c)->editableRoot(f)) { s.caretNode = f; s.caretOff = o; } PG(c)->selOther = node(c, n, a, 4); PG(c)->setSelection(std::move(s), f, o);
  // Putting the selection inside an editor from script also focuses that editor.
  if (Element* h = f ? PG(c)->editableRoot(f) : nullptr) { Element* w = PG(c)->doc->focused; while (w && w != h) w = w->parentElement(); if (!w) PG(c)->setFocus(h, false, false); } return UNDEF; }
FN(moveCaret) { N0 auto [k, o] = PG(c)->moveCaret(e, num(c, n, a, 1), S(c, n, a, 2), S(c, n, a, 3)); if (!k) return NUL; JSValueRef v[2] = {W(k), NUM(o)}; return JSObjectMakeArray(c, 2, v, nullptr); }

// ---- forms, focus, page
FN(value) { E0 if (e->tag == T::textarea && !e->valueDirty) return jsStr(c, e->value.empty() ? e->textContent() : e->value); return jsStr(c, e->valueDirty || !e->value.empty() ? e->value : Str(e->attrOr(T::value))); }
FN(setValue) { E0 Str v = S(c, n, a, 1); sv ty = e->attrOr(T::type); if (ieq(ty, "hidden") || ieq(ty, "submit") || ieq(ty, "button") || ieq(ty, "checkbox") || ieq(ty, "radio")) { e->setAttr(T::value, v); e->value = v; return UNDEF; } if (e->valueDirty && e->value == v) return UNDEF; bool diff = e->value != v; e->value = v; e->valueDirty = true; if (diff) { e->selStart = e->selEnd = (int)v.size(); e->scrollX = 0; PG(c)->doc->markStyle(e); if (e->tag == T::textarea) PG(c)->doc->needsLayout = true; PG(c)->markPaint(e); } return UNDEF; }
FN(sel) { E0 return nums(c, {(double)u8to16(e->value, e->selStart), (double)u8to16(e->value, e->selEnd)}); } FN(setSel) { E0 e->selBack = false; e->selStart = u16to8(e->value, std::max(0., num(c, n, a, 1))); e->selEnd = std::max<int>(e->selStart, u16to8(e->value, std::max(0., num(c, n, a, 2, 1e9)))); PG(c)->markPaint(e); return UNDEF; }
FN(checked) { E0 return BOOL_(e->checked); } FN(setChecked) { E0 bool v = truthy(c, n, a, 1); if (v != e->checked) { if (v && e->tag == T::input && ieq(e->attrOr(T::type), "radio")) for (Node* k = PG(c)->doc; k; k = k->nextInTree(PG(c)->doc)) if (Element* x = k->asElement(); x && x != e && x->tag == T::input && x->checked && ieq(x->attrOr(T::type), "radio") && x->attrOr(T::name) == e->attrOr(T::name)) { x->checked = false; PG(c)->doc->markStyle(x); } e->checked = v; PG(c)->doc->markStyle(e); PG(c)->styles->noteHas(e, true); PG(c)->markPaint(e); } return UNDEF; }
FN(focus) { Element* e = elem(c, n, a, 0); PG(c)->flush(); if (e && !e->isFocusable()) return UNDEF; PG(c)->setFocus(e, e && e->isTextControl(), e && !truthy(c, n, a, 1)); return UNDEF; } FN(focusable) { E0 return BOOL_(e->isFocusable()); } FN(active) { return W(PG(c)->doc->focused); } FN(editable) { N0 return BOOL_(PG(c)->editableRoot(e) != nullptr); }
FN(click) { E0 PG(c)->click(e); return UNDEF; } FN(capture) { Element* e = elem(c, n, a, 0); if (!e || e->connected) PG(c)->capture = e; return UNDEF; }
FN(fullscreen) { Page* p = PG(c); return n ? BOOL_(p->setFullscreen(elem(c, n, a, 0))) : W(p->fullscreenEl); }
FN(image) { E0 Str u = PG(c)->imageUrlFor(e).first; auto im = PG(c)->cachedImage(e); return nums(c, {im && im->state == Image::Ready ? (double)im->w : 0, im && im->state == Image::Ready ? (double)im->h : 0, u.empty() || (im && im->state >= Image::Ready) ? 1. : 0}); }
FN(setSheet) { E0 PG(c)->setSheet(e, S(c, n, a, 1)); return UNDEF; }
FN(log) { PG(c)->log(S(c, n, a, 0), S(c, n, a, 1)); return UNDEF; } FN(now) { return NUM(nowMs()); } FN(online) { return BOOL_(PG(c)->online); } FN(navAt) { double t = PG(c)->navT0; return NUM(t ? t : nowMs()); }
FN(resolve) { return jsStr(c, PG(c)->resolve(S(c, n, a, 0))); } FN(join) { return jsStr(c, resolveUrl(S(c, n, a, 0), S(c, n, a, 1))); } FN(url) { return jsStr(c, PG(c)->url()); } FN(referrer) { return jsStr(c, PG(c)->referrer); }
FN(cookie) { return jsStr(c, PG(c)->net->cookies(PG(c)->url())); } FN(setCookie) { PG(c)->net->setCookie(PG(c)->url(), S(c, n, a, 0)); return UNDEF; } FN(ready) { return jsStr(c, PG(c)->readyState); } FN(visible) { return BOOL_(PG(c)->client->visible()); } FN(windowFocus) { return BOOL_(PG(c)->client->focused()); } FN(current) { return W(PG(c)->currentScript); }
FN(write) { PG(c)->documentWrite(S(c, n, a, 0)); return UNDEF; } FN(navigate) { Page* p = PG(c); Str u = S(c, n, a, 0); bool r = truthy(c, n, a, 1); uint64_t g = p->gen; soon(^{ if (p->gen == g) p->navigate(u, r); }); return UNDEF; }
FN(submit) { Page* p = PG(c); Str u = S(c, n, a, 0), b = S(c, n, a, 1); uint64_t g = p->gen; soon(^{ if (p->gen == g) p->load(u, b, false, true); }); return UNDEF; }
FN(reload) { Page* p = PG(c); uint64_t g = p->gen; soon(^{ if (p->gen == g) p->reload(); }); return UNDEF; }
FN(fragment) { Page* p = PG(c); p->fragment(S(c, n, a, 0), false); return UNDEF; }
FN(manualScroll) { Page* p = PG(c); if (n) p->setManualScroll(truthy(c, n, a, 0)); return BOOL_(p->manualScroll()); }
FN(go) { double d = num(c, n, a, 0); if (d >= INT_MIN && d <= INT_MAX) PG(c)->go((int)d); return UNDEF; } FN(pushState) { return NUM(PG(c)->pushState(S(c, n, a, 1), truthy(c, n, a, 2))); } FN(historyLength) { return NUM(PG(c)->historyLength()); }
FN(exec) { Page* p = PG(c); Str k = toLower(S(c, n, a, 0)); if (k == "copy" || k == "cut") { if (!p->gesture()) return BOOL_(false); Str t = p->copy(k == "cut"); if (!t.empty()) p->client->setClipboard(t); return BOOL_(true); } if (k == "inserttext") { p->insertText(S(c, n, a, 1)); return BOOL_(true); } if (k == "selectall") { p->selectAll(); return BOOL_(true); } if (k == "delete") return BOOL_(p->command("deleteBackward")); return BOOL_(false); }
FN(observe) { PG(c)->observing = truthy(c, n, a, 0); return UNDEF; } FN(open) { Page* p = PG(c); Str u = S(c, n, a, 0); bool self = S(c, n, a, 1) == "_self"; uint64_t g = p->gen; soon(^{ if (p->gen == g) { (void)self; p->navigate(u, false); } }); return UNDEF; }
FN(dialog) { return BOOL_(PG(c)->ask(S(c, n, a, 0), S(c, n, a, 1))); } FN(clip) { if (!PG(c)->gesture()) return BOOL_(false); PG(c)->client->setClipboard(S(c, n, a, 1)); return BOOL_(true); }
static std::function<void(Str)> cbStr(Page* p, JSObjectRef f) {
  if (!f) return [](Str) {};
  JSValueProtect(p->js, f);
  auto a = p->alive_;
  uint64_t g = p->gen;
  // Notification callbacks can be released on an AppKit or system queue.
  // Balance protection on the page loop while this document still exists.
  auto keep = std::shared_ptr<void>(nullptr, [=](void*) {
    soon(^{ if (*a && p->gen == g && p->js) JSValueUnprotect(p->js, f); });
  });
  return [=](Str s) {
    (void)keep;
    if (!*a || p->gen != g || !p->js) return;
    JSValueRef v = jsStr(p->js, s);
    JSObjectCallAsFunction(p->js, f, nullptr, 1, &v, nullptr);
    p->runInserted(); p->wake();
  };
}
FN(notify) { Str op = S(c, n, a, 0); JSObjectRef f = nullptr; std::vector<Str> l; for (size_t i = 1; i < n; i++) if (auto g = fnArg(c, n, a, i)) f = g; else l.push_back(S(c, n, a, i)); if (PG(c)->parent) return jsStr(c, "denied"); return jsStr(c, PG(c)->client->notify(op, l, cbStr(PG(c), f))); }
FN(media) { E0 return PG(c)->mediaCall(e, S(c, n, a, 1), n > 2 && !JSValueIsObject(c, a[2]) ? S(c, n, a, 2) : Str(), n > 2 && JSValueIsObject(c, a[2]) ? a[2] : n > 3 ? a[3] : UNDEF); }
FN(mse) {
  Page* p = PG(c); Str op = S(c, n, a, 0);
  if (op == "create") { uint64_t id = p->nextMseId_++; p->mseSources[id] = std::make_shared<MseSource>(id, p); return NUM((double)id); }
  if (op == "bindUrl") { p->mseUrls[S(c, n, a, 2)] = (uint64_t)num(c, n, a, 1); return UNDEF; }
  if (op == "revokeUrl") { p->mseUrls.erase(S(c, n, a, 1)); return UNDEF; }
  if (op == "attach") {
    uint64_t id = (uint64_t)num(c, n, a, 1); Element* e = elem(c, n, a, 2); if (!e) return UNDEF;
    if (id == 0) { if (Media* m = p->media(e, false)) m->attachMse(nullptr); return UNDEF; }
    if (auto it = p->mseSources.find(id); it != p->mseSources.end()) p->media(e, true)->attachMse(it->second);
    return UNDEF;
  }
  uint64_t id = (uint64_t)num(c, n, a, 1);
  auto sit = p->mseSources.find(id);
  if (sit == p->mseSources.end()) return UNDEF;
  auto& src = sit->second;
  if (op == "setDuration") { src->explicitDuration = n > 2 ? JSValueToNumber(c, a[2], nullptr) : NAN; src->tick(); return UNDEF; }
  if (op == "addBuffer") { Str err; if (!src->addBuffer(S(c, n, a, 2), err)) return NUL; return NUM((double)(src->buffers.size() - 1)); }
  if (op == "removeBuffer") { return BOOL_(src->removeBuffer((size_t)num(c, n, a, 2))); }
  if (op == "endOfStream") { src->endOfStream(n > 2 ? S(c, n, a, 2) : Str()); return UNDEF; }
  if (op == "readyState") { return jsStr(c, src->readyState); }
  if (op == "destroy") { src->detach(); p->mseSources.erase(sit); return UNDEF; }
  int idx = (int)num(c, n, a, 2, -1);
  if (op == "buffered") {
    auto r = (idx >= 0 && (size_t)idx < src->buffers.size()) ? src->buffers[(size_t)idx]->buffered() : src->buffered();
    Vals out(c);
    for (auto [s0, e0] : r) { JSValueRef pair[2] = {NUM(s0), NUM(e0)}; out.push_back(JSObjectMakeArray(c, 2, pair, nullptr)); }
    return arr(c, out);
  }
  if (idx < 0 || (size_t)idx >= src->buffers.size()) return UNDEF;
  auto& buf = src->buffers[(size_t)idx];
  if (op == "append") {
    sv data = bytes(c, n, a, 3); Str err;
    bool ok = buf->append((const uint8_t*)data.data(), data.size(), err);
    if (ok) { src->tick(); p->mediaTick(); }
    return BOOL_(ok);
  }
  if (op == "remove") { buf->remove(num(c, n, a, 3), num(c, n, a, 4)); return UNDEF; }
  if (op == "abort") { buf->abort(); return UNDEF; }
  if (op == "setOffset") { buf->timestampOffset = num(c, n, a, 3); return UNDEF; }
  if (op == "setWindow") { buf->appendWindowStart = num(c, n, a, 3); buf->appendWindowEnd = n > 4 ? JSValueToNumber(c, a[4], nullptr) : INFINITY; return UNDEF; }
  return UNDEF;
}
FN(fontLoad) { if (PG(c)->parent) return NUM(-1); return NUM(webFaceState(toLower(S(c, n, a, 0)), (int)num(c, n, a, 1), truthy(c, n, a, 2))); } FN(fontAdd) { Page* p = PG(c); if (p->parent) return UNDEF; WebFace f; f.family = toLower(S(c, n, a, 0)); f.url = p->resolve(S(c, n, a, 1)); f.w0 = (int)num(c, n, a, 2); f.w1 = (int)num(c, n, a, 3); f.italic = truthy(c, n, a, 4); f.ranged = truthy(c, n, a, 5); addWebFace(std::move(f)); return UNDEF; }
FN(canvas) { E0 JSValueRef out = UNDEF; canvasOp(PG(c), e, S(c, n, a, 1), c, n - 2, a + 2, out); return out; }
FN(timer) { return NUM(PG(c)->addTimer(num(c, n, a, 0), truthy(c, n, a, 1))); } FN(clearTimer) { PG(c)->clearTimer((uint32_t)num(c, n, a, 0)); return UNDEF; } FN(task) { if (auto f = fnArg(c, n, a, 0)) PG(c)->task(f); return UNDEF; } FN(wake) { PG(c)->wake(); return UNDEF; }
FN(store) { Storage& s = PG(c)->storage(S(c, n, a, 0) == "local"); Str op = S(c, n, a, 1); if (op == "keys") { Vals v(c); for (auto& k : s.order) v.push_back(jsStr(c, k)); return arr(c, v); } Str k = S(c, n, a, 2); if (op == "get") { auto it = s.kv.find(k); return it == s.kv.end() ? NUL : jsStr(c, it->second); } auto it = s.kv.find(k); size_t had = it == s.kv.end() ? 0 : k.size() + it->second.size(); if (op == "set") { Str v = S(c, n, a, 3); if (had && it->second == v) return BOOL_(true); if (s.size - had + k.size() + v.size() > 6u << 20) return BOOL_(false); s.size += k.size() + v.size() - had; if (it == s.kv.end()) { s.order.push_back(k); s.kv[k] = v; } else it->second = v; } else if (op == "del") { if (it == s.kv.end()) return BOOL_(true); s.size -= had; s.kv.erase(it); std::erase(s.order, k); } else if (op == "clear") { if (s.kv.empty()) return BOOL_(true); s.kv.clear(); s.order.clear(); s.size = 0; } if (&s == &PG(c)->storage(true)) PG(c)->storageDirty(); return BOOL_(true); }

// ---- bytes, crypto
FN(utf8) { Str s = S(c, n, a, 0); return buffer(c, s.data(), s.size()); }
FN(fromUtf8) { sv b = bytes(c, n, a, 0); if (b.size() >= 3 && b.substr(0, 3) == "\xEF\xBB\xBF") b.remove_prefix(3); if (b.empty()) return jsStr(c, ""); NSString* s = [[NSString alloc] initWithBytes:b.data() length:b.size() encoding:NSUTF8StringEncoding]; if (!s) { if (truthy(c, n, a, 1)) return NUL; Str o; size_t i = 0; while (i < b.size()) { unsigned char x = b[i]; size_t l = x < 0x80 ? 1 : x >= 0xF0 && x < 0xF5 ? 4 : x >= 0xE0 && x < 0xF0 ? 3 : x >= 0xC2 && x < 0xE0 ? 2 : 0; bool ok = l && i + l <= b.size(); for (size_t k = 1; ok && k < l; k++) ok = ((unsigned char)b[i + k] & 0xC0) == 0x80; if (ok) { o.append(b.substr(i, l)); i += l; } else { o += "\xEF\xBF\xBD"; i++; } } s = ns(o); } JSStringRef j = JSStringCreateWithCFString((__bridge CFStringRef)s); JSValueRef v = JSValueMakeString(c, j); JSStringRelease(j); return v; }
FN(b64) { sv b = bytes(c, n, a, 0); return jsStr(c, str([[NSData dataWithBytesNoCopy:(void*)b.data() length:b.size() freeWhenDone:NO] base64EncodedStringWithOptions:0])); }
FN(random) { Str s((size_t)num(c, n, a, 0), 0); arc4random_buf(s.data(), s.size()); return buffer(c, s.data(), s.size()); }
struct Hash { CCHmacAlgorithm h; int len; CCPseudoRandomAlgorithm prf; }; static bool hashFor(const Str& s, Hash& h) { if (s == "SHA-1") h = {kCCHmacAlgSHA1, 20, kCCPRFHmacAlgSHA1}; else if (s == "SHA-256") h = {kCCHmacAlgSHA256, 32, kCCPRFHmacAlgSHA256}; else if (s == "SHA-384") h = {kCCHmacAlgSHA384, 48, kCCPRFHmacAlgSHA384}; else if (s == "SHA-512") h = {kCCHmacAlgSHA512, 64, kCCPRFHmacAlgSHA512}; else return false; return true; }
FN(keyWrap) { bool on = truthy(c, n, a, 0); sv k = bytes(c, n, a, 1), d = bytes(c, n, a, 2); if ((k.size() != 16 && k.size() != 24 && k.size() != 32) || d.size() < 16 || d.size() % 8) return NUL; Str o(d.size() + 8, 0); size_t w = o.size(); auto *kp = (const uint8_t*)k.data(), *dp = (const uint8_t*)d.data(); int e = on ? CCSymmetricKeyWrap(kCCWRAPAES, CCrfc3394_iv, CCrfc3394_ivLen, kp, k.size(), dp, d.size(), (uint8_t*)o.data(), &w) : CCSymmetricKeyUnwrap(kCCWRAPAES, CCrfc3394_iv, CCrfc3394_ivLen, kp, k.size(), dp, d.size(), (uint8_t*)o.data(), &w); return e ? NUL : buffer(c, o.data(), w); }
// Packs or unpacks a whole buffer. kind: gzip, deflate or deflate-raw.
FN(zip) { bool on = truthy(c, n, a, 0); Str f = S(c, n, a, 1); sv d = bytes(c, n, a, 2); int bits = f == "gzip" ? 31 : f == "deflate" ? 15 : -15; z_stream z{}; if ((on ? deflateInit2(&z, 6, Z_DEFLATED, bits, 8, Z_DEFAULT_STRATEGY) : inflateInit2(&z, bits)) != Z_OK) return NUL; Str o; std::vector<char> t(65536); z.next_in = (Bytef*)d.data(); z.avail_in = (uInt)d.size(); int e; do { z.next_out = (Bytef*)t.data(); z.avail_out = (uInt)t.size(); e = on ? deflate(&z, Z_FINISH) : inflate(&z, Z_NO_FLUSH); o.append(t.data(), t.size() - z.avail_out); } while (e == Z_OK && o.size() < 512u << 20); on ? deflateEnd(&z) : inflateEnd(&z); return e == Z_STREAM_END ? buffer(c, o.data(), o.size()) : NUL; }
FN(digest) { Hash h; if (!hashFor(S(c, n, a, 0), h)) return NUL; sv b = bytes(c, n, a, 1); unsigned char o[64]; CC_LONG L = (CC_LONG)b.size(); switch (h.len) { case 20: CC_SHA1(b.data(), L, o); break; case 32: CC_SHA256(b.data(), L, o); break; case 48: CC_SHA384(b.data(), L, o); break; default: CC_SHA512(b.data(), L, o); } return buffer(c, o, h.len); }
FN(hmac) { Hash h; if (!hashFor(S(c, n, a, 0), h)) return NUL; sv k = bytes(c, n, a, 1), b = bytes(c, n, a, 2); unsigned char o[64]; CCHmac(h.h, k.data(), k.size(), b.data(), b.size(), o); return buffer(c, o, h.len); }
FN(pbkdf2) { Hash h; if (!hashFor(S(c, n, a, 0), h)) return NUL; sv k = bytes(c, n, a, 1), s = bytes(c, n, a, 2); double want = num(c, n, a, 4); if (!(want > 0 && want <= 1 << 20)) return NUL; Str o((size_t)want, 0); CCKeyDerivationPBKDF(kCCPBKDF2, k.data(), k.size(), (const uint8_t*)s.data(), s.size(), h.prf, (uint32_t)num(c, n, a, 3), (uint8_t*)o.data(), o.size()); return buffer(c, o.data(), o.size()); }
using B16 = std::array<uint8_t, 16>;
static void gmul(uint64_t& zh, uint64_t& zl, const uint64_t T[16][2]) { static const uint64_t R[16] = {0, 0x1c20, 0x3840, 0x2460, 0x7080, 0x6ca0, 0x48c0, 0x54e0, 0xe100, 0xfd20, 0xd940, 0xc560, 0x9180, 0x8da0, 0xa9c0, 0xb5e0}; uint8_t x[16]; for (int i = 0; i < 8; i++) { x[i] = zh >> (56 - 8 * i); x[8 + i] = zl >> (56 - 8 * i); } uint64_t h = 0, l = 0; for (int i = 15; i >= 0; i--) for (int s = 0; s < 2; s++) { int nib = s ? x[i] >> 4 : x[i] & 15; if (i != 15 || s) { int rem = l & 15; l = h << 60 | l >> 4; h = h >> 4 ^ R[rem] << 48; } h ^= T[nib][0]; l ^= T[nib][1]; } zh = h; zl = l; }
static uint64_t be(const uint8_t* p) { uint64_t v = 0; for (int i = 0; i < 8; i++) v = v << 8 | p[i]; return v; }
static B16 ghash(const uint8_t H[16], sv aad, sv ct) { uint64_t T[16][2] = {}; uint64_t h = be(H), l = be(H + 8); T[8][0] = h; T[8][1] = l; for (int i = 4; i; i >>= 1) { uint64_t c = l & 1; l = h << 63 | l >> 1; h = h >> 1 ^ (c ? 0xe100000000000000ull : 0); T[i][0] = h; T[i][1] = l; } for (int i = 2; i < 16; i <<= 1) for (int j = 1; j < i; j++) { T[i + j][0] = T[i][0] ^ T[j][0]; T[i + j][1] = T[i][1] ^ T[j][1]; } uint64_t zh = 0, zl = 0; auto run = [&](sv d) { for (size_t i = 0; i < d.size(); i += 16) { uint8_t b[16] = {}; memcpy(b, d.data() + i, std::min<size_t>(16, d.size() - i)); zh ^= be(b); zl ^= be(b + 8); gmul(zh, zl, T); } }; run(aad); run(ct); zh ^= (uint64_t)aad.size() * 8; zl ^= (uint64_t)ct.size() * 8; gmul(zh, zl, T); B16 o; for (int i = 0; i < 8; i++) { o[i] = zh >> (56 - 8 * i); o[8 + i] = zl >> (56 - 8 * i); } return o; }
static bool ctr(sv key, const uint8_t iv[16], sv in, Str& out) { CCCryptorRef r; if (CCCryptorCreateWithMode(kCCEncrypt, kCCModeCTR, kCCAlgorithmAES, ccNoPadding, iv, key.data(), key.size(), nullptr, 0, 0, kCCModeOptionCTR_BE, &r)) return false; out.resize(in.size()); size_t m = 0; CCCryptorUpdate(r, in.data(), in.size(), out.data(), out.size(), &m); CCCryptorRelease(r); return true; }
extern "C" int facet_aes_gcm_128(bool, const uint8_t*, size_t, const uint8_t*, size_t, const uint8_t*, size_t, const uint8_t*, size_t, uint8_t*);
bool aesGcm(bool encrypt, sv key, sv iv, sv in, sv aad, int tagLen, Str& out) {
  if (tagLen < 4 || tagLen > 16) return false;
  if (tagLen == 16 && iv.size() >= 12) {
    if (!encrypt && in.size() < 16) return false;
    Str o(encrypt ? in.size() + 16 : in.size() - 16, 0);
    if (!facet_aes_gcm_128(encrypt, (const uint8_t*)key.data(), key.size(), (const uint8_t*)iv.data(), iv.size(), in.empty() ? nullptr : (const uint8_t*)in.data(), in.size(), aad.empty() ? nullptr : (const uint8_t*)aad.data(), aad.size(), o.empty() ? nullptr : (uint8_t*)o.data())) return false;
    out = std::move(o);
    return true;
  }
  uint8_t H[16] = {}, z[16] = {}; size_t m = 0; if (CCCrypt(kCCEncrypt, kCCAlgorithmAES, kCCOptionECBMode, key.data(), key.size(), nullptr, z, 16, H, 16, &m)) return false; uint8_t J[16] = {}; if (iv.size() == 12) { memcpy(J, iv.data(), 12); J[15] = 1; } else { B16 g = ghash(H, "", iv); memcpy(J, g.data(), 16); }
  uint8_t K[16]; CCCrypt(kCCEncrypt, kCCAlgorithmAES, kCCOptionECBMode, key.data(), key.size(), nullptr, J, 16, K, 16, &m); uint8_t I[16]; memcpy(I, J, 16); for (int i = 15; i > 11 && !++I[i]; i--) {} sv ct = in; if (!encrypt) { if ((int)in.size() < tagLen) return false; ct = in.substr(0, in.size() - tagLen); }
  Str o; if (encrypt) { if (!ctr(key, I, in, o)) return false; B16 t = ghash(H, aad, o); for (int i = 0; i < tagLen; i++) o += (char)(t[i] ^ K[i]); } else { B16 t = ghash(H, aad, ct); uint8_t d = 0; for (int i = 0; i < tagLen; i++) d |= (uint8_t)in[ct.size() + i] ^ t[i] ^ K[i]; if (d) return false; if (!ctr(key, I, ct, o)) return false; } out = std::move(o); return true;
}
FN(aes) { Str m = S(c, n, a, 0); bool en = truthy(c, n, a, 1); sv k = bytes(c, n, a, 2), iv = bytes(c, n, a, 3), d = bytes(c, n, a, 4), ad = bytes(c, n, a, 5); Str o; if (k.size() != 16 && k.size() != 24 && k.size() != 32) return NUL; if (m == "AES-GCM") { int tl = (int)num(c, n, a, 6, 128); if (tl != 32 && tl != 64 && (tl < 96 || tl > 128 || tl % 8)) return NUL; if (!aesGcm(en, k, iv, d, ad, tl / 8, o)) return NUL; } else if (m == "AES-CTR") { if (iv.size() != 16 || !ctr(k, (const uint8_t*)iv.data(), d, o)) return NUL; } else if (m == "AES-CBC") { if (iv.size() != 16) return NUL; o.resize(d.size() + 16); size_t w = 0; if (CCCrypt(en ? kCCEncrypt : kCCDecrypt, kCCAlgorithmAES, kCCOptionPKCS7Padding, k.data(), k.size(), iv.data(), d.data(), d.size(), o.data(), o.size(), &w)) return NUL; o.resize(w); } else return NUL; return buffer(c, o.data(), o.size()); }

// ---- network
FN(blobUrl) { Page* p = PG(c); sv b = bytes(c, n, a, 0); Str u = "blob:" + originOf(p->url()) + "/" + str(NSUUID.UUID.UUIDString.lowercaseString); p->setBlob(u, [NSData dataWithBytes:b.data() length:b.size()], S(c, n, a, 1)); return jsStr(c, u); } FN(revoke) { Str u = S(c, n, a, 0); PG(c)->eraseBlob(u); PG(c)->images.orphan(u); return UNDEF; }
static bool isSimpleMethod(const Str& m) { return m == "GET" || m == "HEAD" || m == "POST"; }
static bool hasUnsafeHeaderByte(sv v, bool accept) {
  if (v.size() > 128) return true;
  for (unsigned char c : v) {
    if ((c < 0x20 && c != '\t') || c == 0x7f) return true;
    if (accept && sv("\"():<>?@[\\]{}").find((char)c) != sv::npos) return true;
  }
  return false;
}
static bool isSimpleHeader(const Str& k, sv v) {
  if (k == "accept" || k == "accept-language") return !hasUnsafeHeaderByte(v, true);
  if (k == "content-language") {
    if (v.size() > 128) return false;
    for (unsigned char c : v) if (!(isalnum(c) || sv(" *,-.;=").find((char)c) != sv::npos)) return false;
    return true;
  }
  if (k == "content-type") {
    if (hasUnsafeHeaderByte(v, false)) return false;
    Str ess = toLower(trim(v.substr(0, v.find(';'))));
    return ess == "application/x-www-form-urlencoded" || ess == "multipart/form-data" || ess == "text/plain";
  }
  return false;
}
static std::set<Str> headerTokens(sv v, bool upper) {
  std::set<Str> out;
  for (sv part : splitTop(v, ',')) {
    sv t = trim(part);
    if (t.empty()) continue;
    Str s(t);
    for (char& ch : s) ch = (char)(upper ? toupper((unsigned char)ch) : tolower((unsigned char)ch));
    out.insert(std::move(s));
  }
  return out;
}
FN(fetch) {
  Page* p = PG(c); Request r; r.url = S(c, n, a, 0); if (size_t h = r.url.find('#'); h != Str::npos) r.url.resize(h); r.method = S(c, n, a, 1); for (char& ch : r.method) ch = (char)toupper((unsigned char)ch); r.credentials = S(c, n, a, 4); r.mode = S(c, n, a, 5); r.referrer = p->url(); r.origin = originOf(p->url());
  if (n > 2 && JSValueIsObject(c, a[2])) for (unsigned i = 0;; i++) { JSValueRef q = JSObjectGetPropertyAtIndex(c, (JSObjectRef)a[2], i, nullptr); if (!JSValueIsObject(c, q)) break; Str k = toLower(toStr(c, JSObjectGetPropertyAtIndex(c, (JSObjectRef)q, 0, nullptr))); static const std::unordered_set<Str> bad = {"cookie", "host", "origin", "referer", "user-agent", "content-length", "connection"}; if (!bad.count(k) && !sv(k).starts_with("sec-")) r.headers.push_back({k, toStr(c, JSObjectGetPropertyAtIndex(c, (JSObjectRef)q, 1, nullptr))}); }
  if (n > 3 && JSValueIsObject(c, a[3])) { sv b = bytes(c, n, a, 3); r.body = [NSData dataWithBytes:b.data() length:b.size()]; }
  JSObjectRef f[3] = {fnArg(c, n, a, 6), fnArg(c, n, a, 7), fnArg(c, n, a, 8)}; for (auto x : f) JSValueProtect(c, x); uint64_t g = p->gen, id = p->nextFetch++; p->fetchFns_[id] = {f[0], f[1], f[2]}; JSObjectRef f0 = f[0], f1 = f[1], f2 = f[2]; auto live = [p, g] { return p->gen == g && p->js; };
  auto call = [p](JSObjectRef fn, std::initializer_list<JSValueRef> v) { JSValueRef ex = nullptr; JSObjectCallAsFunction(p->js, fn, nullptr, v.size(), v.begin(), &ex); if (ex) p->log("error", "fetch callback: " + toStr(p->js, ex)); p->runInserted(); p->wake(); };
  auto fin = [=](const Str& e) { if (!live() || !p->fetches_.count(id)) return; p->fetches_.erase(id); call(f2, {jsStr(p->js, e)}); p->fetchFns_.erase(id); if (live()) for (auto x : {f0, f1, f2}) JSValueUnprotect(p->js, x); };
  auto resp = [=](int st, const Str& u, const std::vector<std::pair<Str, Str>>& hs) { Vals v(p->js); for (auto& [k, x] : hs) { if (k == "set-cookie") continue; JSValueRef q[2] = {jsStr(p->js, k), jsStr(p->js, x)}; v.push_back(JSObjectMakeArray(p->js, 2, q, nullptr)); } call(f0, {JSValueMakeNumber(p->js, st), jsStr(p->js, u), JSObjectMakeArray(p->js, v.size(), v.data(), nullptr)}); };
  p->fetches_[id] = 0; Str url = r.url; NSData* local = nil; Str mime; if (sv(url).starts_with("blob:")) { if (auto q = p->blob(url)) { local = q->first; mime = q->second; } } else if (sv(url).starts_with("data:")) parseDataUrl(url, mime, local);
  if (local || sv(url).starts_with("blob:")) { p->post(^{ if (!live() || !p->fetches_.count(id)) return; if (!local) { fin("Not found"); return; } resp(200, url, {{"content-type", mime}, {"content-length", std::to_string(local.length)}}); if (live()) call(f1, {buffer(p->js, local.bytes, local.length)}); fin(""); }); return NUM((double)id); }
  bool cross = originOf(url) != r.origin, cors = r.mode == "cors", same = r.mode == "same-origin", cred = r.credentials == "include"; Str org = r.origin;
  if (cross && same) { p->post(^{ fin("Blocked: another origin"); }); return NUM((double)id); }
  auto sendActual = [=] {
    if (!live() || !p->fetches_.count(id)) return;
    auto dark = std::make_shared<bool>(false);  // a reply from elsewhere that this page may not look at
    p->fetches_[id] = p->net->start(r, {[=](const Response& x) { if (!live() || !p->fetches_.count(id)) return; bool away = cross || (!x.url.empty() && originOf(x.url) != org); if (away && !cors && !same) { *dark = true; resp(0, "", {}); return; } if (away) { Str o = x.header("access-control-allow-origin"); if (same || !(o == org || (o == "*" && !cred)) || (cred && x.header("access-control-allow-credentials") != "true")) { p->log("error", "Blocked by CORS: " + url.substr(0, 120)); uint64_t t = p->fetches_[id]; fin("Blocked by CORS policy"); p->net->cancel(t); return; } } resp(x.status, x.url, x.headers); }, [=](NSData* d) { if (*dark || !live() || !p->fetches_.count(id)) return; [d enumerateByteRangesUsingBlock:^(const void* b, NSRange rg, BOOL*) { if (live() && p->fetches_.count(id)) call(f1, {buffer(p->js, b, rg.length)}); }]; }, fin});
  };
  std::set<Str> needSet;
  if (cross && cors) for (auto& [k, v] : r.headers) if (!isSimpleHeader(k, v)) needSet.insert(k);
  std::vector<Str> needHeaders(needSet.begin(), needSet.end());
  bool needPreflight = cross && cors && (!isSimpleMethod(r.method) || !needHeaders.empty());
  if (!needPreflight) { sendActual(); return NUM((double)id); }
  Str ckey = org + "|" + (cred ? "1|" : "0|") + url;
  if (auto it = p->preflights.find(ckey); it != p->preflights.end() && nowMs() < it->second.expires) {
    const auto& e = it->second;
    bool mOk = isSimpleMethod(r.method) || e.methods.count(r.method) || (!cred && e.starMethods);
    bool hOk = true;
    for (auto& h : needHeaders) if (!(e.headers.count(h) || (!cred && h != "authorization" && e.starHeaders))) { hOk = false; break; }
    if (mOk && hOk) { sendActual(); return NUM((double)id); }
  }
  Request pre; pre.url = url; pre.method = "OPTIONS"; pre.dest = "empty"; pre.mode = "cors"; pre.credentials = "omit"; pre.referrer = p->url(); pre.origin = org;
  pre.headers.push_back({"Access-Control-Request-Method", r.method});
  if (!needHeaders.empty()) { Str j; for (auto& h : needHeaders) j += (j.empty() ? "" : ",") + h; pre.headers.push_back({"Access-Control-Request-Headers", j}); }
  auto preResp = std::make_shared<Response>();
  p->fetches_[id] = p->net->start(pre, {
    [preResp](const Response& x) { *preResp = x; },
    [](NSData*) {},
    [=](const Str& err) {
      if (!live() || !p->fetches_.count(id)) return;
      bool ok = err.empty() && preResp->ok();
      if (ok) {
        Str acao = preResp->header("access-control-allow-origin");
        ok = (acao == org || (acao == "*" && !cred)) && (!cred || preResp->header("access-control-allow-credentials") == "true");
      }
      std::set<Str> acam, acah;
      bool starM = false, starH = false;
      if (ok) {
        acam = headerTokens(preResp->header("access-control-allow-methods"), true);
        acah = headerTokens(preResp->header("access-control-allow-headers"), false);
        starM = acam.count("*") > 0; starH = acah.count("*") > 0;
        ok = isSimpleMethod(r.method) || acam.count(r.method) || (!cred && starM);
        if (ok) for (auto& h : needHeaders) if (!(acah.count(h) || (!cred && h != "authorization" && starH))) { ok = false; break; }
      }
      if (!ok) { p->log("error", "Blocked by CORS preflight: " + url.substr(0, 120)); fin("Blocked by CORS policy"); return; }
      double maxAge = 5;
      Str ma = preResp->header("access-control-max-age");
      if (!ma.empty()) {
        sv t = trim(ma); bool digits = !t.empty(); for (unsigned char ch : t) if (!isdigit(ch)) { digits = false; break; }
        maxAge = digits ? std::min(600.0, strtod(Str(t).c_str(), nullptr)) : 0;
      }
      if (maxAge > 0) p->preflights[ckey] = {nowMs() + maxAge * 1000.0, std::move(acam), std::move(acah), starM, starH};
      sendActual();
    },
    [=](const Str&) { p->post(^{ fin("Blocked by CORS policy"); }); return false; }
  });
  return NUM((double)id);
}
FN(abort) { Page* p = PG(c); auto it = p->fetches_.find((uint64_t)num(c, n, a, 0)); if (it != p->fetches_.end()) { uint64_t t = it->second, id = it->first; p->fetches_.erase(it); p->net->cancel(t); if (auto k = p->fetchFns_.find(id); k != p->fetchFns_.end()) { for (auto x : k->second) JSValueUnprotect(c, x); p->fetchFns_.erase(k); } } return UNDEF; }
FN(wsOpen) { Page* p = PG(c); std::vector<Str> ps; if (JSValueIsObject(c, a[1])) for (unsigned i = 0;; i++) { JSValueRef v = JSObjectGetPropertyAtIndex(c, (JSObjectRef)a[1], i, nullptr); if (!JSValueIsString(c, v)) break; ps.push_back(toStr(c, v)); } JSObjectRef f[3] = {fnArg(c, n, a, 2), fnArg(c, n, a, 3), fnArg(c, n, a, 4)}; for (auto x : f) JSValueProtect(c, x); JSObjectRef o = f[0], m = f[1], k = f[2]; uint64_t g = p->gen; auto call = [p, g](JSObjectRef fn, const std::function<Vals()>& mk) { if (p->gen != g || !p->js) return; auto v = mk(); JSValueRef ex = nullptr; JSObjectCallAsFunction(p->js, fn, nullptr, v.size(), v.data(), &ex); if (ex) p->log("error", "socket: " + toStr(p->js, ex)); p->runInserted(); p->wake(); };
  auto own = std::make_shared<uint64_t>(0); uint64_t id = *own = p->net->openSocket(S(c, n, a, 0), ps, originOf(p->url()), {[=](Str pr) { call(o, [&] { return Vals(p->js, {jsStr(p->js, pr)}); }); }, [=](NSData* d, bool t) { call(m, [&] { return Vals(p->js, {t ? jsStr(p->js, sv((const char*)d.bytes, d.length)) : buffer(p->js, d.bytes, d.length), JSValueMakeBoolean(p->js, t)}); }); }, [=](int code, Str r, bool cl) { if (p->gen != g || !p->js) return; p->sockets_.erase(*own); call(k, [&] { return Vals(p->js, {JSValueMakeNumber(p->js, code), jsStr(p->js, r), JSValueMakeBoolean(p->js, cl)}); }); if (p->gen == g && p->js) for (auto x : {o, m, k}) JSValueUnprotect(p->js, x); }}); if (id) p->sockets_.insert(id); return NUM((double)id); }
FN(wsSend) { Page* p = PG(c); if (truthy(c, n, a, 2)) { Str s = S(c, n, a, 1); p->net->sendSocket((uint64_t)num(c, n, a, 0), [NSData dataWithBytes:s.data() length:s.size()], true); } else { sv b = bytes(c, n, a, 1); p->net->sendSocket((uint64_t)num(c, n, a, 0), [NSData dataWithBytes:b.data() length:b.size()], false); } return UNDEF; } FN(wsClose) { PG(c)->net->closeSocket((uint64_t)num(c, n, a, 0), (int)num(c, n, a, 1), S(c, n, a, 2)); return UNDEF; }

template <class F> static void props(JSContextRef c, JSObjectRef o, F f) { JSPropertyNameArrayRef l = JSObjectCopyPropertyNames(c, o); for (size_t i = 0; i < JSPropertyNameArrayGetCount(l); i++) { JSStringRef k = JSPropertyNameArrayGetNameAtIndex(l, i); char b[128]; JSStringGetUTF8CString(k, b, 128); JSValueRef v = JSObjectGetProperty(c, o, k, nullptr); if (JSValueIsObject(c, v)) f(Str(b), (JSObjectRef)v); } JSPropertyNameArrayRelease(l); }
// Object.prototype.toString reports the class name, so each interface gets a class of its own below gNodeClass.
static JSClassRef kindOf(JSContextRef c, JSObjectRef proto) {
  auto get = [&](JSObjectRef o, const char* k) { JSStringRef s = JSStringCreateWithUTF8CString(k); JSValueRef v = JSObjectGetProperty(c, o, s, nullptr); JSStringRelease(s); return v; };
  JSValueRef ctor = get(proto, "constructor"); if (!ctor || !JSValueIsObject(c, ctor)) return gNodeClass; Str n = toStr(c, get((JSObjectRef)ctor, "name")); if (n.ends_with("Base")) n.resize(n.size() - 4);
  std::lock_guard lk(gClassMx);
  auto& k = gKind[n]; if (!k) { JSClassDefinition d = kJSClassDefinitionEmpty; d.className = n.c_str(); d.parentClass = gNodeClass; d.attributes = kJSClassAttributeNoAutomaticPrototype; k = JSClassCreate(&d); } return k;
}
FN(protos) { Page* p = PG(c); props(c, (JSObjectRef)a[0], [&](Str k, JSObjectRef v) { JSValueProtect(c, v); p->protos[k] = v; p->kinds[k] = kindOf(c, v); }); props(c, (JSObjectRef)a[1], [&](Str k, JSObjectRef v) { JSValueProtect(c, v); p->tagProtos[intern(k)] = v; p->tagKinds[intern(k)] = kindOf(c, v); }); return UNDEF; }
FN(hooks) { Page* p = PG(c); props(c, (JSObjectRef)a[0], [&](Str k, JSObjectRef v) { JSValueProtect(c, v); p->hooks[k] = v; }); return UNDEF; }

// ---- canvas
void Canvas::reset(int W_, int H_) { w = std::clamp(W_, 0, 8192); h = std::clamp(H_, 0, 8192); originClean = true; if (ctx) CGContextRelease(ctx); if (snap) CGImageRelease(snap); if (path) CGPathRelease(path); snap = nullptr; path = CGPathCreateMutable(); static CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB); ctx = w && h ? CGBitmapContextCreate(nullptr, w, h, 8, 0, cs, (uint32_t)kCGImageAlphaPremultipliedFirst | (uint32_t)kCGBitmapByteOrder32Little) : nullptr; if (ctx) { CGContextTranslateCTM(ctx, 0, h); CGContextScaleCTM(ctx, 1, -1); } }
Canvas::~Canvas() { if (ctx) CGContextRelease(ctx); if (snap) CGImageRelease(snap); if (path) CGPathRelease(path); if (held) CGPathRelease(held); if (ct) CFRelease(ct); for (auto g : grad) if (g) CGGradientRelease(g); }
Canvas* canvasOp(Page* p, Element* e, const Str& op, JSContextRef c, size_t n, Args a, JSValueRef& out) {
  Canvas* k = p->canvas(e, true); auto N = [&](size_t i) { return num(c, n, a, i); }; if (op == "reset") { k->reset(N(0), N(1)); if (e->connected) p->doc->needsLayout = true; return k; } CGContextRef x = k->ctx; if (!x) return k; bool drew = false;
  auto rgba = [&](Color q, bool st) { double r = q.r() / 255., g = q.g() / 255., b = q.b() / 255., al = q.a() / 255.; st ? CGContextSetRGBStrokeColor(x, r, g, b, al) : CGContextSetRGBFillColor(x, r, g, b, al); };
  auto line = [&](const Str& t) { NSDictionary* at = @{(id)kCTFontAttributeName: (__bridge id)k->ct, (id)kCTForegroundColorFromContextAttributeName: @YES}; return CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)[[NSAttributedString alloc] initWithString:ns(t) attributes:at]); };
  auto addPath = [&](CGPathRef pt) { CGAffineTransform m = CGContextGetCTM(x); (void)m; CGContextAddPath(x, pt); };
  if (op == "state") { parseColor(S(c, n, a, 0), k->fill); parseColor(S(c, n, a, 1), k->stroke); CGContextSetLineWidth(x, N(2)); CGContextSetAlpha(x, N(3)); Str f = S(c, n, a, 4); if (!k->ct || f != k->fontSpec) {
      Style st; st.fontSize = 10; st.fontWeight = 400; Str fam = "sans-serif"; size_t at = 0;
      for (sv w : splitSpace(f)) { float v; size_t u = parseNumber(w, v); at = w.data() - f.data() + w.size(); if (u && (w.substr(u).starts_with("px") || w.substr(u).starts_with("pt"))) { st.fontSize = v * (w[u + 1] == 't' ? 4 / 3.f : 1); if (at < f.size()) fam = Str(trim(sv(f).substr(at))); break; } if (w == "bold") st.fontWeight = 700; else if (w == "italic" || w == "oblique") st.italic = true; else if (u == w.size() && v >= 1 && v <= 1000) st.fontWeight = (int)v; }
      st.family = intern(fam); if (k->ct) CFRelease(k->ct); k->font = st.fontSize; k->ct = (CTFontRef)CFRetain(fontFor(st)->ct); k->fontSpec = f; }
    // Gradients arrive as "x0 y0 r0 x1 y1 r1|offset color|..."; r0 < 0 marks a linear one.
    for (int g = 0; g < 2; g++) { Str q = S(c, n, a, 10 + g); if (q == k->gspec[g]) continue; k->gspec[g] = q; if (k->grad[g]) { CGGradientRelease(k->grad[g]); k->grad[g] = nullptr; } if (q.empty()) continue;
      auto ps = splitTop(q, '|'); std::vector<CGFloat> comp, loc; for (size_t i = 0; i < ps.size(); i++) { if (!i) { int m = 0; for (sv w : splitSpace(ps[0])) if (m < 6) k->gp[g][m++] = toFloat(w); continue; } size_t sp = ps[i].find(' '); Color q2{0xff}; parseColor(ps[i].substr(sp + 1), q2); loc.push_back(std::clamp(toFloat(ps[i].substr(0, sp)), 0.f, 1.f)); for (double v : {q2.r() / 255., q2.g() / 255., q2.b() / 255., q2.a() / 255.}) comp.push_back(v); }
      static CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB); if (!loc.empty()) k->grad[g] = CGGradientCreateWithColorComponents(cs, comp.data(), loc.data(), loc.size()); }
    static const std::unordered_map<Str, CGBlendMode> B = {{"source-over", kCGBlendModeNormal}, {"destination-over", kCGBlendModeDestinationOver}, {"source-in", kCGBlendModeSourceIn}, {"destination-in", kCGBlendModeDestinationIn}, {"destination-out", kCGBlendModeDestinationOut}, {"source-atop", kCGBlendModeSourceAtop}, {"multiply", kCGBlendModeMultiply}, {"screen", kCGBlendModeScreen}, {"copy", kCGBlendModeCopy}, {"lighter", kCGBlendModePlusLighter}, {"overlay", kCGBlendModeOverlay}}; auto it = B.find(S(c, n, a, 5)); CGContextSetBlendMode(x, it == B.end() ? kCGBlendModeNormal : it->second); Str cap = S(c, n, a, 6), jn = S(c, n, a, 7); CGContextSetLineCap(x, cap == "round" ? kCGLineCapRound : cap == "square" ? kCGLineCapSquare : kCGLineCapButt); CGContextSetLineJoin(x, jn == "round" ? kCGLineJoinRound : jn == "bevel" ? kCGLineJoinBevel : kCGLineJoinMiter); k->align = S(c, n, a, 8); k->base = S(c, n, a, 9); rgba(k->fill, false); rgba(k->stroke, true); return k; }
  // Paints the current clip with the fill gradient.
  auto gradFill = [&] { auto* g = k->gp[0]; auto o = kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation; if (g[2] < 0) CGContextDrawLinearGradient(x, k->grad[0], {g[0], g[1]}, {g[3], g[4]}, o); else CGContextDrawRadialGradient(x, k->grad[0], {g[0], g[1]}, g[2], {g[3], g[4]}, g[5], o); };
  if (op == "pathBegin") { if (k->held) CGPathRelease(k->held); k->held = k->path; k->path = CGPathCreateMutable(); return k; }
  if (op == "pathEnd") { if (k->held) { CGPathRelease(k->path); k->path = k->held; k->held = nullptr; } return k; }
  if (op == "svg") { if (CGPathRef q = svgPath(S(c, n, a, 0))) { CGAffineTransform m = n >= 7 ? CGAffineTransformMake(N(1), N(2), N(3), N(4), N(5), N(6)) : CGAffineTransformIdentity; CGPathAddPath(k->path, &m, q); } return k; }
  if (op == "dash") { std::vector<CGFloat> d; for (size_t i = 1; i < n; i++) d.push_back(N(i)); CGContextSetLineDash(x, N(0), d.data(), d.size()); return k; }
  if (op == "save") CGContextSaveGState(x); else if (op == "restore") CGContextRestoreGState(x); else if (op == "translate") CGContextTranslateCTM(x, N(0), N(1)); else if (op == "scale") CGContextScaleCTM(x, N(0), N(1)); else if (op == "rotate") CGContextRotateCTM(x, N(0)); else if (op == "transform") CGContextConcatCTM(x, CGAffineTransformMake(N(0), N(1), N(2), N(3), N(4), N(5)));
  else if (op == "setTransform" || op == "resetTransform") { CGContextConcatCTM(x, CGAffineTransformInvert(CGContextGetCTM(x))); CGContextTranslateCTM(x, 0, k->h); CGContextScaleCTM(x, 1, -1); if (op[0] == 's' && n >= 6) CGContextConcatCTM(x, CGAffineTransformMake(N(0), N(1), N(2), N(3), N(4), N(5))); }
  else if (op == "beginPath") { CGPathRelease(k->path); k->path = CGPathCreateMutable(); } else if (op == "closePath") { if (!CGPathIsEmpty(k->path)) CGPathCloseSubpath(k->path); } else if (op == "moveTo") CGPathMoveToPoint(k->path, nullptr, N(0), N(1)); else if (op == "lineTo") { CGPathIsEmpty(k->path) ? CGPathMoveToPoint(k->path, nullptr, N(0), N(1)) : CGPathAddLineToPoint(k->path, nullptr, N(0), N(1)); } else if (op == "bezierCurveTo" && !CGPathIsEmpty(k->path)) CGPathAddCurveToPoint(k->path, nullptr, N(0), N(1), N(2), N(3), N(4), N(5)); else if (op == "quadraticCurveTo" && !CGPathIsEmpty(k->path)) CGPathAddQuadCurveToPoint(k->path, nullptr, N(0), N(1), N(2), N(3));
  else if (op == "arc") CGPathAddArc(k->path, nullptr, N(0), N(1), N(2), N(3), N(4), N(5) != 0); else if (op == "arcTo" && !CGPathIsEmpty(k->path)) CGPathAddArcToPoint(k->path, nullptr, N(0), N(1), N(2), N(3), N(4)); else if (op == "rect") CGPathAddRect(k->path, nullptr, CGRectMake(N(0), N(1), N(2), N(3))); else if (op == "roundRect") { float r = N(4), w = N(2), h = N(3); r = std::min({r, w / 2, h / 2}); CGPathAddRoundedRect(k->path, nullptr, CGRectMake(N(0), N(1), w, h), std::max(0.f, r), std::max(0.f, r)); } else if (op == "ellipse") CGPathAddEllipseInRect(k->path, nullptr, CGRectMake(N(0) - N(2), N(1) - N(3), N(2) * 2, N(3) * 2));
  else if (op == "fill") { bool eo = S(c, n, a, 0) == "evenodd"; if (k->grad[0]) { if (!CGPathIsEmpty(k->path)) { CGContextSaveGState(x); addPath(k->path); eo ? CGContextEOClip(x) : CGContextClip(x); gradFill(); CGContextRestoreGState(x); } } else { addPath(k->path); eo ? CGContextEOFillPath(x) : CGContextFillPath(x); } drew = true; } else if (op == "stroke") { addPath(k->path); CGContextStrokePath(x); drew = true; } else if (op == "clip") { addPath(k->path); if (CGPathIsEmpty(k->path)) CGContextClipToRect(x, CGRectZero); else S(c, n, a, 0) == "evenodd" ? CGContextEOClip(x) : CGContextClip(x); }
  else if (op == "fillRect") { CGRect q = CGRectMake(N(0), N(1), N(2), N(3)); if (k->grad[0]) { CGContextSaveGState(x); CGContextClipToRect(x, q); gradFill(); CGContextRestoreGState(x); } else CGContextFillRect(x, q); drew = true; } else if (op == "strokeRect") { CGContextStrokeRect(x, CGRectMake(N(0), N(1), N(2), N(3))); drew = true; } else if (op == "clearRect") { CGContextClearRect(x, CGRectMake(N(0), N(1), N(2), N(3))); drew = true; }
  else if ((op == "fillText" || op == "strokeText" || op == "measure") && k->ct) { CTLineRef l = line(S(c, n, a, 0)); double w = CTLineGetTypographicBounds(l, nullptr, nullptr, nullptr); if (op == "measure") out = NUM(w); else { double px = N(1), py = N(2); if (k->align == "center") px -= w / 2; else if (k->align == "right" || k->align == "end") px -= w; if (k->base == "top" || k->base == "hanging") py += CTFontGetAscent(k->ct); else if (k->base == "middle") py += (CTFontGetAscent(k->ct) - CTFontGetDescent(k->ct)) / 2; else if (k->base == "bottom") py -= CTFontGetDescent(k->ct); CGContextSaveGState(x); CGContextTranslateCTM(x, px, py); CGContextScaleCTM(x, 1, -1); CGContextSetTextPosition(x, 0, 0); CTLineDraw(l, x); CGContextRestoreGState(x); drew = true; } CFRelease(l); }
  else if (op == "image") { Element* s = elem(c, n, a, 0); CGImageRef im = nullptr; double iw = 0, ih = 0; bool srcTaints = false; if (s && s->tag == T::img) { auto q = p->cachedImage(s); if (q && q->state == Image::Ready) { if (!q->originClean) srcTaints = true; iw = q->w; ih = q->h; bool sy = p->images.sync; p->images.sync = true; im = p->images.bitmap(*q, std::max(q->w, q->h)); p->images.sync = sy; } } else if (s) { if (s->tag == T::canvas) { if (Canvas* sc = p->canvas(s, false); sc && !sc->originClean) srcTaints = true; } else if (s->tag == T::video) { Str vu; if (auto* a = s->attr(T::src); a && !a->empty()) vu = p->resolve(*a); else for (Element* ch = s->firstElementChild(); ch; ch = ch->nextElement()) if (ch->tag == T::source && ch->hasAttr(T::src)) { vu = p->resolve(ch->attrOr(T::src)); break; } if (!vu.empty() && !sv(vu).starts_with("data:") && !sv(vu).starts_with("blob:") && originOf(vu) != originOf(p->url())) srcTaints = true; } bool f; im = p->elementImage(s, f); if (im) { iw = CGImageGetWidth(im); ih = CGImageGetHeight(im); } } if (im) { if (srcTaints) k->originClean = false; double sx = 0, sy = 0, sw = iw, sh = ih, dx, dy, dw = iw, dh = ih; if (n >= 9) { sx = N(1); sy = N(2); sw = N(3); sh = N(4); dx = N(5); dy = N(6); dw = N(7); dh = N(8); } else { dx = N(1); dy = N(2); if (n >= 5) { dw = N(3); dh = N(4); } } double fx = CGImageGetWidth(im) / iw, fy = CGImageGetHeight(im) / ih; CGImageRef sub = CGImageCreateWithImageInRect(im, CGRectMake(sx * fx, sy * fy, sw * fx, sh * fy)); if (sub) { CGContextSaveGState(x); CGContextTranslateCTM(x, dx, dy + dh); CGContextScaleCTM(x, 1, -1); CGContextDrawImage(x, CGRectMake(0, 0, dw, dh), sub); CGContextRestoreGState(x); CGImageRelease(sub); drew = true; } } }
  else if (op == "get") { if (!k->originClean) { out = NUL; return k; } int X = N(0), Y = N(1), W2 = std::clamp((int)N(2), 0, 8192), H2 = std::clamp((int)N(3), 0, 8192); Str o((size_t)W2 * H2 * 4, 0); auto* s = (uint8_t*)CGBitmapContextGetData(x); size_t bpr = CGBitmapContextGetBytesPerRow(x); for (int y = 0; y < H2; y++) for (int i = 0; i < W2; i++) { int sx = X + i, sy = Y + y; if (sx < 0 || sy < 0 || sx >= k->w || sy >= k->h) continue; uint8_t* q = s + sy * bpr + sx * 4; int A = q[3]; auto u = [&](int v) { return (char)(A ? std::min(255, v * 255 / A) : 0); }; size_t d = ((size_t)y * W2 + i) * 4; o[d] = u(q[2]); o[d + 1] = u(q[1]); o[d + 2] = u(q[0]); o[d + 3] = (char)A; } out = buffer(c, o.data(), o.size()); }
  else if (op == "put") { sv b = bytes(c, n, a, 0); int W2 = N(1), H2 = N(2), X = N(3), Y = N(4); auto* s = (uint8_t*)CGBitmapContextGetData(x); size_t bpr = CGBitmapContextGetBytesPerRow(x); if (b.size() >= (size_t)W2 * H2 * 4) for (int y = 0; y < H2; y++) for (int i = 0; i < W2; i++) { int dx = X + i, dy = Y + y; if (dx < 0 || dy < 0 || dx >= k->w || dy >= k->h) continue; auto* q = (const uint8_t*)b.data() + ((size_t)y * W2 + i) * 4; uint8_t* d = s + dy * bpr + dx * 4; int A = q[3]; d[0] = q[2] * A / 255; d[1] = q[1] * A / 255; d[2] = q[0] * A / 255; d[3] = A; } drew = true; }
  else if (op == "encode") { if (!k->originClean) { out = NUL; return k; } CGImageRef im = CGBitmapContextCreateImage(x); NSBitmapImageRep* r = [[NSBitmapImageRep alloc] initWithCGImage:im]; CGImageRelease(im); bool jpg = S(c, n, a, 0) == "image/jpeg"; NSData* d = [r representationUsingType:jpg ? NSBitmapImageFileTypeJPEG : NSBitmapImageFileTypePNG properties:jpg ? @{NSImageCompressionFactor: @(num(c, n, a, 1, .92))} : @{}]; out = jsStr(c, str([d base64EncodedStringWithOptions:0])); }
  if (drew) { if (k->snap) { CGImageRelease(k->snap); k->snap = nullptr; } if (e->connected) p->markPaint(e); } return k;
}

void installBindings(Page* p) {
  JSGlobalContextRef c = p->js;
  if (tLc == c) { tLc = nullptr; tLp = nullptr; }
  { std::lock_guard lk(gPagesMx); for (auto it = gPages.begin(); it != gPages.end();) if (it->second == p && it->first != c) it = gPages.erase(it); else ++it; gPages[c] = p; }
  { std::lock_guard lk(gClassMx); if (!gNodeClass) { JSClassDefinition d = kJSClassDefinitionEmpty; d.className = "Node"; d.attributes = kJSClassAttributeNoAutomaticPrototype; d.finalize = [](JSObjectRef o) { if (auto* r = (WrapRec*)JSObjectGetPrivate(o)) { std::lock_guard k(gDeadMx); gDead.push_back(r); } }; gNodeClass = JSClassCreate(&d); } }
  JSObjectRef N = JSObjectMake(c, nullptr, nullptr); auto put = [&](const char* k, JSValueRef v) { JSStringRef s = JSStringCreateWithUTF8CString(k); JSObjectSetProperty(c, N, s, v, 0, nullptr); JSStringRelease(s); };
#define R(x) { JSStringRef s = JSStringCreateWithUTF8CString(#x); JSObjectSetProperty(c, N, s, JSObjectMakeFunctionWithCallback(c, s, f_##x), 0, nullptr); JSStringRelease(s); }
  R(type) R(name) R(local) R(svg) R(parent) R(first) R(last) R(next) R(prev) R(kids) R(firstEl) R(nextEl) R(prevEl) R(connected) R(text) R(setText) R(insert) R(remove) R(contains) R(clone) R(compare) R(query) R(byTag) R(matches) R(closest) R(attr) R(setAttr) R(delAttr) R(attrNames) R(html) R(setHtml) R(content) R(create) R(createText) R(createComment) R(createFragment) R(byId) R(document) R(root) R(body) R(head)
  R(styleGet) R(stylePrio) R(styleSet) R(styleNames) R(knownProp) R(computed) R(rect) R(rects) R(offsetParent) R(metrics) R(clientBox) R(contentBox) R(intersect) R(scroll) R(winScroll) R(intoView) R(win) R(media_) R(supports) R(fromPoint) R(caretFrom) R(innerText) R(rangeRects) R(rangeText) R(look) R(caretRect) R(setSelection) R(moveCaret)
  R(value) R(setValue) R(sel) R(setSel) R(checked) R(setChecked) R(focus) R(focusable) R(active) R(editable) R(click) R(capture) R(fullscreen) R(image) R(setSheet) R(log) R(now) R(navAt) R(online) R(resolve) R(join) R(url) R(referrer) R(cookie) R(setCookie) R(ready) R(visible) R(windowFocus) R(current) R(write) R(navigate) R(submit) R(reload) R(fragment) R(manualScroll) R(go) R(pushState) R(historyLength) R(exec) R(observe) R(open) R(dialog) R(clip) R(notify) R(media) R(mse) R(canvas) R(fontLoad) R(fontAdd) R(timer) R(clearTimer) R(task) R(wake) R(store)
  R(utf8) R(fromUtf8) R(b64) R(random) R(digest) R(keyWrap) R(zip) R(hmac) R(pbkdf2) R(aes) R(blobUrl) R(revoke) R(fetch) R(abort) R(wsOpen) R(wsSend) R(wsClose) R(protos) R(hooks)
  platformInstall(p, N); put("ua", jsStr(c, kUserAgent)); put("cpus", NUM((double)NSProcessInfo.processInfo.activeProcessorCount)); Vals ls(c); for (NSString* l in NSLocale.preferredLanguages) if (ls.size() < 4) ls.push_back(jsStr(c, str(l))); if (ls.empty()) ls.push_back(jsStr(c, "en-US")); put("langs", arr(c, ls));
  JSValueRef ex = nullptr; JSStringRef s = JSStringCreateWithUTF8CString(builtin().c_str()), u = JSStringCreateWithUTF8CString("facet:prelude"); JSValueRef f = JSEvaluateScript(c, s, nullptr, u, 1, &ex); JSStringRelease(s); JSStringRelease(u);
  if (f && !ex) { JSValueRef a = N; JSObjectCallAsFunction(c, (JSObjectRef)f, nullptr, 1, &a, &ex); }
  if (ex) { JSStringRef k = JSStringCreateWithUTF8CString("stack"); p->log("error", "PRELUDE FAILED: " + toStr(c, ex) + "\n" + (JSValueIsObject(c, ex) ? toStr(c, JSObjectGetProperty(c, (JSObjectRef)ex, k, nullptr)) : "")); JSStringRelease(k); }
  if (auto it = p->hooks.find("reject"); it != p->hooks.end()) {
    using RejectFn = void (*)(JSGlobalContextRef, JSObjectRef, JSValueRef*);
    static auto setReject = (RejectFn)dlsym(RTLD_DEFAULT, "JSGlobalContextSetUnhandledRejectionCallback");
    if (setReject) setReject(c, it->second, nullptr);
  }
}
}  // namespace facet
