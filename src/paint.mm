#include <map>
#include "paint.h"
#include "net.h"
#import <Accelerate/Accelerate.h>
namespace facet {
static CGRect cg(Rect r) { return CGRectMake(r.x, r.y, r.w, r.h); }
CGPathRef roundedPath(Rect r, const float q[4]) {
  CGMutablePathRef p = CGPathCreateMutable(); float x = r.x, y = r.y, w = r.w, h = r.h;
  CGPathMoveToPoint(p, nullptr, x + q[0], y);
  CGPathAddArcToPoint(p, nullptr, x + w, y, x + w, y + h, q[1]); CGPathAddArcToPoint(p, nullptr, x + w, y + h, x, y + h, q[2]);
  CGPathAddArcToPoint(p, nullptr, x, y + h, x, y, q[3]); CGPathAddArcToPoint(p, nullptr, x, y, x + w, y, q[0]); CGPathCloseSubpath(p);
  return p;
}
bool radii(const Style& s, Rect r, float out[4], float inset = 0) {
  float f = 1; for (int i = 0; i < 4; i++) out[i] = std::max(0.f, s.radius[i].orZero(std::min(r.w, r.h)));
  auto lim = [&](float a, float b, float side) { if (a + b > side && a + b > 0) f = std::min(f, side / (a + b)); };
  lim(out[0], out[1], r.w); lim(out[3], out[2], r.w); lim(out[0], out[3], r.h); lim(out[1], out[2], r.h);
  bool any = false; for (int i = 0; i < 4; i++) { out[i] = std::max(0.f, out[i] * f - inset); any |= out[i] > 0; }
  return any;
}
void Painter::fill(Color c, const Style& s) { if (c.current) c = s.color; CGContextSetRGBFillColor(c_, c.r() / 255., c.g() / 255., c.b() / 255., c.a() / 255.); }
void Painter::glyphs(const Shaped& s, float x, float base) {
  CGContextSetTextMatrix(c_, CGAffineTransformMake(1, 0, 0, -1, x, base));
  for (auto& r : s.runs) CTFontDrawGlyphs(r.font, r.g.data(), r.p.data(), r.g.size(), c_);
}
void Painter::image(CGImageRef im, Rect r) {
  CGContextSaveGState(c_); CGContextTranslateCTM(c_, r.x, r.y + r.h); CGContextScaleCTM(c_, 1, -1);
  CGContextSetInterpolationQuality(c_, kCGInterpolationMedium); CGContextDrawImage(c_, CGRectMake(0, 0, r.w, r.h), im); CGContextRestoreGState(c_);
}
static void drawGradient(CGContextRef c, const Gradient& g, Rect r, Color cur) {
  std::vector<CGFloat> comp, loc; auto st = g.stops; if (st.empty()) return;
  double a = g.angle * M_PI / 180, dx = sin(a), dy = -cos(a); if (g.corner) { double k = g.angle; bool rt = k < 180; bool dn = k > 90 && k < 270; dx = (rt ? 1 : -1) * r.h; dy = (dn ? 1 : -1) * r.w; double l = hypot(dx, dy); dx /= l; dy /= l; }
  double L = g.radial ? hypot(std::max(g.cx, 1 - g.cx) * r.w, std::max(g.cy, 1 - g.cy) * r.h) : fabs(r.w * dx) + fabs(r.h * dy);
  for (auto& s : st) if (s.px && L > 0) s.pos /= L;
  if (FACET_ISNAN(st[0].pos)) st[0].pos = 0; if (FACET_ISNAN(st.back().pos)) st.back().pos = 1;
  for (size_t i = 1; i < st.size(); i++) if (FACET_ISNAN(st[i].pos)) { size_t j = i; while (FACET_ISNAN(st[j].pos)) j++; for (size_t k = i; k < j; k++) st[k].pos = st[i - 1].pos + (st[j].pos - st[i - 1].pos) * (k - i + 1) / (j - i + 1); }
  float m = 0; for (size_t i = 0; i < st.size(); i++) { auto& s = st[i]; Color k = s.c.current ? cur : s.c; if (k.a() == 0) { Color n = i ? st[i - 1].c : i + 1 < st.size() ? st[i + 1].c : k; if (n.current) n = cur; k.v = (n.v & ~255u); }  // premultiplied-style fade
    m = std::clamp(std::max(m, s.pos), 0.f, 1.f); for (double v : {k.r() / 255., k.g() / 255., k.b() / 255., k.a() / 255.}) comp.push_back(v); loc.push_back(m); }
  static CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB); CGGradientRef gr = CGGradientCreateWithColorComponents(cs, comp.data(), loc.data(), loc.size());
  auto o = kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation; double mx = r.x + r.w / 2, my = r.y + r.h / 2;
  if (g.radial) { CGPoint p = {r.x + g.cx * r.w, r.y + g.cy * r.h}; CGContextDrawRadialGradient(c, gr, p, 0, p, L, o); }
  else CGContextDrawLinearGradient(c, gr, {mx - dx * L / 2, my - dy * L / 2}, {mx + dx * L / 2, my + dy * L / 2}, o);
  CGGradientRelease(gr);
}
void Painter::background(const Style& s, Rect r, const std::vector<BgLayer>& ls) {
  for (size_t i = ls.size(); i-- > 0;) {
    auto& L = ls[i]; const Rect box = r; struct Back { Rect& r; Rect b; ~Back() { r = b; } } back{r, box}; if (L.fixed) r = {0, 0, lay_.vw, lay_.vh}; float iw = r.w, ih = r.h; ImageRef im;
    if (!L.url.empty()) { im = img_.get(host_.resolveUrl(L.url)); if (im->state != Image::Ready) continue; iw = im->w; ih = im->h; } else if (!L.grad) continue;
    float w = iw, h = ih;
    if (L.size) { float k = L.size == 1 ? std::max(r.w / iw, r.h / ih) : std::min(r.w / iw, r.h / ih); w = iw * k; h = ih * k; }
    else { bool aw = !L.w.numeric(), ah = !L.h.numeric(); if (!aw) w = L.w.orZero(r.w); if (!ah) h = L.h.orZero(r.h); if (!aw && ah && im) h = w * ih / iw; if (aw && !ah && im) w = h * iw / ih; }
    if (w <= 0 || h <= 0) continue;
    float x = r.x + L.px.px + L.px.pct * (r.w - w), y = r.y + L.py.px + L.py.pct * (r.h - h);
    float x0 = x, y0 = y, x1 = x + w, y1 = y + h;
    if (L.fixed && !im && w >= lay_.vw - .5f && h >= lay_.vh - .5f) { CGContextSaveGState(c_); CGContextClipToRect(c_, cg(box)); drawGradient(c_, *L.grad, {x, y, w, h}, s.color); CGContextRestoreGState(c_); continue; }  // beyond the window its last colours go on, for what is drawn before it slides in
    if (L.fixed) { if (L.repX) x0 = x + std::floor((box.x - x) / w) * w, x1 = box.x + box.w; if (L.repY) y0 = y + std::floor((box.y - y) / h) * h, y1 = box.y + box.h; }
    else { if (L.repX) { x0 = x - std::ceil((x - r.x) / w) * w; x1 = r.x + r.w; } if (L.repY) { y0 = y - std::ceil((y - r.y) / h) * h; y1 = r.y + r.h; } }
    CGImageRef b = im ? img_.bitmap(*im, (int)std::ceil(std::max(w, h) * scale_)) : nullptr; if (im && !b) continue;
    int guard = 0;
    for (float yy = y0; yy < y1 - .01f; yy += h) for (float xx = x0; xx < x1 - .01f; xx += w) { Rect t{xx, yy, w, h}; if (!t.intersects(dmg_) && !L.fixed) continue; if (guard++ > 4000) return; if (b) image(b, t); else { CGContextSaveGState(c_); CGContextClipToRect(c_, cg(t)); drawGradient(c_, *L.grad, t, s.color); CGContextRestoreGState(c_); } }
  }
}
static CGColorSpaceRef colorSpace() { static CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB); return cs; }
// The blurred shadow of a rounded box, as a small picture to stretch: blurring one afresh takes milliseconds.
static CGImageRef shadowTile(const float rad[4], float blur, Color k, int margin, int corner) {
  struct Tile { CGImageRef im; uint64_t used; }; static std::map<std::array<int, 6>, Tile> tiles; static uint64_t clock = 0;
  std::array<int, 6> key{(int)std::lround(blur * 8), (int)k.v}; for (int i = 0; i < 4; i++) key[2 + i] = (int)std::lround(rad[i] * 8); if (auto it = tiles.find(key); it != tiles.end()) { it->second.used = ++clock; return it->second.im; }
  const int n = 2 * (margin + corner) + 1; CGContextRef c = CGBitmapContextCreate(nullptr, n, n, 8, 0, colorSpace(), (uint32_t)kCGImageAlphaPremultipliedFirst | (uint32_t)kCGBitmapByteOrder32Little); if (!c) return nullptr;
  CGContextTranslateCTM(c, 0, n); CGContextScaleCTM(c, 1, -1); CGColorRef col = CGColorCreateSRGB(k.r() / 255., k.g() / 255., k.b() / 255., k.a() / 255.); const float far = 20000; CGContextSetShadowWithColor(c, {-far, 0}, blur, col); CGColorRelease(col);
  float q[4]; std::copy(rad, rad + 4, q); CGPathRef p = roundedPath({margin + far, (float)margin, 2.f * corner + 1, 2.f * corner + 1}, q); CGContextSetRGBFillColor(c, 0, 0, 0, 1); CGContextAddPath(c, p); CGContextFillPath(c); CGPathRelease(p);
  CGImageRef im = CGBitmapContextCreateImage(c); CGContextRelease(c); if (!im) return nullptr;
  if (tiles.size() >= 32) { auto old = std::min_element(tiles.begin(), tiles.end(), [](auto& a, auto& b) { return a.second.used < b.second.used; }); CGImageRelease(old->second.im); tiles.erase(old); }
  tiles[key] = {im, ++clock}; return im;
}
bool Painter::softShadow(Rect o, const float q[4], float blur, Color k) {
  CGAffineTransform t = CGContextGetCTM(c_); if (t.b || t.c || std::fabs(t.a - scale_) > 1e-3 || std::fabs(t.d + scale_) > 1e-3) return false; const float B = blur * scale_; float rad[4], most = 0; for (int i = 0; i < 4; i++) most = std::max(most, rad[i] = q[i] * scale_);
  const int m = (int)std::ceil(B * 1.6f) + 2, c = (int)std::ceil(most) + m; double x0 = std::round(o.x * t.a + t.tx), x1 = std::round((o.x + o.w) * t.a + t.tx), y0 = std::round(-(o.y * t.d + t.ty)), y1 = std::round(-((o.y + o.h) * t.d + t.ty)); if (x1 - x0 < 2 * c || y1 - y0 < 2 * c || c > 700) return false;
  CGImageRef im = shadowTile(rad, B, k, m, c); if (!im) return false; double X[4] = {x0 - m, x0 + c, x1 - c, x1 + m}, Y[4] = {y0 - m, y0 + c, y1 - c, y1 + m}; const int s[4] = {0, m + c, m + c + 1, 2 * (m + c) + 1};
  CGContextSetShouldAntialias(c_, false); CGContextSetInterpolationQuality(c_, kCGInterpolationNone);
  for (int j = 0; j < 3; j++) for (int i = 0; i < 3; i++) {
    Rect d{(float)((X[i] - t.tx) / t.a), (float)((-Y[j] - t.ty) / t.d), (float)((X[i + 1] - X[i]) / t.a), (float)((Y[j + 1] - Y[j]) / -t.d)}; if (d.empty() || !d.intersects(dmg_)) continue;
    if (i == 1 && j == 1) { CGContextSetRGBFillColor(c_, k.r() / 255., k.g() / 255., k.b() / 255., k.a() / 255.); CGContextFillRect(c_, cg(d)); continue; }
    CGImageRef part = CGImageCreateWithImageInRect(im, CGRectMake(s[i], s[j], s[i + 1] - s[i], s[j + 1] - s[j])); if (!part) continue; CGContextSaveGState(c_); CGContextTranslateCTM(c_, d.x, d.y + d.h); CGContextScaleCTM(c_, 1, -1); CGContextDrawImage(c_, CGRectMake(0, 0, d.w, d.h), part); CGContextRestoreGState(c_); CGImageRelease(part);
  }
  CGContextSetShouldAntialias(c_, true); return true;
}
void Painter::decorations(Box* b, Rect r, bool first, bool last) {
  const Style& s = *b->s;
  if (!s.visible || r.w <= 0 || r.h <= 0) return;
  float q[4]; bool round = radii(s, r, q); if (!first) q[0] = q[3] = 0; if (!last) q[1] = q[2] = 0;
  for (size_t i = s.shadows.size(); i-- > 0;) {
    auto& sh = s.shadows[i]; Color k = sh.c.current ? s.color : sh.c; if (!k.a()) continue;
    CGContextSaveGState(c_);
    CGPathRef edge = roundedPath(r, q); CGColorRef col = CGColorCreateSRGB(k.r() / 255., k.g() / 255., k.b() / 255., k.a() / 255.);
    if (sh.inset) {
      CGContextAddPath(c_, edge); CGContextClip(c_);
      Rect in{r.x + sh.x + sh.spread, r.y + sh.y + sh.spread, r.w - 2 * sh.spread, r.h - 2 * sh.spread}; float iq[4]; for (int j = 0; j < 4; j++) iq[j] = std::max(0.f, q[j] - sh.spread);
      CGPathRef hole = roundedPath(in, iq); if (sh.blur > 0) CGContextSetShadowWithColor(c_, {0, 0}, sh.blur * scale_, col);
      CGContextSetFillColorWithColor(c_, col); CGContextAddRect(c_, CGRectInset(cg(r), -50 - sh.blur, -50 - sh.blur)); CGContextAddPath(c_, hole); CGContextEOFillPath(c_); CGPathRelease(hole);
    } else {
      CGContextAddRect(c_, CGRectInset(cg(r), -2000, -2000)); CGContextAddPath(c_, edge); CGContextEOClip(c_);
      Rect o{r.x + sh.x - sh.spread, r.y + sh.y - sh.spread, r.w + 2 * sh.spread, r.h + 2 * sh.spread}; float oq[4]; for (int j = 0; j < 4; j++) oq[j] = q[j] > 0 ? std::max(0.f, q[j] + sh.spread) : 0;
      if (sh.blur > 0 && !k.current && softShadow(o, oq, sh.blur, k)) { CGColorRelease(col); CGPathRelease(edge); CGContextRestoreGState(c_); continue; }
      if (sh.blur > 0) { const float far = 20000; CGContextSetShadowWithColor(c_, {-far * scale_, 0}, sh.blur * scale_, col); o.x += far; CGContextSetRGBFillColor(c_, 0, 0, 0, 1); } else CGContextSetFillColorWithColor(c_, col);
      CGPathRef sp = roundedPath(o, oq); CGContextAddPath(c_, sp); CGContextFillPath(c_); CGPathRelease(sp);
    }
    CGColorRelease(col); CGPathRelease(edge); CGContextRestoreGState(c_);
  }
  Color bg = s.bg.current ? s.color : s.bg; bool bgs = !s.bgLayers.empty() && !s.bgClipText;
  if (bg.a() || bgs) {
    CGContextSaveGState(c_);
    if (round) { CGPathRef p = roundedPath(r, q); CGContextAddPath(c_, p); CGPathRelease(p); if (bgs) CGContextClip(c_); }
    if (bg.a()) { fill(bg, s); if (round && !bgs) CGContextFillPath(c_); else CGContextFillRect(c_, cg(r)); }
    if (bgs) { if (!round) CGContextClipToRect(c_, cg(r)); background(s, {r.x + b->b[3], r.y + b->b[0], r.w - b->b[1] - b->b[3], r.h - b->b[0] - b->b[2]}, s.bgLayers); }
    CGContextRestoreGState(c_);
  }
  float bw[4]; for (int i = 0; i < 4; i++) bw[i] = b->b[i]; if (!first) bw[3] = 0; if (!last) bw[1] = 0;
  if (bw[0] + bw[1] + bw[2] + bw[3] > 0) {
    Color c[4]; for (int i = 0; i < 4; i++) c[i] = s.borderC[i].current ? s.color : s.borderC[i];
    bool same = true; for (int i = 1; i < 4; i++) if (!(c[i] == c[0]) || s.borderS[i] != s.borderS[0] || bw[i] != bw[0]) same = false;
    CGContextSaveGState(c_);
    if (same && s.borderS[0] >= 2) { CGContextSetRGBStrokeColor(c_, c[0].r() / 255., c[0].g() / 255., c[0].b() / 255., c[0].a() / 255.); CGFloat d[2] = {bw[0] * (s.borderS[0] == 2 ? 3 : 1), bw[0] * 2}; CGContextSetLineDash(c_, 0, d, 2); CGContextSetLineWidth(c_, bw[0]); float hw = bw[0] / 2, iq[4]; for (int i = 0; i < 4; i++) iq[i] = std::max(0.f, q[i] - hw); CGPathRef p = roundedPath({r.x + hw, r.y + hw, r.w - 2 * hw, r.h - 2 * hw}, iq); CGContextAddPath(c_, p); CGContextStrokePath(c_); CGPathRelease(p); }
    else {
      Rect in{r.x + bw[3], r.y + bw[0], std::max(0.f, r.w - bw[1] - bw[3]), std::max(0.f, r.h - bw[0] - bw[2])}; float iq[4] = {std::max(0.f, q[0] - std::max(bw[0], bw[3])), std::max(0.f, q[1] - std::max(bw[0], bw[1])), std::max(0.f, q[2] - std::max(bw[2], bw[1])), std::max(0.f, q[3] - std::max(bw[2], bw[3]))};
      if (round) { CGPathRef o = roundedPath(r, q), n = roundedPath(in, iq); CGContextAddPath(c_, o); CGContextAddPath(c_, n); CGPathRelease(o); CGPathRelease(n); CGContextEOClip(c_); }
      if (same && round) { fill(c[0], s); CGContextFillRect(c_, cg(r)); }
      else { CGPoint O[4] = {{r.x, r.y}, {r.x + r.w, r.y}, {r.x + r.w, r.y + r.h}, {r.x, r.y + r.h}}, I[4] = {{in.x, in.y}, {in.x + in.w, in.y}, {in.x + in.w, in.y + in.h}, {in.x, in.y + in.h}};
        for (int i = 0; i < 4; i++) if (bw[i] > 0 && c[i].a()) { fill(c[i], s); int j = (i + 1) % 4; bool plain = bw[j] == 0 && bw[(i + 3) % 4] == 0; if (plain || same) { CGRect e = i == 0 ? CGRectMake(r.x, r.y, r.w, bw[0]) : i == 1 ? CGRectMake(r.x + r.w - bw[1], r.y + (same ? bw[0] : 0), bw[1], r.h - (same ? bw[0] + bw[2] : 0)) : i == 2 ? CGRectMake(r.x, r.y + r.h - bw[2], r.w, bw[2]) : CGRectMake(r.x, r.y + (same ? bw[0] : 0), bw[3], r.h - (same ? bw[0] + bw[2] : 0)); CGContextFillRect(c_, e); } else { CGPoint pts[4] = {O[i], O[j], I[j], I[i]}; CGContextAddLines(c_, pts, 4); CGContextClosePath(c_); CGContextFillPath(c_); } } }
    }
    CGContextRestoreGState(c_);
  }
  if (s.outlineS && s.outlineW > 0) {
    Color k = s.outlineC.current ? s.color : s.outlineC; if (k.a()) { float g = s.outlineOff + s.outlineW / 2; Rect o{r.x - g, r.y - g, r.w + 2 * g, r.h + 2 * g}; float oq[4]; for (int i = 0; i < 4; i++) oq[i] = q[i] > 0 ? std::max(0.f, q[i] + g) : 0;
      CGPathRef p = roundedPath(o, oq); CGContextSetRGBStrokeColor(c_, k.r() / 255., k.g() / 255., k.b() / 255., k.a() / 255.); CGContextSetLineWidth(c_, s.outlineW); CGContextAddPath(c_, p); CGContextStrokePath(c_); CGPathRelease(p); }
  }
}

