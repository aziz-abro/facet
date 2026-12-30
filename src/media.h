// Facet media: <video>/<audio> on AVPlayer or fragmented-MP4 MSE. Frames are composited by a layer under the page.
#pragma once
#include "page.h"
#import <AVFoundation/AVFoundation.h>
namespace facet {
struct MseSource;
void meterAttach(AVPlayerItem* it); Str meterRead();  // test aid, see meter.mm
struct Media {
  Page* page; Element* el; AVPlayer* __strong player = nil; AVPlayerItemVideoOutput* __strong out = nil; id __strong endObs = nil;
  std::shared_ptr<MseSource> mse;
  uint64_t revision = 0;
  int w = 0, h = 0, ready = 0, network = 0, error = 0; double duration = NAN, seekTo = -1, lastTick = 0; bool paused = true, ended = false, seeking = false, started = false, muted = false, waiting = false, autoDone = false; float volume = 1, rate = 1;
  bool shown = false, lazy = false, parked = false, again = false, offscreen = false, byPage = false; double bufEnd = -1; void drop(); void park(); void quiet(); void rest(); bool far(float screens);
  Str src, temp; void dropTemp(); std::vector<JSObjectRef> promises; CGImageRef frame = nullptr;
  Media(Page* p, Element* e); ~Media();
  void attachMse(std::shared_ptr<MseSource> s);
  void load(); bool ensure(); void play(JSObjectRef cb); void pause(); void seek(double t); void tick(double now); CGImageRef still(); void settle(const Str& err); void fire(const char* t);
};
}
