// facet-shell: headless runner used for development and tests.
#include "media.h"
#include "tiles.h"
#import <AppKit/AppKit.h>
#import <ImageIO/ImageIO.h>
#include <cerrno>
#include <cmath>
#include <cctype>
using namespace facet;
struct Shell : PageClient {
  Page* page = nullptr; bool quiet = false, q = false; int errors = 0; Str clip; std::vector<Str> notes; std::vector<double> frames; bool verify = false; int badFrames = 0, checked = 0, lists = 0; std::vector<uint32_t> inc, ref; std::unique_ptr<Tiles> tiles;
  void scheduleFrame() override { if (q) return; q = true; dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ this->q = false; double t = nowMs(); page->frame(); frames.push_back(nowMs() - t); if (verify) check(); }); }
  // --verify: keep the tiles up to date with only the reported damage, as the app's window does, and compare what they show with a full repaint.
  void draw(std::vector<uint32_t>& px, const std::vector<facet::Rect>& r) {
    int W = page->vw, H = page->vh; CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB); CGContextRef c = CGBitmapContextCreate(px.data(), W, H, 8, W * 4, cs, (uint32_t)kCGImageAlphaPremultipliedFirst | (uint32_t)kCGBitmapByteOrder32Little);
    CGContextTranslateCTM(c, 0, H); CGContextScaleCTM(c, 1, -1); page->paint(c, 1, r); CGContextRelease(c); CGColorSpaceRelease(cs);
  }
  static void save(const Str& f, std::vector<uint32_t>& px, int W, int H) { CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB); CGContextRef c = CGBitmapContextCreate(px.data(), W, H, 8, W * 4, cs, (uint32_t)kCGImageAlphaPremultipliedFirst | (uint32_t)kCGBitmapByteOrder32Little); CGImageRef i = CGBitmapContextCreateImage(c); CGImageDestinationRef d = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:ns(f)], CFSTR("public.png"), 1, nullptr); CGImageDestinationAddImage(d, i, nullptr); CGImageDestinationFinalize(d); CFRelease(d); CGImageRelease(i); CGContextRelease(c); CGColorSpaceRelease(cs); }
  void check() {
    if (page->held()) return;
    int W = page->vw, H = page->vh; if (!tiles) tiles = std::make_unique<Tiles>(page, 96); inc.assign((size_t)W * H, 0); ref.assign((size_t)W * H, ~0u);
    if (tiles->update(2)) scheduleFrame(); tiles->picture(inc.data(), W, H); facet::Rect k; float al; const bool bar = page->layout && Painter::windowBar(*page->layout, page->doc, k, al); draw(ref, {{0, 0, (float)W, (float)H}}); checked++;
    std::vector<facet::Rect> skip; for (auto& [e, m] : page->medias) if (e->connected && e->box) skip.push_back(e->box->rect());  // a video can move on between the two pictures
    if (auto* b = page->layout ? page->layout->list.box : nullptr) { facet::Rect p = b->padRect(); skip.push_back({p.x + p.w - 14, p.y, 14, p.h}); lists++; }  // its scroll bar is a layer of its own
    int x0 = W, y0 = H, x1 = -1, y1 = -1, bad = 0;
    for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) { uint32_t a = inc[(size_t)y * W + x], b = ref[(size_t)y * W + x]; if (a == b || (bar && x >= W - 14)) continue; int m = 0; for (int s = 0; s < 32; s += 8) m = std::max(m, std::abs((int)(a >> s & 255) - (int)(b >> s & 255))); if (m < 24 || std::any_of(skip.begin(), skip.end(), [&](const facet::Rect& r) { return r.contains(x, y); })) continue; bad++; x0 = std::min(x0, x); y0 = std::min(y0, y); x1 = std::max(x1, x); y1 = std::max(y1, y); }
    if (bad > 3) { auto h = page->layout->hitTest((x0 + x1) / 2.f, (y0 + y1) / 2.f); Element* e = h.node ? (h.node->isElement() ? (Element*)h.node : h.node->parentElement()) : nullptr; if (badFrames++ < 6) fprintf(stderr, "[stale] frame %d: %d px in %d,%d %dx%d over <%s class=\"%s\"> scroll %.0f\n", checked, bad, x0, y0, x1 - x0 + 1, y1 - y0 + 1, e ? atomStr(e->tag).c_str() : "", e ? Str(e->attrOr(T::class_)).c_str() : "", page->layout->scrollY); if (const char* f = getenv("FACET_STALE")) { save(Str(f) + "-tiles.png", inc, W, H); save(Str(f) + "-whole.png", ref, W, H); } tiles->reset(); page->repaintAll(); }
  }
  void console(const Str& l, const Str& m) override { if (l == "error") errors++; if (!quiet || l == "error" || l == "site" || l == "compat") fprintf(stderr, "[%s] %s\n", l.c_str(), m.substr(0, 700).c_str()); }
  std::vector<Str> files; void pickFiles(bool, const Str&, std::function<void(std::vector<Str>)> cb) override { auto l = files; dispatch_async(dispatch_get_main_queue(), ^{ cb(l); }); }
  void saveFile(NSData* d, const Str& n) override { fprintf(stderr, "[save] %s %lu\n", n.c_str(), (unsigned long)d.length); }
  bool dialog(const Str& k, const Str& m) override { fprintf(stderr, "[dialog] %s %s\n", k.c_str(), m.c_str()); return k == "leave"; }
  void openExternal(const Str& u) override { fprintf(stderr, "[external] %s\n", u.c_str()); } void iframeBlocked(const Str& u, bool cp) override { fprintf(stderr, "[iframe] %s%s\n", cp ? "checkpoint " : "", u.c_str()); } void setClipboard(const Str& s) override { clip = s; }
  Str notify(const Str& op, const std::vector<Str>& a, std::function<void(Str)> cb) override { if (op == "show") { notes.push_back(a[0]); fprintf(stderr, "[notification] %s: %s\n", a[0].c_str(), a[1].c_str()); return "1"; } if (op == "request") { dispatch_async(dispatch_get_main_queue(), ^{ cb("granted"); }); } return "granted"; }
};
static double gSlow = getenv("FACET_SLOW") ? atof(getenv("FACET_SLOW")) : 1;  // stretches every wait, for slower builds
static void spin(double ms) { double end = nowMs() + ms; while (nowMs() < end) @autoreleasepool { CFRunLoopRunInMode(kCFRunLoopDefaultMode, std::max(0.001, std::min(0.01, (end - nowMs()) / 1000)), false); } }
static void png(Page& p, const Str& f, float w, float h, float s) {
  CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB); CGContextRef c = CGBitmapContextCreate(nullptr, w * s, h * s, 8, 0, cs, (uint32_t)kCGImageAlphaPremultipliedFirst | (uint32_t)kCGBitmapByteOrder32Little); CGContextTranslateCTM(c, 0, h * s); CGContextScaleCTM(c, s, -s);
  p.paint(c, s, {{0, 0, w, h}}); for (int i = 0; i < 60 && (i < 2 || p.pendingRequests()); i++) spin(25); p.frame();  // painting starts background and SVG image loads
  double t = nowMs(); p.paint(c, s, {{0, 0, w, h}}); fprintf(stderr, "[paint] %.1f ms\n", nowMs() - t); CGImageRef im = CGBitmapContextCreateImage(c); CGImageDestinationRef d = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:ns(f)], CFSTR("public.png"), 1, nullptr); CGImageDestinationAddImage(d, im, nullptr); CGImageDestinationFinalize(d); CFRelease(d); CGImageRelease(im); CGContextRelease(c); CGColorSpaceRelease(cs);
}
// Validate the complete command line before starting a page or performing actions.
static bool number(const char* s, double& value) {
  if (!s || !*s) return false;
  char* end = nullptr; errno = 0; value = strtod(s, &end);
  return end != s && !*end && errno != ERANGE && std::isfinite(value);
}
static bool coordinates(const char* s, int count, bool optionalClick = false) {
  for (int i = 0; i < count; i++) {
    char* end = nullptr; errno = 0; double v = strtod(s, &end);
    if (end == s || errno == ERANGE || !std::isfinite(v)) return false;
    if (i == count - 1) {
      if (!*end) return true;
      if (optionalClick && *end == ',') {
        double clicks; return number(end + 1, clicks) && clicks >= 1 && clicks <= 3 && clicks == std::floor(clicks);
      }
      return false;
    }
    if (*end != ',') return false;
    s = end + 1;
  }
  return false;
}
static bool arguments(int argc, char** argv) {
  static const std::unordered_map<Str, int> arity = {
    {"--size",1},{"--base",1},{"--scale",1},{"--profile",1},{"--wait",1},{"--expect",2},
    {"--files",1},{"--hover",1},{"--until",1},{"--png",1},{"--js",1},{"--jsfile",1},
    {"--click",1},{"--move",1},{"--wheel",1},{"--scroll",1},{"--type",1},{"--drag",1},
    {"--key",1},{"--cmd",1},{"--compose",1},{"--commit",1},{"--paste",1},
    {"--quiet",0},{"--dark",0},{"--stats",0},{"--verify",0},{"--sound",0},{"--text",0},
    {"--layout",0},{"--back",0}
  };
  for (int i = 2; i < argc;) {
    Str a = argv[i++]; auto it = arity.find(a);
    if (it == arity.end()) { fprintf(stderr, "unknown option: %s\n", a.c_str()); return false; }
    if (argc - i < it->second) { fprintf(stderr, "%s requires %d argument(s)\n", a.c_str(), it->second); return false; }
    const char* v = it->second ? argv[i] : nullptr; double n = 0;
    bool valid = true;
    if (a == "--size") {
      char extra; float w, h;
      valid = sscanf(v, "%fx%f%c", &w, &h, &extra) == 2 && std::isfinite(w) && std::isfinite(h) && w >= 1 && h >= 1 && w <= 16384 && h <= 16384;
    } else if (a == "--scale" || a == "--wait" || a == "--scroll") {
      valid = number(v, n) && (a == "--scroll" || (a == "--wait" ? n >= 0 : n > 0 && n <= 8));
    } else if (a == "--move" || a == "--wheel" || a == "--drag") {
      valid = coordinates(v, a == "--move" ? 2 : a == "--wheel" ? 3 : 4, a == "--drag");
    }
    if (!valid) { fprintf(stderr, "invalid value for %s: %s\n", a.c_str(), v); return false; }
    i += it->second;
  }
  return true;
}
int main(int argc, char** argv) {
  @autoreleasepool {
    if (argc < 2) { fprintf(stderr, "usage: facet-shell <url|file> [--size WxH] [--wait ms] [--png f] [--text] [--layout] [--js code] [--click x,y] [--scroll dy] [--type text] [--key Name] [--quiet] [--dark] [--stats]\nActions run in order.\n"); return 2; }
    if (!arguments(argc, argv)) return 2;
    Shell sh; float w = 1280, h = 800, s = 1; bool dark = false, stats = false; for (int i = 2; i < argc; i++) { Str a = argv[i]; if (a == "--size") sscanf(argv[++i], "%fx%f", &w, &h); else if (a == "--quiet") sh.quiet = true; else if (a == "--dark") dark = true; else if (a == "--stats") stats = true; else if (a == "--verify") sh.verify = true; else if (a == "--scale") s = atof(argv[++i]); }
    // Test profiles use their own on-disk keystore, never the app's Keychain.
    setenv("FACET_PROFILE", "shell", 1);
    Net net(true); Str prof; for (int i = 2; i + 1 < argc; i++) if (Str(argv[i]) == "--profile") prof = argv[i + 1]; Page pageObj(&sh, &net, prof); Page* pp = &pageObj; Page& page = pageObj; sh.page = &page; page.images.sync = true; page.resize(w, h, s, dark); double t0 = nowMs(); Str u = argv[1];
    if (u.find("://") != Str::npos) page.load(u); else { NSData* d = [NSData dataWithContentsOfFile:ns(u)]; if (!d) { fprintf(stderr, "cannot read %s\n", u.c_str()); return 2; } Str base = "file://" + str([ns(u) hasPrefix:@"/"] ? ns(u) : [NSFileManager.defaultManager.currentDirectoryPath stringByAppendingPathComponent:ns(u)]); for (int i = 2; i < argc; i++) if (Str(argv[i]) == "--base") base = argv[i + 1]; page.loadHtml(Str((const char*)d.bytes, d.length), base); }
    int rc = 0; bool waited = false; auto ensure = [&] { if (!waited) { spin(1500); waited = true; } };
    for (int i = 2; i < argc; i++) { Str a = argv[i]; auto next = [&] { return Str(argv[++i]); };
      if (a == "--size" || a == "--base" || a == "--scale" || a == "--profile") i++; else if (a == "--wait") { spin(atof(argv[++i]) * gSlow); waited = true; }
      else if (a == "--expect") { ensure(); Str name = next(), js = next(), o; double end = nowMs() + 9000 * gSlow; do { page.eval("(()=>{try{const v=(" + js + ");return v===true?'true':'got '+JSON.stringify(v)}catch(e){return 'threw '+e}})()", &o); if (o != "true") spin(20); } while (o != "true" && nowMs() < end); if (o == "true") printf("ok %s\n", name.c_str()); else { printf("FAIL %s: %s\n", name.c_str(), o.substr(0, 400).c_str()); rc = 1; } }
      else if (a == "--sound") { ensure(); printf("sound: %s\n", meterRead().c_str()); }
      else if (a == "--files") sh.files.push_back(next());
      else if (a == "--hover") { ensure(); Str o, selector = next(); float x, y; page.eval("(()=>{const r=document.querySelector(`" + selector + "`).getBoundingClientRect();return (r.left+r.width/2)+','+(r.top+r.height/2)})()", &o); if (sscanf(o.c_str(), "%f,%f", &x, &y) != 2) { fprintf(stderr, "FAIL --hover: no matching element (%s): %s\n", selector.c_str(), o.c_str()); return 3; } page.mouseMove(x, y, 0, 0); spin(60); }
      else if (a == "--until") { Str js = next(); double end = nowMs() + 15000 * gSlow; Str o; while (nowMs() < end) { spin(20); if (page.js) page.eval("String(!!(" + js + "))", &o); if (o == "true") break; } if (o != "true") { fprintf(stderr, "FAIL --until timed out: %s (last result: %s)\n", js.c_str(), o.substr(0, 400).c_str()); return 1; } waited = true; }
      else if (a == "--png") { ensure(); page.frame(); png(page, next(), w, h, s); } else if (a == "--text") { ensure(); printf("%s", page.dumpText().c_str()); } else if (a == "--layout") { ensure(); printf("%s", page.dumpLayout().c_str()); }
      else if (a == "--js") { ensure(); Str o; if (!page.eval(next(), &o)) { fprintf(stderr, "FAIL --js: %s\n", o.c_str()); rc = 1; } else printf("%s\n", o.c_str()); spin(30); } else if (a == "--jsfile") { ensure(); NSString* f = ns(next()); NSString* source = [NSString stringWithContentsOfFile:f encoding:NSUTF8StringEncoding error:nil]; if (!source) { fprintf(stderr, "cannot read script %s\n", f.UTF8String); return 2; } Str o; if (!page.eval(str(source), &o)) { fprintf(stderr, "FAIL --jsfile: %s\n", o.c_str()); rc = 1; } else printf("%s\n", o.c_str()); spin(30); }
      else if (a == "--click") { ensure(); float x, y; Str v = next(); if (sscanf(v.c_str(), "%f,%f", &x, &y) != 2) { Str o; page.eval("(()=>{const e=document.querySelector(" + Str("`") + v + "`" + ");if(!e)return '';const r=e.getBoundingClientRect();return (r.left+r.width/2)+','+(r.top+r.height/2)})()", &o); if (sscanf(o.c_str(), "%f,%f", &x, &y) != 2) { fprintf(stderr, "no element %s\n", v.c_str()); return 3; } } page.mouseDown(x, y, 0, 1, 0); page.mouseUp(x, y, 0, 1, 0); spin(60); }
      else if (a == "--move") { ensure(); float x, y; sscanf(argv[++i], "%f,%f", &x, &y); page.mouseMove(x, y, 0, 0); spin(60); } else if (a == "--wheel") { ensure(); float x, y, d; sscanf(argv[++i], "%f,%f,%f", &x, &y, &d); page.mouseMove(x, y, 0, 0); page.wheel(x, y, 0, d, 0); spin(16); auto& l = page.layout->list; if (getenv("FACET_LISTS")) fprintf(stderr, "[list] %s%s\n", l.want ? Str(l.want->attrOr(T::id)).c_str() : "none", l.box ? "" : (Str(": ") + l.why).c_str()); } else if (a == "--scroll") { ensure(); page.wheel(w / 2, h / 2, 0, atof(argv[++i]), 0); spin(60); }
      else if (a == "--type") { ensure(); NSString* t = ns(next()); [t enumerateSubstringsInRange:NSMakeRange(0, t.length) options:NSStringEnumerationByComposedCharacterSequences usingBlock:^(NSString* ch, NSRange, NSRange, BOOL*) { Page& page = *pp; Str k = str(ch); if (!page.key(true, k, "", (k.empty() ? 0 : std::toupper((unsigned char)k[0])), 0, false)) page.insertText(k); page.key(false, k, "", (k.empty() ? 0 : std::toupper((unsigned char)k[0])), 0, false); spin(3); }]; spin(40); }
      else if (a == "--drag") { ensure(); float x, y, X, Y; int c = 1; sscanf(argv[++i], "%f,%f,%f,%f,%d", &x, &y, &X, &Y, &c); page.mouseDown(x, y, 0, c, 0); for (int k = 1; k <= 4; k++) { page.mouseMove(x + (X - x) * k / 4, y + (Y - y) * k / 4, 1, 0); spin(20); } spin(400); page.mouseUp(X, Y, 0, c, 0); spin(40); }
      else if (a == "--key") { ensure(); Str k = next(); int md = 0; for (auto& [n, v] : {std::pair{"Shift+", 2}, {"Alt+", 4}, {"Meta+", 8}}) if (sv(k).starts_with(n)) { md |= v; k = k.substr(strlen(n)); } static const std::unordered_map<Str, std::pair<int, Str>> M = {{"Enter", {13, "insertNewline"}}, {"Backspace", {8, "deleteBackward"}}, {"ArrowLeft", {37, "moveLeft"}}, {"ArrowRight", {39, "moveRight"}}, {"ArrowUp", {38, "moveUp"}}, {"ArrowDown", {40, "moveDown"}}, {"Tab", {9, ""}}, {"Escape", {27, ""}}}; auto it = M.find(k); int kc = it == M.end() ? 0 : it->second.first; if (!page.key(true, k, k, kc, md, false) && it != M.end() && !it->second.second.empty()) page.command(it->second.second + (md & 2 && it->second.second.starts_with("move") ? "AndModifySelection" : "")); page.key(false, k, k, kc, 0, false); spin(40); }
      else if (a == "--cmd") { ensure(); page.command(next()); spin(30); } else if (a == "--compose") { ensure(); page.setComposition(next()); spin(20); } else if (a == "--commit") { page.commitComposition(next()); spin(20); } else if (a == "--paste") { page.paste(next(), ""); spin(30); } else if (a == "--back") { page.go(-1); spin(300); }
    }
    if (stats) { double mx = 0, sum = 0; for (double f : sh.frames) { mx = std::max(mx, f); sum += f; } fprintf(stderr, "[stats] %.0f ms total, %zu frames, avg %.1f max %.1f ms, %zu boxes, %zu rules, %zu images %.1f MB decoded, %d errors, title=%s\n", nowMs() - t0, sh.frames.size(), sh.frames.empty() ? 0 : sum / sh.frames.size(), mx, page.layout ? page.layout->boxCount() : 0, page.styles ? page.styles->ruleCount() : 0, page.images.count(), page.images.decodedBytes() / 1e6, sh.errors, page.title().c_str()); }
    if (sh.verify) { fprintf(stderr, "[verify] %d frames checked, %d stale, %d with a list on its own\n", sh.checked, sh.badFrames, sh.lists); if (sh.badFrames) rc = 4; }
    return rc;
  }
}
