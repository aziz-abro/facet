#include "tiles.h"
#import <IOSurface/IOSurfaceObjC.h>
#import <QuartzCore/QuartzCore.h>
namespace facet {
static int down(int a, int n) { return a >= 0 ? a / n : -((n - 1 - a) / n); }
IOSurface* Tiles::surface() {
  for (size_t i = 0; i < pool_.size(); i++) if (!pool_[i].inUse) { IOSurface* s = pool_[i]; pool_.erase(pool_.begin() + i); return s; }
  if (pool_.size() > 24) pool_.erase(pool_.begin());  // still held by the screen, or by a recording of it
  IOSurface* s = [[IOSurface alloc] initWithProperties:@{IOSurfacePropertyKeyWidth: @(N), IOSurfacePropertyKeyHeight: @(N), IOSurfacePropertyKeyBytesPerElement: @4, IOSurfacePropertyKeyBytesPerRow: @(IOSurfaceAlignProperty(kIOSurfaceBytesPerRow, N * 4)), IOSurfacePropertyKeyPixelFormat: @((uint32_t)'BGRA')}];
  if (s) IOSurfaceSetValue((__bridge IOSurfaceRef)s, CFSTR("IOSurfaceColorSpace"), kCGColorSpaceSRGB); return s;
}
void Tiles::drop(Tile& t) { if (t.px) pool_.push_back(t.px); t.px = nil; [t.layer removeFromSuperlayer]; t.layer = nil; t.done = false; }
void Tiles::rest() {
  for (int pl : {0, 2}) { const View& v = v_[pl]; const int j0 = down(v.y + v.oy, N) - 1, j1 = down(v.y + v.oy + v.h - 1, N) + 1; std::erase_if(map_[pl], [&](auto& k) { int j = (int)(uint32_t)k.first; if (j >= j0 && j <= j1) return false; this->drop(k.second); return true; }); }
  pool_.clear(); pad_ = {};
}
size_t Tiles::bytes() const { size_t n = pool_.size(); for (auto& m : map_) for (auto& [k, t] : m) n += t.px != nil; return n * N * N * 4 + pad_.capacity() * 4; }
// A tile in one colour needs no pixels, and a clear one no layer.
void Tiles::show(int pl, int i, int j, Tile& t) {
  if (!host[pl]) return; if (!t.px && !(t.fill >> 24)) { [t.layer removeFromSuperlayer]; t.layer = nil; return; }
  if (!t.layer) { static NSDictionary* off = @{@"contents": NSNull.null, @"bounds": NSNull.null, @"position": NSNull.null, @"backgroundColor": NSNull.null}; CALayer* l = t.layer = [CALayer layer]; l.actions = off; l.anchorPoint = CGPointZero; l.contentsScale = points; l.frame = CGRectMake(i * N / points, j * N / points, N / points, N / points); [host[pl] addSublayer:l]; }
  if (t.px) { t.layer.contents = t.px; t.layer.backgroundColor = nil; } else { t.layer.contents = nil; double a = t.fill >> 24; CGColorRef c = CGColorCreateSRGB((t.fill >> 16 & 255) / a, (t.fill >> 8 & 255) / a, (t.fill & 255) / a, a / 255); t.layer.backgroundColor = c; CGColorRelease(c); }
}
// Draws a part of a plane aside, then hands it to the tiles it lies on. A tile on screen is never drawn into: it gets new pixels.
void Tiles::draw(int pl, int X, int Y, int w, int h, float ps) {
  const int M = 4, sw = w + 2 * M, sh = h + 2 * M;  // a few pixels more all around: a thin line at the very edge of a bitmap comes out differently
  if (pad_.size() < (size_t)sw * sh) pad_.resize((size_t)sw * sh); if (pl) memset(pad_.data(), 0, (size_t)sw * sh * 4); drawn += (long)w * h;
  static CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB); CGContextRef c = CGBitmapContextCreate(pad_.data(), sw, sh, 8, sw * 4, cs, (uint32_t)kCGImageAlphaPremultipliedFirst | (uint32_t)kCGBitmapByteOrder32Little);
  CGContextTranslateCTM(c, 0, sh); CGContextScaleCTM(c, ps, -ps); CGContextTranslateCTM(c, (M - X) / ps, (M - Y) / ps); page_->paintPlane(c, ps, pl, {(X - M) / ps, (Y - M) / ps, sw / ps, sh / ps}); CGContextRelease(c);
  auto one = [&](const char* p, size_t bpr) { const uint32_t* q = (const uint32_t*)p; for (int i = 1; i < N; i++) if (q[i] != q[0]) return false; for (int i = 1; i < N; i++) if (memcmp(p, p + i * bpr, N * 4)) return false; return true; };
  for (int j = down(Y, N); j * N < Y + h; j++) for (int i = down(X, N); i * N < X + w; i++) {
    Tile& t = map_[pl][key(i, j)]; const int x0 = std::max(X, i * N), y0 = std::max(Y, j * N), x1 = std::min(X + w, (i + 1) * N), y1 = std::min(Y + h, (j + 1) * N); const bool whole = x1 - x0 == N && y1 - y0 == N; const char* src = (const char*)(pad_.data() + (size_t)(y0 - Y + M) * sw + (x0 - X + M));
    if (whole && one(src, sw * 4)) { if (t.px) { pool_.push_back(t.px); t.px = nil; } t.fill = *(const uint32_t*)src; t.done = true; t.stale = false; show(pl, i, j, t); continue; }
    IOSurface* s = surface(); if (!s) continue; [s lockWithOptions:0 seed:nullptr]; char* d = (char*)s.baseAddress; const size_t bpr = s.bytesPerRow;
    if (!whole) { if (t.px) { [t.px lockWithOptions:kIOSurfaceLockReadOnly seed:nullptr]; memcpy(d, t.px.baseAddress, bpr * N); [t.px unlockWithOptions:kIOSurfaceLockReadOnly seed:nullptr]; } else for (int y = 0; y < N; y++) memset_pattern4(d + y * bpr, &t.fill, N * 4); }
    for (int y = y0; y < y1; y++) memcpy(d + (y - j * N) * bpr + (x0 - i * N) * 4, src + (size_t)(y - y0) * sw * 4, (x1 - x0) * 4);
    bool flat = !whole && one(d, bpr); uint32_t f = *(uint32_t*)d; [s unlockWithOptions:0 seed:nullptr]; if (t.px) pool_.push_back(t.px);
    if (flat) { pool_.push_back(s); t.px = nil; t.fill = f; } else t.px = s; if (whole) { t.done = true; t.stale = false; } show(pl, i, j, t);
  }
}
// Draws the tiles of a row that are missing or out of date.
bool Tiles::row(int pl, int j, int i0, int i1, float ps, bool ahead) {
  bool any = false; const double now = nowMs();
  for (int i = i0; i <= i1; i++) { auto want = [&](int k) { auto it = map_[pl].find(key(k, j)); return it == map_[pl].end() || !it->second.done || (it->second.stale && (!ahead || now - it->second.since > 120)); }; if (!want(i)) continue; int e = i; while (e < i1 && want(e + 1)) e++; draw(pl, i * N, j * N, (e - i + 1) * N, N, ps); i = e; any = true; }
  return any;
}
bool Tiles::update(double budget) {
  Page::Damage d; if (!page_->takeDamage(d)) return false; const double t0 = nowMs(); const float ps = page_->dpr; const int W = (int)std::lround(page_->vw * ps), H = (int)std::lround(page_->vh * ps); if (W < 1 || H < 1) return false;
  if (fresh_ || W != w_ || H != h_) { fresh_ = false; d.all = true; w_ = W; h_ = H; } const long drew = drawn; Layout* l = page_->layout.get(); auto* li = l && l->list.box ? &l->list : nullptr; auto px = [&](float v) { return (int)std::lround(v * ps); };
  auto stand = [&](int pl, int ox, int oy, int x, int y, int w, int h) { View& v = v_[pl]; if (oy != v.oy || ox != v.ox) { if (!d.all) { v.movedAt = t0; if (oy != v.oy) v.dir = oy > v.oy ? 1 : -1; } } v.ox = ox; v.oy = oy; v.x = x; v.y = y; v.w = w; v.h = h; };
  stand(0, l ? px(l->atX) : 0, l ? px(l->atY) : 0, 0, 0, W, H); for (int pl : {1, 3}) stand(pl, 0, 0, 0, 0, W, H);
  if (l && gen_ != l->list.gen) { gen_ = l->list.gen; for (int pl : {1, 2}) { for (auto& [k, t] : map_[pl]) drop(t); map_[pl].clear(); } v_[2] = {}; }  // another list
  if (li) { const Rect& s = li->see; const int x0 = std::max(0, px(s.x)), y0 = std::max(0, px(s.y)), x1 = std::min(W, px(s.x + s.w)), y1 = std::min(H, px(s.y + s.h)); const double was = v_[2].movedAt; const bool first = !v_[2].w; stand(2, px(li->x), px(li->y), x0, y0, std::max(0, x1 - x0), std::max(0, y1 - y0)); if (first) v_[2].movedAt = was, v_[2].dir = 1; rim_[0] = li->rim.x * ps; rim_[1] = li->rim.y * ps; rim_[2] = (li->rim.x + li->rim.w) * ps; rim_[3] = (li->rim.y + li->rim.h) * ps; rim_[4] = li->round * ps; rim_[5] = li->corners; } else v_[2] = {};
  int I0[4], I1[4], J0[4], J1[4], K0[4], K1[4];  // the columns and rows that show, and the rows worth keeping
  for (int pl = 0; pl < 4; pl++) { const View& v = v_[pl]; const int x = v.x + v.ox, y = v.y + v.oy; I0[pl] = down(x, N); I1[pl] = down(x + v.w - 1, N); J0[pl] = down(y, N); J1[pl] = down(y + v.h - 1, N); const int far = std::max(v.h * 5 / 4, H * 3 / 4), near = std::max(v.h, H / 2);
    K0[pl] = pl == 0 ? down(y - H, N) : pl == 2 ? down(y - (v.dir > 0 ? near : far), N) : J0[pl]; K1[pl] = pl == 0 ? down(y + H * 9 / 4, N) : pl == 2 ? down(y + v.h + (v.dir > 0 ? far : near), N) : J1[pl]; const bool none = !v.w || !v.h;
    std::erase_if(map_[pl], [&](auto& k) { int i = (int)(k.first >> 32), j = (int)(uint32_t)k.first; if (!d.all && !none && j >= K0[pl] && j <= K1[pl] && i >= I0[pl] && i <= I1[pl]) return false; this->drop(k.second); return true; }); }
  for (int pl = 0; pl < 4; pl++) {
    if (!v_[pl].w || !v_[pl].h || (pl == 1 && !li)) continue; const int a = I0[pl], b = I1[pl], u = J0[pl], v = J1[pl], keep0 = K0[pl], keep1 = K1[pl]; const bool slides = pl == 0 || pl == 2;
    if (!d.all) {  // whole pixels, or edges blend twice
      struct R { int x0, y0, x1, y1; long area() const { return (long)(x1 - x0) * (y1 - y0); } }; std::vector<R> in;
      for (const Rect& r : d.at[pl]) {
        int x0 = (int)std::floor(r.x * ps) - 1, y0 = (int)std::floor(r.y * ps) - 1, x1 = (int)std::ceil((r.x + r.w) * ps) + 1, y1 = (int)std::ceil((r.y + r.h) * ps) + 1; if (slides) for (int j = std::max(keep0, down(y0, N)); j <= std::min(keep1, down(y1, N)); j++) if (j < u || j > v) for (int i = a; i <= b; i++) if (i * N < x1 && (i + 1) * N > x0) if (auto it = map_[pl].find(key(i, j)); it != map_[pl].end()) { it->second.stale = true; it->second.since = t0; }
        R q{std::max(x0, a * N), std::max(y0, u * N), std::min(x1, (b + 1) * N), std::min(y1, (v + 1) * N)}; if (!slides) { q.x1 = std::min(q.x1, W); q.y1 = std::min(q.y1, H); } if (q.x0 >= q.x1 || q.y0 >= q.y1) continue; in.push_back(q);
      }
      // Few parts: overlapping work is worse than slightly larger work, and beyond a dozen the two that waste least are joined.
      auto join = [](R p, const R& q) { return R{std::min(p.x0, q.x0), std::min(p.y0, q.y0), std::max(p.x1, q.x1), std::max(p.y1, q.y1)}; };
      std::vector<R> out; for (R r : in) { out.push_back(r); for (bool again = true; again;) { again = false; for (size_t i = 0; i + 1 < out.size(); i++) if (R k = join(out[i], out.back()); k.area() <= (out[i].area() + out.back().area()) * 1.15) { out.erase(out.begin() + i); out.back() = k; again = true; break; } }
        if (out.size() < 13) continue; long best = LONG_MAX; size_t bi = 0, bj = 1; for (size_t i = 0; i < out.size(); i++) for (size_t j = i + 1; j < out.size(); j++) if (long w = join(out[i], out[j]).area() - out[i].area() - out[j].area(); w < best) { best = w; bi = i; bj = j; } out[bi] = join(out[bi], out[bj]); out.erase(out.begin() + bj); }
      for (const R& r : out) for (int j = down(r.y0, N); j <= down(r.y1 - 1, N); j++) for (int i = down(r.x0, N), e; i <= down(r.x1 - 1, N); i = e + 1) {
        auto ready = [&](int k) { auto it = map_[pl].find(key(k, j)); return it != map_[pl].end() && it->second.done && !it->second.stale; }; e = i; if (!ready(i)) continue; while (e < down(r.x1 - 1, N) && ready(e + 1)) e++;
        const int x0 = std::max(r.x0, i * N), y0 = std::max(r.y0, j * N), x1 = std::min(r.x1, (e + 1) * N), y1 = std::min(r.y1, (j + 1) * N); draw(pl, x0, y0, x1 - x0, y1 - y0, ps);
      }
    }
    for (int j = u; j <= v; j++) row(pl, j, a, b, ps, false);
  }
  // While it moves, draw what comes next before it is needed.
  bool more = false; float least = 0, most = 0; page_->listRange(least, most);
  for (int pl : {2, 0}) { const View& v = v_[pl]; if (more || t0 - v.movedAt > 1000 || !l || !v.w || !v.h || page_->fullscreenEl) continue; const int y = v.y + v.oy, first = pl ? down(px(least) + v.y, N) : 0, last = pl ? down(px(most) + v.y + v.h - 1, N) : down((int)std::ceil(std::max(l->docH(), l->vh) * ps) - 1, N), reach = pl ? std::max(v.h * 5 / 4, H * 3 / 4) : H * 5 / 4;
    for (int k = 1; !more; k++) { const int f = v.dir > 0 ? J1[pl] + k : J0[pl] - k, g = v.dir > 0 ? J0[pl] - k : J1[pl] + k; const bool far = (v.dir > 0 ? (f * N - y - v.h) : (y - (f + 1) * N)) > reach; if (far) break;
      for (int j : {f, g}) { if (j < first || j > last || j < K0[pl] || j > K1[pl] || (j == g && k * N > v.h / 2)) continue; if (nowMs() - t0 > budget) { more = true; break; } row(pl, j, I0[pl], I1[pl], ps, true); } } }
  Stand st[2]; for (int n = 0; n < 2; n++) { const int pl = n * 2; const View& v = v_[pl]; if (!v.w || !v.h) continue; auto full = [&](int j) { for (int i = I0[pl]; i <= I1[pl]; i++) { auto it = map_[pl].find(key(i, j)); if (it == map_[pl].end() || !it->second.done) return false; } return true; };
    int a = J0[pl], b = J1[pl]; while (a - 1 >= K0[pl] && full(a - 1)) a--; while (b + 1 <= K1[pl] && full(b + 1)) b++; st[n] = {v.x + v.ox, v.y + v.oy, a * N, (b + 1) * N}; }
  if (place) place(st[0], st[1]); else if (host[0]) { CGPoint p = CGPointMake(-st[0].x / points, -st[0].y / points); host[0].position = p; movies.position = p; }
  if (drawn != drew) page_->painted(); shown_ = true; return more;
}
uint32_t Tiles::at(int x, int y) {
  auto px = [&](int pl, int X, int Y) -> uint32_t { auto it = map_[pl].find(key(down(X, N), down(Y, N))); if (it == map_[pl].end()) return 0; Tile& t = it->second; if (!t.px) return t.fill; [t.px lockWithOptions:kIOSurfaceLockReadOnly seed:nullptr]; uint32_t v = ((const uint32_t*)((const char*)t.px.baseAddress + (Y - down(Y, N) * N) * t.px.bytesPerRow))[X - down(X, N) * N]; [t.px unlockWithOptions:kIOSurfaceLockReadOnly seed:nullptr]; return v; };
  for (int pl = 3; pl >= 0; pl--) { const View& v = v_[pl]; if (x < v.x || y < v.y || x >= v.x + v.w || y >= v.y + v.h) continue; uint32_t f = px(pl, x + v.ox, y + v.oy); if (f >> 24 == 255) return f; if (f) return 0; } return 0;
}
// How much of a pixel of the list lies inside the rounded corners that cut it.
float Tiles::cover(int x, int y) const {
  const float r = rim_[4], X = x + .5f, Y = y + .5f; const int on = (int)rim_[5]; if (!on) return 1; const float cx[4] = {rim_[0] + r, rim_[2] - r, rim_[2] - r, rim_[0] + r}, cy[4] = {rim_[1] + r, rim_[1] + r, rim_[3] - r, rim_[3] - r};
  for (int i = 0; i < 4; i++) if (on >> i & 1) { const float dx = i == 1 || i == 2 ? X - cx[i] : cx[i] - X, dy = i > 1 ? Y - cy[i] : cy[i] - Y; if (dx > 0 && dy > 0) return std::clamp(r - hypotf(dx, dy) + .5f, 0.f, 1.f); } return 1;
}
void Tiles::picture(uint32_t* out, int w, int h) {
  for (int pl = 0; pl < 4; pl++) { const View& v = v_[pl]; if (!v.w || !v.h) continue; const int X = v.x + v.ox, Y = v.y + v.oy; for (int j = down(Y, N); j * N < Y + v.h; j++) for (int i = down(X, N); i * N < X + v.w; i++) { auto it = map_[pl].find(key(i, j)); if (it == map_[pl].end()) continue; Tile& t = it->second; if (t.px) [t.px lockWithOptions:kIOSurfaceLockReadOnly seed:nullptr];
    for (int y = std::max(Y, j * N); y < std::min(Y + v.h, (j + 1) * N); y++) { const uint32_t* q = t.px ? (const uint32_t*)((const char*)t.px.baseAddress + (y - j * N) * t.px.bytesPerRow) : nullptr; for (int x = std::max(X, i * N); x < std::min(X + v.w, (i + 1) * N); x++) { const int wx = x - v.ox, wy = y - v.oy; if (wx >= w || wy >= h) continue; uint32_t s = q ? q[x - i * N] : t.fill, &o = out[(size_t)wy * w + wx], a = s >> 24; if (float k = pl == 2 ? cover(wx, wy) : 1; k < 1) { uint32_t q = 0; for (int b = 0; b < 32; b += 8) q |= (uint32_t)std::lround((s >> b & 255) * k) << b; s = q; a = s >> 24; } if (!pl || a == 255) { o = s; continue; } if (!s) continue; uint32_t r = 0; for (int b = 0; b < 32; b += 8) r |= std::min(255u, (s >> b & 255) + ((o >> b & 255) * (255 - a) + 127) / 255) << b; o = r; } }
    if (t.px) [t.px unlockWithOptions:kIOSurfaceLockReadOnly seed:nullptr]; } }
}
}  // namespace facet