// ---------------------------------------------------------------- form controls
std::vector<TextLine> controlLines(Element* e, float width, const Str* text) {
  std::vector<TextLine> r; const Style& s = *e->style; const Font* f = fontFor(s); sv t = text ? sv(*text) : sv(e->value);
  if (e->tag != T::textarea) { r.push_back({0, (uint32_t)t.size(), shape(f, t, s.letterSpacing)->width}); return r; }
  size_t st = 0;
  while (true) {
    size_t nl = t.find('\n', st), e2 = nl == sv::npos ? t.size() : nl;
    while (true) {
      sv para = t.substr(st, e2 - st); float w = shape(f, para, s.letterSpacing)->width;
      if (w <= width || para.empty()) { r.push_back({(uint32_t)st, (uint32_t)para.size(), w}); break; }
      size_t n = caretIndex(f, para, width, s.letterSpacing); while (n > 0 && caretX(f, para, n, s.letterSpacing) > width) { n--; while (n > 0 && ((unsigned char)para[n] & 0xC0) == 0x80) n--; }
      size_t sp = para.substr(0, n).rfind(' '); if (sp != sv::npos && sp > 0) n = sp + 1; if (n == 0) decodeUtf8(para, n);
      r.push_back({(uint32_t)st, (uint32_t)n, width}); st += n;
    }
    if (nl == sv::npos) break; st = nl + 1;
  }
  return r;
}
static Rect controlInner(Box* b) { return {b->ax + b->innerX(), b->ay + b->innerY(), b->w - b->edgeW(), b->h - b->edgeH()}; }
float textHeight(Element* e) { Box* b = e->box; return b ? controlLines(e, b->w - b->edgeW()).size() * lineHeightOf(*e->style, fontFor(*e->style)) + b->p[0] + b->p[2] : 0; }
Rect Painter::controlCaret(Element* e) {
  Box* b = e->box; if (!b) return {};
  Rect in = controlInner(b); const Font* f = fontFor(*e->style); float lh = lineHeightOf(*e->style, f); auto L = controlLines(e, in.w); size_t i = 0;
  while (i + 1 < L.size() && (uint32_t)e->selEnd >= L[i + 1].start) i++;
  float x = caretX(f, sv(e->value).substr(L[i].start, L[i].len), std::min<size_t>(e->selEnd - L[i].start, L[i].len), e->style->letterSpacing);
  float y = e->tag == T::textarea ? in.y + i * lh - e->scrollY : in.y + (in.h - lh) / 2;
  return {in.x + x - (e->tag == T::textarea ? 0 : e->scrollX), y + (lh - f->ascent - f->descent) / 2, 1, f->ascent + f->descent};
}
void Painter::control(Box* b, Rect in) {
  Element* e = b->el(); const Style& s = *b->s; const Font* f = fontFor(s); Str type = toLower(e->attrOr(T::type, "text"));
  if (e->tag == T::input && (type == "checkbox" || type == "radio")) {
    if (e->checked) { Rect r = b->rect(); CGContextSetRGBFillColor(c_, .031, .4, 1, 1); if (type == "radio") { CGContextFillEllipseInRect(c_, CGRectInset(cg(r), r.w * .22, r.h * .22)); } else { float q[4] = {2, 2, 2, 2}; CGPathRef p = roundedPath(r, q); CGContextAddPath(c_, p); CGPathRelease(p); CGContextFillPath(c_); CGContextSetRGBStrokeColor(c_, 1, 1, 1, 1); CGContextSetLineWidth(c_, r.w / 7); CGContextMoveToPoint(c_, r.x + r.w * .22, r.y + r.h * .52); CGContextAddLineToPoint(c_, r.x + r.w * .42, r.y + r.h * .72); CGContextAddLineToPoint(c_, r.x + r.w * .78, r.y + r.h * .3); CGContextStrokePath(c_); } }
    return;
  }
  if (type == "range" && e->tag == T::input) { float mn = toFloat(e->attrOr(intern("min")), 0), mx = toFloat(e->attrOr(intern("max")), 100), v = toFloat(e->value, (mn + mx) / 2), p = mx > mn ? (v - mn) / (mx - mn) : 0; CGContextSetRGBFillColor(c_, .8, .8, .8, 1); CGContextFillRect(c_, CGRectMake(in.x, in.y + in.h / 2 - 2, in.w, 4)); CGContextSetRGBFillColor(c_, .1, .46, .95, 1); CGContextFillRect(c_, CGRectMake(in.x, in.y + in.h / 2 - 2, in.w * p, 4)); CGContextFillEllipseInRect(c_, CGRectMake(in.x + (in.w - 12) * p, in.y + in.h / 2 - 6, 12, 12)); return; }
  Str text = e->value; bool secret = type == "password", ph = false; const Style* ts = &s;
  if (e->tag == T::select) { text.clear(); Element* pick = nullptr; for (Node* n = e->first; n; n = n->nextInTree(e)) if (Element* o = n->asElement(); o && o->tag == T::option) { if (!pick || o->checked) pick = o; } if (pick) text = Str(trim(pick->textContent())); CGContextSetRGBStrokeColor(c_, .4, .4, .4, 1); CGContextSetLineWidth(c_, 1.5); float cx = b->ax + b->w - 11, cy = b->ay + b->h / 2; CGContextMoveToPoint(c_, cx - 3.5, cy - 1.5); CGContextAddLineToPoint(c_, cx, cy + 2); CGContextAddLineToPoint(c_, cx + 3.5, cy - 1.5); CGContextStrokePath(c_); }
  if (text.empty() && e->isTextControl()) { text = Str(e->attrOr(T::placeholder)); ph = true; if (e->placeholder) ts = e->placeholder.p; }
  Str vis; if (secret && !ph) { for (size_t i = 0; i < text.size();) { decodeUtf8(text, i); vis += "•"; } } else vis = text;
  bool foc = doc_->focused == e && e->isTextControl();
  CGContextSaveGState(c_); CGContextClipToRect(c_, CGRectInset(cg(in), -1, 0));
  float lh = lineHeightOf(s, f);
  auto mapOff = [&](size_t o) { if (!secret || ph) return o; size_t n = 0, i = 0; while (i < o && i < e->value.size()) { decodeUtf8(e->value, i); n += 3; } return n; };
  if (e->tag == T::textarea) {
    if (ph) { fill(ts->color, *ts); float y = in.y; for (auto& l : controlLines(e, in.w, &vis)) { if (l.len) glyphs(*shape(fontFor(*ts), sv(vis).substr(l.start, l.len), ts->letterSpacing), in.x, y + (lh - f->ascent - f->descent) / 2 + f->ascent); y += lh; } }
    else { auto L = controlLines(e, in.w); int a = std::min(e->selStart, e->selEnd), z = std::max(e->selStart, e->selEnd); e->scrollY = std::clamp(e->scrollY, 0.f, std::max(0.f, L.size() * lh - in.h)); float y = in.y - e->scrollY;
      for (auto& l : L) { sv t = sv(text).substr(l.start, l.len); if (foc && a < z && a < (int)(l.start + l.len + 1) && z > (int)l.start) { float x0 = caretX(f, t, std::clamp<int>(a - l.start, 0, l.len), s.letterSpacing), x1 = caretX(f, t, std::clamp<int>(z - l.start, 0, l.len), s.letterSpacing); CGContextSetRGBFillColor(c_, .7, .84, 1, 1); CGContextFillRect(c_, CGRectMake(in.x + x0, y, std::max(x1 - x0, 4.f), lh)); } fill(s.color, s); if (!t.empty()) glyphs(*shape(f, t, s.letterSpacing), in.x, y + (lh - f->ascent - f->descent) / 2 + f->ascent); y += lh; } }
  } else {
    const Font* tf = fontFor(*ts); auto w = shape(tf, vis, ts->letterSpacing); float y = in.y + (in.h - tf->ascent - tf->descent) / 2, x = in.x;
    if (s.textAlign == TextAlign::Center) x += std::max(0.f, (in.w - w->width) / 2); else if (b->rtl) x += std::max(0.f, in.w - w->width);
    if (e->isTextControl() && !ph) { float cx = caretX(f, vis, mapOff(e->selBack ? e->selStart : e->selEnd), s.letterSpacing); if (foc) { if (cx - e->scrollX > in.w - 2) e->scrollX = cx - in.w + 2; if (cx - e->scrollX < 0) e->scrollX = cx; } if (w->width <= in.w) e->scrollX = 0; x -= e->scrollX;
      if (foc && e->selStart != e->selEnd) { float a = caretX(f, vis, mapOff(e->selBack ? e->selEnd : e->selStart), s.letterSpacing); CGContextSetRGBFillColor(c_, .7, .84, 1, 1); CGContextFillRect(c_, CGRectMake(x + std::min(a, cx), y, std::fabs(a - cx), tf->ascent + tf->descent)); } }
    fill(ts->color, *ts); if (!vis.empty()) glyphs(*w, x, y + tf->ascent);
    if (foc && sel_ && sel_->caretOn && e->selStart == e->selEnd) { float cx = ph ? 0 : caretX(f, vis, mapOff(e->selEnd), s.letterSpacing); fill(s.color, s); CGContextFillRect(c_, CGRectMake(x + cx, y, 1, f->ascent + f->descent)); }
  }
  if (e->tag == T::textarea && foc && sel_ && sel_->caretOn && e->selStart == e->selEnd) { Rect k = controlCaret(e); fill(s.color, s); CGContextFillRect(c_, cg(k)); }
  CGContextRestoreGState(c_);
}

