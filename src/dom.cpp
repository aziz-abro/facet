#include "dom.h"
#include "css.h"
#include "style.h"
namespace facet {
void refStyle(Style* s) { s->refs++; }
void derefStyle(Style* s) { if (--s->refs == 0) delete s; }

Node::~Node() {
  for (Node* c = first; c;) { Node* n = c->next; c->parent = c->prev = c->next = nullptr; c->deref(); c = n; }
  if (!isElement() && doc && doc != this && doc->obs) doc->obs->destroyed(this);
}
Element::~Element() {
  // Page::destroyed consults Element state, which must still be alive.
  if (doc && doc->obs) doc->obs->destroyed(this);
  if (content) content->deref();
}
Document::~Document() {
  obs = nullptr;
  for (Node* c = first; c;) { Node* n = c->next; c->parent = c->prev = c->next = nullptr; c->deref(); c = n; }
  first = last = nullptr;
}

Node* Node::nextSkipChildren(const Node* root) const {
  for (const Node* n = this; n && n != root; n = n->parent) if (n->next) return n->next;
  return nullptr;
}
Node* Node::nextInTree(const Node* root) const { return first ? first : nextSkipChildren(root); }

// Rules such as :first-child, :empty or a + b may now match differently. Only noted here; restyling looks at the children once, however many moved.
static void structuralDirty(Node* parent, Node* moved) {
  Element* p = parent->asElement();
  if (!p || !p->connected) return;
  StyleEngine* se = p->doc->styles;
  if (!se) return;
  if (!p->kidsMoved || moved->isElement()) se->noteHas(p);
  if (se->keys[StyleEngine::Structural].empty() && se->ancKeys[StyleEngine::Structural].empty() && se->keys[StyleEngine::Sibling].empty()) return;
  Element* m = moved->asElement(); bool first = !p->kidsMoved; p->kidsMoved = std::max<uint8_t>(p->kidsMoved, m && se->affects(m, StyleEngine::Sibling) ? 2 : 1); if (!first) return;
  for (Element* q = p; q && !q->childDirty; q = q->parentElement()) q->childDirty = true; p->doc->needsStyle = true;
}

static void connect(Node* root) {
  Document* d = root->doc;
  for (Node* n = root; n; n = n->nextInTree(root)) {
    n->connected = true;
    if (Element* e = n->asElement()) {
      e->styleDirty = e->childDirty = true;
      if (e->id) d->ids[e->id].push_back(e);
    }
    if (d->obs) d->obs->connected(n);
  }
}
static void disconnect(Node* root) {
  Document* d = root->doc;
  for (Node* n = root; n; n = n->nextInTree(root)) {
    n->connected = false; n->box = nullptr;
    if (Element* e = n->asElement()) {
      if (e->id) {
        auto it = d->ids.find(e->id);
        if (it != d->ids.end()) { std::erase(it->second, e); if (it->second.empty()) d->ids.erase(it); }
      }
      e->hovered = e->active = false;
      e->style = e->before = e->after = e->placeholder = StyleRef();
    }
    if (d->obs) d->obs->disconnected(n);
    if (d->focused == n) d->focused = nullptr;
  }
}

static void unlink(Node* c) {
  Node* p = c->parent;
  (c->prev ? c->prev->next : p->first) = c->next;
  (c->next ? c->next->prev : p->last) = c->prev;
  c->parent = c->prev = c->next = nullptr;
}

bool Node::insert(Node* child, Node* before) {
  if (child->containsNode(this)) return false;
  if (before && before->parent != this) return false;
  if (before == child) before = child->next;
  std::vector<Node*> add;
  if (child->type == NodeType::Fragment) {
    for (Node* c = child->first; c; c = c->next) add.push_back(c);
    if (add.empty()) return true;
    for (Node* c : add) unlink(c);  // the fragment's ref carries over to the new parent
    if (doc->obs) doc->obs->childList(child, {}, add, nullptr, nullptr);
  } else {
    child->ref();
    if (child->parent) child->remove();
    add.push_back(child);
  }
  Node* prevSib = before ? before->prev : last;
  for (Node* c : add) {
    c->parent = this; c->prev = before ? before->prev : last; c->next = before;
    (c->prev ? c->prev->next : first) = c;
    (before ? before->prev : last) = c;
  }
  if (connected) {
    for (Node* c : add) connect(c);
    // New children are restyled even when the parent's own style turns out unchanged (they may come from elsewhere in the tree).
    for (Node* c : add) if (Element* ce = c->asElement()) ce->styleDirty = ce->subtreeDirty = ce->childDirty = true;
    if (Element* pe = asElement()) { doc->markStyle(pe); pe->childDirty = true; for (Node* c : add) structuralDirty(pe, c); }
    doc->needsStyle = doc->needsLayout = true;
  }
  if (doc->obs) doc->obs->childList(this, add, {}, prevSib, before);
  return true;
}

void Node::remove() {
  Node* p = parent;
  if (!p) return;
  Node *pv = prev, *nx = next;
  bool was = connected;
  unlink(this);
  if (was) { disconnect(this); structuralDirty(p, this); doc->needsStyle = doc->needsLayout = true; }
  if (doc->obs) doc->obs->childList(p, {}, {this}, pv, nx);
  deref();
}
void Node::removeAllChildren() { while (last) last->remove(); }

Str Node::textContent() const {
  if (type == NodeType::Text || type == NodeType::Comment) return ((const CharData*)this)->data;
  Str r;
  for (Node* n = first; n; n = n->nextInTree(this)) if (n->isText()) r += ((CharData*)n)->data;
  return r;
}
void Node::setText(sv s) {
  if (type == NodeType::Text || type == NodeType::Comment) { ((CharData*)this)->setData(s); return; }
  removeAllChildren();
  if (!s.empty()) insert(doc->createText(s), nullptr);
}
void CharData::setData(sv s) {
  Str old = std::move(data);
  data = Str(s);
  if (connected) doc->needsLayout = true;
  if (doc->obs) doc->obs->characterData(this, old);
}

Element* Element::firstElementChild() const { for (Node* n = first; n; n = n->next) if (n->isElement()) return (Element*)n; return nullptr; }
Element* Element::nextElement() const { for (Node* n = next; n; n = n->next) if (n->isElement()) return (Element*)n; return nullptr; }
Element* Element::prevElement() const { for (Node* n = prev; n; n = n->prev) if (n->isElement()) return (Element*)n; return nullptr; }

bool Element::isTextControl() const {
  if (ns != NS::HTML) return false;
  if (tag == T::textarea) return true;
  if (tag != T::input) return false;
  Str t = toLower(attrOr(T::type, "text"));
  return !(t == "hidden" || t == "checkbox" || t == "radio" || t == "submit" || t == "button" || t == "reset" || t == "file" || t == "image" || t == "range" || t == "color");
}
bool Element::isDisabled() const {
  return hasAttr(T::disabled) && (tag == T::input || tag == T::button || tag == T::textarea || tag == T::select || tag == T::option);
}
bool Element::isFocusable() const {
  if (ns != NS::HTML || isDisabled()) return false;
  if (hasAttr(T::tabindex)) return true;
  if (tag == T::a) return hasAttr(T::href);
  if (tag == T::input) return !ieq(attrOr(T::type), "hidden");
  if (auto* c = attr(T::contenteditable)) return *c != "false";
  return tag == T::button || tag == T::textarea || tag == T::select;
}

// Attributes that layout itself reads. The rest act through styles or painting.
static bool shapes(Atom n) { static const std::unordered_set<Atom> l = [] { std::unordered_set<Atom> s; for (auto* a : {"src", "srcset", "sizes", "poster", "width", "height", "dir", "viewBox", "viewbox", "size", "colspan", "rowspan", "rows", "cols", "type", "value", "placeholder", "start", "label", "controls", "hidden", "open", "wrap"}) s.insert(intern(a)); return s; }(); return l.count(n); }
void Element::setAttr(Atom name, sv v, bool notify) {
  Str old; bool had = false;
  auto it = std::find_if(attrs.begin(), attrs.end(), [&](Attr& a) { return a.name == name; });
  if (it != attrs.end()) { had = true; old = std::move(it->value); it->value = Str(v); }
  else attrs.push_back({name, Str(v)});
  bool changed = !had || old != v;
  if (changed && connected && ((before && before->contentAttr) || (after && after->contentAttr))) doc->markStyle(this);
  if (name == T::class_) {
    if (changed) {
      auto prevClasses = std::move(classes);
      classes.clear();
      size_t i = 0;
      while (i < v.size()) {
        while (i < v.size() && isSpace(v[i])) i++;
        size_t s = i;
        while (i < v.size() && !isSpace(v[i])) i++;
        if (i > s) { Atom a = intern(v.substr(s, i - s)); if (!hasClass(a)) classes.push_back(a); }
      }
      if (connected) {
        bool sub = false, sib = false;
        if (auto* se = doc->styles) {
          auto check = [&](const std::vector<Atom>& x, const std::vector<Atom>& y) {
            for (Atom a : x) if (std::find(y.begin(), y.end(), a) == y.end()) { sub |= se->ancestorKeys.count(a); sib |= se->siblingKeys.count(a); }
          };
          check(classes, prevClasses); check(prevClasses, classes);
        }
        if (sib && parentElement()) doc->markStyle(parentElement(), true); else doc->markStyle(this, sub);
        if (doc->styles) doc->styles->noteHas(this);
      }
    }
  } else if (name == T::id) {
    if (connected && id) { auto& l = doc->ids[id]; std::erase(l, this); if (l.empty()) doc->ids.erase(id); }
    id = intern(v);
    if (connected && id) doc->ids[id].push_back(this);
    if (connected && changed) { doc->markStyle(this, true); if (doc->styles) doc->styles->noteHas(this); }
  } else if (name == T::style_) {
    inlineStyle = v.empty() ? nullptr : std::make_shared<DeclBlock>(DeclBlock::parseOwned(v));
    if (connected && changed) doc->markStyle(this);
  } else {
    if (name == T::value && !valueDirty && tag == T::input) { value = Str(v); selStart = selEnd = (int)value.size(); }
    if (name == T::checked && !valueDirty) checked = true;
    if (connected && changed) {
      if (!doc->styles || doc->styles->attrKeys.count(name) || name == T::disabled) { doc->markStyle(this, true); if (doc->styles) doc->styles->noteHas(this); }
      else if (ns == NS::SVG || tag == T::img || tag == T::input || tag == T::textarea || name == T::width || name == T::height || name == T::dir) doc->markStyle(this);
      if (shapes(name)) doc->needsLayout = true;
    }
  }
  if (notify && doc->obs) doc->obs->attributeChanged(this, name, had ? &old : nullptr);
}
void Element::removeAttr(Atom name) {
  if (connected && shapes(name)) doc->needsLayout = true;
  auto it = std::find_if(attrs.begin(), attrs.end(), [&](Attr& a) { return a.name == name; });
  if (it == attrs.end()) return;
  Str old = it->value;
  if (name == T::class_ || name == T::id || name == T::style_) setAttr(name, "", false);
  it = std::find_if(attrs.begin(), attrs.end(), [&](Attr& a) { return a.name == name; });
  attrs.erase(it);
  if (name == T::checked && !valueDirty) checked = false;
  if (connected) { doc->markStyle(this, !doc->styles || doc->styles->attrKeys.count(name) || name == T::disabled); if (doc->styles && doc->styles->attrKeys.count(name)) doc->styles->noteHas(this); }
  if (doc->obs) doc->obs->attributeChanged(this, name, &old);
}

Element* Document::childOfRoot(Atom t) const {
  if (Element* r = root()) for (Element* c = r->firstElementChild(); c; c = c->nextElement()) if (c->tag == t) return c;
  return nullptr;
}
Element* Document::body() const { return childOfRoot(T::body); }
Element* Document::head() const { return childOfRoot(T::head); }
Element* Document::createElement(sv tag, NS ns) {
  auto* e = new Element(ns == NS::HTML ? intern(toLower(tag)) : intern(tag), ns, this);
  if (ns == NS::HTML && e->tag == T::template_) { e->content = new Node(NodeType::Fragment, this); e->content->ref(); }
  return e;
}
void Document::markStyle(Element* e, bool subtree) {
  e->styleDirty = true;
  if (subtree) e->subtreeDirty = e->childDirty = true;
  for (Element* p = e->parentElement(); p && !p->childDirty; p = p->parentElement()) p->childDirty = true;
  needsStyle = true;
}

bool isVoidTag(Atom t) {
  static const std::unordered_set<Atom> v{T::area, T::base, T::br, T::col, T::embed, T::hr, T::img, T::input, T::link, T::meta, T::param, T::source, T::track, T::wbr};
  return v.count(t);
}
Str escapeHtml(sv s, bool attr) {
  Str r; r.reserve(s.size() + 8);
  for (size_t i = 0; i < s.size(); i++) switch (s[i]) {
    case '&': r += "&amp;"; break;
    case '<': attr ? r += '<' : r += "&lt;"; break;
    case '>': attr ? r += '>' : r += "&gt;"; break;
    case '"': attr ? r += "&quot;" : r += '"'; break;
    case '\xC2': if (i + 1 < s.size() && s[i + 1] == '\xA0') { r += "&nbsp;"; i++; break; } [[fallthrough]];
    default: r += s[i];
  }
  return r;
}
static void ser(const Node* n, Str& o) {
  switch (n->type) {
    case NodeType::Text: {
      Atom pt = n->parentElement() ? n->parentElement()->tag : 0;
      auto& d = ((const CharData*)n)->data;
      o += (pt == T::script || pt == T::style || pt == T::noscript) ? d : escapeHtml(d, false);
      break;
    }
    case NodeType::Comment: o += "<!--" + ((const CharData*)n)->data + "-->"; break;
    case NodeType::Doctype: o += "<!DOCTYPE html>"; break;
    case NodeType::Element: {
      auto* e = (const Element*)n;
      o += '<'; o += atomStr(e->tag);
      for (auto& a : e->attrs) { o += ' '; o += atomStr(a.name); o += "=\""; o += escapeHtml(a.value, true); o += '"'; }
      o += '>';
      if (e->ns == NS::HTML && isVoidTag(e->tag)) return;
      for (Node* c = e->content ? e->content->first : n->first; c; c = c->next) ser(c, o);
      o += "</"; o += atomStr(e->tag); o += '>';
      break;
    }
    default: for (Node* c = n->first; c; c = c->next) ser(c, o);
  }
}
Str serializeOuter(const Node* n) { Str o; ser(n, o); return o; }
Str serializeInner(const Node* n) {
  Str o;
  const Node* src = n->type == NodeType::Element && ((const Element*)n)->content ? ((const Element*)n)->content : n;
  for (Node* c = src->first; c; c = c->next) ser(c, o);
  return o;
}
Str imageSource(const Element* e) {
  sv s = e->attrOr(T::src); static const Atom srcset = intern("srcset"); sv set = e->attrOr(srcset); if (!s.empty() || set.empty()) return Str(s);
  sv best; float have = 0;
  for (sv part : splitTop(set, ',')) {
    auto w = splitSpace(part); if (w.empty()) continue; float d = w.size() > 1 ? toFloat(w[1]) * (w[1].back() == 'x' ? 600 : 1) : 600;
    if (best.empty() || (have < 1080 ? d > have : d >= 1080 && d < have)) { best = w[0]; have = d; }
  }
  return Str(best);
}
}  // namespace facet
