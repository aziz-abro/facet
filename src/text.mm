#include "text.h"
#include "style.h"
#import <AppKit/AppKit.h>
namespace facet {
std::function<void(const Str&)> onWebFontNeeded;
static std::unordered_map<Str, std::vector<std::unique_ptr<WebFace>>>& webFaces() { static auto* m = new std::unordered_map<Str, std::vector<std::unique_ptr<WebFace>>>; return *m; }
static std::unordered_map<uint64_t, std::unique_ptr<Font>>& fontCache() { static auto* m = new std::unordered_map<uint64_t, std::unique_ptr<Font>>; return *m; }
static std::vector<std::unique_ptr<Font>>& retiredFonts() { static auto* v = new std::vector<std::unique_ptr<Font>>; return *v; }
struct WordKey { const Font* f; float ls; Str t; bool operator==(const WordKey&) const = default; };
struct WordHash { size_t operator()(const WordKey& k) const { return std::hash<Str>()(k.t) ^ ((size_t)k.f >> 4) * 0x9E3779B97F4A7C15ull ^ std::hash<float>()(k.ls); } };
using WordCache = std::unordered_map<WordKey, ShapedRef, WordHash>;
static WordCache& words() { static auto* c = new WordCache; return *c; }
static WordCache& olderWords() { static auto* c = new WordCache; return *c; }
Font::~Font() { if (ct) CFRelease(ct); }
void clearDocumentFonts() {
  // Shaped runs retain their CTFonts. Clear pointer-based keys before freeing
  // Font objects so an address reused by the next document cannot hit a stale word.
  words().clear(); olderWords().clear();
  fontCache().clear(); retiredFonts().clear();
  for (auto& [name, faces] : webFaces()) for (auto& f : faces) if (f->descs) CFRelease(f->descs);
  webFaces().clear();
}
void addWebFace(WebFace f) {
  auto& l = webFaces()[f.family];
  for (auto& x : l) if (x->url == f.url && x->w0 == f.w0 && x->italic == f.italic) return;
  l.push_back(std::make_unique<WebFace>(std::move(f)));
}
bool webFaceLoaded(const Str& url, CFDataRef data) {
  CFArrayRef d = data ? CTFontManagerCreateFontDescriptorsFromData(data) : nullptr; bool ok = d && CFArrayGetCount(d) > 0;
  std::unordered_set<Str> changed;
  for (auto& [n, l] : webFaces()) for (auto& f : l) if (f->url == url && f->state < 2) { f->state = ok ? 2 : 3; if (ok) { if (f->descs) CFRelease(f->descs); f->descs = (CFArrayRef)CFRetain(d); changed.insert(n); } }
  if (d) CFRelease(d);
  if (!ok) return false;
  // Keep previously returned pointers valid through the document's lifetime.
  // Only retire entries whose family lists include a newly loaded face.
  auto& cache = fontCache();
  for (auto it = cache.begin(); it != cache.end();) {
    bool affected = false;
    for (sv name : splitTop(atomStr((Atom)(it->first >> 32)), ',')) {
      if (name.size() > 1 && (name[0] == '"' || name[0] == '\'')) name = name.substr(1, name.size() - 2);
      if (changed.count(toLower(name))) { affected = true; break; }
    }
    if (affected) { retiredFonts().push_back(std::move(it->second)); it = cache.erase(it); }
    else ++it;
  }
  return true;
}
static WebFace* pickFace(const Str& family, int weight, bool italic) {
  auto it = webFaces().find(family); if (it == webFaces().end()) return nullptr;
  WebFace* best = nullptr; int bs = INT_MAX;
  for (auto& f : it->second) {
    if (f->ranged) continue;
    int d = weight < f->w0 ? f->w0 - weight : weight > f->w1 ? weight - f->w1 : 0; d = d * 4 + (f->italic != italic ? 2000 : 0) + (f->fits ? 0 : 1) + (f->state == 3 ? 100000 : 0);
    if (d < bs) { bs = d; best = f.get(); }
  }
  if (best && best->state == 0) { best->state = 1; if (onWebFontNeeded) onWebFontNeeded(best->url); }
  return best;
}
int webFaceState(const Str& family, int weight, bool italic) { WebFace* f = pickFace(family, weight, italic); return f ? f->state : -1; }
static CTFontRef webFont(const Str& family, float size, int weight, bool italic) CF_RETURNS_RETAINED {
  WebFace* best = pickFace(family, weight, italic); if (!best) return nullptr;
  if (best->state != 2) return nullptr;
  CTFontRef base = CTFontCreateWithFontDescriptor((CTFontDescriptorRef)CFArrayGetValueAtIndex(best->descs, 0), size, nullptr);
  NSArray* axes = CFBridgingRelease(CTFontCopyVariationAxes(base)); bool ital = best->italic;
  if (!axes.count && !(italic && !ital)) return base;
  NSMutableDictionary* v = [NSMutableDictionary new];
  for (NSDictionary* a in axes) {
    NSNumber* axis = a[(id)kCTFontVariationAxisIdentifierKey]; double lo = [a[(id)kCTFontVariationAxisMinimumValueKey] doubleValue], hi = [a[(id)kCTFontVariationAxisMaximumValueKey] doubleValue], x = [a[(id)kCTFontVariationAxisDefaultValueKey] doubleValue];
    uint32_t t = axis.unsignedIntValue; if (t == 'wght') x = weight; else if (t == 'wdth') x = 100; else if (t == 'ital') { x = italic ? hi : lo; ital |= italic; } else if (t == 'opsz') x = size;
    // CoreText drops a value equal to the font's default, which would leave the first named instance (often Thin) in place.
    x = std::clamp(x, lo, hi); if (x == [a[(id)kCTFontVariationAxisDefaultValueKey] doubleValue]) x += x < hi ? .01 : -.01; v[axis] = @(x);
  }
  CTFontDescriptorRef d = CTFontDescriptorCreateWithAttributes((__bridge CFDictionaryRef)@{(id)kCTFontVariationAttribute: v});
  CGAffineTransform slant = CGAffineTransformMake(1, 0, italic && !ital ? .25 : 0, 1, 0, 0);
  CTFontRef r = CTFontCreateCopyWithAttributes(base, size, italic && !ital ? &slant : nullptr, axes.count ? d : nullptr); CFRelease(d); CFRelease(base);
  return r;
}
// Asked name by name: listing every family on the Mac takes 40 ms.
static bool installed(const Str& l, NSString* name) {
  static std::unordered_map<Str, bool> known; if (auto it = known.find(l); it != known.end()) return it->second;
  CTFontDescriptorRef d = CTFontDescriptorCreateWithAttributes((__bridge CFDictionaryRef)@{(id)kCTFontFamilyNameAttribute: name}), m = CTFontDescriptorCreateMatchingFontDescriptor(d, (__bridge CFSetRef)[NSSet setWithObject:(id)kCTFontFamilyNameAttribute]);
  bool ok = m != nullptr; if (m) CFRelease(m); CFRelease(d); return known[l] = ok;
}
static CTFontRef makeFont(sv family, float size, int weight, bool italic) {
  CGFloat w = weight <= 100 ? -0.8 : weight <= 200 ? -0.6 : weight <= 300 ? -0.4 : weight <= 400 ? 0 : weight <= 500 ? 0.23 : weight <= 600 ? 0.3 : weight <= 700 ? 0.4 : weight <= 800 ? 0.56 : 0.62;
  NSFont* f = nil;
  for (sv n : splitTop(family, ',')) {
    if (n.size() > 1 && (n[0] == '"' || n[0] == '\'')) n = n.substr(1, n.size() - 2);
    Str l = toLower(n);
    if (CTFontRef w = webFont(l, size, weight, italic)) return w;
    if (l == "-apple-system" || l == "system-ui" || l == "blinkmacsystemfont" || l == "sans-serif" || l == "ui-sans-serif" || l == ".sfnstext-regular" || l == "inherit") break;
    if (l == "monospace" || l == "ui-monospace") { f = [NSFont monospacedSystemFontOfSize:size weight:w]; break; }
    NSString* ns = l == "serif" ? @"Times New Roman" : [[NSString alloc] initWithBytes:n.data() length:n.size() encoding:NSUTF8StringEncoding];
    if (ns && installed(l, ns)) {
      f = [NSFontManager.sharedFontManager fontWithFamily:ns traits:(italic ? NSItalicFontMask : 0) | (weight >= 600 ? NSBoldFontMask : 0) weight:5 size:size];
      if (!f) f = [NSFontManager.sharedFontManager fontWithFamily:ns traits:0 weight:5 size:size];
      if (f) return (CTFontRef)CFBridgingRetain(f);
    }
  }
  if (!f) f = [NSFont systemFontOfSize:size weight:w];
  if (italic) if (NSFont* it = [NSFont fontWithDescriptor:[f.fontDescriptor fontDescriptorWithSymbolicTraits:f.fontDescriptor.symbolicTraits | NSFontDescriptorTraitItalic] size:size]) f = it;
  return (CTFontRef)CFBridgingRetain(f);
}
const Font* fontFor(const Style& s) {
  auto& cache = fontCache();
  float size = std::max(s.fontSize, 0.01f);
  uint64_t key = (uint64_t)s.family << 32 | (uint64_t)(uint32_t)std::lround(size * 16) << 12 | (s.fontWeight & 1023) << 1 | s.italic;
  if (auto it = cache.find(key); it != cache.end()) return it->second.get();
  // makeFont can start a download that completes synchronously and invalidates
  // the cache. Do not retain a reference or iterator into the map across it.
  CTFontRef ct = makeFont(atomStr(s.family), size, s.fontWeight, s.italic);
  UniChar sp = ' '; CGGlyph g = 0; CGSize adv{};
  if (CTFontGetGlyphsForCharacters(ct, &sp, &g, 1)) CTFontGetAdvancesForGlyphs(ct, kCTFontOrientationHorizontal, &g, &adv, 1);
  auto f = std::unique_ptr<Font>(new Font{ct, (float)std::round(CTFontGetAscent(ct)), (float)std::round(CTFontGetDescent(ct)), (float)CTFontGetXHeight(ct), (float)adv.width, size});
  auto [it, inserted] = cache.try_emplace(key, std::move(f));
  return it->second.get();
}
Shaped::~Shaped() { for (auto& r : runs) CFRelease(r.font); }

static CTLineRef makeLine(const Font* f, sv text, float ls) CF_RETURNS_RETAINED {
  CFStringRef s = CFStringCreateWithBytes(nullptr, (const UInt8*)text.data(), text.size(), kCFStringEncodingUTF8, false);
  if (!s) s = CFStringCreateWithBytes(nullptr, (const UInt8*)text.data(), text.size(), kCFStringEncodingISOLatin1, false);
  CGFloat k = ls; CFNumberRef kern = CFNumberCreate(nullptr, kCFNumberCGFloatType, &k);
  const void* keys[] = {kCTFontAttributeName, kCTKernAttributeName}; const void* vals[] = {f->ct, kern};
  CFDictionaryRef d = CFDictionaryCreate(nullptr, keys, vals, ls != 0 ? 2 : 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
  CFAttributedStringRef a = CFAttributedStringCreate(nullptr, s, d);
  CTLineRef l = CTLineCreateWithAttributedString(a);
  CFRelease(a); CFRelease(d); CFRelease(s); CFRelease(kern);
  return l;
}
ShapedRef shape(const Font* f, sv text, float ls) {
  auto& cache = words(); auto& older = olderWords();  // live fragments retain their shaped runs
  if (cache.size() > 6000) { older = std::move(cache); cache.clear(); }
  WordKey key{f, ls, Str(text)};
  if (auto it = cache.find(key); it != cache.end()) return it->second;
  if (auto it = older.find(key); it != older.end()) { ShapedRef r = it->second; older.erase(it); cache.emplace(std::move(key), r); return r; }
  auto r = std::make_shared<Shaped>();
  CTLineRef line = makeLine(f, text, ls);
  r->width = (float)CTLineGetTypographicBounds(line, nullptr, nullptr, nullptr);
  CFArrayRef runs = CTLineGetGlyphRuns(line);
  for (CFIndex i = 0; i < CFArrayGetCount(runs); i++) {
    CTRunRef run = (CTRunRef)CFArrayGetValueAtIndex(runs, i);
    CFIndex n = CTRunGetGlyphCount(run);
    Shaped::Run R;
    R.font = (CTFontRef)CFRetain(CFDictionaryGetValue(CTRunGetAttributes(run), kCTFontAttributeName));
    R.g.resize(n); R.p.resize(n);
    CTRunGetGlyphs(run, {0, 0}, R.g.data()); CTRunGetPositions(run, {0, 0}, R.p.data());
    if (CTRunGetStatus(run) & kCTRunStatusRightToLeft) r->rtl = true;
    r->runs.push_back(std::move(R));
  }
  CFRelease(line);
  cache.emplace(std::move(key), r);
  return r;
}
static CFIndex utf16Len(sv s) { CFIndex n = 0; for (size_t i = 0; i < s.size();) n += decodeUtf8(s, i) > 0xFFFF ? 2 : 1; return n; }
float caretX(const Font* f, sv t, size_t off, float ls) {
  if (t.empty()) return 0;
  CTLineRef l = makeLine(f, t, ls);
  float x = CTLineGetOffsetForStringIndex(l, utf16Len(t.substr(0, off)), nullptr);
  CFRelease(l);
  return x;
}
size_t caretIndex(const Font* f, sv t, float x, float ls) {
  if (t.empty()) return 0;
  CTLineRef l = makeLine(f, t, ls);
  CFIndex u = CTLineGetStringIndexForPosition(l, {x, 0});
  CFRelease(l);
  size_t i = 0; CFIndex n = 0;
  while (i < t.size() && n < u) n += decodeUtf8(t, i) > 0xFFFF ? 2 : 1;
  return i;
}
int strongDirection(sv t) {
  for (size_t i = 0; i < t.size();) {
    uint32_t c = decodeUtf8(t, i);
    if ((c >= 0x590 && c <= 0x8FF) || (c >= 0xFB1D && c <= 0xFDFF) || (c >= 0xFE70 && c <= 0xFEFF) || c == 0x200F) return 1;
    if ((c < 0x80 && isAlpha((char)c)) || (c >= 0xC0 && c < 0x590) || (c >= 0x900 && c < 0x2000) || (c >= 0x3040 && c < 0xFB00) || c == 0x200E) return 0;
  }
  return -1;
}
}  // namespace facet
