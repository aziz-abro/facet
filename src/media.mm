#include "media.h"
#include "mse.h"
#import <CoreImage/CoreImage.h>
namespace facet {
static bool currentMedia(Page* p, Element* e, Media* m, uint64_t rev) {
  auto it = p->medias.find(e);
  return it != p->medias.end() && it->second.get() == m && m->revision == rev;
}
Media::Media(Page* p, Element* e) : page(p), el(e) { muted = e->hasAttr(intern("muted")); }
Media::~Media() { if (mse) { mse->detach(); mse.reset(); } if (endObs) [NSNotificationCenter.defaultCenter removeObserver:endObs]; [player pause]; [player replaceCurrentItemWithPlayerItem:nil]; dropTemp(); if (frame) CGImageRelease(frame); if (page->js) for (auto f : promises) JSValueUnprotect(page->js, f); }
void Media::attachMse(std::shared_ptr<MseSource> s) {
  if (mse == s) return;
  if (mse) { mse->detach(); mse.reset(); }
  drop();
  ready = network = error = 0; w = h = 0; duration = NAN; ended = seeking = started = waiting = false; seekTo = -1; autoDone = false;
  mse = std::move(s);
  if (mse) {
    mse->volume = volume; mse->muted = muted; mse->rate = rate;
    network = 2;
    mse->attach(this);
    fire("loadstart");
    page->mediaTick();
    page->wake();
  }
}
void Media::dropTemp() { if (!temp.empty()) [NSFileManager.defaultManager removeItemAtPath:ns(temp) error:nil]; temp.clear(); }
// Stops the player and lets go of it.
void Media::drop() { ++revision; if (mse) { mse->detach(); mse.reset(); } if (endObs) { [NSNotificationCenter.defaultCenter removeObserver:endObs]; endObs = nil; } [player pause]; [player replaceCurrentItemWithPlayerItem:nil]; dropTemp(); player = nil; out = nil; }
// A paused player nobody can see is given up; ensure() brings it back where it was, without telling the page.
void Media::park() { if (mse || !player || !paused || ready < 1 || error || seeking || !promises.empty() || !temp.empty()) return; double t = seekTo >= 0 ? seekTo : CMTimeGetSeconds(player.currentTime); drop(); parked = true; seekTo = isfinite(t) ? t : 0; }
bool Media::far(float k) { if (!el->connected || el->tag != T::video) return false; Box* b = el->box; if (!b) return page->doc->needsStyle || page->doc->needsLayout; Rect r = b->rect(); float w = page->vw, h = page->vh; return r.y > h * (1 + k) || r.y + r.h < -h * k || r.x > w * (1 + k) || r.x + r.w < -w * k; }
// A muted track is switched off: silence sent to the speaker still keeps the Mac awake.
void Media::quiet() { if (el->tag != T::video || w <= 0) return; bool on = !muted && volume > 0; for (AVPlayerItemTrack* t in player.currentItem.tracks) if ([t.assetTrack.mediaType isEqual:AVMediaTypeAudio] && t.enabled != on) t.enabled = on; }
// Silent clips that started by themselves rest while out of sight. Only a video being watched keeps the display on.
void Media::rest() {
  if (!player && !mse) return;
  bool see = shown && page->client->visible(), off = autoDone && !byPage && muted && !paused && !see;
  if (off != offscreen) {
    offscreen = off;
    if (mse) {
      if (mse->sync) [mse->sync setRate:(off || paused) ? 0 : rate];
    } else if (off) [player pause];
    else if (!paused) [player setRate:rate];
    if (!off) page->mediaTick();
  }
  if (!player) return;
  bool watch = see && !paused && !muted && volume > 0 && !el->hasAttr(intern("loop")); if (player.preventsDisplaySleepDuringVideoPlayback != watch) player.preventsDisplaySleepDuringVideoPlayback = watch;
}
void Media::fire(const char* t) { static const std::unordered_set<Str> loading = {"loadstart", "durationchange", "loadedmetadata", "loadeddata", "canplay", "canplaythrough", "seeking", "progress"}; if (again && loading.count(t)) return; page->dispatch(el, t, false, false); }
void Media::settle(const Str& err) { auto l = std::move(promises); promises.clear(); for (auto f : l) { JSValueRef a = err.empty() ? JSValueMakeNull(page->js) : jsStr(page->js, err); JSObjectCallAsFunction(page->js, f, nullptr, 1, &a, nullptr); JSValueUnprotect(page->js, f); } }
void Media::load() {
  settle("AbortError:The play() request was interrupted by a new load request."); drop(); lazy = parked = again = offscreen = byPage = false; bufEnd = -1; if (frame) { CGImageRelease(frame); frame = nullptr; }
  bool had = !src.empty(); src.clear(); ready = network = error = 0; w = h = 0; duration = NAN; ended = seeking = started = waiting = false; seekTo = -1; autoDone = false; if (had) fire("emptied"); lazy = el->attrOr(intern("preload")) != "none"; if (lazy && !far(1.5f)) ensure(); page->mediaTick(); page->wake();
}
bool Media::ensure() {
  if (mse || player) return true; lazy = false; if (parked) { parked = false; again = true; ready = 0; } sv s = el->attrOr(T::src); if (s.empty()) for (Element* c = el->firstElementChild(); c; c = c->nextElement()) if (c->tag == T::source && !c->attrOr(T::src).empty() && !contains(c->attrOr(T::type), "webm") && !contains(c->attrOr(T::type), "ogg")) { s = c->attrOr(T::src); break; } if (s.empty()) return false; src = page->resolve(s);
  if (auto mit = page->mseUrls.find(src); mit != page->mseUrls.end()) {
    if (auto sit = page->mseSources.find(mit->second); sit != page->mseSources.end()) { attachMse(sit->second); return true; }
    error = 4; network = 3; fire("error"); return false;
  }
  NSURL* u = nil; if (sv(src).starts_with("blob:") || sv(src).starts_with("data:")) {  // the player needs a file; it goes away with the video
    NSData* d = nil; Str mime; if (src[0] == 'd') { if (!parseDataUrl(src, mime, d)) return false; } else { auto q = page->blob(src); if (!q) return false; d = q->first; mime = q->second; }
    dropTemp(); NSString* f = [ns(page->tempDir()) stringByAppendingPathComponent:[NSUUID.UUID.UUIDString stringByAppendingString:contains(mime, "audio") ? @".m4a" : @".mp4"]]; [d writeToFile:f atomically:YES]; temp = str(f); u = [NSURL fileURLWithPath:f]; } else if (!sv(src).starts_with("https:") && !sv(src).starts_with("http:") && !(sv(src).starts_with("file:") && sv(page->url()).starts_with("file:"))) { error = 4; network = 3; fire("error"); return false; } else u = [NSURL URLWithString:ns(src)]; if (!u) return false;
  NSDictionary* o = @{@"AVURLAssetHTTPHeaderFieldsKey": @{@"User-Agent": ns(kUserAgent), @"Referer": ns(originOf(page->url()) + "/")}}; AVPlayerItem* it = [AVPlayerItem playerItemWithAsset:[AVURLAsset URLAssetWithURL:u options:o]]; it.preferredForwardBufferDuration = 12; meterAttach(it); player = [AVPlayer playerWithPlayerItem:it]; player.muted = muted; player.volume = volume; player.actionAtItemEnd = AVPlayerActionAtItemEndPause; player.preventsDisplaySleepDuringVideoPlayback = NO;
  Page* p = page; Element* e = el; auto* me = this; uint64_t rev = revision;
  endObs = [NSNotificationCenter.defaultCenter addObserverForName:AVPlayerItemDidPlayToEndTimeNotification object:it queue:nil usingBlock:^(NSNotification*) {
    soon(^{
      if (!currentMedia(p, e, me, rev) || me->player.currentItem != it) return;
      if (e->hasAttr(intern("loop"))) {
        [me->player seekToTime:kCMTimeZero]; [me->player playImmediatelyAtRate:me->rate]; me->fire("seeked"); return;
      }
      me->ended = me->paused = true;
      me->fire("timeupdate");
      if (!currentMedia(p, e, me, rev)) return;
      me->fire("pause");
      if (!currentMedia(p, e, me, rev)) return;
      me->fire("ended"); p->runInserted();
    });
  }];
  network = 2; fire("loadstart"); return true;
}
void Media::play(JSObjectRef cb) {
  if (cb) { JSValueProtect(page->js, cb); promises.push_back(cb); }
  if (!muted && volume > 0 && !page->userActivated) { settle("NotAllowedError:play() can only start with sound after the user interacts with the page."); return; }
  if (!ensure()) { settle("NotSupportedError:The element has no supported sources."); return; }
  if (mse) {
    if (ended) { ended = false; seekTo = -1; }
    bool was = paused; paused = false; started = true;
    mse->play();
    if (was) { fire("play"); if (ready < 3) { waiting = true; fire("waiting"); } }
    page->mediaTick(); page->markPaint(el);
    return;
  }
  if (ended) { ended = false; seekTo = -1; [player seekToTime:kCMTimeZero]; } bool was = paused; paused = false; [player setRate:rate]; started = true; if (was) { fire("play"); if (ready < 3) { waiting = true; fire("waiting"); } } page->mediaTick(); page->markPaint(el);
}
void Media::pause() {
  if (mse) { mse->pause(); if (paused) return; paused = true; settle("AbortError:The play() request was interrupted by a call to pause()."); if (page->js && page->doc) { fire("timeupdate"); fire("pause"); } return; }
  [player pause]; if (paused) return; paused = true; settle("AbortError:The play() request was interrupted by a call to pause()."); if (page->js && page->doc) { fire("timeupdate"); fire("pause"); }
}
void Media::seek(double t) {
  ensure();
  if (mse) {
    auto source = mse; Page* p = page; Element* e = el; Media* me = this; uint64_t rev = revision;
    ended = false; seeking = true; fire("seeking");
    if (currentMedia(p, e, me, rev) && me->mse == source) source->seek(t);
    return;
  }
  if (!player) return; ended = false; if (ready < 1) { seekTo = t; return; }
  t = std::max(0.0, t); if (isfinite(duration)) t = std::min(t, duration);
  AVPlayer* current = player; uint64_t rev = revision; Page* p = page; Element* e = el; auto* me = this; bool hush = again;
  seeking = true; fire("seeking");
  if (!currentMedia(p, e, me, rev)) return;
  [current seekToTime:CMTimeMakeWithSeconds(t, 600) toleranceBefore:CMTimeMake(1, 10) toleranceAfter:CMTimeMake(1, 10) completionHandler:^(BOOL finished) { soon(^{ auto it = p->medias.find(e); if (it == p->medias.end() || it->second.get() != me || me->revision != rev) return; me->seeking = false; if (hush || !finished) return; me->fire("timeupdate"); if (currentMedia(p, e, me, rev)) me->fire("seeked"); }); }];
}
void Media::tick(double now) {
  if (mse) { mse->tick(); return; }
  AVPlayerItem* it = player.currentItem; if (!it) return;
  Page* p = page; Element* e = el; auto* me = this; auto g = p->gen; uint64_t rev = revision;
  auto ok = [&] { auto found = p->medias.find(e); return g == p->gen && found != p->medias.end() && found->second.get() == me && me->revision == rev; };
  if (it.status == AVPlayerItemStatusFailed && !error) { error = 4; network = 3; page->log("error", "video: " + str(it.error.localizedDescription) + " " + src.substr(0, 160)); fire("error"); if (ok()) settle("NotSupportedError:The media could not be decoded."); return; }
  if (it.status == AVPlayerItemStatusReadyToPlay && ready < 1) { ready = 1; CGSize z = it.presentationSize; w = (int)std::fabs(z.width); h = (int)std::fabs(z.height); quiet(); duration = CMTIME_IS_INDEFINITE(it.duration) ? INFINITY : CMTimeGetSeconds(it.duration); if (el->connected) { page->doc->needsLayout = true; page->markPaint(el); } fire("durationchange"); if (ok()) fire("loadedmetadata"); if (!ok()) return; if (seekTo >= 0) { double t = seekTo; seekTo = -1; seek(t); if (!ok()) return; } if (el->tag == T::video && !page->client->hasVideoLayers() && !out) { out = [[AVPlayerItemVideoOutput alloc] initWithPixelBufferAttributes:@{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA)}]; [it addOutput:out]; } }
  if (ready >= 1 && ready < 4 && (it.isPlaybackLikelyToKeepUp || it.isPlaybackBufferFull || player.rate > 0)) { bool f = ready < 2; ready = 4; if (f) fire("loadeddata"); if (ok()) fire("canplay"); if (ok()) fire("canplaythrough"); if (!ok()) return; network = 1; again = false; }
  quiet(); rest(); if (offscreen) return;
  if (ready >= 4 && !paused) { bool stalled = player.timeControlStatus == AVPlayerTimeControlStatusWaitingToPlayAtSpecifiedRate && !it.isPlaybackLikelyToKeepUp; if (player.timeControlStatus == AVPlayerTimeControlStatusPaused && rate != 0 && !ended && !seeking) [player setRate:rate]; bool held = rate == 0 && (it.isPlaybackLikelyToKeepUp || it.isPlaybackBufferFull);  // Facebook holds the rate at 0 while buffering and waits for "playing"
    if ((player.timeControlStatus == AVPlayerTimeControlStatusPlaying || held) && (waiting || !promises.empty())) { waiting = false; fire("playing"); if (ok()) settle(""); } else if (stalled && !waiting) { waiting = true; fire("waiting"); } if (!ok()) return; if (now - lastTick > 230) { lastTick = now; fire("timeupdate"); if (!ok()) return; NSArray* b = it.loadedTimeRanges; double e = b.count ? CMTimeGetSeconds(CMTimeRangeGetEnd([b.lastObject CMTimeRangeValue])) : 0; if (e != bufEnd) { bufEnd = e; fire("progress"); } } }
  if (ok() && out && el->connected) { CMTime t = it.currentTime; if ([out hasNewPixelBufferForItemTime:t]) if (CVPixelBufferRef pb = [out copyPixelBufferForItemTime:t itemTimeForDisplay:nil]) { static CIContext* ci = [CIContext contextWithOptions:nil]; CIImage* im = [CIImage imageWithCVPixelBuffer:pb]; if (frame) CGImageRelease(frame); frame = [ci createCGImage:im fromRect:im.extent]; CVPixelBufferRelease(pb); page->markPaint(el); } }
}
CGImageRef Media::still() { return frame; }