void Painter::replaced(Box* b) {
  Element* e = b->el(); const Style& s = *b->s; if (!e || !s.visible) return;
  Rect in = controlInner(b); if (in.empty()) return;
  if (e->ns == NS::SVG) { CGContextSaveGState(c_); if (s.clips()) CGContextClipToRect(c_, cg(b->padRect())); paintSvg(c_, e, in, scale_, &img_, [&](sv u) { return host_.resolveUrl(u); }); CGContextRestoreGState(c_); return; }
  if (e->tag == T::input || e->tag == T::textarea || e->tag == T::select) { control(b, in); return; }
  if (e->tag == T::iframe) {
    Str u = e->hasAttr(T::src) ? host_.resolveUrl(e->attrOr(T::src)) : "";
    bool hasDoc = e->hasAttr(intern("srcdoc"));
    bool web = sv(u).starts_with("http://") || sv(u).starts_with("https://");
    if ((!web && !hasDoc && (u.empty() || u == "about:blank")) || in.w < 40 || in.h < 24) return;
    bool darkBg = false;
    if (doc_ && doc_->body() && doc_->body()->style && doc_->body()->style->bg.a() > 200) {
      Color bc = doc_->body()->style->bg;
      darkBg = (bc.r() * 0.3 + bc.g() * 0.59 + bc.b() * 0.11) < 128;
    } else if (doc_ && doc_->root() && doc_->root()->style && doc_->root()->style->bg.a() > 200) {
      Color rc = doc_->root()->style->bg;
      darkBg = (rc.r() * 0.3 + rc.g() * 0.59 + rc.b() * 0.11) < 128;
    }
    CGContextSaveGState(c_);
    float rad = std::min({14.f, in.w * 0.2f, in.h * 0.2f});
    float rr[4] = {rad, rad, rad, rad};
    CGPathRef card = roundedPath(in, rr);
    CGContextAddPath(c_, card);
    CGContextClip(c_);
    static CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGFloat gcols[8] = {
      darkBg ? 0.16 : 0.965, darkBg ? 0.175 : 0.976, darkBg ? 0.20 : 0.996, darkBg ? 0.94 : 0.96,
      darkBg ? 0.12 : 0.918, darkBg ? 0.13 : 0.938, darkBg ? 0.155 : 0.973, darkBg ? 0.94 : 0.96
    };
    CGFloat glocs[2] = {0.0, 1.0};
    CGGradientRef grad = CGGradientCreateWithColorComponents(cs, gcols, glocs, 2);
    CGContextDrawLinearGradient(c_, grad, CGPointMake(in.x, in.y), CGPointMake(in.x, in.y + in.h), 0);
    CGGradientRelease(grad);
    CGPathRelease(card);
    // Crisp top-lit specular border.
    Rect innerBorder = {in.x + 0.5f, in.y + 0.5f, std::max(0.f, in.w - 1.f), std::max(0.f, in.h - 1.f)};
    CGPathRef bp = roundedPath(innerBorder, rr);
    CGContextAddPath(c_, bp);
    CGContextSetLineWidth(c_, 1);
    if (darkBg) CGContextSetRGBStrokeColor(c_, 1, 1, 1, 0.16);
    else CGContextSetRGBStrokeColor(c_, 0.12, 0.24, 0.45, 0.14);
    CGContextStrokePath(c_);
    CGPathRelease(bp);
    // Subtle top edge highlight line.
    if (in.w > 48) {
      CGContextSetRGBStrokeColor(c_, 1, 1, 1, darkBg ? 0.14 : 0.85);
      CGContextSetLineWidth(c_, 1);
      CGContextMoveToPoint(c_, in.x + rad, in.y + 1.5f);
      CGContextAddLineToPoint(c_, in.x + in.w - rad, in.y + 1.5f);
      CGContextStrokePath(c_);
    }
    auto drawCentered = [&](sv txt, float sz, int weight, Color col, float yOff) {
      Style ts; ts.fontSize = sz; ts.fontWeight = weight; ts.family = intern("-apple-system,sans-serif");
      const Font* f = fontFor(ts); auto w = shape(f, txt, 0);
      fill(col, ts); glyphs(*w, in.x + std::max(8.f, (in.w - w->width) / 2), in.y + in.h / 2 + yOff);
      return w->width;
    };
    Color titleCol = darkBg ? Color{0xf2f4f8ff} : Color{0x1c1e21ff};
    Color subCol = darkBg ? Color{0xa8b0bdff} : Color{0x5c6470ff};
    bool showPill = web && in.h >= 96 && in.w >= 190;
    drawCentered("Embedded frame not supported in Facet", 13, 600, titleCol, showPill ? -18 : (web ? -10 : -2));
    Str sub = web ? hostOf(u) : "Inline frame";
    if (!sub.empty()) drawCentered(sub, 12, 400, subCol, showPill ? 0 : (web ? 8 : 14));
    if (showPill) {
      sv pillTxt = "Open in Default Browser ↗";
      Style ps; ps.fontSize = 11.5f; ps.fontWeight = 600; ps.family = intern("-apple-system,sans-serif");
      const Font* pf = fontFor(ps); auto pw = shape(pf, pillTxt, 0);
      float pillW = std::min(in.w - 24.f, pw->width + 24.f), pillH = 26.f;
      Rect pr{in.x + (in.w - pillW) / 2, in.y + in.h / 2 + 12.f, pillW, pillH};
      float prr[4] = {13, 13, 13, 13};
      CGPathRef pp = roundedPath(pr, prr);
      CGContextAddPath(c_, pp);
      if (darkBg) CGContextSetRGBFillColor(c_, 0x38 / 255., 0x97 / 255., 0xF0 / 255., 0.22);
      else CGContextSetRGBFillColor(c_, 0x18 / 255., 0x77 / 255., 0xF2 / 255., 0.12);
      CGContextFillPath(c_);
      CGContextAddPath(c_, pp);
      if (darkBg) CGContextSetRGBStrokeColor(c_, 0x62 / 255., 0xB0 / 255., 0xFF / 255., 0.40);
      else CGContextSetRGBStrokeColor(c_, 0x18 / 255., 0x77 / 255., 0xF2 / 255., 0.28);
      CGContextSetLineWidth(c_, 1);
      CGContextStrokePath(c_);
      CGPathRelease(pp);
      fill(darkBg ? Color{0x6fb8ffff} : Color{0x0b63e5ff}, ps);
      glyphs(*pw, pr.x + std::max(8.f, (pr.w - pw->width) / 2), pr.y + 17.f);
    } else if (web && in.h >= 84) {
      drawCentered("Click to open in default browser", 11, 500, darkBg ? Color{0x6fb8ffff} : Color{0x0866ffff}, 26);
    }
    CGContextRestoreGState(c_);
    return;
  }
  float iw = 0, ih = 0; CGImageRef bmp = nullptr; bool flip = false;
  if (e->tag == T::video && host_.paintVideo(e, in)) {  // the movie is a layer behind the page: cut a hole to it
    CGContextSaveGState(c_); float q[4]; if (radii(s, b->rect(), q, std::max(b->b[0], b->b[3]))) { CGPathRef p = roundedPath(b->padRect(), q); CGContextAddPath(c_, p); CGPathRelease(p); CGContextClip(c_); }
    Rect v = in; float vw = 0, vh = 0; if ((s.fit == Fit::Contain || s.fit == Fit::ScaleDown) && host_.videoSize(e, vw, vh) && vw > 0 && vh > 0) { float k = std::min(in.w / vw, in.h / vh); v = {in.x + (in.w - vw * k) / 2, in.y + (in.h - vh * k) / 2, vw * k, vh * k}; }
    CGContextSetBlendMode(c_, kCGBlendModeClear); CGContextFillRect(c_, cg(v)); CGContextRestoreGState(c_); return;
  }
  if (e->tag == T::video) { bmp = host_.elementImage(e, flip); if (bmp) { iw = CGImageGetWidth(bmp); ih = CGImageGetHeight(bmp); } }
  if (e->tag == T::img || (e->tag == T::video && !bmp)) {
    Str src = e->tag == T::img ? imageSource(e) : Str(e->attrOr(T::poster));
    if (src.empty()) return;
    auto [cors, creds] = imageRequestMode(e);
    auto im = img_.get(host_.resolveUrl(src), cors, creds); if (im->state != Image::Ready) return;
    iw = im->w; ih = im->h;
    float k = s.fit == Fit::Cover ? std::max(in.w / iw, in.h / ih) : 1; bmp = img_.bitmap(*im, (int)std::ceil((s.fit == Fit::Cover ? std::max(iw, ih) * k : std::max(in.w, in.h)) * scale_));
  } else if (e->tag == T::canvas) { bmp = host_.elementImage(e, flip); if (bmp) { iw = CGImageGetWidth(bmp); ih = CGImageGetHeight(bmp); } }
  if (!bmp) return;
  Rect r = in;
  if (s.fit != Fit::Fill && iw > 0 && ih > 0) { float a = in.w / iw, c = in.h / ih, k = s.fit == Fit::Cover ? std::max(a, c) : s.fit == Fit::None ? 1 : s.fit == Fit::ScaleDown ? std::min(1.f, std::min(a, c)) : std::min(a, c); r.w = iw * k; r.h = ih * k; r.x = in.x + s.posX.px + s.posX.pct * (in.w - r.w); r.y = in.y + s.posY.px + s.posY.pct * (in.h - r.h); }
  CGContextSaveGState(c_); float q[4];
  if (radii(s, b->rect(), q, std::max(b->b[0], b->b[3]))) { CGPathRef p = roundedPath(b->padRect(), q); CGContextAddPath(c_, p); CGPathRelease(p); CGContextClip(c_); } else if (r.w > in.w + .5f || r.h > in.h + .5f) CGContextClipToRect(c_, cg(in));
  image(bmp, r); CGContextRestoreGState(c_);
}

