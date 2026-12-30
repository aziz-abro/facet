// Facet layout. A box tree is rebuilt per layout pass; geometry is memoised per constraint set
// because Facebook nests flexboxes 20+ levels deep, where naive re-measuring is exponential.
#pragma once
#include "dom.h"
#include "style.h"
#include "text.h"
#include <deque>
namespace facet {
struct Rect {
  float x = 0, y = 0, w = 0, h = 0;
  bool intersects(const Rect& o) const { return x < o.x + o.w && o.x < x + w && y < o.y + o.h && o.y < y + h; }
  bool contains(float px, float py) const { return px >= x && py >= y && px < x + w && py < y + h; }
  bool empty() const { return w <= 0 || h <= 0; }
  Rect inter(const Rect& o) const { float l = std::max(x, o.x), t = std::max(y, o.y); return {l, t, std::max(0.f, std::min(x + w, o.x + o.w) - l), std::max(0.f, std::min(y + h, o.y + o.h) - t)}; }
  void unite(const Rect& o) { if (o.empty()) return; if (empty()) { *this = o; return; } float r = std::max(x + w, o.x + o.w), b = std::max(y + h, o.y + o.h); x = std::min(x, o.x); y = std::min(y, o.y); w = r - x; h = b - y; }
};
struct Box;
struct InlineItem { enum K : uint8_t { Word, Space, Break, Open, Close, Atomic, Abs, Float } k; bool brk = false; Box* box; ShapedRef s; uint32_t start = 0, len = 0; float w = 0; };
struct Frag { enum K : uint8_t { Text, Atomic, BoxRect } k; Box* box; float x, y, w, h, base; ShapedRef s; uint32_t start = 0, len = 0; bool first = true, last = true; };
struct Line { float x, y, w, h, base; uint32_t from, to; };

struct Box {
  enum Kind : uint8_t { Block, Inline, Text, Replaced } kind = Block;
  Node* node = nullptr;
  Style* s = nullptr; StyleRef hold;
  uint8_t pseudo = 0;               // 1 before, 2 after, 3 anonymous
  bool rtl = false, vcenter = false, pctH = false, inlineCtx = false, flexItem = false;
  bool br = false;
  Box *parent = nullptr, *cb = nullptr, *pos = nullptr, *ctx = nullptr, *clip = nullptr;  // pos: box that x/y are relative to
  std::vector<Box*> kids;
  float x = 0, y = 0, w = 0, h = 0, m[4] = {}, p[4] = {}, b[4] = {};
  bool mAuto[4] = {};
  float mTopOut = 0, mBotOut = 0;   // margins that escaped through this box
  float minC = kNaN, maxC = kNaN;
  float sx = 0, sy = 0;             // static position for out-of-flow boxes
  Box* sParent = nullptr;
  Str text;                         // Text boxes: transformed content; markers
  std::vector<InlineItem> items; bool itemsReady = false;
  std::vector<Frag> frags; std::vector<Line> lines;
  struct Args { float cw = -1, ch = -1, fw = -1, fh = -1; bool operator==(const Args& o) const { auto e = [](float a, float b) { return a == b || (FACET_ISNAN(a) && FACET_ISNAN(b)); }; return e(cw, o.cw) && e(ch, o.ch) && e(fw, o.fw) && e(fh, o.fh); } };
  Args last; bool laid = false;
  struct Memo { Args a; float w, h; } memo[4]; uint8_t memoN = 0; bool autoH = false; float natH = kNaN, natW = kNaN;
  // ---- after layout
  float ax = 0, ay = 0;             // viewport coordinates, scroll and translations applied
  float cw = 0, ch = 0;             // scrollable content extent (padding box)
  Rect esc;                         // pinned or placed things inside that a clipping box around them does not cut
  Rect ink, vis;                    // ink: painted area before this box's own scale or rotation; vis: after it
  bool inXf = false;                // an ancestor scales or rotates
  float soft = 0;                   // how far a blur around it spreads what it draws
  uint8_t stuck = 0;                // 0 moves with the page, 1 stays put in the window, 2 stays put but lies under the page (or inside such a box)
  uint8_t plane = 0, space = 0;     // which plane it is drawn on, and what it moves with (0 the page, 1 nothing, 2 the list): see Layout::sortPlanes
  bool layered = false, mixed = false, rides = false; uint8_t held = 0;  // it is a layer; layers in it lie on other planes; it scrolls with the list; it sticks to an edge of the list (1: when it gets there, 2: now)
  std::vector<Box*> layers;         // stacking contexts: positioned descendants in z order
  float iw = 0, ih = 0, ratio = 0;  // replaced intrinsic size

