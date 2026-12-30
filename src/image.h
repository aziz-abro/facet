// Facet image cache: encoded bytes are kept, bitmaps are decoded at display size and evicted LRU.
// An endless feed would otherwise hold gigabytes of full-size photos.
#pragma once
#include "base.h"
#include <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
namespace facet {
struct Image {
  enum State { Idle, Loading, Ready, Failed } state = Idle;
  Str url;
  NSData* data = nil;
  int w = 0, h = 0;               // natural size, EXIF orientation applied
  bool svg = false, decoding = false;
  bool corsOk = false, originClean = false, requestCors = false, requestCreds = false;
  bool orphan = false, again = false; CGImageRef bmp = nullptr; int bmpSize = 0; size_t bytes = 0;  // decoded at max dimension bmpSize
  uint64_t used = 0;
  int frames = 1, at = 0, loops = 0, played = 0; std::vector<float> delays; CGImageSourceRef src = nullptr; bool ticking = false;  // animated pictures: seconds per frame, times to play (0: for ever)
  ~Image() { if (bmp) CGImageRelease(bmp); if (src) CFRelease(src); }
};
using ImageRef = std::shared_ptr<Image>;
class ImageCache {
 public:
  ImageCache() = default;
  ~ImageCache() { clear(); }
  ImageCache(const ImageCache&) = delete;
  ImageCache& operator=(const ImageCache&) = delete;
  std::function<void(const Str& url, bool cors, bool creds, std::function<void(NSData*, bool ok, bool corsOk, bool originClean)>)> fetch;
  std::function<void(Image*)> onReady;    // natural size known (layout may change)
  std::function<void(Image*)> onDecoded;  // repaint it
  bool still = false;                     // animated pictures do not move
  size_t budget = 64u << 20;              // decoded pixels; whatever is on screen stays regardless
  void trim(bool hard); void orphan(const Str& url);  // its blob: address is gone
  void bytes(const Str& url, std::function<void(NSData*)> cb, bool cors = false, bool creds = false);  // the file itself
  std::function<void(std::unordered_set<Str>&)> shown;          // addresses the page still uses
  ImageRef get(const Str& url, bool cors = false, bool creds = false);           // starts loading
  ImageRef peek(const Str& url, bool cors = false, bool creds = false) const {
    auto it = map_.find(key(url, cors, creds)); return it == map_.end() ? nullptr : it->second;
  }
  CGImageRef bitmap(Image& im, int maxPx); // may return a lower-res bitmap or null while decoding
  void evict();
  // Invalidate pending callbacks and release cached content when leaving a site.
  void clear();
  size_t decodedBytes() const { return total_; }
  size_t count() const { return map_.size(); }
  bool sync = false;                      // headless: decode on the calling thread
 private:
  std::unordered_map<Str, ImageRef> map_;
  static Str key(const Str& url, bool cors, bool creds) {
    Str k = url; k.push_back('\0'); k.push_back((cors ? 1 : 0) | (creds ? 2 : 0)); return k;
  }
  std::shared_ptr<int> lifetime_ = std::make_shared<int>(0);
  size_t total_ = 0, enc_ = 0, floor_ = 0; uint64_t tick_ = 0; void forget(size_t keep);
  void store(Image& im, CGImageRef b, int size); void advance(Image& im);
  void discard(Image& im);
};
CGImageRef renderSvgImage(sv source, int& w, int& h, int maxPx);  // svg.mm
}
