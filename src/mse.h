// Facet MSE: minimal fragmented-MP4 (H.264 + AAC) Media Source Extensions
// driving AVSampleBufferRenderSynchronizer, AVSampleBufferDisplayLayer, and AVSampleBufferAudioRenderer.
#pragma once
#include "dom.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#include <deque>
#include <memory>
#include <utility>
#include <vector>

namespace facet {
class Page;
struct Media;

struct MseSample {
  double dts = 0, pts = 0, dur = 0;
  bool sync = false;
  bool video = false, queued = false;
  NSData* __strong data = nil;
  CMFormatDescriptionRef fmt = nullptr;
  MseSample() = default;
  MseSample(const MseSample& o);
  MseSample& operator=(const MseSample& o);
  MseSample(MseSample&& o) noexcept;
  MseSample& operator=(MseSample&& o) noexcept;
  ~MseSample();
};

struct MseTrackDefaults {
  uint32_t sampleDescIdx = 1;
  uint32_t dur = 0;
  uint32_t size = 0;
  uint32_t flags = 0;
};

struct MseTrackInfo {
  uint32_t id = 0;
  uint32_t timescale = 1;
  uint64_t duration = 0;
  bool isVideo = false;
  bool isAudio = false;
  int width = 0, height = 0;
  CMFormatDescriptionRef fmt = nullptr;
  MseTrackDefaults defaults{};
  ~MseTrackInfo();
};

struct MseBuffer {
  Str mime;
  double timestampOffset = 0;
  double appendWindowStart = 0;
  double appendWindowEnd = INFINITY;
  std::vector<uint8_t> pending;
  size_t moofStart = std::string::npos;
  uint32_t movieTimescale = 1;
  uint64_t movieDuration = 0;
  std::vector<std::unique_ptr<MseTrackInfo>> tracks;
  std::vector<MseSample> samples;
  bool hasInit = false;
  bool isVideo = false;
  bool isAudio = false;
  int width = 0, height = 0;
  double initDuration = NAN;
  double highestEnd = 0;
  size_t videoCursor = 0, audioCursor = 0;

  bool append(const uint8_t* bytes, size_t len, Str& err);
  void remove(double start, double end);
  void abort();
  std::vector<std::pair<double, double>> buffered() const;
};

struct MseSource : std::enable_shared_from_this<MseSource> {
  uint64_t id = 0;
  Page* page = nullptr;
  Media* media = nullptr;
  Str readyState = "closed";  // "closed", "open", "ended"
  double explicitDuration = NAN;
  std::vector<std::shared_ptr<MseBuffer>> buffers;

  AVSampleBufferRenderSynchronizer* __strong sync = nil;
  AVSampleBufferDisplayLayer* __strong videoLayer = nil;
  AVSampleBufferAudioRenderer* __strong audioRenderer = nil;
  bool videoAdded = false, audioAdded = false;
  bool metaReady = false, dataReady = false;
  bool paused = true, ended = false, started = false;
  float volume = 1, rate = 1;
  bool muted = false;
  int width = 0, height = 0;
  double nextTrim = 0;

  explicit MseSource(uint64_t id_, Page* p);
  ~MseSource();

  void attach(Media* m);
  void detach();
  MseBuffer* addBuffer(const Str& mime, Str& err);
  bool removeBuffer(size_t idx);
  void endOfStream(const Str& err);
  void resetCursors(double t);
  void ensureRenderers();
  void feed();
  void play();
  void pause();
  void seek(double t);
  void setRate(float r);
  void setVolume(float v);
  void setMuted(bool m);
  double currentTime() const;
  double duration() const;
  std::vector<std::pair<double, double>> buffered() const;
  void tick();
  void teardown();
};
}  // namespace facet
