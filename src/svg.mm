#include "css.h"
#include "html.h"
#include "paint.h"
namespace facet {
// ---------------------------------------------------------------- path data
namespace {
struct PathParser {
  sv s; size_t i = 0;
  void sep() { while (i < s.size() && (isSpace(s[i]) || s[i] == ',')) i++; }
  bool num(double& o) { sep(); float f; size_t n = parseNumber(s.substr(i), f); if (!n) return false; if (n > 1 && s[i + n - 1] == '.' ) {} i += n; o = f; return true; }
  bool flag(bool& o) { sep(); if (i < s.size() && (s[i] == '0' || s[i] == '1')) { o = s[i++] == '1'; return true; } return false; }
};
void arc(CGMutablePathRef p, double x1, double y1, double rx, double ry, double phi, bool large, bool sweep, double x2, double y2) {
  if (rx == 0 || ry == 0) { CGPathAddLineToPoint(p, nullptr, x2, y2); return; }
  if (x1 == x2 && y1 == y2) return;
  rx = fabs(rx); ry = fabs(ry); phi *= M_PI / 180;
  double cp = cos(phi), sp = sin(phi), dx = (x1 - x2) / 2, dy = (y1 - y2) / 2, xp = cp * dx + sp * dy, yp = -sp * dx + cp * dy;
  double l = xp * xp / (rx * rx) + yp * yp / (ry * ry); if (l > 1) { rx *= sqrt(l); ry *= sqrt(l); }
  double n = rx * rx * ry * ry - rx * rx * yp * yp - ry * ry * xp * xp, q = sqrt(std::max(0.0, n / (rx * rx * yp * yp + ry * ry * xp * xp))) * (large == sweep ? -1 : 1);
  double cxp = q * rx * yp / ry, cyp = -q * ry * xp / rx, cx = cp * cxp - sp * cyp + (x1 + x2) / 2, cy = sp * cxp + cp * cyp + (y1 + y2) / 2;
  double t1 = atan2((yp - cyp) / ry, (xp - cxp) / rx), t2 = atan2((-yp - cyp) / ry, (-xp - cxp) / rx), dt = t2 - t1;
  if (sweep && dt < 0) dt += 2 * M_PI; if (!sweep && dt > 0) dt -= 2 * M_PI;
  int seg = std::max(1, (int)ceil(fabs(dt) / (M_PI / 2) - 1e-9)); double d = dt / seg, k = 4.0 / 3 * tan(d / 4);
  auto pt = [&](double a, double b) { return CGPointMake(cx + cp * rx * a - sp * ry * b, cy + sp * rx * a + cp * ry * b); };
  for (int i = 0; i < seg; i++) { double a = t1 + i * d, b = a + d; CGPoint c1 = pt(cos(a) - k * sin(a), sin(a) + k * cos(a)), c2 = pt(cos(b) + k * sin(b), sin(b) - k * cos(b)), e = pt(cos(b), sin(b)); CGPathAddCurveToPoint(p, nullptr, c1.x, c1.y, c2.x, c2.y, e.x, e.y); }
}
}
CGPathRef svgPath(sv d) {
  static std::unordered_map<Str, CGPathRef> cache;
  Str key(d);
  if (auto it = cache.find(key); it != cache.end()) return it->second;
  if (cache.size() > 4000) { for (auto& [k, v] : cache) CGPathRelease(v); cache.clear(); }
  CGMutablePathRef p = CGPathCreateMutable();
  PathParser q{d}; char cmd = 0, prev = 0; double x = 0, y = 0, sx = 0, sy = 0, cx = 0, cy = 0; bool open = false;
  auto ensure = [&] { if (!open) { CGPathMoveToPoint(p, nullptr, x, y); open = true; } };
  while (true) {
    q.sep();
    if (q.i >= d.size()) break;
    if (isAlpha(d[q.i])) cmd = d[q.i++]; else if (cmd == 'M') cmd = 'L'; else if (cmd == 'm') cmd = 'l'; else if (!cmd || cmd == 'Z' || cmd == 'z') break;
    bool r = cmd >= 'a'; double a, b, c, e, f, g; double ox = r ? x : 0, oy = r ? y : 0;
    switch (cmd | 32) {
      case 'm': if (!q.num(a) || !q.num(b)) goto done; x = sx = ox + a; y = sy = oy + b; CGPathMoveToPoint(p, nullptr, x, y); open = true; break;
      case 'l': if (!q.num(a) || !q.num(b)) goto done; ensure(); x = ox + a; y = oy + b; CGPathAddLineToPoint(p, nullptr, x, y); break;
      case 'h': if (!q.num(a)) goto done; ensure(); x = ox + a; CGPathAddLineToPoint(p, nullptr, x, y); break;
      case 'v': if (!q.num(a)) goto done; ensure(); y = oy + a; CGPathAddLineToPoint(p, nullptr, x, y); break;
      case 'c': if (!q.num(a) || !q.num(b) || !q.num(c) || !q.num(e) || !q.num(f) || !q.num(g)) goto done; ensure(); CGPathAddCurveToPoint(p, nullptr, ox + a, oy + b, ox + c, oy + e, ox + f, oy + g); cx = ox + c; cy = oy + e; x = ox + f; y = oy + g; break;
      case 's': { if (!q.num(c) || !q.num(e) || !q.num(f) || !q.num(g)) goto done; ensure(); bool sm = (prev | 32) == 'c' || (prev | 32) == 's'; double x1 = sm ? 2 * x - cx : x, y1 = sm ? 2 * y - cy : y; CGPathAddCurveToPoint(p, nullptr, x1, y1, ox + c, oy + e, ox + f, oy + g); cx = ox + c; cy = oy + e; x = ox + f; y = oy + g; break; }
      case 'q': if (!q.num(a) || !q.num(b) || !q.num(f) || !q.num(g)) goto done; ensure(); cx = ox + a; cy = oy + b; x = ox + f; y = oy + g; CGPathAddQuadCurveToPoint(p, nullptr, cx, cy, x, y); break;
      case 't': { if (!q.num(f) || !q.num(g)) goto done; ensure(); bool sm = (prev | 32) == 'q' || (prev | 32) == 't'; cx = sm ? 2 * x - cx : x; cy = sm ? 2 * y - cy : y; x = ox + f; y = oy + g; CGPathAddQuadCurveToPoint(p, nullptr, cx, cy, x, y); break; }
      case 'a': { bool lg, sw; if (!q.num(a) || !q.num(b) || !q.num(c) || !q.flag(lg) || !q.flag(sw) || !q.num(f) || !q.num(g)) goto done; ensure(); arc(p, x, y, a, b, c, lg, sw, ox + f, oy + g); x = ox + f; y = oy + g; break; }
      case 'z': if (open) CGPathCloseSubpath(p); x = sx; y = sy; open = false; break;
      default: goto done;
    }
    prev = cmd;
  }
done:
  cache[key] = p;
  return p;
}
CGAffineTransform svgTransform(sv t) {
  CGAffineTransform m = CGAffineTransformIdentity;
  size_t i = 0;
  while (i < t.size()) {
    while (i < t.size() && !isAlpha(t[i])) i++;
    size_t b = i; while (i < t.size() && isAlpha(t[i])) i++;
    sv fn = t.substr(b, i - b); size_t o = t.find('(', i), c = t.find(')', i);
    if (o == sv::npos || c == sv::npos) break;
    PathParser q{t.substr(o + 1, c - o - 1)}; double v[6] = {}; int n = 0; while (n < 6 && q.num(v[n])) n++;
    i = c + 1; CGAffineTransform x = CGAffineTransformIdentity;
    if (fn == "translate") x = CGAffineTransformMakeTranslation(v[0], v[1]);
    else if (fn == "scale") x = CGAffineTransformMakeScale(v[0], n > 1 ? v[1] : v[0]);
    else if (fn == "rotate") { x = CGAffineTransformMakeTranslation(v[1], v[2]); x = CGAffineTransformRotate(x, v[0] * M_PI / 180); x = CGAffineTransformTranslate(x, -v[1], -v[2]); }
    else if (fn == "matrix") x = CGAffineTransformMake(v[0], v[1], v[2], v[3], v[4], v[5]);
    else if (fn == "skewX") x = CGAffineTransformMake(1, 0, tan(v[0] * M_PI / 180), 1, 0, 0); else if (fn == "skewY") x = CGAffineTransformMake(1, tan(v[0] * M_PI / 180), 0, 1, 0, 0);
    m = CGAffineTransformConcat(x, m);
  }
  return m;
}

namespace {
struct Svg {
  CGContextRef c; Document* doc; float vw, vh, scale; ImageCache* img; const std::function<Str(sv)>& url; int depth = 0, budget = 2000;
  float len(sv v, float base, float d = 0) { v = trim(v); float f; size_t n = parseNumber(v, f); if (!n) return d; return n < v.size() && v[n] == '%' ? f / 100 * base : f; }
  float at(Element* e, Atom a, float base, float d = 0) { return len(e->attrOr(a), base, d); }
  Element* ref(sv u) { size_t h = u.find('#'); if (h == sv::npos) return nullptr; u = u.substr(h + 1); u = u.substr(0, u.find_first_of(")'\"")); auto it = doc->ids.find(intern(u)); return it == doc->ids.end() || it->second.empty() ? nullptr : it->second[0]; }
  CGPathRef shapeOf(Element* e) CF_RETURNS_RETAINED {
    Atom t = e->tag;
    if (t == T::path) { auto* d = e->attr(T::d); return d ? CGPathCreateCopy(svgPath(*d)) : nullptr; }
    CGMutablePathRef p = CGPathCreateMutable(); float dg = std::sqrt((vw * vw + vh * vh) / 2);
    if (t == T::circle) { float r = at(e, T::r, dg), x = at(e, T::cx, vw), y = at(e, T::cy, vh); CGPathAddEllipseInRect(p, nullptr, CGRectMake(x - r, y - r, 2 * r, 2 * r)); }
    else if (t == T::ellipse) { float rx = at(e, T::rx, vw), ry = at(e, T::ry, vh), x = at(e, T::cx, vw), y = at(e, T::cy, vh); CGPathAddEllipseInRect(p, nullptr, CGRectMake(x - rx, y - ry, 2 * rx, 2 * ry)); }
    else if (t == T::rect) { float w = at(e, T::width, vw), h = at(e, T::height, vh), rx = at(e, T::rx, vw, -1), ry = at(e, T::ry, vh, -1); if (rx < 0) rx = std::max(ry, 0.f); if (ry < 0) ry = rx; rx = std::min(rx, w / 2); ry = std::min(ry, h / 2); if (w > 0 && h > 0) CGPathAddRoundedRect(p, nullptr, CGRectMake(at(e, T::x, vw), at(e, T::y, vh), w, h), rx, ry); }
    else if (t == T::line) { CGPathMoveToPoint(p, nullptr, at(e, T::x1, vw), at(e, T::y1, vh)); CGPathAddLineToPoint(p, nullptr, at(e, T::x2, vw), at(e, T::y2, vh)); }
    else if (t == T::polygon || t == T::polyline) { PathParser q{e->attrOr(T::points)}; double x, y; bool f = true; while (q.num(x) && q.num(y)) { f ? CGPathMoveToPoint(p, nullptr, x, y) : CGPathAddLineToPoint(p, nullptr, x, y); f = false; } if (t == T::polygon && !f) CGPathCloseSubpath(p); }
    else { CGPathRelease(p); return nullptr; }
    return p;
  }
  static CGAffineTransform xform(Element* e) {
    CGAffineTransform m = e->hasAttr(T::transform) ? svgTransform(e->attrOr(T::transform)) : CGAffineTransformIdentity;
    if (e->style && e->tag != T::svg) for (auto& o : e->style->transform) { if (o.t == TOp::Translate) m = CGAffineTransformTranslate(m, o.x.orZero(0), o.y.orZero(0)); else if (o.t == TOp::Scale) m = CGAffineTransformScale(m, o.a, o.b); }
    return m;
  }
  void addShapes(Element* e, CGMutablePathRef in, std::vector<CGPathRef>* cut, CGAffineTransform m) {
    for (Element* k = e->firstElementChild(); k; k = k->nextElement()) {
      CGAffineTransform t = CGAffineTransformConcat(xform(k), m);
      if (k->tag == T::g) { addShapes(k, in, cut, t); continue; }
      if (k->tag == T::use) { if (Element* r = ref(k->attrOr(T::href, k->attrOr(T::xlinkHref)))) if (CGPathRef p = shapeOf(r)) { CGPathAddPath(in, &t, p); CGPathRelease(p); } continue; }
      CGPathRef p = shapeOf(k); if (!p) continue;
      if (!cut) { CGPathAddPath(in, &t, p); CGPathRelease(p); continue; }
      if (!k->style) { CGPathAddPath(in, &t, p); CGPathRelease(p); continue; }
      const Style& ks = *k->style;
      if (ks.display == Display::None || ks.opacity <= 0) { CGPathRelease(p); continue; }
      if (k->tag != T::line && ks.fill.k != 0 && ks.fillOpacity > 0) {
        if (ks.fill.k == 2) CGPathAddPath(in, &t, p);
        else {
          Color fc = ks.fill.c.current ? ks.color : ks.fill.c;
          if (fc.a() > 0) {
            if ((fc.v >> 8) == 0) cut->push_back(CGPathCreateCopyByTransformingPath(p, &t));
            else CGPathAddPath(in, &t, p);
          }
        }
      }
      if (ks.stroke.k != 0 && ks.strokeWidth > 0 && ks.strokeOpacity > 0) {
        Color sc = ks.stroke.k == 1 ? (ks.stroke.c.current ? ks.color : ks.stroke.c) : Color{0xffffffff};
        if (ks.stroke.k == 2 || sc.a() > 0) {
          CGPathRef sp = CGPathCreateCopyByStrokingPath(p, nullptr, ks.strokeWidth, (CGLineCap)ks.lineCap, (CGLineJoin)ks.lineJoin, 10);
          if (sp) {
            if (ks.stroke.k == 1 && (sc.v >> 8) == 0) cut->push_back(CGPathCreateCopyByTransformingPath(sp, &t));
            else CGPathAddPath(in, &t, sp);
            CGPathRelease(sp);
          }
        }
      }
      CGPathRelease(p);
    }
  }
  void clipWith(Element* m, bool mask, CGRect bbox) {
    CGMutablePathRef in = CGPathCreateMutable(); std::vector<CGPathRef> cut;
    CGAffineTransform base = CGAffineTransformIdentity;
    if (m->attrOr(intern("maskContentUnits")) == "objectBoundingBox" || m->attrOr(intern("clipPathUnits")) == "objectBoundingBox") base = CGAffineTransformMake(bbox.size.width, 0, 0, bbox.size.height, bbox.origin.x, bbox.origin.y);
    addShapes(m, in, mask ? &cut : nullptr, base);
    CGContextAddPath(c, in); CGPathRelease(in); CGContextClip(c);
    for (CGPathRef p : cut) { CGContextAddRect(c, CGRectInfinite.size.width > 0 ? CGRectMake(-1e5, -1e5, 2e5, 2e5) : CGRectZero); CGContextAddPath(c, p); CGContextEOClip(c); CGPathRelease(p); }
  }
  void setFill(Color col, Style& s, float op) { if (col.current) col = s.color; CGContextSetRGBFillColor(c, col.r() / 255., col.g() / 255., col.b() / 255., col.a() / 255. * op); }
  void gradient(Element* g, CGRect bb, float op) {
    std::vector<CGFloat> comp, loc; Element* src = g;
    for (int i = 0; i < 4 && src && !src->firstElementChild(); i++) src = ref(src->attrOr(T::href, src->attrOr(T::xlinkHref)));
    if (!src) return;
    for (Element* s = src->firstElementChild(); s; s = s->nextElement()) if (s->tag == T::stop) {
      Color col = s->style ? s->style->stopColor : Color{255}; if (col.current && s->style) col = s->style->color; float so = s->style ? s->style->stopOpacity : 1;
      for (double v : {col.r() / 255., col.g() / 255., col.b() / 255., col.a() / 255. * so * op}) comp.push_back(v);
      loc.push_back(std::clamp(len(s->attrOr(T::offset), 1), 0.f, 1.f));
    }
    if (loc.empty()) return;
    static CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGGradientRef gr = CGGradientCreateWithColorComponents(cs, comp.data(), loc.data(), loc.size());
    bool user = g->attrOr(T::gradientUnits) == "userSpaceOnUse"; float bw = user ? vw : 1, bh = user ? vh : 1;
    CGContextSaveGState(c);
    if (!user) CGContextConcatCTM(c, CGAffineTransformMake(bb.size.width, 0, 0, bb.size.height, bb.origin.x, bb.origin.y));
    if (g->hasAttr(T::gradientTransform)) CGContextConcatCTM(c, svgTransform(g->attrOr(T::gradientTransform)));
    auto o = kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation;
    if (g->tag == T::radialGradient) { CGPoint p = {at(g, T::cx, bw, bw / 2), at(g, T::cy, bh, bh / 2)}; CGContextDrawRadialGradient(c, gr, p, 0, p, at(g, T::r, bw, bw / 2), o); }
    else CGContextDrawLinearGradient(c, gr, {at(g, T::x1, bw), at(g, T::y1, bh)}, {at(g, T::x2, bw, bw), at(g, T::y2, bh)}, o);
    CGContextRestoreGState(c); CGGradientRelease(gr);
  }
  // Content reached through <use> inherits from the <use> element, not from where it is defined.
  const Style* from = nullptr;
  Style& effective(Element* e, Style& buf) {
    if (!from || (e->style->own & 31) == 31) return *e->style; buf = *e->style; uint8_t o = buf.own;
    if (!(o & 1)) buf.color = from->color; if (!(o & 2)) buf.fill = from->fill; if (!(o & 4)) buf.stroke = from->stroke; if (!(o & 8)) buf.strokeWidth = from->strokeWidth; if (!(o & 16)) buf.fillOpacity = from->fillOpacity;
    buf.vars = from->vars; auto live = [&](Atom n, Paint& p) { auto* a = e->attr(n); Str v; Color k; if (!a || !contains(*a, "var(") || !doc->styles || !resolveVars(*doc->styles, *a, buf, v)) return; if (v == "none") p = {0}; else if (parseColor(v, k)) p = {1, k}; };
    static const Atom kFill = intern("fill"), kStroke = intern("stroke"); live(kFill, buf.fill); live(kStroke, buf.stroke); return buf;
  }
  // Maps e's viewBox onto a w by h area and makes it the current viewport.
  void viewport(Element* e, double w, double h) {
    vw = w; vh = h; auto* v = e->attr(T::viewBox); if (!v) return; PathParser q{*v}; double t[4]; if (!(q.num(t[0]) && q.num(t[1]) && q.num(t[2]) && q.num(t[3]) && t[2] > 0 && t[3] > 0)) return;
    double sx = w / t[2], sy = h / t[3]; sv par = e->attrOr(T::preserveAspectRatio); if (par != "none") { sx = sy = contains(par, "slice") ? std::max(sx, sy) : std::min(sx, sy); double fx = contains(par, "xMin") ? 0 : contains(par, "xMax") ? 1 : .5, fy = contains(par, "YMin") ? 0 : contains(par, "YMax") ? 1 : .5; CGContextTranslateCTM(c, (w - t[2] * sx) * fx, (h - t[3] * sy) * fy); }
    CGContextScaleCTM(c, sx, sy); CGContextTranslateCTM(c, -t[0], -t[1]); vw = t[2]; vh = t[3];
  }
  void draw(Element* e) {
    if (!e->style || e->style->display == Display::None || depth > 24) return;
    Style buf; Style& s = effective(e, buf); Atom t = e->tag;
    if (t == T::defs || t == T::mask || t == T::clipPath || t == T::linearGradient || t == T::radialGradient || t == T::symbol || t == T::title || t == T::marker) return;
    depth++;
    CGContextSaveGState(c);
    CGContextConcatCTM(c, xform(e));
    CGPathRef p = shapeOf(e);
    CGRect bb = p ? CGPathGetPathBoundingBox(p) : CGRectMake(0, 0, vw, vh);
    if (t == T::image) {
      float w = s.width.numeric() ? s.width.resolve(vw) : at(e, T::width, vw, vw);
      float h = s.height.numeric() ? s.height.resolve(vh) : at(e, T::height, vh, vh);
      bb = CGRectMake(at(e, T::x, vw), at(e, T::y, vh), w, h);
    }
    Str cp = s.clipPathUrl.empty() ? Str(e->attrOr(T::clip_path)) : s.clipPathUrl;
    if (!cp.empty()) if (Element* m = ref(cp)) clipWith(m, false, bb);
    if (auto* mk = e->attr(T::mask)) if (Element* m = ref(*mk)) clipWith(m, true, bb);
    bool grp = s.opacity < 1 && t != T::svg; if (grp) { CGContextSetAlpha(c, s.opacity); CGContextBeginTransparencyLayer(c, nullptr); }
    if (p && s.visible) {
      if (s.fill.k == 1 && t != T::line) { setFill(s.fill.c, s, s.fillOpacity); CGContextAddPath(c, p); s.evenOdd ? CGContextEOFillPath(c) : CGContextFillPath(c); }
      else if (s.fill.k == 2) if (Element* g = ref(s.fill.url)) { CGContextSaveGState(c); CGContextAddPath(c, p); s.evenOdd ? CGContextEOClip(c) : CGContextClip(c); gradient(g, bb, s.fillOpacity); CGContextRestoreGState(c); }
      if (s.stroke.k && s.strokeWidth > 0) {
        CGContextSetLineWidth(c, s.strokeWidth); CGContextSetLineCap(c, (CGLineCap)s.lineCap); CGContextSetLineJoin(c, (CGLineJoin)s.lineJoin);
        if (!s.dash.empty()) { std::vector<CGFloat> d(s.dash.begin(), s.dash.end()); CGFloat sum = 0; for (auto v : d) sum += v; if (sum > 0) CGContextSetLineDash(c, s.dashOffset, d.data(), d.size()); }
        if (s.stroke.k == 1) { Color k = s.stroke.c.current ? s.color : s.stroke.c; CGContextSetRGBStrokeColor(c, k.r() / 255., k.g() / 255., k.b() / 255., k.a() / 255. * s.strokeOpacity); CGContextAddPath(c, p); CGContextStrokePath(c); }
        else if (Element* g = ref(s.stroke.url)) { CGContextSaveGState(c); CGContextAddPath(c, p); CGContextReplacePathWithStrokedPath(c); CGContextClip(c); gradient(g, bb, s.strokeOpacity); CGContextRestoreGState(c); }
      }
    }
    if (t == T::image && img) {
      sv h = e->attrOr(T::xlinkHref, e->attrOr(T::href));
      if (!h.empty()) { auto im = img->get(url(h));
        if (CGImageRef b = img->bitmap(*im, (int)(std::max(bb.size.width, bb.size.height) * scale * std::max(1.0, CGContextGetCTM(c).a / scale)))) {
          float iw = im->w, ih = im->h, k = e->attrOr(T::preserveAspectRatio) == "none" ? 0 : contains(e->attrOr(T::preserveAspectRatio), "slice") ? std::max(bb.size.width / iw, bb.size.height / ih) : std::min(bb.size.width / iw, bb.size.height / ih);
          CGRect r = k ? CGRectMake(CGRectGetMidX(bb) - iw * k / 2, CGRectGetMidY(bb) - ih * k / 2, iw * k, ih * k) : bb;
          CGContextClipToRect(c, bb); CGContextTranslateCTM(c, r.origin.x, r.origin.y + r.size.height); CGContextScaleCTM(c, 1, -1); CGContextDrawImage(c, CGRectMake(0, 0, r.size.width, r.size.height), b); } }
    } else if (t == T::use) {
      if (Element* r = ref(e->attrOr(T::href, e->attrOr(T::xlinkHref))); r && !r->containsNode(e) && budget-- > 0) { CGContextTranslateCTM(c, at(e, T::x, vw), at(e, T::y, vh)); auto* old = from; from = &s; if ((r->tag == T::symbol || r->tag == T::svg) && r->style) { auto ow = vw; auto oh = vh; Style b2; from = &effective(r, b2); viewport(r, at(e, T::width, vw, vw), at(e, T::height, vh, vh)); kids(r); vw = ow; vh = oh; } else draw(r); from = old; }
    } else if (t == T::text) {
      const Font* f = fontFor(s); auto w = shape(f, trim(e->textContent()), s.letterSpacing); float x = at(e, T::x, vw), y = at(e, T::y, vh); sv an = e->attrOr(intern("text-anchor")); if (an == "middle") x -= w->width / 2; else if (an == "end") x -= w->width;
      setFill(s.fill.c, s, s.fillOpacity); CGContextSetTextMatrix(c, CGAffineTransformMake(1, 0, 0, -1, x, y)); for (auto& r : w->runs) CTFontDrawGlyphs(r.font, r.g.data(), r.p.data(), r.g.size(), c);
    } else if (!p) { auto* old = from; if (from) from = &s; auto ow = vw; auto oh = vh; if (t == T::svg) { CGContextTranslateCTM(c, at(e, T::x, vw), at(e, T::y, vh)); viewport(e, at(e, T::width, vw, vw), at(e, T::height, vh, vh)); } kids(e); vw = ow; vh = oh; from = old; }
    if (p) CGPathRelease(p);
    if (grp) CGContextEndTransparencyLayer(c);
    CGContextRestoreGState(c);
    depth--;
  }
  void kids(Element* e) { for (Element* k = e->firstElementChild(); k; k = k->nextElement()) draw(k); }
};
}
void paintSvg(CGContextRef c, Element* e, Rect r, float scale, ImageCache* img, const std::function<Str(sv)>& url) {
  if (r.empty()) return;
  CGContextSaveGState(c);
  CGContextTranslateCTM(c, r.x, r.y);
  double vb[4] = {0, 0, r.w, r.h};
  if (auto* v = e->attr(T::viewBox)) {
    PathParser q{*v}; double t[4]; if (q.num(t[0]) && q.num(t[1]) && q.num(t[2]) && q.num(t[3]) && t[2] > 0 && t[3] > 0) {
      std::copy(t, t + 4, vb); sv par = e->attrOr(T::preserveAspectRatio); double sx = r.w / t[2], sy = r.h / t[3];
      if (par != "none") { sx = sy = contains(par, "slice") ? std::max(sx, sy) : std::min(sx, sy); double fx = contains(par, "xMin") ? 0 : contains(par, "xMax") ? 1 : .5, fy = contains(par, "YMin") ? 0 : contains(par, "YMax") ? 1 : .5; CGContextTranslateCTM(c, (r.w - t[2] * sx) * fx, (r.h - t[3] * sy) * fy); }
      CGContextScaleCTM(c, sx, sy); CGContextTranslateCTM(c, -t[0], -t[1]);
    }
  }
  Svg s{c, e->doc, (float)vb[2], (float)vb[3], scale, img, url};
  s.kids(e);
  CGContextRestoreGState(c);
}
CGImageRef renderSvgImage(sv src, int& w, int& h, int maxPx) {
  Document* d = new Document; d->ref(); StyleEngine se; d->styles = &se;
  HtmlParser p(d, Str(src)); while (p.run()) {}
  Element* svg = nullptr;
  for (Node* n = d; n; n = n->nextInTree(d)) if (n->isElement() && ((Element*)n)->tag == T::svg) { svg = (Element*)n; break; }
  CGImageRef out = nullptr; w = h = 0;
  if (svg) {
    for (Node* n = svg; n; n = n->nextInTree(svg)) if (n->isElement() && ((Element*)n)->tag == T::style) se.addSheet(n->textContent(), n, 1);
    d->styles = &se; se.restyle(d, 0);
    float fw = toFloat(svg->attrOr(T::width)), fh = toFloat(svg->attrOr(T::height)); PathParser q{svg->attrOr(T::viewBox)}; double v[4];
    if (q.num(v[0]) && q.num(v[1]) && q.num(v[2]) && q.num(v[3]) && v[3] > 0) { if (fw <= 0 && fh <= 0) { fw = v[2]; fh = v[3]; } else if (fw <= 0) fw = fh * v[2] / v[3]; else if (fh <= 0) fh = fw * v[3] / v[2]; }
    if (fw <= 0) fw = 300; if (fh <= 0) fh = 150;
    w = std::max(1, (int)std::lround(fw)); h = std::max(1, (int)std::lround(fh));
    float k = maxPx > 1 ? maxPx / std::max(fw, fh) : 1; size_t pw = std::max(1.f, std::ceil(fw * k)), ph = std::max(1.f, std::ceil(fh * k));
    if (pw <= 4096 && ph <= 4096) {
      CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
      CGContextRef c = CGBitmapContextCreate(nullptr, pw, ph, 8, 0, cs, (uint32_t)kCGImageAlphaPremultipliedFirst | (uint32_t)kCGBitmapByteOrder32Little); CGColorSpaceRelease(cs);
      CGContextTranslateCTM(c, 0, ph); CGContextScaleCTM(c, k, -k);
      paintSvg(c, svg, {0, 0, fw, fh}, k, nullptr, [](sv u) { return Str(u); });
      out = CGBitmapContextCreateImage(c); CGContextRelease(c);
    }
  }
  d->styles = nullptr; d->deref();
  return out;
}
}  // namespace facet