  Element* el() const { return node && !pseudo ? node->asElement() : nullptr; }
  bool blockLevel() const;
  bool outOfFlow() const { return s->outOfFlow() && kind != Text; }
  float innerX() const { return b[3] + p[3]; }
  float innerY() const { return b[0] + p[0]; }
  float edgeW() const { return b[3] + b[1] + p[3] + p[1]; }
  float edgeH() const { return b[0] + b[2] + p[0] + p[2]; }
  bool scroller() const { return el() && kind == Block && (s->scrollsX() || s->scrollsY()); }
  Rect rect() const { return {ax, ay, w, h}; }
  Rect padRect() const { return {ax + b[3], ay + b[0], w - b[3] - b[1], h - b[0] - b[2]}; }
};

struct LayoutHost {  // intrinsic sizes come from the page (images, video, canvas)
  virtual ~LayoutHost() = default;
  virtual bool intrinsicSize(Element* e, float& w, float& h) = 0;
};

class Layout {
 public:
  Layout(Document* d, LayoutHost* h) : doc_(d), host_(h) {}
  void run(float vw, float vh);
  void refreshStyles();                   // after a restyle that did not need layout
  static bool xform(const Box* b, float m[6]);  // scale, rotation, skew and matrices, about the origin; false when there are none
  static Rect map(const float m[6], const Rect& r);
  static Rect circleClip(const Style& s, Rect r);  // circle bounds in the box's coordinates
  static float reach(const Style& s);    // how far shadows and outlines go past the box
  static Rect screenInk(const Box* b);    // where the box shows on screen
  static Rect toScreen(const Box* b, Rect r, bool self = false);
  void updatePositions();                 // cheap: after scrolling or transform changes
  // ---- the picture has four planes: the page, which slides when the window scrolls; what stays put under the list; the contents of one list
  // (a chat, say), which slide when that list scrolls; and what stays put in front of it all, with whatever covers the list
  enum : uint8_t { OnPage, Under, OnList, Front };
  struct Pin { Rect page, view, list; uint8_t kind = 0, plane = 0; };  // kind: 0 moves with the page or list for now, 1 stays put, 2 stays put under the page, 3 moves, yet is drawn in front
  struct Lift { Rect r; uint8_t plane; };
  std::vector<Box*> washes;  // boxes whose background stays put in the window while they move
  std::unordered_map<uintptr_t, Pin> pins; std::vector<Lift> lifts; float atX = 0, atY = 0, dpr = 1;  // the scroll position the boxes stand at
  struct List {  // want: the list to slide by itself, if it can; box: set while it does
    Element* want = nullptr; Box* box = nullptr; const char* why = ""; uint32_t gen = 0; Element* on = nullptr;
    float x = 0, y = 0, by = 0;       // window coordinates plus (x, y) are places on its plane; by: how far its contents were pushed along by things added above
    Rect see, rim; float round = 0; uint8_t corners = 0;  // the part of the window it shows in, and rounded corners that cut it (1 top left, 2 top right, 4 bottom right, 8 bottom left)
    std::vector<Box*> rides; size_t before = 0;  // its layers in painting order, and how many of them lie under its text
  } list;
  Rect toPlane(Rect r, uint8_t p) const { if (p == OnPage) { r.x += atX; r.y += atY; } else if (p == OnList) { r.x += list.x; r.y += list.y; } return r; }
  uint8_t inside(const Box* b) const { return b == list.box ? (uint8_t)OnList : b->plane; }  // the plane of what is in it
  void shiftList(float d) { list.by += d; list.y -= d; for (auto& [k, p] : pins) p.list.y -= d; }
  Box* root() const { return root_; }
  float docW() const { return docW_; }
  float docH() const { return docH_; }
  float scrollX = 0, scrollY = 0, vw = 0, vh = 0;
  bool steadyBars = true; float bar = 0; Element* barEl = nullptr;  // scrollbars: always shown, or `bar` strong on the last thing scrolled (null: the window)
  float maxScrollY() const { return std::max(0.f, std::round(docH_ - vh)); }  // whole pixels, so that scrolling can reuse what is drawn
  struct Hit { Node* node = nullptr; Node* text = nullptr; Box* box = nullptr; uint32_t offset = 0; };
  Hit hitTest(float x, float y);
  static std::vector<Rect> clientRects(Node* n);
  static Rect boundingRect(Node* n);
  size_t boxCount() const { return pool_.size(); } ~Layout() { clear(); }
  const std::deque<Box>& boxes() const { return pool_; }
  void clear();

