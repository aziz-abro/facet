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
  bool orphan = false, again = false; CGImageRef bmp = nullptr; int bmpSize = 0; size_t bytes = 0;  // decoded at max dimension bmpSize
  uint64_t used = 0;
  int frames = 1, at = 0, loops = 0, played = 0; std::vector<float> delays; CGImageSourceRef src = nullptr; bool ticking = false;  // animated pictures: seconds per frame, times to play (0: for ever)
  ~Image() { if (bmp) CGImageRelease(bmp); if (src) CFRelease(src); }
};
using ImageRef = std::shared_ptr<Image>;
class ImageCache {
 public:
  std::function<void(const Str& url, std::function<void(NSData*, bool ok)>)> fetch;
  std::function<void(Image*)> onReady;    // natural size known (layout may change)
  std::function<void(Image*)> onDecoded;  // repaint it
  bool still = false;                     // animated pictures do not move
  size_t budget = 64u << 20;              // decoded pixels; whatever is on screen stays regardless
  void trim(bool hard); void orphan(const Str& url) { if (auto i = peek(url)) i->orphan = true; }  // orphan: its blob: address is gone
  void bytes(const Str& url, std::function<void(NSData*)> cb);  // the file itself, fetched again if need be
  std::function<void(std::unordered_set<Str>&)> shown;          // addresses the page still uses
  ImageRef get(const Str& url);           // starts loading
  ImageRef peek(const Str& url) const { auto it = map_.find(url); return it == map_.end() ? nullptr : it->second; }
  CGImageRef bitmap(Image& im, int maxPx); // may return a lower-res bitmap or null while decoding
  void evict();
  size_t decodedBytes() const { return total_; }
  size_t count() const { return map_.size(); }
  bool sync = false;                      // headless: decode on the calling thread
 private:
  std::unordered_map<Str, ImageRef> map_;
  size_t total_ = 0, enc_ = 0, floor_ = 0; uint64_t tick_ = 0; void forget(size_t keep);
  void store(Image& im, CGImageRef b, int size); void advance(Image& im);
};
CGImageRef renderSvgImage(sv source, int& w, int& h, int maxPx);  // svg.mm
}