void Painter::frags(Box* b) {
  for (auto& f : b->frags) if (f.k == Frag::BoxRect) { Style& s = *f.box->s; if (s.bg.a() || !s.bgLayers.empty() || f.box->edgeW() > 0 || s.outlineS || !s.shadows.empty()) decorations(f.box, {b->ax + f.x, b->ay + f.y, f.w, f.h}, f.first, f.last); }
  if (!b->text.empty() && b->s->display == Display::ListItem && b->s->visible) { const Font* f = fontFor(*b->s); auto w = shape(f, b->text, 0); float base = b->lines.empty() ? b->innerY() + f->ascent : b->lines[0].base; if (b->lines.empty()) for (Box* k : b->kids) if (!k->lines.empty()) { base = k->y + k->lines[0].base; break; } fill(b->s->color, *b->s); glyphs(*w, b->ax + b->innerX() - w->width - 7, b->ay + base); }
  for (auto& f : b->frags) {
    if (f.k == Frag::Atomic) { Box* k = f.box; if (!k->s->positioned() && !k->s->stacking()) box(k, true); continue; }
    if (f.k != Frag::Text || !f.s) continue;
    const Style& s = *f.box->s; Rect r{b->ax + f.x, b->ay + f.y, f.w, f.h}; if (!Rect{r.x - 3, r.y - 3, r.w + 6 + s.fontSize * .5f, r.h + 6}.intersects(dmg_)) continue;  // slanted letters and a selection reach a little past the text
    if (!s.visible) continue;
    if (sel_ && f.box->node) if (auto it = sel_->text.find(f.box->node); it != sel_->text.end() && it->second.from < f.start + f.len && it->second.to > f.start) {
      sv t = f.box->text.empty() && f.box->node->isText() ? sv(((CharData*)f.box->node)->data) : sv(f.box->text); t = t.substr(f.start, f.len); const Font* fn = fontFor(s); uint32_t a = std::max(it->second.from, f.start) - f.start, z = std::min(it->second.to, f.start + f.len) - f.start;
      float x0 = caretX(fn, t, a, s.letterSpacing), x1 = caretX(fn, t, z, s.letterSpacing); if (it->second.to > f.start + f.len) x1 += fn->space; Color tc = s.color; bool light = tc.r() * 3 + tc.g() * 6 + tc.b() > 1500; if (light) CGContextSetRGBFillColor(c_, .16, .35, .62, 1); else CGContextSetRGBFillColor(c_, .7, .84, 1, 1); CGContextFillRect(c_, CGRectMake(r.x + x0, r.y, x1 - x0, r.h)); }
    Color col = s.color;
    if (s.bgClipText && !s.bgLayers.empty() && s.bgLayers[0].grad && !s.bgLayers[0].grad->stops.empty()) col = s.bgLayers[0].grad->stops[0].c;
    if (!col.a()) continue;
    if (!s.textShadow.empty()) { CGContextSaveGState(c_); auto& sh = s.textShadow[0]; Color k = sh.c.current ? s.color : sh.c; CGColorRef cc = CGColorCreateSRGB(k.r() / 255., k.g() / 255., k.b() / 255., k.a() / 255.); CGContextSetShadowWithColor(c_, {sh.x * scale_, -sh.y * scale_}, sh.blur * scale_, cc); CGColorRelease(cc); }
    fill(col, s); glyphs(*f.s, r.x, b->ay + f.base);
    if (!s.textShadow.empty()) CGContextRestoreGState(c_);
    bool ul = false, lt = false; for (Box* p = f.box; p; p = p->parent) { if (p->pseudo != 3) { ul |= p->s->underline; lt |= p->s->lineThrough; } if (p->kind == Box::Block && (p->s->display == Display::InlineBlock || p->outOfFlow() || p->parent == nullptr || p == b)) break; }
    if (ul || lt) { float th = std::max(1.f, s.fontSize / 14), y = b->ay + f.base + (lt ? -s.fontSize * .3f : th + 1); size_t n = &f - b->frags.data(); float w = f.w; if (n + 1 < b->frags.size() && b->frags[n + 1].k == Frag::Text && b->frags[n + 1].base == f.base && b->frags[n + 1].x > f.x && b->frags[n + 1].x - f.x - f.w < s.fontSize && b->frags[n + 1].box == f.box) w = b->frags[n + 1].x - f.x; CGContextFillRect(c_, CGRectMake(r.x, y, w, th)); }
  }
}
void Painter::clipTo(Box* b) { Rect r = b->padRect(); float q[4]; if (radii(*b->s, b->rect(), q, std::max(b->b[0], b->b[3]))) { CGPathRef p = roundedPath(r, q); CGContextAddPath(c_, p); CGPathRelease(p); CGContextClip(c_); } else CGContextClipToRect(c_, cg(r)); }
bool Painter::listBar(const Layout& l, const Box* b, Rect& out, float& k) {
  Element* e = b->el(); if (!e || e->noBar || b->s->oy == Overflow::Hidden || b->ch <= b->h + 1 || !(l.steadyBars ? e->hovered : l.bar > 0 && l.barEl == e) || !b->s->scrollsY()) return false; k = .55f * (l.steadyBars ? 1 : l.bar);
  Rect r = b->padRect(); float th = std::max(24.f, r.h * r.h / b->ch), at = e->scrollY / std::max(1.f, b->ch - r.h); if (b->s->column && b->s->reverse) at += 1; const float y = r.y + (r.h - th) * std::clamp(at, 0.f, 1.f); out = {r.x + r.w - 9, y + 2, 6, th - 4}; return true;
}
void Painter::scrollbar(Box* b) {
  Rect r; float k; if (!listBar(lay_, b, r, k)) return; float q[4] = {3, 3, 3, 3}; CGPathRef p = roundedPath(r, q); CGContextSetRGBFillColor(c_, .5, .5, .5, k); CGContextAddPath(c_, p); CGContextFillPath(c_); CGPathRelease(p);
}
void Painter::content(Box* b) {
  if (b->kind == Box::Replaced) { replaced(b); return; } if (b == lay_.list.box && pass_ != Pass::All) return;  // on a plane of its own
  if (!b->inlineCtx) for (Box* k : b->kids) { if (k->kind == Box::Text || (k->pseudo != 3 && (k->s->positioned() || k->s->stacking() || (!k->s->zAuto && k->flexItem)))) continue; box(k, true); }
  frags(b);
}
void Painter::box(Box* b, bool self) {
  if (!b->ink.intersects(dmg_)) return;
  if (self && b->pseudo != 3 && b->rect().intersects({dmg_.x - 60, dmg_.y - 60, dmg_.w + 120, dmg_.h + 120})) decorations(b, b->rect());
  if (b->kind == Box::Block && b->s->clips() && b != lay_.root() && b->pseudo != 3) { if (!b->rect().intersects(dmg_)) return; if (b == lay_.list.box && pass_ != Pass::All) return; CGContextSaveGState(c_); clipTo(b); content(b); scrollbar(b); CGContextRestoreGState(c_); }
  else content(b);
}
void Painter::layer(Box* l, Box* within) {
  if (!l->vis.intersects(dmg_) && l->layers.empty()) return;
  const bool own = l->s->stacking() || (!l->s->zAuto && l->flexItem), mine = pass_ == Pass::All || l->plane == (uint8_t)pass_; if (!mine && (!l->mixed || !own)) return;
  bool saved = false;
  for (Box* c = l->clip; c; c = c->clip) { if (list_ && c == lay_.list.box) break; if (!saved) { CGContextSaveGState(c_); saved = true; } clipTo(c); if (c == within) break; bool in = false; for (Box* p = c; p; p = p->parent) if (p == within) { in = true; break; } if (!in) break; }
  if (!mine) for (Box* k : l->layers) layer(k, l);
  else { Pass was = pass_; if (!l->mixed) pass_ = Pass::All; if (own) ctx(l); else box(l, true); pass_ = was; }
  if (saved) CGContextRestoreGState(c_);
}
void Painter::withFilter(Box* b, const std::function<void()>& fn) {
  auto& fs = b->s->filter; float pad = 0; float most = 0; for (auto& f : fs) if (f.t == FilterOp::Blur) { pad += std::ceil(f.v * 3) + 2; most = std::max(most, f.v); }
  if (fs.size() == 1 && fs[0].t == FilterOp::DropShadow) { auto& sh = fs[0].sh; Color k = sh.c.current ? b->s->color : sh.c; CGContextSaveGState(c_); CGColorRef cc = CGColorCreateSRGB(k.r() / 255., k.g() / 255., k.b() / 255., k.a() / 255.); CGContextSetShadowWithColor(c_, {sh.x * scale_, -sh.y * scale_}, sh.blur * 2 * scale_, cc); CGColorRelease(cc); CGContextBeginTransparencyLayer(c_, nullptr); fn(); CGContextEndTransparencyLayer(c_); CGContextRestoreGState(c_); return; }
  Rect r{b->ink.x - pad, b->ink.y - pad, b->ink.w + 2 * pad, b->ink.h + 2 * pad}; r = r.inter({dmg_.x - pad, dmg_.y - pad, dmg_.w + 2 * pad, dmg_.h + 2 * pad}); r.w = std::ceil(r.x + r.w) - std::floor(r.x); r.h = std::ceil(r.y + r.h) - std::floor(r.y); r.x = std::floor(r.x); r.y = std::floor(r.y);
  if (r.empty()) return;
  struct Keep { float& s; float v; ~Keep() { s = v; } } keep{scale_, scale_}; if (most * scale_ > 12) scale_ = 12 / most;  // a wide blur looks the same drawn small, and costs far less
  size_t W = std::max(1.f, r.w * scale_), H = std::max(1.f, r.h * scale_); static CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  CGContextRef o = CGBitmapContextCreate(nullptr, W, H, 8, 0, cs, (uint32_t)kCGImageAlphaPremultipliedFirst | (uint32_t)kCGBitmapByteOrder32Little); if (!o) return;
  CGContextTranslateCTM(o, 0, H); CGContextScaleCTM(o, W / r.w, -(H / r.h)); CGContextTranslateCTM(o, -r.x, -r.y);
  Rect cut = dmg_; dmg_ = r; std::swap(o, c_); fn(); std::swap(o, c_); dmg_ = cut;  // what lies just outside is blurred in too
  vImage_Buffer v{CGBitmapContextGetData(o), H, W, CGBitmapContextGetBytesPerRow(o)}; float alpha = 1;
  for (auto& f : fs) {
    if (f.t == FilterOp::Blur) { uint32_t k = (uint32_t)(f.v * scale_ * 1.88f) | 1; if (k < 3) continue; std::vector<uint8_t> tmp(v.rowBytes * H); vImage_Buffer t{tmp.data(), H, W, v.rowBytes}; vImageBoxConvolve_ARGB8888(&v, &t, nullptr, 0, 0, k, k, nullptr, kvImageEdgeExtend); vImageBoxConvolve_ARGB8888(&t, &v, nullptr, 0, 0, k, k, nullptr, kvImageEdgeExtend); vImageBoxConvolve_ARGB8888(&v, &t, nullptr, 0, 0, k, k, nullptr, kvImageEdgeExtend); memcpy(v.data, t.data, v.rowBytes * H); continue; }
    if (f.t == FilterOp::Opacity) { alpha *= f.v; continue; } if (f.t == FilterOp::DropShadow) continue;
    float m[9] = {1, 0, 0, 0, 1, 0, 0, 0, 1}, add = 0, a = f.v;  // rows: r g b
    auto lum = [&](float s, float r1, float g1, float b1, float r2, float g2, float b2) { float x[9] = {r1 + r2 * s, g1 - g1 * s, b1 - b1 * s, r1 - r1 * s, g1 + g2 * s, b1 - b1 * s, r1 - r1 * s, g1 - g1 * s, b1 + b2 * s}; std::copy(x, x + 9, m); };
    switch (f.t) {
      case FilterOp::Brightness: m[0] = m[4] = m[8] = a; break; case FilterOp::Contrast: m[0] = m[4] = m[8] = a; add = .5f - .5f * a; break;
      case FilterOp::Invert: a = std::min(a, 1.f); m[0] = m[4] = m[8] = 1 - 2 * a; add = a; break;
      case FilterOp::Saturate: lum(a, .213f, .715f, .072f, .787f, .285f, .928f); break; case FilterOp::Grayscale: lum(1 - std::min(a, 1.f), .2126f, .7152f, .0722f, .7874f, .2848f, .9278f); break;
      case FilterOp::Sepia: { float k = 1 - std::min(a, 1.f); float x[9] = {.393f + .607f * k, .769f - .769f * k, .189f - .189f * k, .349f - .349f * k, .686f + .314f * k, .168f - .168f * k, .272f - .272f * k, .534f - .534f * k, .131f + .869f * k}; std::copy(x, x + 9, m); break; }
      case FilterOp::HueRotate: { float h = a * M_PI / 180, C = cos(h), S = sin(h); float x[9] = {.213f + C * .787f - S * .213f, .715f - C * .715f - S * .715f, .072f - C * .072f + S * .928f, .213f - C * .213f + S * .143f, .715f + C * .285f + S * .140f, .072f - C * .072f - S * .283f, .213f - C * .213f - S * .787f, .715f - C * .715f + S * .715f, .072f + C * .928f + S * .072f}; std::copy(x, x + 9, m); break; }
      default: break;
    }
    for (size_t y = 0; y < H; y++) { uint8_t* p = (uint8_t*)v.data + y * v.rowBytes; for (size_t x = 0; x < W; x++, p += 4) { float A = p[3]; if (!A) continue; float B = p[0], G = p[1], R = p[2], t = add * A; auto put = [&](float q) { return (uint8_t)std::clamp(q + .5f, 0.f, A); }; p[2] = put(m[0] * R + m[1] * G + m[2] * B + t); p[1] = put(m[3] * R + m[4] * G + m[5] * B + t); p[0] = put(m[6] * R + m[7] * G + m[8] * B + t); } }
  }
  CGImageRef im = CGBitmapContextCreateImage(o); CGContextRelease(o); CGContextSaveGState(c_); CGContextSetAlpha(c_, alpha); image(im, r); CGContextRestoreGState(c_); CGImageRelease(im);
}
void Painter::ctx(Box* b) {
  const Style& s = *b->s; bool isRoot = b == lay_.root();
  if (s.opacity <= 0 && !isRoot) return;
  if (!isRoot && !b->vis.intersects(dmg_) && b->layers.empty()) return;
  float q[6]; bool tf = !isRoot && Layout::xform(b, q), clipP = s.clipShape != 0 && !isRoot, grp = s.opacity < 1 && !isRoot, mask = s.masked() && !isRoot;
  Rect keep = dmg_;
  if (tf || clipP || grp || mask) CGContextSaveGState(c_);
  if ((grp || mask) && !b->vis.empty()) { Rect v = b->vis.inter(dmg_); if (v.empty()) { CGContextRestoreGState(c_); return; } float x = std::floor(v.x) - 1, y = std::floor(v.y) - 1; v = Rect{x, y, std::ceil(v.x + v.w) + 1 - x, std::ceil(v.y + v.h) + 1 - y}.inter(dmg_); CGContextClipToRect(c_, cg(v)); dmg_ = v; }  // a see-through group needs a copy of its area only
  if (tf) {
    CGAffineTransform m = CGAffineTransformMake(q[0], q[1], q[2], q[3], q[4], q[5]);
    if (std::fabs(m.a * m.d - m.b * m.c) < 1e-6) { CGContextRestoreGState(c_); return; }
    CGContextConcatCTM(c_, m); CGRect d = CGRectApplyAffineTransform(cg(dmg_), CGAffineTransformInvert(m)); dmg_ = {(float)d.origin.x, (float)d.origin.y, (float)d.size.width, (float)d.size.height};
  }
  if (clipP) {
    Rect r = b->rect();
    if (s.clipShape == 1) {
      float t = s.clipArgs[0].orZero(r.h), R = s.clipArgs[1].orZero(r.w), B = s.clipArgs[2].orZero(r.h), L = s.clipArgs[3].orZero(r.w);
      CGContextClipToRect(c_, CGRectMake(r.x + L, r.y + t, std::max(0.f, r.w - L - R), std::max(0.f, r.h - t - B)));
    } else {
      CGContextAddEllipseInRect(c_, cg(Layout::circleClip(s, r))); CGContextClip(c_);
    }
  }
  if (grp) CGContextSetAlpha(c_, s.opacity);
  if (grp || mask) { Rect t = dmg_; CGContextBeginTransparencyLayerWithRect(c_, cg(t), nullptr); }
  auto body = [&] {
    if (!isRoot && b->ink.intersects(dmg_) && b->pseudo != 3) { bool clip = b->kind == Box::Block && s.clips(); decorations(b, b->rect()); size_t i = 0;
      for (; i < b->layers.size() && b->layers[i]->s->z < 0; i++) layer(b->layers[i], b);
      if (clip) { CGContextSaveGState(c_); clipTo(b); } content(b); if (clip) { CGContextRestoreGState(c_); }
      for (; i < b->layers.size(); i++) layer(b->layers[i], b);
      if (clip && (b != lay_.list.box || pass_ == Pass::All)) scrollbar(b);
    } else { size_t i = 0; for (; i < b->layers.size() && b->layers[i]->s->z < 0; i++) layer(b->layers[i], b); if (isRoot) content(b); for (; i < b->layers.size(); i++) layer(b->layers[i], b); }
  };
  if (!s.filter.empty() && !isRoot) withFilter(b, body); else body();
  if (mask) { CGContextSetBlendMode(c_, kCGBlendModeDestinationIn); CGContextBeginTransparencyLayerWithRect(c_, cg(dmg_), nullptr); CGContextSetBlendMode(c_, kCGBlendModeNormal); background(s, b->rect(), s.maskLayers); CGContextEndTransparencyLayer(c_); }
  if (grp || mask) CGContextEndTransparencyLayer(c_);
  if (tf || clipP || grp || mask) CGContextRestoreGState(c_);
  dmg_ = keep;
}
bool Painter::caretRect(Node* n, uint32_t off, Rect& out) {
  if (n->isText() && n->box) {
    Box* c = n->box->parent; while (c && c->kind == Box::Inline) c = c->parent; if (!c) return false;
    const Frag* best = nullptr; for (auto& f : c->frags) if (f.box == n->box && f.k == Frag::Text && f.start <= off) best = &f;
    if (!best) for (auto& f : c->frags) if (f.box == n->box && f.k == Frag::Text) { best = &f; break; }
    const Font* fn = fontFor(*n->box->s);
    if (!best) { out = {c->ax + c->innerX(), c->ay + c->innerY(), 1, fn->ascent + fn->descent}; return true; }
    sv t = sv(((CharData*)n)->data).substr(best->start, best->len); float x = caretX(fn, t, std::min<uint32_t>(off - std::min(off, best->start), best->len), n->box->s->letterSpacing); if (off > best->start + best->len) x += fn->space * (off - best->start - best->len);
    out = {c->ax + best->x + x, c->ay + best->y, 1, best->h}; return true;
  }
  if (Element* e = n->asElement()) { Node* k = e->first; for (uint32_t i = 0; k && i < off; i++) k = k->next; if (k && k->isText()) return caretRect(k, 0, out); Box* b = e->box; if (!b) return false; if (k && k->isElement() && ((Element*)k)->tag != T::br && ((Element*)k)->box) return caretRect(k, 0, out); if (b->br || b->kind == Box::Inline) { b = b->parent; while (b && b->kind == Box::Inline) b = b->parent; if (!b) return false; } const Font* f = fontFor(*b->s); float lh = lineHeightOf(*b->s, f); out = {b->ax + b->innerX(), b->ay + b->innerY() + (lh - f->ascent - f->descent) / 2, 1, f->ascent + f->descent}; return true; }
  return false;
}
void Painter::paint(Rect d, const PaintSelection* sel, Pass pass) {
  dmg_ = d; sel_ = sel; pass_ = pass; Box* r = lay_.root(); Box* top = doc_->fullscreen ? doc_->fullscreen->box : nullptr;
  CGContextSaveGState(c_); CGContextClipToRect(c_, cg(d)); CGContextSetShouldSmoothFonts(c_, false);
  if ((pass == Pass::Page || pass == Pass::All) && !top) {  // The canvas takes the root's background, or the body's when the root has none.
    const Style* bg = r ? r->s : nullptr; if (bg && !bg->bg.a() && bg->bgLayers.empty()) if (Element* b = doc_->body(); b && b->style) bg = b->style.p;
    CGContextSetRGBFillColor(c_, 1, 1, 1, 1); CGContextFillRect(c_, cg(d));
    if (bg && bg->bg.a()) { fill(bg->bg, *bg); CGContextFillRect(c_, cg(d)); }
  }
  Layout::List& li = lay_.list; if (top && pass != Pass::Front && pass != Pass::All) { CGContextRestoreGState(c_); return; }
  if (top) { CGContextSetRGBFillColor(c_, 0, 0, 0, 1); CGContextFillRect(c_, cg(d)); pass_ = Pass::All; ctx(top); }
  else if (pass == Pass::List) { if (li.box) { pass_ = Pass::All; list_ = true; for (size_t i = 0; i < li.before; i++) layer(li.rides[i], li.box); Box* b = li.box; if (!b->inlineCtx) for (Box* k : b->kids) if (k->kind != Box::Text && (k->pseudo == 3 || !k->layered)) box(k, true); frags(b); for (size_t i = li.before; i < li.rides.size(); i++) layer(li.rides[i], li.box); list_ = false; } }
  else if (r && (pass == Pass::Under || pass == Pass::Front)) for (Box* l : r->layers) layer(l, r); else if (r) ctx(r);
  if (sel && sel->caretOn && sel->caretNode) { Rect k; if (caretRect(sel->caretNode, sel->caretOff, k)) { Element* e = sel->caretNode->isElement() ? (Element*)sel->caretNode : sel->caretNode->parentElement(); if (e && e->style && (pass == Pass::All || top || (e->box && lay_.inside(e->box) == (uint8_t)pass))) { fill(e->style->color, *e->style); CGContextFillRect(c_, cg(k)); } } }
  if (pass == Pass::All) drawBar();
  CGContextRestoreGState(c_);
}
bool Painter::windowBar(const Layout& l, Document* d, Rect& out, float& k) {
  if (d->fullscreen || l.docH() <= l.vh + 1 || hidesBar(d) || !(l.steadyBars || (l.bar > 0 && !l.barEl))) return false;
  float H = l.vh, th = std::max(30.f, H * H / l.docH()), y = (H - th) * l.scrollY / std::max(1.f, l.maxScrollY()); out = {l.vw - 10, y + 2, 7, th - 4}; k = l.steadyBars ? .5f : .6f * l.bar; return true;
}
void Painter::drawBar() { Rect r; float k; if (!windowBar(lay_, doc_, r, k)) return; float q[4] = {3.5, 3.5, 3.5, 3.5}; CGPathRef p = roundedPath(r, q); CGContextSetRGBFillColor(c_, .5, .5, .5, k); CGContextAddPath(c_, p); CGContextFillPath(c_); CGPathRelease(p); }
}  // namespace facet