Media* Page::media(Element* e, bool make) { auto it = medias.find(e); if (it != medias.end()) return it->second.get(); if (!make) return nullptr; auto& m = medias[e]; m = std::make_unique<Media>(this, e); return m.get(); }
void Page::mediaTick() {
  double wait = 240; for (auto& [e, m] : medias) if ((m->mse || m->player) && !m->error && (m->ready < 4 || m->waiting || m->seeking || !m->promises.empty() || (m->out && !m->paused) || (m->mse && !m->paused))) wait = 40;  // often only while something is about to change
  const double due = nowMs() + wait; if (tickDue_ && tickDue_ <= due + 1) return; tickDue_ = due; auto a = alive_;
  later(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_MSEC)), ^{
    if (!*a || tickDue_ != due) return;
    tickDue_ = 0;
    if (!js) return;
    bool busy = false; uint64_t g = gen;
    std::vector<Element*> l;
    for (auto& [e, m] : medias) l.push_back(e);
    for (Element* e : l) {
      auto it = medias.find(e);
      if (it == medias.end()) continue;
      it->second->tick(nowMs());
      if (g != gen) return;
      // Event handlers can remove or replace the media while tick dispatches.
      it = medias.find(e);
      if (it == medias.end()) continue;
      Media* m = it->second.get();
      if ((m->mse || m->player) && !m->error && ((!m->paused && !m->offscreen) || m->ready < 4)) busy = true;
    }
    runInserted();
    if (g == gen && busy) this->mediaTick();
  });
}
JSValueRef Page::mediaCall(Element* e, const Str& op, const Str& k, JSValueRef v) {
  Media* m = media(e, true); auto num = [&](double d) { return JSValueMakeNumber(js, d); }; auto bol = [&](bool b) { return JSValueMakeBoolean(js, b); };
  if (op == "play") { m->byPage = true; m->play(JSValueIsObject(js, v) ? (JSObjectRef)v : nullptr); return JSValueMakeUndefined(js); } if (op == "pause") { m->pause(); return JSValueMakeUndefined(js); } if (op == "load") { m->load(); return JSValueMakeUndefined(js); }
  if (op == "set") { double d = JSValueToNumber(js, v, nullptr); if (k == "currentTime") m->seek(d); else if (k == "volume") { m->volume = std::clamp(d, 0.0, 1.0); if (m->mse) m->mse->setVolume(m->volume); else m->player.volume = m->volume; m->quiet(); m->rest(); m->fire("volumechange"); } else if (k == "muted") { bool b = JSValueToBoolean(js, v); if (b != m->muted) { m->muted = b; if (m->mse) m->mse->setMuted(b); else m->player.muted = b; m->quiet(); m->rest(); m->fire("volumechange"); } } else if (k == "playbackRate") { m->rate = d; if (m->mse) m->mse->setRate((float)d); else if (!m->paused) m->player.rate = d; m->fire("ratechange"); } return JSValueMakeUndefined(js); }
  if (k == "currentTime") { if (m->mse) return num(m->mse->currentTime()); if (m->seekTo >= 0) return num(m->seekTo); double t = m->player ? CMTimeGetSeconds(m->player.currentTime) : 0; return num(isfinite(t) ? std::max(0.0, t) : 0); } if (k == "duration") return num(m->mse ? m->mse->duration() : m->duration); if (k == "paused") return bol(m->paused); if (k == "ended") return bol(m->ended); if (k == "seeking") return bol(m->seeking); if (k == "readyState") return num(m->ready); if (k == "networkState") return num(m->network); if (k == "volume") return num(m->volume); if (k == "muted") return bol(m->muted); if (k == "playbackRate") return num(m->rate); if (k == "videoWidth") return num(m->w); if (k == "videoHeight") return num(m->h); if (k == "error") return num(m->error);
  if (k == "buffered") {
    Vals out(js);
    if (m->mse) {
      for (auto [s0, e0] : m->mse->buffered()) {
        JSValueRef pair[2] = {num(s0), num(e0)};
        out.push_back(JSObjectMakeArray(js, 2, pair, nullptr));
      }
      return JSObjectMakeArray(js, out.size(), out.data(), nullptr);
    }
    NSArray* r = m->player.currentItem.loadedTimeRanges;
    if (r.count) {
      for (NSValue* nv in r) {
        CMTimeRange x = nv.CMTimeRangeValue;
        JSValueRef pair[2] = {num(CMTimeGetSeconds(x.start)), num(CMTimeGetSeconds(CMTimeRangeGetEnd(x)))};
        out.push_back(JSObjectMakeArray(js, 2, pair, nullptr));
      }
    }
    return JSObjectMakeArray(js, out.size(), out.data(), nullptr);
  }
  return JSValueMakeUndefined(js);
}
}  // namespace facet
