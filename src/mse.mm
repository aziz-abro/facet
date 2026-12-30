#include "mse.h"
#include "media.h"
#include "page.h"
#import <QuartzCore/QuartzCore.h>
#include <algorithm>
#include <cmath>
#include <cstring>

namespace facet {

// ---------------------------------------------------------------- sample & track lifetime
MseSample::MseSample(const MseSample& o)
    : dts(o.dts), pts(o.pts), dur(o.dur), sync(o.sync), video(o.video), queued(o.queued), data(o.data), fmt(o.fmt) {
  if (fmt) CFRetain(fmt);
}
MseSample& MseSample::operator=(const MseSample& o) {
  if (this == &o) return *this;
  if (fmt) CFRelease(fmt);
  dts = o.dts; pts = o.pts; dur = o.dur; sync = o.sync; video = o.video; queued = o.queued; data = o.data; fmt = o.fmt;
  if (fmt) CFRetain(fmt);
  return *this;
}
MseSample::MseSample(MseSample&& o) noexcept
    : dts(o.dts), pts(o.pts), dur(o.dur), sync(o.sync), video(o.video), queued(o.queued), data(o.data), fmt(o.fmt) {
  o.fmt = nullptr; o.data = nil;
}
MseSample& MseSample::operator=(MseSample&& o) noexcept {
  if (this == &o) return *this;
  if (fmt) CFRelease(fmt);
  dts = o.dts; pts = o.pts; dur = o.dur; sync = o.sync; video = o.video; queued = o.queued; data = o.data; fmt = o.fmt;
  o.fmt = nullptr; o.data = nil;
  return *this;
}
MseSample::~MseSample() { if (fmt) CFRelease(fmt); }
MseTrackInfo::~MseTrackInfo() { if (fmt) CFRelease(fmt); }

// ---------------------------------------------------------------- ISO-BMFF helpers
namespace {
static uint16_t r16(const uint8_t* p) { return (uint16_t)(p[0] << 8 | p[1]); }
static uint32_t r24(const uint8_t* p) { return (uint32_t)(p[0] << 16 | p[1] << 8 | p[2]); }
static uint32_t r32(const uint8_t* p) {
  return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | (uint32_t)p[3];
}
static int32_t ri32(const uint8_t* p) { return (int32_t)r32(p); }
static uint64_t r64(const uint8_t* p) { return ((uint64_t)r32(p) << 32) | r32(p + 4); }
static uint32_t cc(const char s[4]) { return r32((const uint8_t*)s); }

struct Mp4Box {
  uint32_t type = 0;
  size_t start = 0;
  size_t body = 0;
  size_t end = 0;
};

static bool readBoxHeader(const uint8_t* d, size_t len, size_t off, Mp4Box& out) {
  if (off > len || len - off < 8) return false;
  uint64_t sz = r32(d + off);
  uint32_t ty = r32(d + off + 4);
  size_t hdr = 8;
  if (sz == 1) {
    if (len - off < 16) return false;
    sz = r64(d + off + 8);
    hdr = 16;
  } else if (sz == 0) {
    sz = len - off;
  }
  if (sz < hdr || sz > len - off) return false;
  out = {ty, off, off + hdr, off + (size_t)sz};
  return true;
}

template <class F>
static void forBox(const uint8_t* d, size_t start, size_t end, F&& f) {
  size_t off = start;
  while (off + 8 <= end) {
    Mp4Box b;
    if (!readBoxHeader(d, end, off, b)) break;
    f(b);
    if (b.end <= off) break;
    off = b.end;
  }
}

static bool readDescrHeader(const uint8_t* d, size_t end, size_t& off, uint8_t& tag, size_t& len) {
  if (off >= end) return false;
  tag = d[off++];
  len = 0;
  for (int i = 0; i < 4; i++) {
    if (off >= end) return false;
    uint8_t b = d[off++];
    len = (len << 7) | (b & 0x7f);
    if (!(b & 0x80)) return true;
  }
  return false;
}

struct BitReader {
  const uint8_t* d;
  size_t bits;
  size_t pos = 0;
  uint32_t read(int n) {
    uint32_t v = 0;
    for (int i = 0; i < n; i++) {
      if (pos >= bits) return v << (n - i);
      v = (v << 1) | ((d[pos >> 3] >> (7 - (pos & 7))) & 1);
      pos++;
    }
    return v;
  }
};

static bool parseEsds(const uint8_t* body, size_t bodyLen, double& outRate, uint32_t& outCh,
                      const uint8_t*& outCookie, size_t& outCookieLen) {
  if (bodyLen < 5) return false;
  // Skip 4-byte FullBox version/flags; magic cookie for CoreMedia starts at tag 0x03.
  const uint8_t* desc = body + 4;
  size_t dlen = bodyLen - 4;
  outCookie = desc;
  outCookieLen = dlen;

  size_t off = 0;
  uint8_t tag = 0;
  size_t len = 0;
  if (!readDescrHeader(desc, dlen, off, tag, len) || tag != 0x03) return false;
  size_t esEnd = std::min(dlen, off + len);
  if (off + 3 > esEnd) return false;
  off += 2;  // ES_ID
  uint8_t flags = desc[off++];
  if (flags & 0x80) off += 2;                    // streamDependenceFlag
  if (flags & 0x40) { if (off >= esEnd) return false; off += 1 + desc[off]; }  // URL_Flag
  if (flags & 0x20) off += 2;                    // OCRstreamFlag

  while (off < esEnd) {
    if (!readDescrHeader(desc, esEnd, off, tag, len)) return false;
    size_t subEnd = std::min(esEnd, off + len);
    if (tag == 0x04) {
      if (off + 13 > subEnd) return false;
      off += 13;  // objectTypeIndication(1) + streamType(1) + bufferSizeDB(3) + maxBitrate(4) + avgBitrate(4)
      while (off < subEnd) {
        uint8_t stag = 0;
        size_t slen = 0;
        if (!readDescrHeader(desc, subEnd, off, stag, slen)) return false;
        size_t sEnd = std::min(subEnd, off + slen);
        if (stag == 0x05 && off < sEnd) {
          BitReader br{desc + off, (sEnd - off) * 8};
          uint32_t aot = br.read(5);
          if (aot == 31) aot = 32 + br.read(6);
          uint32_t sfi = br.read(4);
          static const double kRates[13] = {
              96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350};
          if (sfi == 15) outRate = (double)br.read(24);
          else if (sfi < 13) outRate = kRates[sfi];
          uint32_t ch = br.read(4);
          static const uint32_t kCh[8] = {0, 1, 2, 3, 4, 5, 6, 8};
          if (ch > 0 && ch < 8) outCh = kCh[ch];
          return outRate > 0 && outCh > 0;
        }
        off = sEnd;
      }
      return false;
    }
    off = subEnd;
  }
  return false;
}

static bool parseStsd(const uint8_t* d, const Mp4Box& stsd, MseTrackInfo& t, Str& err) {
  if (stsd.body + 8 > stsd.end) return false;
  uint32_t count = r32(d + stsd.body + 4);
  size_t off = stsd.body + 8;
  for (uint32_t i = 0; i < count && off + 8 <= stsd.end; i++) {
    Mp4Box entry;
    if (!readBoxHeader(d, stsd.end, off, entry)) break;
    off = entry.end;
    if (entry.type == cc("avc1") || entry.type == cc("avc3")) {
      if (entry.body + 78 > entry.end) continue;
      int w = r16(d + entry.body + 24);
      int h = r16(d + entry.body + 26);
      if (w > 0 && h > 0) { t.width = w; t.height = h; }
      NSData* avcC = nil;
      forBox(d, entry.body + 78, entry.end, [&](const Mp4Box& ch) {
        if (ch.type == cc("avcC")) avcC = [NSData dataWithBytes:d + ch.body length:ch.end - ch.body];
      });
      if (!avcC || !avcC.length) { err = "Missing avcC box"; return false; }
      NSDictionary* exts = @{
        (id)kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: @{@"avcC": avcC},
      };
      CMVideoFormatDescriptionRef vf = nullptr;
      OSStatus st = CMVideoFormatDescriptionCreate(
          kCFAllocatorDefault, kCMVideoCodecType_H264,
          t.width > 0 ? t.width : 1, t.height > 0 ? t.height : 1,
          (__bridge CFDictionaryRef)exts, &vf);
      if (st != noErr || !vf) { err = "CMVideoFormatDescriptionCreate failed"; return false; }
      if (t.fmt) CFRelease(t.fmt);
      t.fmt = vf;
      t.isVideo = true;
      return true;
    }
    if (entry.type == cc("mp4a")) {
      if (entry.body + 28 > entry.end) continue;
      uint16_t ver = r16(d + entry.body + 8);
      size_t skip = 28 + (ver == 1 ? 16 : ver == 2 ? 36 : 0);
      if (entry.body + skip > entry.end) continue;
      double sr = (double)r32(d + entry.body + 24) / 65536.0;
      uint32_t ch = r16(d + entry.body + 16);
      const uint8_t* cookie = nullptr;
      size_t cookieLen = 0;
      bool gotEsds = false;
      forBox(d, entry.body + skip, entry.end, [&](const Mp4Box& chb) {
        if (chb.type == cc("esds")) gotEsds = parseEsds(d + chb.body, chb.end - chb.body, sr, ch, cookie, cookieLen);
      });
      if (!gotEsds || sr <= 0 || ch == 0) { err = "Invalid mp4a/esds"; return false; }
      AudioStreamBasicDescription asbd{};
      asbd.mSampleRate = sr;
      asbd.mFormatID = kAudioFormatMPEG4AAC;
      asbd.mFormatFlags = kMPEG4Object_AAC_LC;
      asbd.mFramesPerPacket = 1024;
      asbd.mChannelsPerFrame = ch;
      CMAudioFormatDescriptionRef af = nullptr;
      OSStatus st = CMAudioFormatDescriptionCreate(
          kCFAllocatorDefault, &asbd, 0, nullptr, cookieLen, cookie, nullptr, &af);
      if (st != noErr || !af) { err = "CMAudioFormatDescriptionCreate failed"; return false; }
      if (t.fmt) CFRelease(t.fmt);
      t.fmt = af;
      t.isAudio = true;
      return true;
    }
  }
  err = "Unsupported codec in stsd";
  return false;
}

static bool parseMoov(MseBuffer& b, const uint8_t* d, const Mp4Box& moov, Str& err) {
  std::vector<std::unique_ptr<MseTrackInfo>> tracks;
  std::unordered_map<uint32_t, MseTrackDefaults> trexMap;
  uint32_t mTimescale = 1;
  uint64_t mDur = 0;
  forBox(d, moov.body, moov.end, [&](const Mp4Box& ch) {
    if (ch.type == cc("mvhd") && ch.body + 20 <= ch.end) {
      uint8_t v = d[ch.body];
      if (v == 1 && ch.body + 32 <= ch.end) { mTimescale = r32(d + ch.body + 20); mDur = r64(d + ch.body + 24); }
      else if (v == 0) { mTimescale = r32(d + ch.body + 12); mDur = r32(d + ch.body + 16); }
    } else if (ch.type == cc("mvex")) {
      forBox(d, ch.body, ch.end, [&](const Mp4Box& x) {
        if (x.type == cc("trex") && x.body + 24 <= x.end) {
          uint32_t tid = r32(d + x.body + 4);
          trexMap[tid] = {r32(d + x.body + 8), r32(d + x.body + 12), r32(d + x.body + 16), r32(d + x.body + 20)};
        }
      });
    } else if (ch.type == cc("trak")) {
      auto t = std::make_unique<MseTrackInfo>();
      uint32_t hdlr = 0;
      forBox(d, ch.body, ch.end, [&](const Mp4Box& tc) {
        if (tc.type == cc("tkhd") && tc.body + 84 <= tc.end) {
          uint8_t v = d[tc.body];
          size_t base = tc.body + (v == 1 ? 20 : 12);
          if (base + 4 <= tc.end) t->id = r32(d + base);
          size_t dim = tc.body + (v == 1 ? 88 : 76);
          if (dim + 8 <= tc.end) {
            int tw = (int)(r32(d + dim) >> 16);
            int th = (int)(r32(d + dim + 4) >> 16);
            if (tw > 0 && th > 0) { t->width = tw; t->height = th; }
          }
        } else if (tc.type == cc("mdia")) {
          forBox(d, tc.body, tc.end, [&](const Mp4Box& mc) {
            if (mc.type == cc("mdhd") && mc.body + 20 <= mc.end) {
              uint8_t v = d[mc.body];
              if (v == 1 && mc.body + 32 <= mc.end) { t->timescale = r32(d + mc.body + 20); t->duration = r64(d + mc.body + 24); }
              else if (v == 0) { t->timescale = r32(d + mc.body + 12); t->duration = r32(d + mc.body + 16); }
            } else if (mc.type == cc("hdlr") && mc.body + 12 <= mc.end) {
              hdlr = r32(d + mc.body + 8);
            } else if (mc.type == cc("minf")) {
              forBox(d, mc.body, mc.end, [&](const Mp4Box& nc) {
                if (nc.type == cc("stbl")) {
                  forBox(d, nc.body, nc.end, [&](const Mp4Box& sc) {
                    if (sc.type == cc("stsd")) parseStsd(d, sc, *t, err);
                  });
                }
              });
            }
          });
        }
      });
      if (t->fmt && (hdlr == cc("vide") || hdlr == cc("soun") || t->isVideo || t->isAudio)) {
        if (hdlr == cc("vide")) { t->isVideo = true; t->isAudio = false; }
        else if (hdlr == cc("soun")) { t->isAudio = true; t->isVideo = false; }
        if (t->timescale == 0) t->timescale = 1;
        tracks.push_back(std::move(t));
      }
    }
  });
  if (tracks.empty()) { if (err.empty()) err = "No supported tracks in moov"; return false; }
  for (auto& t : tracks) {
    if (auto it = trexMap.find(t->id); it != trexMap.end()) t->defaults = it->second;
    if (t->isVideo) { b.isVideo = true; if (t->width > 0) b.width = t->width; if (t->height > 0) b.height = t->height; }
    if (t->isAudio) b.isAudio = true;
  }
  b.tracks = std::move(tracks);
  b.movieTimescale = mTimescale ? mTimescale : 1;
  b.movieDuration = mDur;
  if (mDur > 0 && mTimescale > 0) b.initDuration = (double)mDur / (double)mTimescale;
  b.hasInit = true;
  err.clear();
  return true;
}

static MseTrackInfo* findTrack(MseBuffer& b, uint32_t id) {
  for (auto& t : b.tracks) if (t->id == id) return t.get();
  return nullptr;
}

static bool parseFragment(MseBuffer& b, const uint8_t* d, size_t moofOff, size_t moofEnd, size_t totalLen, Str& err) {
  if (!b.hasInit) { err = "Fragment arrived before init segment"; return false; }
  Mp4Box moof;
  if (!readBoxHeader(d, totalLen, moofOff, moof) || moof.type != cc("moof")) return false;
  std::vector<MseSample> added;
  bool valid = true;
  forBox(d, moof.body, moof.end, [&](const Mp4Box& ch) {
    if (ch.type != cc("traf")) return;
    uint32_t tid = 0;
    uint64_t baseOffset = moofOff;
    bool hasBaseDataOffset = false;
    bool defaultBaseIsMoof = false;
    MseTrackDefaults td{};
    uint64_t decodeTime = 0;
    bool hasTfdt = false;
    std::vector<Mp4Box> truns;
    forBox(d, ch.body, ch.end, [&](const Mp4Box& tc) {
      if (tc.type == cc("tfhd") && tc.body + 8 <= tc.end) {
        uint32_t flags = r24(d + tc.body + 1);
        tid = r32(d + tc.body + 4);
        if (auto* tr = findTrack(b, tid)) td = tr->defaults;
        size_t p = tc.body + 8;
        if (flags & 0x01) { if (p + 8 <= tc.end) { baseOffset = (size_t)r64(d + p); hasBaseDataOffset = true; } p += 8; }
        if (flags & 0x02) { if (p + 4 <= tc.end) td.sampleDescIdx = r32(d + p); p += 4; }
        if (flags & 0x08) { if (p + 4 <= tc.end) td.dur = r32(d + p); p += 4; }
        if (flags & 0x10) { if (p + 4 <= tc.end) td.size = r32(d + p); p += 4; }
        if (flags & 0x20) { if (p + 4 <= tc.end) td.flags = r32(d + p); p += 4; }
        if (flags & 0x020000) defaultBaseIsMoof = true;
      } else if (tc.type == cc("tfdt") && tc.body + 8 <= tc.end) {
        uint8_t v = d[tc.body];
        if (v == 1 && tc.body + 12 <= tc.end) { decodeTime = r64(d + tc.body + 4); hasTfdt = true; }
        else if (v == 0) { decodeTime = r32(d + tc.body + 4); hasTfdt = true; }
      } else if (tc.type == cc("trun")) {
        truns.push_back(tc);
      }
    });
    (void)defaultBaseIsMoof;
    (void)hasBaseDataOffset;
    MseTrackInfo* track = findTrack(b, tid);
    if (!track || !track->fmt) return;
    double scale = (double)track->timescale;
    uint64_t curDts = hasTfdt ? decodeTime : 0;
    size_t cursor = baseOffset;
    for (const Mp4Box& trun : truns) {
      if (trun.body + 8 > trun.end) continue;
      uint8_t ver = d[trun.body];
      uint32_t flags = r24(d + trun.body + 1);
      uint32_t count = r32(d + trun.body + 4);
      size_t p = trun.body + 8;
      size_t perSample = ((flags & 0x100) ? 4 : 0) + ((flags & 0x200) ? 4 : 0)
                       + ((flags & 0x400) ? 4 : 0) + ((flags & 0x800) ? 4 : 0);
      if (flags & 0x01) {
        if (p + 4 > trun.end) continue;
        int32_t rel = ri32(d + p);
        p += 4;
        cursor = (size_t)((int64_t)baseOffset + rel);
      }
      uint32_t firstFlags = td.flags;
      bool hasFirstFlags = (flags & 0x04) != 0;
      if (hasFirstFlags) {
        if (p + 4 > trun.end) continue;
        firstFlags = r32(d + p);
        p += 4;
      }
      if (count > 1000000 || (perSample && count > (trun.end - p) / perSample) ||
          (!perSample && count && (!td.size || count > totalLen / td.size))) {
        valid = false; return;
      }
      for (uint32_t i = 0; i < count; i++) {
        uint32_t sDur = td.dur;
        uint32_t sSize = td.size;
        uint32_t sFlags = (i == 0 && hasFirstFlags) ? firstFlags : td.flags;
        int64_t cto = 0;
        if (flags & 0x100) { if (p + 4 > trun.end) break; sDur = r32(d + p); p += 4; }
        if (flags & 0x200) { if (p + 4 > trun.end) break; sSize = r32(d + p); p += 4; }
        if (flags & 0x400) { if (p + 4 > trun.end) break; sFlags = r32(d + p); p += 4; }
        if (flags & 0x800) {
          if (p + 4 > trun.end) break;
          cto = ver == 0 ? (int64_t)r32(d + p) : (int64_t)ri32(d + p);
          p += 4;
        }
        if (sSize == 0 || cursor > totalLen || sSize > totalLen - cursor) {
          valid = false; return;
        }
        double dts = (double)curDts / scale + b.timestampOffset;
        double pts = (double)((int64_t)curDts + cto) / scale + b.timestampOffset;
        double dur = (double)sDur / scale;
        curDts += sDur;
        if (pts < b.appendWindowStart - 1e-6 || pts >= b.appendWindowEnd) { cursor += sSize; continue; }
        MseSample s;
        s.dts = dts;
        s.pts = pts;
        s.dur = dur;
        s.video = track->isVideo;
        s.sync = track->isAudio || !((sFlags >> 16) & 1) || ((sFlags >> 24) & 3) == 2;
        s.data = [NSData dataWithBytes:d + cursor length:sSize];
        s.fmt = track->fmt;
        CFRetain(s.fmt);
        if (pts + dur > b.highestEnd) b.highestEnd = pts + dur;
        added.push_back(std::move(s));
        cursor += sSize;
      }
    }
  });
  if (!valid) { err = "Invalid fragment sample data"; return false; }
  if (!added.empty()) {
    b.samples.insert(b.samples.end(), std::make_move_iterator(added.begin()), std::make_move_iterator(added.end()));
    std::stable_sort(b.samples.begin(), b.samples.end(), [](const MseSample& a, const MseSample& c) { return a.dts < c.dts; });
    // New segments may precede already queued samples after an adaptive switch.
    // Queued flags survive the sort, so scanning again cannot duplicate them.
    b.videoCursor = b.audioCursor = 0;
  }
  return true;
}

static std::vector<std::pair<double, double>> coalesce(std::vector<std::pair<double, double>> r) {
  if (r.empty()) return r;
  std::sort(r.begin(), r.end());
  std::vector<std::pair<double, double>> out;
  out.push_back(r[0]);
  for (size_t i = 1; i < r.size(); i++) {
    if (r[i].first <= out.back().second + 0.08) {
      if (r[i].second > out.back().second) out.back().second = r[i].second;
    } else {
      out.push_back(r[i]);
    }
  }
  return out;
}

static std::vector<std::pair<double, double>> intersectRanges(
    const std::vector<std::pair<double, double>>& a,
    const std::vector<std::pair<double, double>>& b) {
  std::vector<std::pair<double, double>> out;
  size_t i = 0, j = 0;
  while (i < a.size() && j < b.size()) {
    double lo = std::max(a[i].first, b[j].first);
    double hi = std::min(a[i].second, b[j].second);
    if (hi > lo) out.push_back({lo, hi});
    if (a[i].second < b[j].second) i++;
    else j++;
  }
  return out;
}

static CMSampleBufferRef makeSampleBuffer(const MseSample& s) {
  if (!s.data || !s.data.length || !s.fmt) return nullptr;
  size_t len = s.data.length;
  CMBlockBufferRef bb = nullptr;
  OSStatus st = CMBlockBufferCreateWithMemoryBlock(
      kCFAllocatorDefault, nullptr, len, kCFAllocatorDefault, nullptr, 0, len, 0, &bb);
  if (st != kCMBlockBufferNoErr || !bb) return nullptr;
  st = CMBlockBufferReplaceDataBytes(s.data.bytes, bb, 0, len);
  if (st != kCMBlockBufferNoErr) { CFRelease(bb); return nullptr; }
  CMSampleTimingInfo timing{};
  timing.duration = CMTimeMakeWithSeconds(std::max(0.0, s.dur), 90000);
  timing.presentationTimeStamp = CMTimeMakeWithSeconds(std::max(0.0, s.pts), 90000);
  timing.decodeTimeStamp = CMTimeMakeWithSeconds(std::max(0.0, s.dts), 90000);
  size_t sampleSize = len;
  CMSampleBufferRef sb = nullptr;
  st = CMSampleBufferCreateReady(
      kCFAllocatorDefault, bb, s.fmt, 1, 1, &timing, 1, &sampleSize, &sb);
  CFRelease(bb);
  if (st != noErr || !sb) return nullptr;
  if (!s.sync) {
    CFArrayRef atts = CMSampleBufferGetSampleAttachmentsArray(sb, true);
    if (atts && CFArrayGetCount(atts) > 0) {
      auto dict = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(atts, 0);
      CFDictionarySetValue(dict, kCMSampleAttachmentKey_NotSync, kCFBooleanTrue);
    }
  }
  return sb;
}
}  // namespace

// ---------------------------------------------------------------- MseBuffer
bool MseBuffer::append(const uint8_t* bytes, size_t len, Str& err) {
  if (bytes && len) pending.insert(pending.end(), bytes, bytes + len);
  size_t off = 0;
  size_t consumeTo = 0;
  while (off < pending.size()) {
    Mp4Box box;
    if (!readBoxHeader(pending.data(), pending.size(), off, box)) break;
    if (box.type == cc("moov")) {
      if (!parseMoov(*this, pending.data(), box, err)) return false;
      moofStart = std::string::npos;
      consumeTo = box.end;
    } else if (box.type == cc("moof")) {
      moofStart = box.start;
    } else if (box.type == cc("mdat")) {
      if (moofStart != std::string::npos) {
        if (!parseFragment(*this, pending.data(), moofStart, box.start, box.end, err)) return false;
        moofStart = std::string::npos;
      }
      consumeTo = box.end;
    } else if (moofStart == std::string::npos) {
      consumeTo = box.end;
    }
    off = box.end;
  }
  if (consumeTo > 0) {
    pending.erase(pending.begin(), pending.begin() + (ptrdiff_t)consumeTo);
    if (moofStart != std::string::npos) {
      if (moofStart >= consumeTo) moofStart -= consumeTo;
      else moofStart = std::string::npos;
    }
  }
  return true;
}

void MseBuffer::remove(double start, double end) {
  if (end <= start) return;
  std::erase_if(samples, [&](const MseSample& s) { return s.pts >= start - 1e-6 && s.pts < end; });
  videoCursor = audioCursor = 0;
}

void MseBuffer::abort() {
  pending.clear();
  moofStart = std::string::npos;
}

std::vector<std::pair<double, double>> MseBuffer::buffered() const {
  if (samples.empty()) return {};
  std::vector<std::pair<double, double>> video, audio;
  for (const auto& s : samples) (s.video ? video : audio).push_back({s.pts, s.pts + std::max(0.0, s.dur)});
  if (isVideo && isAudio) return intersectRanges(coalesce(std::move(video)), coalesce(std::move(audio)));
  return coalesce(isVideo ? std::move(video) : std::move(audio));
}

// ---------------------------------------------------------------- MseSource
MseSource::MseSource(uint64_t id_, Page* p) : id(id_), page(p) {}
MseSource::~MseSource() { teardown(); }

void MseSource::teardown() {
  if (sync) {
    [sync setRate:0];
    if (videoLayer && videoAdded) {
      [sync removeRenderer:videoLayer.sampleBufferRenderer atTime:kCMTimeInvalid completionHandler:nil];
      videoAdded = false;
    }
    if (audioRenderer && audioAdded) {
      [sync removeRenderer:audioRenderer atTime:kCMTimeInvalid completionHandler:nil];
      audioAdded = false;
    }
    sync = nil;
  }
  videoLayer = nil;
  audioRenderer = nil;
  media = nullptr;
}

void MseSource::attach(Media* m) {
  media = m;
  readyState = "open";
  ensureRenderers();
  if (page && page->js) page->hook("mseEvent", {JSValueMakeNumber(page->js, (double)id), jsStr(page->js, "sourceopen")});
}

void MseSource::detach() {
  auto keepAlive = shared_from_this();
  if (media && page && page->client) {
    page->client->placeSampleLayer(media, nil, {}, Fit::Contain, false, 0);
  }
  teardown();
  buffers.clear();
  metaReady = dataReady = started = ended = false;
  paused = true; width = height = 0; nextTrim = 0; explicitDuration = NAN;
  if (readyState != "closed") {
    readyState = "closed";
    if (page && page->js) page->hook("mseEvent", {JSValueMakeNumber(page->js, (double)id), jsStr(page->js, "sourceclose")});
  }
}

MseBuffer* MseSource::addBuffer(const Str& mime, Str& err) {
  auto buf = std::make_shared<MseBuffer>();
  buf->mime = mime;
  buffers.push_back(buf);
  return buf.get();
}

bool MseSource::removeBuffer(size_t idx) {
  if (idx >= buffers.size()) return false;
  buffers.erase(buffers.begin() + (ptrdiff_t)idx);
  return true;
}

void MseSource::endOfStream(const Str& err) {
  if (!err.empty()) {
    readyState = "closed";
    if (media) { media->error = 3; media->fire("error"); }
    return;
  }
  readyState = "ended";
  if (page && page->js) page->hook("mseEvent", {JSValueMakeNumber(page->js, (double)id), jsStr(page->js, "sourceended")});
  tick();
}

void MseSource::ensureRenderers() {
  if (!sync) sync = [[AVSampleBufferRenderSynchronizer alloc] init];
  bool hasV = false, hasA = false;
  for (auto& b : buffers) {
    if (b->isVideo) { hasV = true; if (b->width > 0) width = b->width; if (b->height > 0) height = b->height; }
    if (b->isAudio) hasA = true;
  }
  if (hasV && !videoLayer) {
    videoLayer = [[AVSampleBufferDisplayLayer alloc] init];
    videoLayer.actions = @{@"bounds": NSNull.null, @"position": NSNull.null, @"hidden": NSNull.null};
    videoLayer.videoGravity = AVLayerVideoGravityResizeAspect;
  }
  if (hasV && videoLayer && !videoAdded) {
    [sync addRenderer:videoLayer.sampleBufferRenderer];
    videoAdded = true;
  }
  if (hasA && !audioRenderer) {
    audioRenderer = [[AVSampleBufferAudioRenderer alloc] init];
    audioRenderer.volume = volume;
    audioRenderer.muted = muted;
  }
  if (hasA && audioRenderer && !audioAdded) {
    [sync addRenderer:audioRenderer];
    audioAdded = true;
  }
}

void MseSource::resetCursors(double t) {
  for (auto& b : buffers) {
    size_t videoStart = 0, audioStart = 0;
    bool foundVideo = false, foundAudio = false;
    for (size_t i = 0; i < b->samples.size(); i++) {
      const auto& s = b->samples[i];
      if (s.video && s.sync && s.pts <= t + 1e-4) { videoStart = i; foundVideo = true; }
      if (!s.video && !foundAudio && s.pts + s.dur > t) { audioStart = i; foundAudio = true; }
    }
    for (size_t i = 0; i < b->samples.size(); i++) {
      auto& s = b->samples[i];
      s.queued = s.video ? (foundVideo && i < videoStart) : (foundAudio && i < audioStart);
    }
    b->videoCursor = b->audioCursor = 0;
  }
}

void MseSource::feed() {
  if (!sync) return;
  double now = currentTime();
  double horizon = now + 1.5;
  for (auto& b : buffers) {
    if (b->samples.empty()) continue;
    if (b->isVideo && videoLayer && videoAdded) {
      AVSampleBufferVideoRenderer* vr = videoLayer.sampleBufferRenderer;
      if (vr.requiresFlushToResumeDecoding) {
        [vr flush];
        resetCursors(now);
      }
      while (b->videoCursor < b->samples.size() && vr.isReadyForMoreMediaData) {
        auto& s = b->samples[b->videoCursor];
        if (!s.video || s.queued) { b->videoCursor++; continue; }
        if (s.dts > horizon) break;
        if (CMSampleBufferRef sb = makeSampleBuffer(s)) {
          [vr enqueueSampleBuffer:sb];
          CFRelease(sb);
        }
        s.queued = true;
        b->videoCursor++;
      }
    }
    if (b->isAudio && audioRenderer && audioAdded) {
      while (b->audioCursor < b->samples.size() && audioRenderer.isReadyForMoreMediaData) {
        auto& s = b->samples[b->audioCursor];
        if (s.video || s.queued) { b->audioCursor++; continue; }
        if (s.dts > horizon) break;
        if (CMSampleBufferRef sb = makeSampleBuffer(s)) {
          [audioRenderer enqueueSampleBuffer:sb];
          CFRelease(sb);
        }
        s.queued = true;
        b->audioCursor++;
      }
    }
  }
}

void MseSource::play() {
  ensureRenderers();
  if (ended) { ended = false; seek(0); }
  double t = currentTime();
  paused = false;
  started = true;
  if (sync) {
    feed();
    [sync setRate:(media && media->offscreen ? 0 : rate) time:CMTimeMakeWithSeconds(std::max(0.0, t), 600)];
  }
  if (page) page->mediaTick();
}

void MseSource::pause() {
  paused = true;
  if (sync) [sync setRate:0];
}

void MseSource::seek(double t) {
  auto keepAlive = shared_from_this();
  t = std::max(0.0, t);
  ended = false;
  ensureRenderers();
  if (videoLayer && videoAdded) [videoLayer.sampleBufferRenderer flush];
  if (audioRenderer && audioAdded) [audioRenderer flush];
  resetCursors(t);
  if (sync) {
    [sync setRate:(paused || (media && media->offscreen) ? 0.0f : rate) time:CMTimeMakeWithSeconds(t, 600)];
    feed();
  }
  if (media) {
    Media* target = media;
    media->seeking = false;
    target->fire("timeupdate");
    if (media == target) target->fire("seeked");
  }
}

void MseSource::setRate(float r) {
  rate = r;
  if (!paused && sync && !(media && media->offscreen)) [sync setRate:rate];
}

void MseSource::setVolume(float v) {
  volume = v;
  if (audioRenderer) audioRenderer.volume = v;
}

void MseSource::setMuted(bool m) {
  muted = m;
  if (audioRenderer) audioRenderer.muted = m;
}

double MseSource::currentTime() const {
  if (!sync) return 0;
  double t = CMTimeGetSeconds(sync.currentTime);
  return isfinite(t) ? std::max(0.0, t) : 0;
}

double MseSource::duration() const {
  if (isfinite(explicitDuration) && explicitDuration >= 0) return explicitDuration;
  double d = 0;
  for (auto& b : buffers) {
    if (isfinite(b->initDuration) && b->initDuration > d) d = b->initDuration;
    if (b->highestEnd > d) d = b->highestEnd;
  }
  return d > 0 ? d : NAN;
}

std::vector<std::pair<double, double>> MseSource::buffered() const {
  std::vector<std::vector<std::pair<double, double>>> all;
  for (auto& b : buffers) {
    auto r = b->buffered();
    if (r.empty()) return {};
    all.push_back(std::move(r));
  }
  if (all.empty()) return {};
  auto out = all[0];
  for (size_t i = 1; i < all.size(); i++) out = intersectRanges(out, all[i]);
  return out;
}

void MseSource::tick() {
  if (!media) return;
  auto keepAlive = shared_from_this();
  Media* target = media;
  ensureRenderers();
  bool anyInit = false, anyData = false;
  for (auto& b : buffers) {
    if (b->hasInit) anyInit = true;
    if (!b->samples.empty()) anyData = true;
  }
  if (width > 0 && height > 0 && (media->w != width || media->h != height)) {
    media->w = width; media->h = height;
    if (media->el->connected && page && page->doc) { page->doc->needsLayout = true; page->markPaint(media->el); }
  }
  double d = duration();
  if (isfinite(d) && (!isfinite(media->duration) || std::fabs(media->duration - d) > 0.01)) {
    media->duration = d;
    if (metaReady) media->fire("durationchange");
    if (media != target) return;
  }
  if (anyInit && !metaReady) {
    metaReady = true;
    media->ready = 1;
    media->duration = duration();
    media->fire("durationchange");
    if (media != target) return;
    media->fire("loadedmetadata");
    if (media != target) return;
  }
  if (anyData) {
    feed();
    if (!dataReady) {
      dataReady = true;
      media->ready = 4;
      media->fire("loadeddata");
      if (media != target) return;
      media->fire("canplay");
      if (media != target) return;
      media->fire("canplaythrough");
      if (media != target) return;
    }
  }
  if (!paused && !media->offscreen && dataReady) {
    if (media->waiting || !media->promises.empty()) {
      media->waiting = false;
      media->fire("playing");
      if (media != target) return;
      media->settle("");
      if (media != target) return;
    }
    double t = currentTime();
    // Retain a GOP before the back buffer boundary so seeking can still decode.
    // Sample buffers already submitted to the renderers own their data.
    if (t > 60 && t >= nextTrim) {
      nextTrim = t + 5;
      double cutoff = t - 30;
      for (auto& b : buffers) {
        double cut = cutoff;
        if (b->isVideo) {
          cut = 0;
          for (const auto& s : b->samples) {
            if (s.video && s.sync && s.pts <= cutoff) cut = std::max(cut, s.pts);
          }
        }
        if (cut > 0) b->remove(0, cut);
      }
    }
    if (readyState == "ended" && isfinite(d) && d > 0 && t >= d - 0.05) {
      if (media->el->hasAttr(intern("loop"))) {
        seek(0);
      } else {
        pause();
        ended = true;
        media->ended = media->paused = true;
        media->fire("timeupdate");
        if (media != target) return;
        media->fire("pause");
        if (media != target) return;
        media->fire("ended");
      }
      return;
    }
    double now = nowMs();
    if (now - media->lastTick > 230) {
      media->lastTick = now;
      media->fire("timeupdate");
    }
  }
}

}  // namespace facet
