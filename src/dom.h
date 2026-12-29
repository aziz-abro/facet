// Facet DOM tree. Nodes are ref-counted: the parent holds one ref, a JS wrapper holds one.
#pragma once
#include "base.h"
namespace facet {
struct Style; struct Box; struct Document; struct Element; struct StyleEngine; struct DeclBlock;
void refStyle(Style*); void derefStyle(Style*);

struct StyleRef {
  Style* p = nullptr;
  StyleRef() = default;
  StyleRef(Style* s) : p(s) { if (p) refStyle(p); }
  StyleRef(const StyleRef& o) : StyleRef(o.p) {}
  StyleRef(StyleRef&& o) noexcept : p(o.p) { o.p = nullptr; }
  StyleRef& operator=(StyleRef o) noexcept { std::swap(p, o.p); return *this; }
  ~StyleRef() { if (p) derefStyle(p); }
  Style* operator->() const { return p; }
  Style& operator*() const { return *p; }
  explicit operator bool() const { return p; }
};

enum class NodeType : uint8_t { Element = 1, Text = 3, Comment = 8, Document = 9, Doctype = 10, Fragment = 11 };
enum class NS : uint8_t { HTML, SVG, Math };

struct Node {
  NodeType type;
  bool connected = false;
  int refs = 0;
  Document* doc;
  Node *parent = nullptr, *first = nullptr, *last = nullptr, *prev = nullptr, *next = nullptr;
  void* wrapper = nullptr;  // JSObjectRef, owned by the JS layer
  Box* box = nullptr;       // valid until next layout

  Node(NodeType t, Document* d) : type(t), doc(d) {}
  virtual ~Node();
  void ref() { refs++; }
  void deref() { if (--refs <= 0) delete this; }
  bool isElement() const { return type == NodeType::Element; }
  bool isText() const { return type == NodeType::Text; }
  Element* asElement() { return isElement() ? (Element*)this : nullptr; }
  Element* parentElement() const { return parent && parent->isElement() ? (Element*)parent : nullptr; }
  bool containsNode(const Node* n) const { for (; n; n = n->parent) if (n == this) return true; return false; }
  Node* nextInTree(const Node* root) const;       // preorder
  Node* nextSkipChildren(const Node* root) const;
  // Fragments are flattened. `before` null = append. False if it would create a cycle.
  bool insert(Node* child, Node* before);
  void remove();
  void removeAllChildren();
  Str textContent() const;
  void setText(sv s);
};

struct CharData : Node {
  Str data;
  CharData(NodeType t, Document* d, sv s) : Node(t, d), data(s) {}
  void setData(sv s);
};

struct Attr { Atom name; Str value; };

struct Element : Node {
  NS ns = NS::HTML;
  Atom tag, id = 0;
  std::vector<Atom> classes;
  std::vector<Attr> attrs;
  bool styleDirty = true, childDirty = true, subtreeDirty = false; uint8_t kidsMoved = 0;  // 1: children came or went, 2: and one that siblings are styled by
  bool hovered = false, active = false, checked = false, indeterminate = false, valueDirty = false;
  float scrollX = 0, scrollY = 0;
  Str value;                 // form control live value
  int selStart = 0, selEnd = 0; bool selBack = false, noBar = false;  // byte offsets in value
  StyleRef style, before, after, placeholder;
  std::shared_ptr<DeclBlock> inlineStyle;
  Node* content = nullptr;   // <template>
  uint32_t canvasId = 0;

