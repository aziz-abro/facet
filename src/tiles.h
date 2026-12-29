// Facet tiles: the picture of a page, kept as small squares on four planes (see Layout). The page's squares slide when the window scrolls, and
// those of one list, a chat say, when that list does. Scrolling draws only squares that come into view, most of them ahead of time.
#pragma once
#include "page.h"
@class CALayer; @class IOSurface;
namespace facet {
class Tiles {
 public:
  explicit Tiles(Page* p, int size = 512) : page_(p), N(size) {}
  struct Stand { int x = 0, y = 0, from = 0, to = 0; };  // where a plane stands under the window's corner (or the list's), and which rows are ready, in pixels
  CALayer *host[4] = {}, *movies = nullptr; float points = 2;  // the layers to fill (none in tests), and how many pixels a point has
  std::function<void(const Stand& page, const Stand& list)> place;  // told when the planes may stand elsewhere; else the layers are moved at once
  bool update(double budget);        // brings the picture up to date; true: more could be drawn ahead of time
  void reset() { fresh_ = true; }    // another size or scale: start over with the next picture
  void rest();                       // nothing has moved for a while: keep little more than what shows
  uint32_t at(int x, int y);         // the colour of a pixel of the window, or 0 where the planes blend
  void picture(uint32_t* out, int w, int h);  // for tests: what the window shows
  size_t bytes() const; int held(int plane) const { int n = 0; for (auto& [k, t] : map_[plane]) n += t.px != nil; return n; } long drawn = 0; bool shown() const { return shown_; }
 private:
  struct Tile { IOSurface* px = nil; uint32_t fill = 0; bool done = false, stale = false; double since = 0; CALayer* layer = nil; };
  Page* page_; const int N; std::unordered_map<uint64_t, Tile> map_[4]; std::vector<IOSurface*> pool_; std::vector<uint32_t> pad_; bool fresh_ = true, shown_ = false; int w_ = 0, h_ = 0; uint32_t gen_ = 0;
  struct View { int ox = 0, oy = 0, x = 0, y = 0, w = 0, h = 0, dir = 1; double movedAt = -1e9; } v_[4];  // the window's (x, y, w, h) shows what lies on the plane at (x + ox, y + oy)
  float rim_[6] = {}; float cover(int x, int y) const;
  static uint64_t key(int i, int j) { return (uint64_t)(uint32_t)i << 32 | (uint32_t)j; }
  IOSurface* surface(); void drop(Tile& t); void draw(int plane, int x, int y, int w, int h, float ps); void show(int plane, int i, int j, Tile& t); bool row(int plane, int j, int i0, int i1, float ps, bool ahead);
};
}  // namespace facet
