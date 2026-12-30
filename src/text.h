// Facet text: font lookup and a shaped-word cache on top of CoreText.
#pragma once
#include "base.h"
#include <CoreGraphics/CoreGraphics.h>
#include <CoreText/CoreText.h>
namespace facet {
struct Style;
struct Font {
  CTFontRef ct; float ascent, descent, xHeight, space, size;
  ~Font();
};
const Font* fontFor(const Style& s);
struct Shaped {
  struct Run { CTFontRef font; std::vector<CGGlyph> g; std::vector<CGPoint> p; };
  std::vector<Run> runs;
  float width = 0;
  bool rtl = false;
  ~Shaped();
};
using ShapedRef = std::shared_ptr<const Shaped>;
ShapedRef shape(const Font* f, sv text, float letterSpacing);
float caretX(const Font* f, sv text, size_t byteOffset, float ls);     // x of a caret inside `text`
size_t caretIndex(const Font* f, sv text, float x, float ls);          // nearest byte offset
// Page fonts (@font-face): downloaded the first time text asks for the family.
struct WebFace { Str family, url; int w0 = 400, w1 = 400; bool italic = false, fits = true, ranged = false; int state = 0; CFArrayRef descs = nullptr; };  // state: idle, loading, ready, failed
void addWebFace(WebFace f);
int webFaceState(const Str& family, int weight, bool italic);  // starts the download; -1 when the page declares no such family
bool webFaceLoaded(const Str& url, CFDataRef data);   // null data = failed; true if text must be laid out again
// Call after the document's layout and canvas objects have been destroyed.
// Font pointers returned by fontFor remain valid until this call.
void clearDocumentFonts();
extern std::function<void(const Str& url)> onWebFontNeeded;
int strongDirection(sv text);  // 1 rtl, 0 ltr, -1 none
}  // namespace facet
