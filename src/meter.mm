// Test aid: with FACET_METER set, measures the sound a video is really producing.
#include "media.h"
#import <MediaToolbox/MediaToolbox.h>
#import <CoreAudio/CoreAudio.h>
#include <atomic>
namespace facet {
static std::atomic<float> gPeak{0};
static void process(MTAudioProcessingTapRef tap, CMItemCount n, MTAudioProcessingTapFlags, AudioBufferList* l, CMItemCount* got, MTAudioProcessingTapFlags* fl) {
  if (MTAudioProcessingTapGetSourceAudio(tap, n, l, fl, nullptr, got) != noErr) return;
  float p = gPeak; for (UInt32 b = 0; b < l->mNumberBuffers; b++) { auto* d = (const float*)l->mBuffers[b].mData; if (d) for (UInt32 i = 0; i < l->mBuffers[b].mDataByteSize / 4; i++) p = std::max(p, std::fabs(d[i])); } gPeak = p;
}
void meterAttach(AVPlayerItem* it) {
  static bool on = getenv("FACET_METER"); if (!on) return;
  [it.asset loadTracksWithMediaType:AVMediaTypeAudio completionHandler:^(NSArray<AVAssetTrack*>* t, NSError*) { soon(^{
    if (!t.count) return; MTAudioProcessingTapCallbacks cb = {}; cb.version = kMTAudioProcessingTapCallbacksVersion_0; cb.process = process; MTAudioProcessingTapRef tap = nullptr;
    if (MTAudioProcessingTapCreate(kCFAllocatorDefault, &cb, kMTAudioProcessingTapCreationFlag_PostEffects, &tap) != noErr) return;
    AVMutableAudioMixInputParameters* p = [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:t[0]]; p.audioTapProcessor = tap; CFRelease(tap); AVMutableAudioMix* m = [AVMutableAudioMix audioMix]; m.inputParameters = @[p]; it.audioMix = m; }); }];
}
// Loudest sample since the last call (0 to 1), and whether macOS says this process is sending audio to a device.
Str meterRead() {
  pid_t me = getpid(); AudioObjectID o = 0; UInt32 z = sizeof o, run = 0; AudioObjectPropertyAddress a = {kAudioHardwarePropertyTranslatePIDToProcessObject, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
  if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, sizeof me, &me, &z, &o) == noErr && o) { a.mSelector = kAudioProcessPropertyIsRunningOutput; z = sizeof run; AudioObjectGetPropertyData(o, &a, 0, nullptr, &z, &run); }
  char b[80]; snprintf(b, sizeof b, "peak %.3f, audio output %s", gPeak.exchange(0), run ? "on" : "off"); return b;
}
}  // namespace facet
