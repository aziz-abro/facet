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
  const int j0 = down(oy_, N) - 1, j1 = down(oy_ + h_ - 1, N) + 1;
  std::erase_if(map_[0], [&](auto& k) { int j = (int)(uint32_t)k.first; if (j >= j0 && j <= j1) return false; this->drop(k.second); return true; }); pool_.clear(); pad_ = {};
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
  if (fresh_ || W != w_ || H != h_) { fresh_ = false; d.all = true; w_ = W; h_ = H; } const long drew = drawn; Layout* l = page_->layout.get(); const int ox = l ? (int)std::lround(l->atX * ps) : 0, oy = l ? (int)std::lround(l->atY * ps) : 0;
  if (oy != oy_ || ox != ox_) { if (!d.all) { movedAt_ = t0; if (oy != oy_) dir_ = oy > oy_ ? 1 : -1; } ox_ = ox; oy_ = oy; }
  const int keep0 = down(oy - H, N), keep1 = down(oy + H * 9 / 4, N), i0 = down(ox, N), i1 = down(ox + W - 1, N), j0 = down(oy, N), j1 = down(oy + H - 1, N);
  for (int pl = 0; pl < 2; pl++) { const int a = pl ? 0 : keep0, b = pl ? down(H - 1, N) : keep1, x0 = pl ? 0 : i0, x1 = pl ? down(W - 1, N) : i1; std::erase_if(map_[pl], [&](auto& k) { int i = (int)(k.first >> 32), j = (int)(uint32_t)k.first; if (!d.all && j >= a && j <= b && i >= x0 && i <= x1) return false; this->drop(k.second); return true; }); }
  for (int pl = 0; pl < 2; pl++) {
    const int a = pl ? 0 : i0, b = pl ? down(W - 1, N) : i1, u = pl ? 0 : j0, v = pl ? down(H - 1, N) : j1;
    if (!d.all) {  // whole pixels, or edges blend twice
      struct R { int x0, y0, x1, y1; long area() const { return (long)(x1 - x0) * (y1 - y0); } }; std::vector<R> in;
      for (const Rect& r : pl ? d.front : d.page) {
        int x0 = (int)std::floor(r.x * ps) - 1, y0 = (int)std::floor(r.y * ps) - 1, x1 = (int)std::ceil((r.x + r.w) * ps) + 1, y1 = (int)std::ceil((r.y + r.h) * ps) + 1; if (!pl) for (int j = std::max(keep0, down(y0, N)); j <= std::min(keep1, down(y1, N)); j++) if (j < u || j > v) for (int i = a; i <= b; i++) if (i * N < x1 && (i + 1) * N > x0) if (auto it = map_[0].find(key(i, j)); it != map_[0].end()) { it->second.stale = true; it->second.since = t0; }
        R q{std::max(x0, a * N), std::max(y0, u * N), std::min(x1, (b + 1) * N), std::min(y1, (v + 1) * N)}; if (pl) { q.x1 = std::min(q.x1, W); q.y1 = std::min(q.y1, H); } if (q.x0 >= q.x1 || q.y0 >= q.y1) continue; in.push_back(q);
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
  bool more = false; if (t0 - movedAt_ < 1000 && l && !page_->fullscreenEl) { const int last = down((int)std::ceil(std::max(l->docH(), l->vh) * ps) - 1, N); for (int k = 1; !more; k++) { const int f = dir_ > 0 ? j1 + k : j0 - k, g = dir_ > 0 ? j0 - k : j1 + k; const bool far = (dir_ > 0 ? (f * N - oy - H) : (oy - (f + 1) * N)) > H * 5 / 4; if (far) break;
    for (int j : {f, g}) { if (j < 0 || j > last || j < keep0 || j > keep1 || (j == g && k * N > H / 2)) continue; if (nowMs() - t0 > budget) { more = true; break; } row(0, j, i0, i1, ps, true); } } }
  if (place) {
    auto full = [&](int j) { for (int i = i0; i <= i1; i++) { auto it = map_[0].find(key(i, j)); if (it == map_[0].end() || !it->second.done) return false; } return true; };
    int a = j0, b = j1; while (a - 1 >= keep0 && full(a - 1)) a--; while (b + 1 <= keep1 && full(b + 1)) b++; place(ox, oy, a * N, (b + 1) * N);
  } else if (host[0]) { CGPoint p = CGPointMake(-ox / points, -oy / points); host[0].position = p; movies.position = p; }
  if (drawn != drew) page_->painted(); shown_ = true; return more;
}
uint32_t Tiles::at(int x, int y) {
  auto px = [&](int pl, int X, int Y) -> uint32_t { auto it = map_[pl].find(key(down(X, N), down(Y, N))); if (it == map_[pl].end()) return 0; Tile& t = it->second; if (!t.px) return t.fill; [t.px lockWithOptions:kIOSurfaceLockReadOnly seed:nullptr]; uint32_t v = ((const uint32_t*)((const char*)t.px.baseAddress + (Y - down(Y, N) * N) * t.px.bytesPerRow))[X - down(X, N) * N]; [t.px unlockWithOptions:kIOSurfaceLockReadOnly seed:nullptr]; return v; };
  uint32_t f = px(1, x, y); return f >> 24 == 255 ? f : f ? 0 : px(0, x + ox_, y + oy_);
}
void Tiles::picture(uint32_t* out, int w, int h) {
  for (int pl = 0; pl < 2; pl++) { const int X = pl ? 0 : ox_, Y = pl ? 0 : oy_; for (int j = down(Y, N); j * N < Y + h; j++) for (int i = down(X, N); i * N < X + w; i++) { auto it = map_[pl].find(key(i, j)); if (it == map_[pl].end()) continue; Tile& t = it->second; if (t.px) [t.px lockWithOptions:kIOSurfaceLockReadOnly seed:nullptr];
    for (int y = std::max(Y, j * N); y < std::min(Y + h, (j + 1) * N); y++) { const uint32_t* q = t.px ? (const uint32_t*)((const char*)t.px.baseAddress + (y - j * N) * t.px.bytesPerRow) : nullptr; for (int x = std::max(X, i * N); x < std::min(X + w, (i + 1) * N); x++) { uint32_t s = q ? q[x - i * N] : t.fill, &o = out[(size_t)(y - Y) * w + (x - X)], a = s >> 24; if (!pl || a == 255) { o = s; continue; } if (!s) continue; uint32_t r = 0; for (int b = 0; b < 32; b += 8) r |= std::min(255u, (s >> b & 255) + ((o >> b & 255) * (255 - a) + 127) / 255) << b; o = r; } }
    if (t.px) [t.px unlockWithOptions:kIOSurfaceLockReadOnly seed:nullptr]; } }
}
}  // namespace facet