  Element(Atom t, NS n, Document* d) : Node(NodeType::Element, d), ns(n), tag(t) {}
  ~Element() override;
  const Str* attr(Atom name) const { for (auto& a : attrs) if (a.name == name) return &a.value; return nullptr; }
  bool hasAttr(Atom n) const { return attr(n); }
  sv attrOr(Atom n, sv d = "") const { auto* p = attr(n); return p ? sv(*p) : d; }
  void setAttr(Atom name, sv v, bool notify = true);
  void removeAttr(Atom name);
  bool hasClass(Atom c) const { return std::find(classes.begin(), classes.end(), c) != classes.end(); }
  Element* firstElementChild() const;
  Element* nextElement() const;
  Element* prevElement() const;
  bool isTextControl() const;
  bool isFocusable() const;
  bool isDisabled() const;
};

struct DomObserver {
  virtual ~DomObserver() = default;
  virtual void childList(Node* target, const std::vector<Node*>& added, const std::vector<Node*>& removed, Node* prev, Node* next) {}
  virtual void attributeChanged(Element*, Atom name, const Str* old) {}
  virtual void characterData(CharData*, const Str& old) {}
  virtual void connected(Node*) {}
  virtual void disconnected(Node*) {}
  virtual void destroyed(Node*) {}
};

// The address an <img> shows: src, or the srcset candidate that is sharp enough without being the largest one on offer.
Str imageSource(const Element* e);
struct Document : Node {
  DomObserver* obs = nullptr;
  StyleEngine* styles = nullptr;
  std::unordered_map<Atom, std::vector<Element*>> ids;
  Element* focused = nullptr; Element* fullscreen = nullptr;  // fullscreen: laid out over the whole window, above everything
  bool focusVisible = false;
  bool needsStyle = true, needsLayout = true;
  Document() : Node(NodeType::Document, this) { connected = true; }
  ~Document() override;
  Element* root() const { for (Node* n = first; n; n = n->next) if (n->isElement()) return (Element*)n; return nullptr; }
  Element* childOfRoot(Atom tag) const;
  Element* body() const;
  Element* head() const;
  Element* createElement(sv tag, NS ns = NS::HTML);
  CharData* createText(sv s) { return new CharData(NodeType::Text, this, s); }
  void markStyle(Element* e, bool subtree = false);
};

Str serializeInner(const Node* n);
Str serializeOuter(const Node* n);
Str escapeHtml(sv s, bool attr);
bool isVoidTag(Atom t);

#define FACET_ATOMS(X) \
  X(html) X(head) X(body) X(div) X(span) X(a) X(p) X(img) X(input) X(button) X(textarea) X(select) X(option) X(optgroup) \
  X(form) X(label) X(script) X(style) X(link) X(meta) X(title) X(br) X(hr) X(svg) X(path) X(g) X(circle) X(rect) X(line) \
  X(ellipse) X(polygon) X(polyline) X(image) X(defs) X(use) X(mask) X(text) X(stop) X(canvas) X(video) X(audio) X(iframe) \
  X(noscript) X(li) X(ul) X(ol) X(dl) X(dt) X(dd) X(table) X(thead) X(tbody) X(tfoot) X(tr) X(td) X(th) X(h1) X(h2) X(h3) \
  X(h4) X(h5) X(h6) X(b) X(i) X(strong) X(em) X(u) X(s) X(pre) X(code) X(small) X(section) X(article) X(nav) X(aside) \
  X(header) X(footer) X(main) X(id) X(type) X(src) X(href) X(value) X(checked) X(disabled) X(placeholder) X(width) \
  X(height) X(rel) X(media) X(role) X(dir) X(tabindex) X(contenteditable) X(name) X(selected) X(multiple) X(hidden) X(fill) \
  X(stroke) X(d) X(x) X(y) X(x1) X(y1) X(x2) X(y2) X(cx) X(cy) X(r) X(rx) X(ry) X(points) X(offset) X(opacity) X(transform) \
  X(viewBox) X(async) X(defer) X(readonly) X(alt) X(color) X(align) X(poster) X(rows) X(cols) X(colspan) X(xmlns) \
  X(blockquote) X(figure) X(figcaption) X(address) X(fieldset) X(legend) X(details) X(summary) X(dialog) X(center) X(sub) \
  X(sup) X(mark) X(kbd) X(tt) X(samp) X(strike) X(del) X(ins) X(cite) X(dfn) X(var) X(abbr) X(font) X(area) X(base) X(col) \
  X(embed) X(param) X(source) X(track) X(wbr) X(object) X(math) X(tspan) X(symbol) X(marker) X(caption) X(colgroup) X(search)
#define FACET_ATOMS2(X) X(class_, "class") X(template_, "template") X(for_, "for") X(linearGradient, "linearGradient") X(radialGradient, "radialGradient") X(clipPath, "clipPath") X(foreignObject, "foreignObject") X(xlinkHref, "xlink:href") X(clip_path, "clip-path") X(stop_color, "stop-color") X(stop_opacity, "stop-opacity") X(preserveAspectRatio, "preserveAspectRatio") X(gradientUnits, "gradientUnits") X(gradientTransform, "gradientTransform") X(switch_, "switch") X(fill_opacity, "fill-opacity") X(stroke_opacity, "stroke-opacity") X(maxlength, "maxlength")
namespace T {
enum : Atom { none_ = 0,
#define X(n) n,
FACET_ATOMS(X)
#undef X
#define X(n, s) n,
FACET_ATOMS2(X)
#undef X
  style_ = style };
}
}  // namespace facet
