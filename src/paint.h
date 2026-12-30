// Facet painter: walks the box tree in CSS stacking order into a CGContext.
#pragma once
#include "image.h"
#include "layout.h"
namespace facet {
// The same URL can be loaded with different CORS and credential settings.
inline std::pair<bool, bool> imageRequestMode(const Element* e) {
  static const Atom crossOrigin = intern("crossorigin");
  const Str* v = e && e->tag == T::img ? e->attr(crossOrigin) : nullptr;
  return {v != nullptr, v && ieq(*v, "use-credentials")};
}
struct PaintHost {
  virtual ~PaintHost() = default;
  virtual CGImageRef elementImage(Element* e, bool& flipped) { return nullptr; }  // canvas; not retained
  virtual bool paintVideo(Element* e, Rect r) { return false; }                   // true: a hole for the video layer
  virtual bool videoSize(Element* e, float& w, float& h) { return false; }
  virtual Str resolveUrl(sv u) { return Str(u); }
};
struct TextLine { uint32_t start, len; float width; };
std::vector<TextLine> controlLines(Element* e, float width, const Str* text = nullptr);  // textarea/input text layout
inline bool hidesBar(Document* d) { return (d->root() && d->root()->noBar) || (d->body() && d->body()->noBar); }  // the page asked for no window scroll bar
float textHeight(Element* e);  // of a textarea: all its lines and its padding
struct SelRange { uint32_t from, to; };
struct PaintSelection { std::unordered_map<Node*, SelRange> text; Node* caretNode = nullptr; uint32_t caretOff = 0; bool caretOn = false; };

class Painter {
 public:
  Painter(CGContextRef c, float scale, Layout& l, ImageCache& im, PaintHost& h, Document* d) : c_(c), scale_(scale), lay_(l), img_(im), host_(h), doc_(d) {}
  enum class Pass : uint8_t { Page, Under, List, Front, All };  // one plane (see Layout), all but the page on clear ground; or everything
  void paint(Rect damage, const PaintSelection* sel, Pass pass = Pass::All);
  static bool windowBar(const Layout& l, Document* d, Rect& out, float& strength); void drawBar();
  static bool listBar(const Layout& l, const Box* b, Rect& out, float& strength);
  static bool caretRect(Node* n, uint32_t off, Rect& out);
  static Rect controlCaret(Element* e);
 private:
  CGContextRef c_; float scale_; Layout& lay_; ImageCache& img_; PaintHost& host_; Document* doc_;
  Rect dmg_; const PaintSelection* sel_ = nullptr; Pass pass_ = Pass::All; bool list_ = false;
  void ctx(Box* b);
  void box(Box* b, bool self);
  void layer(Box* l, Box* within);
  void content(Box* b);
  void decorations(Box* b, Rect r, bool first = true, bool last = true);
  void replaced(Box* b);
  void control(Box* b, Rect in);
  void frags(Box* b);
  void clipTo(Box* b);
  void background(const Style& s, Rect r, const std::vector<BgLayer>& ls);
  void image(CGImageRef im, Rect r); bool softShadow(Rect o, const float q[4], float blur, Color k);
  void fill(Color c, const Style& s);
  void glyphs(const Shaped& s, float x, float base);
  void scrollbar(Box* b);
  void withFilter(Box* b, const std::function<void()>& fn);
};
void paintSvg(CGContextRef c, Element* svg, Rect r, float scale, ImageCache* img, const std::function<Str(sv)>& url);
CGPathRef svgPath(sv d);           // cached, not retained
CGPathRef roundedPath(Rect r, const float rad[4]) CF_RETURNS_RETAINED;
CGAffineTransform svgTransform(sv t);
}
