#include "image.h"
#include "loop.h"
#import <ImageIO/ImageIO.h>
namespace facet {
static CGImageRef decode(NSData* d, int maxPx, size_t at = 0, CGImageSourceRef from = nullptr) CF_RETURNS_RETAINED {
  CGImageSourceRef src = from ? (CGImageSourceRef)CFRetain(from) : CGImageSourceCreateWithData((__bridge CFDataRef)d, nullptr);
  if (!src) return nullptr;
  NSDictionary* o = @{(id)kCGImageSourceCreateThumbnailFromImageAlways: @YES, (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
                      (id)kCGImageSourceThumbnailMaxPixelSize: @(maxPx), (id)kCGImageSourceShouldCacheImmediately: @YES};
  CGImageRef t = CGImageSourceCreateThumbnailAtIndex(src, at, (__bridge CFDictionaryRef)o);
  CFRelease(src);
  if (!t) return nullptr;
  // Redraw into the native premultiplied BGRA layout so compositing is a straight blit.
  size_t w = CGImageGetWidth(t), h = CGImageGetHeight(t);
  static CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  CGContextRef c = CGBitmapContextCreate(nullptr, w, h, 8, 0, cs, (uint32_t)kCGImageAlphaPremultipliedFirst | (uint32_t)kCGBitmapByteOrder32Little);
  if (!c) return t;
  CGContextDrawImage(c, CGRectMake(0, 0, w, h), t);
  CGImageRef r = CGBitmapContextCreateImage(c);
  CGContextRelease(c); CGImageRelease(t);
  return r;
}
static void naturalSize(Image& im) {
  sv head((const char*)im.data.bytes, std::min<size_t>(im.data.length, 512));
  if (contains(head, "<svg") || (contains(head, "<?xml") && contains(sv((const char*)im.data.bytes, im.data.length), "<svg"))) {
    im.svg = true; CGImageRef b = renderSvgImage(sv((const char*)im.data.bytes, im.data.length), im.w, im.h, 1); if (b) CGImageRelease(b); return;
  }
  CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)im.data, nullptr);
  if (!src) return;
  if (NSDictionary* p = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, 0, nullptr))) {
    im.w = [p[(id)kCGImagePropertyPixelWidth] intValue]; im.h = [p[(id)kCGImagePropertyPixelHeight] intValue];
    if ([p[(id)kCGImagePropertyOrientation] intValue] >= 5) std::swap(im.w, im.h);
  }
  NSString* type = (__bridge NSString*)CGImageSourceGetType(src); id key = [type isEqual:@"com.compuserve.gif"] ? (__bridge id)kCGImagePropertyGIFDictionary : [type isEqual:@"org.webmproject.webp"] ? (__bridge id)kCGImagePropertyWebPDictionary : [type isEqual:@"public.png"] ? (__bridge id)kCGImagePropertyPNGDictionary : nil;
  if (size_t n = CGImageSourceGetCount(src); key && n > 1 && n < 3000) {
    for (size_t i = 0; i < n; i++) { NSDictionary* q = [(NSDictionary*)CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, i, nullptr)) objectForKey:key]; float s = [(q[@"UnclampedDelayTime"] ?: q[@"DelayTime"]) floatValue]; im.delays.push_back(s < .011f ? .1f : s); }
    NSDictionary* all = [(NSDictionary*)CFBridgingRelease(CGImageSourceCopyProperties(src, nullptr)) objectForKey:key]; im.loops = [all[@"LoopCount"] intValue]; im.frames = (int)n; im.src = (CGImageSourceRef)CFRetain(src);
  }
  CFRelease(src);
}
void ImageCache::discard(Image& im) {
  enc_ -= std::min<size_t>(enc_, im.data.length);
  im.data = nil;
  store(im, nullptr, 0);
}
void ImageCache::clear() {
  // In-flight work may retain Image objects. Invalidate it before releasing the map.
  lifetime_.reset();
  for (auto& [u, im] : map_) discard(*im);
  map_.clear();
  total_ = enc_ = floor_ = 0;
  lifetime_ = std::make_shared<int>(0);
}
void ImageCache::orphan(const Str& url) {
  for (auto& [k, im] : map_) if (im->url == url) im->orphan = true;
}
void ImageCache::bytes(const Str& url, std::function<void(NSData*)> cb, bool cors, bool creds) {
  auto i = peek(url, cors, creds);
  if (i && i->data) { cb(i->data); return; }
  if (!fetch) { cb(nil); return; }
  std::weak_ptr<int> life = lifetime_;
  fetch(url, cors, creds, [life, cb](NSData* d, bool ok, bool, bool) {
    if (life.lock()) cb(ok ? d : nil);
  });
}
ImageRef ImageCache::get(const Str& url, bool cors, bool creds) {
  auto& r = map_[key(url, cors, creds)];
  // Reuse pending and failed requests as well as successful ones. A different
  // cross-origin mode gets its own entry, including its own security state.
  if (r) return r;
  r = std::make_shared<Image>(); r->url = url; r->state = Image::Loading;
  r->requestCors = cors; r->requestCreds = creds;
  ImageRef im = r;
  std::weak_ptr<int> life = lifetime_;
  if (fetch) fetch(url, cors, creds, [this, life, im](NSData* d, bool ok, bool corsOk, bool originClean) {
    if (!life.lock() || peek(im->url, im->requestCors, im->requestCreds) != im) return;
    if (ok && d.length) { im->data = d; enc_ += d.length; naturalSize(*im); }
    im->corsOk = corsOk; im->originClean = originClean;
    im->state = im->w > 0 && im->h > 0 ? Image::Ready : Image::Failed;
    if (onReady) onReady(im.get());
  });
  return im;
}
void ImageCache::store(Image& im, CGImageRef b, int size) {
  if (im.bmp) { CGImageRelease(im.bmp); total_ -= im.bytes; }
  im.bmp = b; im.bmpSize = size; im.bytes = b ? CGImageGetBytesPerRow(b) * CGImageGetHeight(b) : 0; total_ += im.bytes;
}
static dispatch_queue_t decoder() { static dispatch_queue_t q = dispatch_queue_create("facet.decode", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_CONCURRENT, QOS_CLASS_USER_INITIATED, 0)); return q; }
// Shows an animated picture's next frame when its time comes. Painting that frame asks for the one after it, so a picture out of sight stands still.
void ImageCache::advance(Image& im) {
  if (im.ticking || still || !im.bmp) return; ImageRef keep = peek(im.url, im.requestCors, im.requestCreds); if (!keep || keep.get() != &im) return; int next = (im.at + 1) % im.frames, size = im.bmpSize; if (!next && im.loops && ++im.played >= im.loops) { im.frames = 1; return; }
  std::weak_ptr<int> life = lifetime_;
  im.ticking = true; dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(im.delays[im.at] * NSEC_PER_SEC)), decoder(), ^{ CGImageRef b = decode(nil, size, next, keep->src); soon(^{ if (!life.lock() || peek(keep->url, keep->requestCors, keep->requestCreds) != keep) { if (b) CGImageRelease(b); return; } keep->ticking = false; if (!b) return; keep->at = next; this->store(*keep, b, size); if (this->onDecoded) this->onDecoded(keep.get()); }); });
}
CGImageRef ImageCache::bitmap(Image& im, int maxPx) {
  im.used = ++tick_;
  if (im.state != Image::Ready) return nullptr;
  if (im.frames > 1) advance(im);
  int nat = std::max(im.w, im.h);
  int want = im.svg ? std::max(maxPx, 1) : std::min(nat, std::max(maxPx, 1));
  if (im.bmp && im.bmpSize >= want) return im.bmp;
  want = im.svg ? want : std::min(nat, (want + 63) / 64 * 64);
  if (!im.data) {
    if (!im.again && fetch) {
      ImageRef keep = peek(im.url, im.requestCors, im.requestCreds);
      if (keep && keep.get() == &im) {
        im.again = true; std::weak_ptr<int> life = lifetime_;
        fetch(im.url, im.requestCors, im.requestCreds, [this, life, keep](NSData* d, bool ok, bool, bool) {
          if (!life.lock() || peek(keep->url, keep->requestCors, keep->requestCreds) != keep) return;
          keep->again = false;
          if (ok && d.length) { keep->data = d; enc_ += d.length; } else keep->state = Image::Failed;
          if (onDecoded) onDecoded(keep.get());
        });
      }
    }
    return im.bmp;
  }
  if (im.svg) { int w, h; store(im, renderSvgImage(sv((const char*)im.data.bytes, im.data.length), w, h, want), want); return im.bmp; }
  if (sync) { store(im, decode(im.data, want, im.at), want); evict(); return im.bmp; }
  if (!im.decoding) {
    im.decoding = true;
    ImageRef keep = peek(im.url, im.requestCors, im.requestCreds); if (!keep || keep.get() != &im) { im.decoding = false; return im.bmp; }
    NSData* d = im.data;
    std::weak_ptr<int> life = lifetime_;
    int at = im.at; dispatch_async(decoder(), ^{ CGImageRef b = decode(d, want, at); soon(^{ if (!life.lock() || peek(keep->url, keep->requestCors, keep->requestCreds) != keep) { if (b) CGImageRelease(b); return; } keep->decoding = false; if (b) { this->store(*keep, b, want); this->evict(); } else keep->state = Image::Failed; if (this->onDecoded) this->onDecoded(keep.get()); }); });
  }
  return im.bmp;
}
void ImageCache::evict() {
  if (total_ > budget) {
    std::vector<Image*> v; for (auto& [u, i] : map_) if (i->bmp) v.push_back(i.get());
    std::sort(v.begin(), v.end(), [](Image* a, Image* b) { return a->used < b->used; });
    for (Image* i : v) { if (total_ <= budget * 3 / 4) break; if (i->used + 200 > tick_) break; store(*i, nullptr, 0); }
  }
  if (enc_ > std::max<size_t>(20u << 20, floor_ + (4u << 20)) || map_.size() > 4000) forget(10u << 20);
}
void ImageCache::trim(bool hard) { size_t b = budget; budget = hard ? 0 : b / 2; evict(); budget = b; forget(hard ? 0 : 8u << 20); }
// Drops downloaded files, oldest first. The size stays known, so nothing on the page moves; the file comes back from the HTTP cache when it is needed at another size.
void ImageCache::forget(size_t keep) {
  std::unordered_set<Str> live; if (shown) shown(live); std::vector<std::pair<uint64_t, Str>> v; for (auto& [u, i] : map_) if (i.use_count() == 1 && (i->state == Image::Ready || i->state == Image::Failed) && !i->decoding && !i->again) v.push_back({i->used, u});
  auto free = [&](Image& i) { enc_ -= std::min<size_t>(enc_, i.data.length); i.data = nil; };
  std::sort(v.begin(), v.end()); for (auto& [t, u] : v) {
    auto it = map_.find(u); Image& i = *it->second; bool used = live.count(i.url), local = sv(i.url).starts_with("blob:") || sv(i.url).starts_with("data:");
    if (!used && (i.orphan || map_.size() > 3000)) { discard(i); map_.erase(it); }
    // An animated image source retains its encoded data until the source is
    // released. Keep it accounted for along with the data property.
    else if (!local && !i.src && enc_ > keep) free(i);
  }
  floor_ = enc_;
}
}