 private:
  Document* doc_; LayoutHost* host_;
  std::deque<Box> pool_; std::vector<Node*> held_;  // nodes with boxes stay alive until the next layout, even if script removes them
  Box* root_ = nullptr;
  float docW_ = 0, docH_ = 0;
  std::vector<Box*> abs_, sticky_; std::vector<Rect> cover_, over_; bool seen_ = false, flat_ = false; const char* bad_ = nullptr; Box* owner_ = nullptr;
  void sortPlanes(); bool sortLayers(Box* c, bool up); const char* fitList(); void spread(Box* b, uint8_t plane, uint8_t space); void inked(const Box* b, bool flow, std::vector<Rect>* out, bool& hit, const Rect* cut = nullptr); void note(const Box* b, uint8_t kind);
  Box* make(Box::Kind k, Node* n, Style* s, Box* parent);
  void build(Element* e, Box* parent);
  void buildKids(Element* e, Box* into);
  void buildPseudo(Element* e, StyleRef& s, int which, Box* into);
  void addText(CharData* t, Box* into);
  void normalize(Box* b);
  void link(Box* b, Box* cbAbs, Box* cbFixed, Box* ctx, Box* clip);
  void edges(Box* b, float cbW);
  void layoutBox(Box* b, float cbW, float cbH, float fw = kNaN, float fh = kNaN);
  float layoutContent(Box* b, float iw, float ih);
  float layoutBlock(Box* b, float iw, float ih);
  float layoutInline(Box* b, float fullW, float ih);
  float layoutFlex(Box* b, float iw, float ih);
  float layoutGrid(Box* b, float iw, float ih);
  float layoutTable(Box* b, float iw, float ih);
  void layoutAbs(Box* b);
  void measure(Box* b, float cbW, float cbH, float fw, float fh, float& w, float& h);
  void intrinsic(Box* b);                 // fills minC/maxC (border box, no margins)
  void contribution(Box* b, float& mn, float& mx);  // margin box, honouring fixed widths
  void prepareItems(Box* b);
  void replacedSize(Box* b, float cbW, float cbH, float fw, float fh);
  float clampW(Box* b, float w, float cbW);
  float clampH(Box* b, float h, float cbH);
  float baseline(Box* b, bool last);
  void position(Box* b);
  bool hitBox(Box* b, float x, float y, Hit& out, bool self);
  bool hitCtx(Box* b, float x, float y, Hit& out);
};
sv textOf(const Box* b);  // rendered (transformed) text of a Text box
float lineHeightOf(const Style& s, const Font* f);
}  // namespace facet
