#include <malloc/malloc.h>
#include <dlfcn.h>
#include "page.h"
#include "media.h"
#include "mse.h"
#import <AppKit/AppKit.h>
#import <objc/message.h>
// JavaScript modules. JavaScriptCore can link and run them, but the class that carries their source is not in its public headers, so it is looked up by name.
using facet::ns; using facet::str;
@interface FacetModules : NSObject { @public facet::Page* page; NSMutableDictionary<NSNumber*, NSArray*>* waiting; NSMutableDictionary<NSString*, NSString*>* inlined; int next; }
@end
@implementation FacetModules
- (void)context:(JSContext*)c fetchModuleForIdentifier:(JSValue*)i withResolveHandler:(JSValue*)ok andRejectHandler:(JSValue*)no {
  if (!page) return; int n = ++next; waiting[@(n)] = @[ok, no]; page->fetchModule(str(i.toString), n);
}
- (void)finish:(int)n url:(NSString*)u source:(NSString*)s {
  @autoreleasepool {
    NSArray<JSValue*>* h = waiting[@(n)]; [waiting removeObjectForKey:@(n)]; if (!h) return; JSContext* c = h[0].context; id script = nil; NSError* e = nil; Class k = NSClassFromString(@"JSScript"); SEL m = NSSelectorFromString(@"scriptOfType:withSource:andSourceURL:andBytecodeCache:inVirtualMachine:error:");
    if (s && [k respondsToSelector:m]) script = ((id (*)(id, SEL, NSInteger, id, id, id, id, NSError**))objc_msgSend)(k, m, 1, s, [NSURL URLWithString:u], nil, c.virtualMachine, &e);
    if (script) [h[0] callWithArguments:@[script]]; else [h[1] callWithArguments:@[[JSValue valueWithNewErrorFromMessage:[@"Could not load module " stringByAppendingString:u] inContext:c]]];
  }
}
@end
namespace facet {
static Element* elOf(Node* n) { return !n ? nullptr : n->isElement() ? (Element*)n : n->parentElement(); }
static double clockMs() { return nowMs(); }
// CSS alone decides how big this picture is.
static bool fixedSize(Element* e) { auto f = [](const Length& l) { return l.k == Length::Fixed && !l.pct; }; return e->tag == T::img && e->style && e->box && f(e->style->width) && f(e->style->height); }
Page::Page(PageClient* c, Net* n, Str dir, bool isWorker) : client(c), net(n), dir_(dir), isWorker_(isWorker) {
  loop_ = (CFRunLoopRef)CFRetain(currentLoop());
  if (isWorker_) return;
  images.fetch = [this](const Str& url, bool cors, bool creds, std::function<void(NSData*, bool, bool, bool)> cb) {
    if (sv(url).starts_with("blob:")) { auto q = blob(url); NSData* d = q ? q->first : nil; post(^{ cb(d, d != nil, true, true); }); return; }
    Str org = originOf(url_);
    Request r; r.url = url; r.dest = "image"; r.mode = cors ? "cors" : "no-cors"; r.credentials = !cors || creds ? "include" : "same-origin"; r.referrer = url_; r.origin = org;
    bool data = sv(url).starts_with("data:");
    getResource(r, [cb, data, cors, creds, url, org](const Response& x, NSData* d, const Str& err) {
      bool same = data || (originOf(url) == org && (x.url.empty() || originOf(x.url) == org));
      bool ok = err.empty() && x.ok();
      bool corsOk = false;
      if (!same && cors && ok) {
        Str acao = x.header("access-control-allow-origin");
        corsOk = (acao == org || (acao == "*" && !creds)) && (!creds || x.header("access-control-allow-credentials") == "true");
        if (!corsOk) ok = false;
      }
      bool clean = same || corsOk;
      cb(d, ok, clean, clean);
    });
  };
  images.onReady = [this](Image* im) {
    Str u = im->url; bool cors = im->requestCors, creds = im->requestCreds; auto a = alive_; bool ok = im->state == Image::Ready;
    if (doc && ok) { bool relayout = false, seen = false; for (auto& [e, st] : imgState_) if (st == 1 && imageUrlFor(e).first == u && imageRequestMode(e) == std::pair{cors, creds}) { markPaint(e); seen = true; relayout |= !fixedSize(e); } if (relayout) doc->needsLayout = true; else if (!seen) imageChanged(u); }
    uint64_t g = gen; soon(^{ if (*a && g == gen) this->imageDone(u, cors, creds); }); wake();
  };
  onWebFontNeeded = [this](const Str& url) {
    Request r; r.url = url; r.dest = "font"; r.mode = "cors"; r.referrer = url_; r.origin = originOf(url_);
    getResource(r, [=, this](const Response& x, NSData* d, const Str& err) {
      bool again = webFaceLoaded(url, err.empty() && x.ok() ? (__bridge CFDataRef)d : nullptr);
      if (again && doc) { doc->needsLayout = true; full_ = true; } if (js) hook("fonts", {}); runInserted(); wake();
    });
  };
  images.onDecoded = [this](Image* im) { imageChanged(im->url); };
  images.shown = [this](std::unordered_set<Str>& s) { for (auto& [e, st] : imgState_) if (e->connected) s.insert(imageUrlFor(e).first); };
}
void Page::retire() { *alive_ = false; teardown(); gen++; if (clock_) { CFRunLoopTimerInvalidate(clock_); CFRelease(clock_); clock_ = nullptr; } client = nullptr; }
Page::~Page() { if (!isWorker_) onWebFontNeeded = nullptr; *alive_ = false; teardown(); if (clock_) { CFRunLoopTimerInvalidate(clock_); CFRelease(clock_); } if (loop_) { CFRelease(loop_); loop_ = nullptr; } }
Str Page::resolve(sv u) { return facet::resolveUrl(base_.empty() ? sv(url_) : sv(base_), u); }
bool Page::isPassword() const { return doc && doc->focused && doc->focused->tag == T::input && ieq(doc->focused->attrOr(T::type), "password"); }
void Page::pauseMedia() {
  // A pause handler can add or remove other media elements.
  std::vector<Element*> playing;
  for (auto& [e, m] : medias) if (!m->paused) playing.push_back(e);
  uint64_t g = gen;
  for (Element* e : playing) {
    if (g != gen) return;
    auto it = medias.find(e);
    if (it != medias.end() && !it->second->paused) it->second->pause();
  }
  wake();
}
Str Page::title() { Element* h = doc ? doc->head() : nullptr; for (Element* e = h ? h->firstElementChild() : nullptr; e; e = e->nextElement()) if (e->tag == T::title) return Str(trim(e->textContent())); return ""; }

// ---------------------------------------------------------------- navigation
void Page::navigate(const Str& u, bool replace) {
  sv v = u; if (v.starts_with("javascript:") || v.empty()) return;
  Str a = url_.substr(0, url_.find('#')), b = u.substr(0, u.find('#'));
  if (a == b && u.find('#') != Str::npos) { fragment(u, replace); return; }
  load(u, "", replace);
}
void Page::hashChanged(const Str& from, const Str& to) {
  auto hash = [](const Str& s) -> sv { auto i = s.find('#'); return i == Str::npos ? sv{} : sv(s).substr(i); };
  if (hash(from) == hash(to)) return;
  auto a = alive_; uint64_t g = gen; Str oldUrl = from, newUrl = to;
  post(^{
    if (!*a || gen != g) return;
    hook("hashchange", {jsStr(js, oldUrl), jsStr(js, newUrl)});
    if (gen == g) runInserted();
  });
}
void Page::fragment(const Str& u, bool replace) {
  if (!doc || u.substr(0, u.find('#')) != url_.substr(0, url_.find('#'))) return;
  Str old = url_;
  if (old != u) {
    pushState(u, replace);
    hook("fragment", {});
    hashChanged(old, u);
  }
  size_t h = u.find('#');
  if (h == Str::npos) return;
  NSString* id = ns(sv(u).substr(h + 1));
  Str name = str(id.stringByRemovingPercentEncoding ?: id);
  if (auto it = doc->ids.find(intern(name)); !name.empty() && it != doc->ids.end() && !it->second.empty())
    scrollIntoView(it->second.front(), "start", false);
  else if (name.empty() || ieq(name, "top")) scrollWindow(0, 0, false);
}
static Str errorPage(const Str& why) {
  return "<!doctype html><title>Can’t open this page</title><style>body{margin:0;height:100vh;display:flex;align-items:center;justify-content:center;font:15px/22px -apple-system;background:#f0f2f5;color:#65676b;text-align:center}h1{font-size:22px;line-height:28px;margin:20px 0 6px;color:#1c1e21}p{margin:0 0 22px;max-width:380px}button{font:600 15px -apple-system;color:#fff;background:#0866ff;border:0;border-radius:8px;padding:0 22px;height:38px;cursor:pointer;transition:background-color .15s}button:hover{background:#0759e0}svg{color:#8a8d91;display:block;margin:auto}@media(prefers-color-scheme:dark){body{background:#18191a;color:#b0b3b8}h1{color:#e4e6eb}}</style><main><svg width='56' height='56' viewBox='0 0 56 56' fill='none' stroke='currentColor' stroke-width='3' stroke-linecap='round' stroke-linejoin='round'><path d='M10 24 L18 12 H38 L46 24 L28 46 Z M10 24 H46 M18 12 L24 24 L28 46 M38 12 L32 24 L28 46'/></svg><h1>Can’t open this page</h1><p>" + escapeHtml(why, false) + "</p><button autofocus onclick='location.reload()'>Try Again</button></main>";
}
// Turns a reply into something to show. False: it is a file, to be saved instead.
static bool pageFrom(const Response& x, NSData* d, Str& html) {
  html.assign((const char*)d.bytes, d.length); Str t = toLower(x.header("content-type")); t = Str(trim(sv(t).substr(0, t.find(';')))); if (toLower(x.header("content-disposition")).starts_with("attachment")) return false;
  if (t.empty() || t == "text/html" || t == "application/xhtml+xml") return true; Str name = escapeHtml(x.name, false);
  if (t.starts_with("image/")) html = "<!doctype html><title>" + name + "</title><style>body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;background:#0e0e0f}img{max-width:100%;max-height:100vh}</style><img src=\"" + escapeHtml(x.url, true) + "\">";
  else if (t.starts_with("text/") || contains(t, "json") || contains(t, "xml") || contains(t, "javascript")) html = "<!doctype html><title>" + name + "</title><style>body{margin:16px;background:#fff;color:#1c1e21}pre{margin:0;font:12px/18px ui-monospace,Menlo;white-space:pre-wrap;overflow-wrap:anywhere}@media(prefers-color-scheme:dark){body{background:#18191a;color:#e4e6eb}}</style><pre>" + escapeHtml(html, false) + "</pre>";
  else return false; return true;
}
bool Page::ask(const Str& kind, const Str& text) {
  modal_++; bool ok = client->dialog(kind, text); if (--modal_) return ok;
  auto a = alive_; soon(^{ if (!*a || modal_) return; if (js) { arm(); if (!tasks_.empty() && !taskQ_) drainTasks(); wake(); } if (auto f = std::move(held_nav_)) { held_nav_ = nullptr; f(); } }); return ok;
}
bool Page::mayLeave() { if (!js || !touched_) return true; uint64_t g = gen; if (!hookBool("leaving", {}) || g != gen) return true; bool go = ask("leave", ""); if (go) touched_ = false; return go; }
void Page::setOnline(bool on) { if (on == online) return; online = on; if (js) { dispatch(nullptr, on ? "online" : "offline", false, false); runInserted(); } if (on && failed_) reload(); }
void Page::load(const Str& url, const Str& post, bool replace, bool isPost, float restore, int traversal) {
  // Check before sending anything, including form data. An external browser can
  // open the destination, but never receives a form body from Facet.
  if (allowNavigation && !allowNavigation(url)) { client->openExternal(url); return; }
  if (!mayLeave()) return; net->cancel(docReq_); docReq_ = 0; want_ = url;
  uint64_t id = ++nav_; loading_ = true; navT0 = nowMs(); client->loading(true);
  Request r; r.url = url; r.dest = "document"; r.mode = "navigate"; r.credentials = "include"; r.userNavigation = url_.empty();
  if (!url_.empty()) { r.referrer = url_; r.origin = originOf(url_); }
  if (isPost || !post.empty()) { r.method = "POST"; r.body = [NSData dataWithBytes:post.data() length:post.size()]; r.headers.push_back({"Content-Type", "application/x-www-form-urlencoded"}); }
  auto a = alive_;
  auto outside = [=, this](const Str& u) { if (!*a || id != nav_ || !allowNavigation || allowNavigation(u)) return false; docReq_ = 0; loading_ = false; client->loading(false); client->openExternal(u); return true; };
  docReq_ = net->get(r, [=, this](const Response& x, NSData* d, const Str& err) {
    if (!*a || id != nav_) return; docReq_ = 0;
    Str html, final = x.url.empty() ? url : x.url;
    // URLSession can omit the fragment because it is local to the browser.
    if (auto h = url.find('#'); h != Str::npos && final.find('#') == Str::npos) final += url.substr(h);
    if (x.status == 204 || x.status == 205) { loading_ = false; client->loading(false); return; }
    if (!err.empty() || !d.length) html = errorPage(err.empty() ? "The server sent back an empty page (" + std::to_string(x.status) + ")." : err);
    if (x.status >= 400) log("error", "HTTP " + std::to_string(x.status) + " for the document");
    if (outside(final)) return; if (err.empty() && d.length && !pageFrom(x, d, html)) { loading_ = false; client->loading(false); client->saveFile(d, x.name); return; }
    auto show = [=, this] { if (!*a || id != nav_) return;
      // A stopped, superseded, or downloaded traversal must leave the active
      // history item alone. Only move the cursor when a document commits.
      if (traversal >= 0 && (traversal >= (int)history_.size() || history_[traversal].url != url)) {
        loading_ = false; client->loading(false); return;
      }
      if (hist_ >= 0 && (!replace || traversal >= 0)) history_[hist_].scroll = layout ? layout->scrollY : 0;
      if (traversal >= 0) hist_ = traversal;
      if (!replace || hist_ < 0) { history_.resize(hist_ + 1); history_.push_back({final, 0, 0}); hist_++; }
      else history_[hist_] = {final, 0, 0, restore};
      commit(html, final, x.referrer, restore); failed_ = !err.empty();
    };
    if (modal_) held_nav_ = show; else show();
  }, [=](const Str& u) { return !outside(u); });
}
void Page::loadHtml(const Str& html, const Str& url) { ++nav_; loading_ = true; history_.resize(hist_ + 1); history_.push_back({url, 0, 0}); hist_++; commit(html, url); }
void Page::reload() { if (!url_.empty()) load(url_, "", true, false, layout && !manualScroll() ? layout->scrollY : 0); }
void Page::stop() { ++nav_; net->cancel(docReq_); docReq_ = 0; loading_ = false; client->loading(false); if (url_.empty() && !want_.empty()) loadHtml(errorPage("Loading was stopped."), want_); }
int Page::pushState(const Str& u, bool replace) {
  int id = nextState_++;
  Entry next{u, gen, id, 0, manualScroll()};
  if (hist_ >= 0) history_[hist_].scroll = layout->scrollY;
  int start = replace && hist_ >= 0 ? hist_ : hist_ + 1;
  int end = replace ? hist_ + 1 : (int)history_.size();
  for (int i = start; i < end; i++) if (history_[i].gen == gen && history_[i].state)
    hook("discardState", {JSValueMakeNumber(js, history_[i].state)});
  if (replace && hist_ >= 0) history_[hist_] = next;
  else { history_.resize(hist_ + 1); history_.push_back(next); hist_++; }
  url_ = u; client->urlChanged(u); return id;
}
void Page::go(int d) {
  if (!canGo(d)) return; auto a = alive_; uint64_t g = gen;
  soon(^{
    if (!*a || gen != g || !canGo(d)) return;
    int target = hist_ + d; Entry e = history_[target];
    if (e.gen != gen) { load(e.url, "", true, false, e.manual ? 0 : e.scroll, target); return; }
    if (docReq_) stop();
    Str old = url_;
    if (layout) history_[hist_].scroll = layout->scrollY;
    hist_ = target; url_ = e.url; client->urlChanged(url_);
    hook("popstate", {JSValueMakeNumber(js, e.state)});
    if (gen != g) return;
    runInserted();
    if (url_ == e.url && !e.manual) scrollWindow(kNaN, e.scroll, false);
    hashChanged(old, e.url); wake();
  });
}

void Page::teardown() {
  if (!doc) return;
  for (auto id : resources_) net->cancel(id);
  resources_.clear();
  for (auto& [key, wait] : imgWait_) for (Element* e : wait) e->deref();
  imgWait_.clear(); imgPending_.clear();
  for (auto& [e, m] : medias) { client->placeVideo(m.get(), nil, {}, Fit::Fill, false, false); client->placeSampleLayer(m.get(), nil, {}, Fit::Fill, false, false); }
  for (auto& [id, s] : mseSources) s->teardown();
  mseSources.clear(); mseUrls.clear();
  platformTeardown(this); medias.clear(); canvases.clear(); parser_.reset(); parsing_ = false;
  // Callbacks for the old document will no longer run. Break the resource →
  // callbacks → resource cycle and release the nodes they kept alive.
  for (auto& [url, r] : res_) r->wait.clear();
  for (Element* e : pendingElements_) e->deref();
  pendingElements_.clear();
  for (Element* e : inserted_) e->deref();
  deferred_.clear(); inserted_.clear(); started_.clear(); res_.clear(); credentialedModules_.clear(); timers_.clear(); queue_.clear();
  images.clear(); frames_.clear();
  if (!bannerUrl_.empty()) { bannerUrl_.clear(); client->iframeBlocked("", false); }
  accessibleNodes.clear();
  findQ_.clear(); findAt_ = -1; selecting_ = winScrolled_ = false; geom_ = true;
  lastInput_ = -1e9; userActivated = false;
  for (auto& [k, v] : fetches_) net->cancel(v); fetches_.clear(); for (auto& [k, fns] : fetchFns_) for (auto x : fns) if (x) JSValueUnprotect(js, x); fetchFns_.clear(); preflights.clear(); for (auto k : sockets_) net->dropSocket(k); sockets_.clear(); clearBlobs(); imgWait_.clear(); imgState_.clear(); dirty_.clear(); sigs_.clear(); seen_.clear(); slid_.clear(); scrolled_.clear(); settling_.clear(); barOn_ = nullptr; smooth_.clear(); snap_ = {}; latch_ = nullptr; latched_ = false; sheetText.clear(); linkSheets_.clear();
  if (down_) down_->deref(); hover_ = down_ = nullptr; if (fullscreenEl) client->fullscreen(false); capture = fullscreenEl = doc->fullscreen = currentScript = nullptr; barDrag_ = false; sel_ = {}; selFocus_ = selOther = anchorN_ = nullptr; selLost_ = false; doc->focused = nullptr; undo_.clear(); redo_.clear(); composing_ = false; compText_.clear();
  for (auto f : tasks_) JSValueUnprotect(js, f); tasks_.clear();
  layout->clear(); doc->obs = nullptr; Document* d = doc; doc = nullptr;
  for (auto& [k, v] : hooks) JSValueUnprotect(js, v); hooks.clear(); tagProtos.clear(); protos.clear();
  drainFinalizers(group, false);
  for (WrapRec* r : wraps) {
    if (r->prot) { r->prot = false; JSValueUnprotect(js, r->obj); }
    if (r->weak) { @autoreleasepool { CFBridgingRelease(r->weak); } r->weak = nullptr; }
    if (r->n->wrapper == r) r->n->wrapper = nullptr;
    r->page = nullptr;
  }
  wraps.clear();
  @autoreleasepool { if (FacetModules* h = moduleHost_) { h->page = nullptr; [h->waiting removeAllObjects]; } moduleHost_ = nil; moduleCtx_ = nil; }
  uninstallBindings(js);
  auto g0 = group; JSGlobalContextRelease(js); JSContextGroupRelease(group); js = nullptr; group = nullptr;
  drainFinalizers(g0, true); d->removeAllChildren(); styles.reset(); layout.reset(); d->styles = nullptr; d->deref();
  if (!isWorker_) clearDocumentFonts();
}
void Page::setup() {
  gen++; doc = new Document; doc->ref(); doc->obs = this; styles = std::make_unique<StyleEngine>(); doc->styles = styles.get(); styles->still = client->lessMotion();
  styles->setEnv({vw, vh, dark, dpr, styles->still, client->contrastPreference(), client->lessTransparency()});
  styles->onLater = [this](double ms) { auto a = alive_; uint64_t g = gen; after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(ms * NSEC_PER_MSEC)), ^{ if (*a && g == gen && styles->resume()) wake(); }); };
  styles->onAnimationEvent = [this](Element* e, const char* t, Atom n) { retainPending(e); Str ty = t; uint64_t g = gen; auto a = alive_; post(^{ if (*a && g == gen) hook("anim", {wrap(e), jsStr(js, ty), jsStr(js, atomStr(n))}); if (*a && g == gen) releasePending(e); }); };
  styles->onRepaint = [this](Element* e, int how) { restyled_ = true; const bool whole = e->box && e->box->kind == Box::Replaced; if (how || whole) markPaint(e, how == 1 && !whole); else wake(); };
  layout = std::make_unique<Layout>(doc, this); layout->steadyBars = client->steadyBars(); layout->vw = vw; layout->vh = vh;
  readyState = "loading"; ordinal_ = 1; sheetsPending_ = loadBlockers_ = 0; parsed_ = loadFired_ = blocked_ = observing = touched_ = failed_ = false; held_ = true; commitT_ = clockMs(); restore_ = 0; full_ = true; pins_.clear(); washed_.clear(); vetoed_ = false; over_ = nullptr; damage_ = {}; base_.clear(); lastTitle_.clear();
  group = JSContextGroupCreate(); js = JSGlobalContextCreateInGroup(group, nullptr);
  @autoreleasepool { FacetModules* h = [FacetModules new]; h->page = this; h->waiting = [NSMutableDictionary new]; h->inlined = [NSMutableDictionary new]; moduleHost_ = h; inlineModules_ = 0; moduleCtx_ = [JSContext contextWithJSGlobalContextRef:js]; SEL m = NSSelectorFromString(@"setModuleLoaderDelegate:"); if ([moduleCtx_ respondsToSelector:m]) ((void (*)(id, SEL, id))objc_msgSend)(moduleCtx_, m, h); }
  installBindings(this);
}
void Page::commit(const Str& html, const Str& url, const Str& source, float restore) {
  dispatch(nullptr, "pagehide", false, false); teardown();
  referrer = source; url_ = url; setup(); restore_ = restore; restoreBy_ = clockMs() + 2500; history_[hist_].gen = gen; client->urlChanged(url); openStorage(originOf(url));
  auto a = alive_; uint64_t g = gen; later(dispatch_time(DISPATCH_TIME_NOW, 3010 * NSEC_PER_MSEC), ^{ if (*a && g == gen && held_) wake(); });
  parser_ = std::make_unique<HtmlParser>(doc, html); prefetch(html); pump();
}
void Page::inert(Node* f) { for (Node* n = f; n; n = n->nextInTree(f)) if (Element* e = n->asElement(); e && e->tag == T::script) started_.insert(e); }  // scripts that arrive as text (innerHTML) never run, nor do their copies
void Page::inert(Node* a, Node* b) { for (Node *x = a, *y = b; x && y; x = x->nextInTree(a), y = y->nextInTree(b)) if (Element* e = x->asElement(); e && e->tag == T::script && started_.count(e)) started_.insert((Element*)y); }
Page::Access Page::accessFor(Element* e, bool module) {
  static const Atom crossOrigin = intern("crossorigin");
  const Str* v = e->attr(crossOrigin);
  if (!v) return module ? Access::Anonymous : Access::Normal;
  return ieq(*v, "use-credentials") ? Access::Credentials : Access::Anonymous;
}
void Page::prefetch(const Str& h) {
  size_t i = 0; int n = 0;
  while ((i = h.find("<script", i)) != Str::npos && n < 400) {
    size_t end = h.find('>', i);
    if (end == Str::npos) break;
    sv t = sv(h).substr(i, end - i); i = end;
    size_t s = t.find(" src=\"");
    if (s == sv::npos) continue;
    sv u = t.substr(s + 6); u = u.substr(0, u.find('"'));
    if (u.empty() || u.starts_with("data:")) continue;
    // Defer ambiguous credential settings to the real tokenizer.
    Str tag = toLower(t);
    if (contains(tag, "use-credentials")) continue;
    bool cors = contains(tag, "crossorigin") || contains(tag, "type=\"module\"") ||
                contains(tag, "type='module'") || contains(tag, "type=module");
    fetchRes(resolve(decodeEntities(u)), "script", cors ? Access::Anonymous : Access::Normal);
    n++;
  }
}
// url() in a stylesheet is relative to that stylesheet, not to the page.
static void absoluteUrls(Str& t, const Str& base) {
  Str out; size_t from = 0;
  for (size_t i = t.find("url("); i != Str::npos; i = t.find("url(", i + 4)) {
    size_t a = i + 4, e = t.find(')', a); if (e == Str::npos) break; if (a < e && (t[a] == '"' || t[a] == '\'')) a++;
    size_t z = e; while (z > a && (t[z - 1] == '"' || t[z - 1] == '\'')) z--; sv u = sv(t).substr(a, z - a);
    if (u.empty() || u[0] == '#' || u.substr(0, 12).find(':') != sv::npos) continue;
    out.append(t, from, a - from); out += facet::resolveUrl(base, u); from = z;
  }
  if (from) { out.append(t, from); t = std::move(out); }
}
void Page::pageFonts(const Sheet& s) {
  for (sv b : s.fontFaces) {
    WebFace f; f.fits = true;
    for (sv d : splitTop(b, ';')) {
      size_t c = d.find(':'); if (c == sv::npos) continue; Str n = toLower(trim(d.substr(0, c))); sv v = trim(d.substr(c + 1));
      if (n == "font-family") { if (v.size() > 1 && (v[0] == '"' || v[0] == '\'')) v = v.substr(1, v.size() - 2); f.family = toLower(v); }
      else if (n == "font-style") f.italic = v.starts_with("italic") || v.starts_with("oblique");
      else if (n == "unicode-range") f.ranged = true;
      else if (n == "font-weight") { auto w = splitSpace(v); auto k = [](sv x) { return x == "bold" ? 700 : x == "normal" ? 400 : (int)toFloat(x, 400); }; if (!w.empty()) { f.w0 = k(w[0]); f.w1 = k(w.back()); } }
      else if (n == "font-stretch") { auto w = splitSpace(v); if (!w.empty()) f.fits = toFloat(w.back(), 100) >= 100; }
      else if (n == "src") for (sv p : splitTop(v, ',')) { size_t u = p.find("url("); if (u == sv::npos) continue; sv q = p.substr(u + 4); q = q.substr(0, q.find(')')); if (q.size() > 1 && (q[0] == '"' || q[0] == '\'')) q = q.substr(1, q.size() - 2); if (f.url.empty() || contains(p, "woff2")) f.url = resolve(q); }
    }
    if (!f.family.empty() && !f.url.empty()) addWebFace(std::move(f));
  }
}
bool Page::isModule(Element* e) { return e->attrOr(T::type) == "module"; }
void Page::fetchModule(const Str& url, int id) {
  FacetModules* h = moduleHost_; NSString* u = ns(url); uint64_t g = gen; auto a = alive_; NSString* in = h->inlined[u]; std::shared_ptr<Res> r = in ? nullptr : fetchRes(url, "script", credentialedModules_.count(url) ? Access::Credentials : Access::Anonymous);
  auto f = [=, this] { if (!*a || g != gen) return; NSString* s = in ?: r->ok ? ns(r->text) : nil; if (r) consumeScript(r); [h finish:id url:u source:s]; if (!*a || g != gen) return; runInserted(); wake(); };
  if (!r || r->done) post(^{ f(); }); else r->wait.push_back(f);
}
// Fetches, links and runs one module script, then calls `then`.
void Page::loadModule(Element* s, std::function<void()> then) {
  @autoreleasepool {
    FacetModules* h = moduleHost_; const Str* src = s->attr(T::src); Str u = src ? resolve(*src) : url_.substr(0, url_.find('#')) + "#module-" + std::to_string(++inlineModules_); if (!src) h->inlined[ns(u)] = ns(s->textContent());
    if (src && accessFor(s, true) == Access::Credentials) credentialedModules_.insert(u);
    retainPending(s); uint64_t g = gen; auto a = alive_; bool ext = src != nullptr;
    void (^ok)(void) = ^{ if (!*a || g != gen) return; if (ext) dispatch(s, "load", false, false); if (g != gen) return; releasePending(s); then(); if (*a && g == gen) wake(); };
    void (^no)(JSValue*) = ^(JSValue* e) { if (!*a || g != gen) return; hook("error", {e.JSValueRef}); if (g != gen) return; if (ext) dispatch(s, "error", false, false); if (g != gen) return; releasePending(s); then(); if (*a && g == gen) wake(); };
    [[moduleCtx_ evaluateScript:@"(u, ok, no) => { import(u).then(() => ok(), no); }"] callWithArguments:@[ns(u), ok, no]];
  }
}
// The first module of a worker, whose source is already here.
void Page::runModule(const Str& url, const Str& code, std::function<void(JSValueRef)> then) {
  @autoreleasepool {
    FacetModules* h = moduleHost_; h->inlined[ns(url)] = ns(code); uint64_t g = gen; auto a = alive_;
    void (^ok)(void) = ^{ if (*a && g == gen) then(nullptr); }; void (^no)(JSValue*) = ^(JSValue* e) { if (*a && g == gen) then(e.JSValueRef); };
    [[moduleCtx_ evaluateScript:@"(u, ok, no) => { import(u).then(() => ok(), no); }"] callWithArguments:@[ns(url), ok, no]];
  }
}
void Page::getResource(const Request& r, std::function<void(const Response&, NSData*, const Str&)> done) {
  auto a = alive_; uint64_t g = gen;
  // data: completes synchronously and has no task identifier.
  auto id = std::make_shared<uint64_t>(0);
  *id = net->get(r, [this, a, g, id, done = std::move(done)](const Response& x, NSData* d, const Str& err) {
    if (!*a || gen != g) return;
    if (*id) resources_.erase(*id);
    done(x, d, err);
  });
  if (*id) resources_.insert(*id);
}
// Removing an entry frees its source once every pending consumer has run.
// A second tag may already hold the same response and still needs its text.
void Page::consumeScript(const std::shared_ptr<Res>& r) {
  auto it = res_.find(r->key);
  if (it != res_.end() && it->second == r) res_.erase(it);
}
std::shared_ptr<Page::Res> Page::fetchRes(const Str& url, const char* dest, Access mode) {
  bool cors = mode != Access::Normal, creds = mode == Access::Credentials;
  Str key = Str(dest) + (creds ? "|include|" : cors ? "|anonymous|" : "|plain|") + url;
  auto& slot = res_[key];
  if (slot) return slot;
  auto r = slot = std::make_shared<Res>(); r->key = std::move(key);
  Request q; q.url = url; q.dest = dest; q.mode = cors ? "cors" : "no-cors";
  q.credentials = cors && !creds ? "same-origin" : "include"; q.referrer = url_; q.origin = originOf(url_);
  bool data = sv(url).starts_with("data:"); uint64_t g = gen;
  getResource(q, [=, this](const Response& x, NSData* d, const Str& err) {
    r->done = true; r->ok = err.empty() && x.ok();
    if (cors && !data && (originOf(url) != q.origin || (!x.url.empty() && originOf(x.url) != q.origin))) {
      Str o = x.header("access-control-allow-origin");
      if (o != q.origin && (o != "*" || creds)) r->ok = false;
      if (creds && x.header("access-control-allow-credentials") != "true") r->ok = false;
    }
    if (r->ok) {
      r->text = Str((const char*)d.bytes, d.length);
      if (q.dest == "style" && !data) absoluteUrls(r->text, x.url.empty() ? url : x.url);
    } else log("error", "Failed to load " + url.substr(0, 160) + " " + std::to_string(x.status) + " " + err);
    auto w = std::move(r->wait); r->wait.clear(); for (auto& f : w) if (g == gen) f();
  });
  return r;
}
bool Page::isJs(Element* e) { sv t = e->attrOr(T::type); if (t == "importmap" && missing.insert("script.importmap").second) log("compat", "script type=importmap"); return (t.empty() || contains(t, "javascript") || contains(t, "ecmascript")) && !e->hasAttr(intern("nomodule")); }
void Page::pump() {
  if (parsing_ || !parser_) return; parsing_ = true; uint64_t g = gen; double t0 = clockMs();
  while (parser_ && g == gen) {
    if (sheetsPending_ > 0 && blocked_) break;
    if (clockMs() - t0 > 30) { auto a = alive_; parsing_ = false; wake(); soon(^{ if (*a && g == gen) this->pump(); }); return; }
    Element* s = parser_->run(); runInserted();
    if (!s) { parsing_ = false; parser_.reset(); finishParse(); return; }
    started_.insert(s);
    if (isModule(s)) { if (const Str* m = s->attr(T::src)) fetchRes(resolve(*m), "script", accessFor(s, true)); if (s->hasAttr(T::async)) { loadBlockers_++; loadModule(s, [this] { loadBlockers_--; maybeLoaded(); }); } else { retainPending(s); deferred_.push_back({s, nullptr}); } continue; }
    if (!isJs(s)) continue;
    const Str* src = s->attr(T::src);
    if (!src) { runScript(s, s->textContent(), ""); continue; }
    Str u = resolve(*src); auto r = fetchRes(u, "script", accessFor(s)); retainPending(s);
    if (s->hasAttr(T::async) && !sv(u).starts_with("data:")) { loadBlockers_++; auto f = [=, this] { consumeScript(r); if (r->ok) runScript(s, r->text, u); dispatch(s, r->ok ? "load" : "error", false, false); releasePending(s); loadBlockers_--; maybeLoaded(); }; if (r->done) { auto a = alive_; soon(^{ if (*a && g == gen) f(); }); } else r->wait.push_back(f); continue; }
    if (s->hasAttr(T::defer) || s->hasAttr(T::async)) { deferred_.push_back({s, r}); continue; }
    auto run = [=, this] { consumeScript(r); if (r->ok) runScript(s, r->text, u); dispatch(s, r->ok ? "load" : "error", false, false); releasePending(s); };
    if (r->done) { run(); continue; }
    r->wait.push_back([=, this] { parsing_ = false; run(); if (g == gen) pump(); }); return;  // parsing_ stays set: only this callback resumes
  }
  if (g == gen) parsing_ = false;
}
void Page::finishParse() {
  uint64_t g = gen;
  while (!deferred_.empty()) { auto [s, r] = deferred_.front(); if (!r) { deferred_.erase(deferred_.begin()); loadModule(s, [this] { finishParse(); }); releasePending(s); return; } if (!r->done) { r->wait.push_back([this] { finishParse(); }); return; } deferred_.erase(deferred_.begin()); consumeScript(r); if (r->ok) runScript(s, r->text, s->attrOr(T::src).starts_with("data:") ? "" : resolve(s->attrOr(T::src))); if (g != gen) return; dispatch(s, r->ok ? "load" : "error", false, false); releasePending(s); if (g != gen) return; }
  if (parsed_) return; parsed_ = true; readyState = "interactive"; dispatch(doc, "readystatechange", false, false); if (g != gen) return; dispatch(doc, "DOMContentLoaded", true, false); if (g != gen) return;
  if (!touched_ && !restore_ && !layout->scrollY && hist_ >= 0 && !history_[hist_].state && url_.find('#') != Str::npos)
    fragment(url_, false);
  wake(); maybeLoaded();
}
void Page::maybeLoaded() {
  if (!parsed_ || loadFired_ || loadBlockers_ > 0 || sheetsPending_ > 0) return; loadFired_ = true; readyState = "complete"; uint64_t g = gen;
  dispatch(doc, "readystatechange", false, false); if (g != gen) return; dispatch(nullptr, "load", false, false); if (g != gen) return; dispatch(nullptr, "pageshow", false, false);
  if (g != gen) return;
  if (!docReq_) { loading_ = false; client->loading(false); }
  wake();
  auto a = alive_; later(dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC), ^{ if (*a && g == gen && js) { JSGarbageCollect(js); malloc_zone_pressure_relief(nullptr, 0); } });  // starting up leaves a lot behind
}
void Page::runScript(Element* e, const Str& text, const Str& src) {
  Element* prev = currentScript; currentScript = e; if (e) e->ref(); uint64_t g = gen; JSValueRef ex = nullptr;
  auto mk = [](const Str& s) { if (memchr(s.data(), 0, s.size())) { NSString* n = ns(s); return JSStringCreateWithCFString((__bridge CFStringRef)n); } return JSStringCreateWithUTF8CString(s.c_str()); };
  JSStringRef c = mk(text), u = mk(src.empty() ? url_ : src);
  JSEvaluateScript(js, c, nullptr, u, 1, &ex); JSStringRelease(c); if (u) JSStringRelease(u);
  if (g != gen) return; if (ex) hook("error", {ex}); currentScript = prev; if (e) e->deref(); runInserted(); wake();
}
void Page::startScript(Element* s, bool) {
  if (!started_.insert(s).second) return;
  if (isModule(s)) { if (!s->hasAttr(T::src) && s->textContent().empty()) { started_.erase(s); return; } bool b = !loadFired_; if (b) loadBlockers_++; loadModule(s, [=, this] { if (b) { loadBlockers_--; maybeLoaded(); } }); return; }
  if (!isJs(s)) return;
  const Str* src = s->attr(T::src); if (!src) { Str t = s->textContent(); if (t.empty()) { started_.erase(s); return; } runScript(s, t, ""); return; }
  Str u = resolve(*src); retainPending(s); if (!loadFired_) loadBlockers_++; bool blocks = !loadFired_; uint64_t g = gen; auto r = fetchRes(u, "script", accessFor(s));
  auto f = [=, this] { consumeScript(r); if (r->ok) runScript(s, r->text, u); if (g != gen) return; dispatch(s, r->ok ? "load" : "error", false, false); releasePending(s); if (blocks) { loadBlockers_--; maybeLoaded(); } };
  auto a = alive_; if (r->done) soon(^{ if (*a && g == gen) f(); }); else r->wait.push_back(f);
}
void Page::setSheet(Element* e, const Str& t) { styles->removeSheet(e); styles->addSheet(t, e, ordinal_++); pageFonts(*styles->sheets.back()); sheetText[e] = t; doc->needsStyle = true; wake(); }
void Page::loadLink(Element* e, bool parser) {
  sv rel = e->attrOr(T::rel); if (!e->hasAttr(T::href)) return;
  if (rel == "modulepreload") { fetchRes(resolve(e->attrOr(T::href)), "script", accessFor(e, true)); return; }
  if (rel == "preload" || rel == "prefetch") { bool css = e->attrOr(intern("as")) == "style", scr = e->attrOr(intern("as")) == "script"; if (css || scr) { retainPending(e); uint64_t g = gen; auto r = fetchRes(resolve(e->attrOr(T::href)), css ? "style" : "script", accessFor(e)); auto f = [=, this] { dispatch(e, r->ok ? "load" : "error", false, false); releasePending(e); }; auto a = alive_; if (r->done) soon(^{ if (*a && g == gen) f(); }); else r->wait.push_back(f); } return; }
  if (rel != "stylesheet") return; bool now = evalMedia(e->attrOr(T::media, "all"), styles->env); if (!now) parser = false;
  uint32_t ord = ordinal_++; retainPending(e); if (parser) { sheetsPending_++; blocked_ = true; } auto r = fetchRes(resolve(e->attrOr(T::href)), "style", accessFor(e)); uint64_t g = gen;
  auto f = [=, this] { if (r->ok && e->connected) { linkSheets_[e] = {r, ord, false}; applyLink(e); } if (parser) sheetsPending_--; dispatch(e, r->ok ? "load" : "error", false, false); releasePending(e); if (g != gen) return; wake(); if (parser) { pump(); maybeLoaded(); } };
  auto a = alive_; if (r->done) soon(^{ if (*a && g == gen) f(); }); else r->wait.push_back(f);
}
void Page::applyLink(Element* e) {
  auto it = linkSheets_.find(e); if (it == linkSheets_.end()) return; auto& l = it->second; bool on = evalMedia(e->attrOr(T::media, "all"), styles->env); if (on == l.on) return; l.on = on;
  for (auto& s : styles->sheets) if (s->owner == e && l.res->text.empty()) l.res->text = std::move(s->text);
  styles->removeSheet(e); if (on) { styles->addSheet(l.res.use_count() > 2 ? l.res->text : std::move(l.res->text), e, l.ord); pageFonts(*styles->sheets.back()); } doc->needsStyle = true; wake();
}
void Page::runInserted() {
  while (!inserted_.empty()) { auto l = std::move(inserted_); inserted_.clear(); uint64_t g = gen; for (Element* e : l) { if (g == gen && e->connected) { if (e->tag == T::script) { if (!parsing_ || !parser_) startScript(e, false); else if (e->hasAttr(T::src) && !started_.count(e) && currentScript) startScript(e, false); else if (currentScript && !started_.count(e)) startScript(e, false); } else if (e->tag == T::link) loadLink(e, parsing_ && !currentScript); else if (e->tag == T::style) { setSheet(e, e->textContent()); } else if (e->tag == T::base) base_ = facet::resolveUrl(url_, e->attrOr(T::href)); } e->deref(); if (g != gen) return; } }
}

// ---------------------------------------------------------------- images
std::pair<Str, Str> Page::imageUrlFor(Element* e) {
  if (e->tag == T::video) { sv p = e->attrOr(T::poster); return {p.empty() ? "" : resolve(p), ""}; }
  Str s = imageSource(e);
  return {s.empty() ? "" : resolve(s), ""};
}
void Page::cancelImageWait(Element* e) {
  auto p = imgPending_.find(e); if (p == imgPending_.end()) return;
  auto w = imgWait_.find(p->second);
  if (w != imgWait_.end()) {
    auto i = std::find(w->second.begin(), w->second.end(), e);
    if (i != w->second.end()) { w->second.erase(i); e->deref(); }
    if (w->second.empty()) imgWait_.erase(w);
  }
  imgPending_.erase(p);
}
void Page::startImage(Element* e) {
  Str u = imageUrlFor(e).first; auto mode = imageRequestMode(e); bool cors = mode.first, creds = mode.second;
  ImageKey key{u, cors, creds};
  if (auto p = imgPending_.find(e); p != imgPending_.end()) {
    if (p->second == key) return;
    cancelImageWait(e);
  }
  if (u.empty()) { imgState_.erase(e); return; }
  imgState_[e] = 1; auto im = images.get(u, cors, creds);
  if (e->tag != T::img) return;
  e->ref(); imgWait_[key].push_back(e); imgPending_[e] = key;
  if (im->state == Image::Ready || im->state == Image::Failed) {
    if (fixedSize(e)) markPaint(e); else doc->needsLayout = true;
    auto a = alive_; uint64_t g = gen;
    soon(^{ if (*a && g == gen) this->imageDone(u, cors, creds); });
  }
}
void Page::imageDone(const Str& url, bool cors, bool creds) {
  ImageKey key{url, cors, creds}; auto it = imgWait_.find(key); if (it == imgWait_.end()) return;
  auto l = std::move(it->second); imgWait_.erase(it);
  for (Element* e : l) imgPending_.erase(e);
  auto im = images.peek(url, cors, creds); bool ok = im && im->state == Image::Ready; uint64_t g = gen;
  for (Element* e : l) {
    if (g == gen && imgState_.count(e) && imageUrlFor(e).first == url && imageRequestMode(e) == std::pair{cors, creds}) {
      imgState_[e] = ok ? 2 : 3;
      if (e->connected) { if (!ok || !fixedSize(e)) doc->needsLayout = true; markPaint(e); }
      dispatch(e, ok ? "load" : "error", false, false);
    }
    e->deref();
  }
  runInserted(); wake();
}
bool Page::intrinsicSize(Element* e, float& w, float& h) {
  if (e->tag == T::canvas) { w = toFloat(e->attrOr(T::width), 300); h = toFloat(e->attrOr(T::height), 150); return true; }
  if (e->tag == T::video) { if (Media* m = media(e, false); m && m->w > 0) { w = m->w; h = m->h; return true; } }
  if (e->tag == T::img || e->tag == T::video) { auto im = cachedImage(e); if (im && im->state == Image::Ready) { w = im->w; h = im->h; return true; } return false; }
  return false;
}
CGImageRef Page::elementImage(Element* e, bool& fl) {
  if (e->tag == T::canvas) { Canvas* c = canvas(e, false); if (!c || !c->ctx) return nullptr; if (!c->snap) c->snap = CGBitmapContextCreateImage(c->ctx); return c->snap; }
  if (e->tag == T::video) if (Media* m = media(e, false)) return m->still();
  return nullptr;
}
bool Page::paintVideo(Element* e, Rect r) { Media* m = media(e, false); return m && m->started && client->hasVideoLayers(); }
Canvas* Page::canvas(Element* e, bool make) { static uint32_t next = 1; if (!e->canvasId) { if (!make) return nullptr; e->canvasId = next++; } auto& c = canvases[e->canvasId]; if (!c) { c = std::make_unique<Canvas>(); c->reset((int)toFloat(e->attrOr(T::width), 300), (int)toFloat(e->attrOr(T::height), 150)); } return c.get(); }

// ---------------------------------------------------------------- DOM observer
void Page::connected(Node* n) {
  if (auto* r = wrapAlive(n) ? (WrapRec*)n->wrapper : nullptr; r && !r->prot) { r->prot = true; JSValueProtect(js, r->obj); }
  Element* e = n->asElement(); if (!e) return;
  if (e->tag == T::iframe) frames_.insert(e);
  if (e->tag == T::script || e->tag == T::link || e->tag == T::style || e->tag == T::base) { if (e->ns == NS::HTML) { e->ref(); inserted_.push_back(e); } }
  else if (e->tag == T::video && !e->attrOr(T::poster).empty()) startImage(e);
  else if (e->tag == T::img && !imgState_.count(e)) startImage(e);
  if (e->tag == T::source && e->parent) if (Element* m = e->parent->asElement(); m && (m->tag == T::video || m->tag == T::audio) && m->attrOr(T::src).empty() && !e->attrOr(T::src).empty()) loadSources(m);
  if (e->tag == T::video && e->attrOr(T::src).empty() && e->firstElementChild()) loadSources(e);
  if ((e->tag == T::video || e->tag == T::audio) && e->ns == NS::HTML && !e->attrOr(T::src).empty() && !media(e, false)) loadSources(e);
}
// <source> children: wait for the whole element to be in place, then pick one.
void Page::loadSources(Element* e) {
  auto a = alive_; uint64_t g = gen; retainPending(e); soon(^{ if (!*a || g != gen) return; if (Media* m = media(e, true); !m->player) m->load(); releasePending(e); });
}
void Page::disconnected(Node* n) {
  if (!accessibleNodes.empty()) accessibleNodes.erase(n);
  if (auto* r = (WrapRec*)n->wrapper; r && r->prot) { r->prot = false; JSValueUnprotect(js, r->obj); }
  if (Element* e = n->asElement()) {
    if (e->tag == T::iframe) frames_.erase(e);
    if (e == hover_) hover_ = nullptr;
    if (e == down_) { down_ = nullptr; retainPending(e); e->deref(); auto a = alive_; uint64_t g = gen; post(^{ if (*a && g == gen) releasePending(e); }); }
    if (e == capture) capture = nullptr; if (e == fullscreenEl) { fullscreenEl = doc->fullscreen = nullptr; full_ = true; client->fullscreen(false); soon([=, this, a = alive_, g = gen] { if (*a && g == gen) dispatch(doc, "fullscreenchange", true, false); }); } if (doc->focused == e) { doc->focused = nullptr; client->editingChanged(); }
    if (e == snap_.e) snap_ = {}; if (e == snap_.child) snap_.child = nullptr; if (e == latch_) { latch_ = nullptr; latched_ = false; } if (e == over_) over_ = nullptr; if (layout && layout->list.want == e) layout->list.want = nullptr; washed_.erase(e); scrolled_.erase(e); settling_.erase(e); if (e == barOn_) { barOn_ = nullptr; barDrag_ = false; } std::erase_if(smooth_, [&](auto& s) { return s.e == e; });
    if (sheetText.count(e) || e->tag == T::link || e->tag == T::style) { styles->removeSheet(e); sheetText.erase(e); linkSheets_.erase(e); }
    if (auto it = medias.find(e); it != medias.end()) { if (!it->second->paused) { retainPending(e); auto a = alive_; uint64_t g = gen; soon(^{ if (!*a || g != gen) return; if (Media* m = media(e, false); m && !e->connected) m->pause(); if (g != gen) return; releasePending(e); runInserted(); }); }  // later: its handlers must not run in the middle of a removal
      client->placeVideo(it->second.get(), nil, {}, Fit::Fill, false, false); client->placeSampleLayer(it->second.get(), nil, {}, Fit::Fill, false, false); auto a = alive_; Media* m = it->second.get(); later(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), ^{ if (!*a) return; auto it = medias.find(e); if (it != medias.end() && it->second.get() == m && !e->connected) m->park(); }); }
  }
  if (n == selFocus_ || n == selOther) { selLost_ = true; if (n == selOther) selOther = nullptr; }
  if (n == selFocus_ || n == sel_.caretNode) { selFocus_ = sel_.caretNode = nullptr; } if (n == anchorN_) anchorN_ = nullptr; sel_.text.erase(n);
  if (n->box) { hurt(n->box->rect(), n->box); n->box = nullptr; }
  dirty_.erase(n);
}
void Page::destroyed(Node* n) { if (!accessibleNodes.empty()) accessibleNodes.erase(n); dirty_.erase(n); if (layout && layout->barEl == n) { layout->barEl = nullptr; layout->bar = 0; } if (Element* e = n->asElement()) { imgState_.erase(e); medias.erase(e); canvases.erase(e->canvasId); started_.erase(e); sheetText.erase(e); styles->forgetElement(e); if (e == hover_) hover_ = nullptr; if (e == down_) down_ = nullptr; } if (n == anchorN_) anchorN_ = nullptr; if (n == selFocus_) selFocus_ = nullptr; if (n == sel_.caretNode) sel_.caretNode = nullptr; sel_.text.erase(n); }
void Page::childList(Node* t, const std::vector<Node*>& add, const std::vector<Node*>& rem, Node* pv, Node* nx) {
  if (!parsing_) for (Node* n : add) if (n->connected && n->isElement()) dirty_[n] = false;  // put back in the same place it can still look different
  if (t->isElement() && ((Element*)t)->tag == T::style && t->connected) { t->ref(); inserted_.push_back((Element*)t); }
  if (t->isElement() && ((Element*)t)->tag == T::script && t->connected && !started_.count((Element*)t) && !parsing_) { t->ref(); inserted_.push_back((Element*)t); }
  // The selection follows the document: ends inside removed nodes move to where those nodes were, and offsets shift with their siblings.
  if (js && (selLost_ || (selFocus_ == t || selOther == t))) { selLost_ = false; hook("selFix", {wrap(t), pv ? wrap(pv) : JSValueMakeNull(js), JSValueMakeNumber(js, add.size()), JSValueMakeNumber(js, rem.size())}); }
  wake(); if (!observing || !js) return;
  auto arr = [&](const std::vector<Node*>& l) -> JSValueRef { Vals v(js); for (Node* n : l) v.push_back(wrap(n)); return JSObjectMakeArray(js, v.size(), v.data(), nullptr); };
  hook("mutation", {jsStr(js, "childList"), wrap(t), arr(add), arr(rem), pv ? wrap(pv) : JSValueMakeNull(js), nx ? wrap(nx) : JSValueMakeNull(js)});
}
void Page::attributeChanged(Element* e, Atom n, const Str* old) {
  if (e->tag == T::img && (n == T::src || n == intern("srcset") || n == intern("crossorigin"))) startImage(e);
  else if (e->tag == T::video && n == T::poster) startImage(e);
  else if (n == T::src && (e->tag == T::video || e->tag == T::audio)) { if (Media* m = media(e, true)) m->load(); }
  else if (n == T::src && e->tag == T::script && e->connected && !started_.count(e)) { e->ref(); inserted_.push_back(e); }
  else if (e->tag == T::link && e->connected && n == T::media) applyLink(e);
  else if (n == T::type && e == doc->focused) client->editingChanged();
  else if (e->tag == T::link && e->connected && (n == T::href || n == T::rel)) { e->ref(); inserted_.push_back(e); }
  if (e->connected && (e->ns == NS::SVG || e->tag == T::img || e->tag == T::input || e->tag == T::textarea || e->tag == T::video || e->tag == T::iframe)) { Element* s = e; while (s->ns == NS::SVG && s->tag != T::svg && s->parentElement()) s = s->parentElement(); markPaint(s); }
  wake(); if (observing && js) hook("mutation", {jsStr(js, "attributes"), wrap(e), JSValueMakeNull(js), JSValueMakeNull(js), JSValueMakeNull(js), JSValueMakeNull(js), jsStr(js, atomStr(n)), old ? jsStr(js, *old) : JSValueMakeNull(js)});
}
void Page::characterData(CharData* c, const Str& old) {
  if (c->parent && c->parent->isElement() && ((Element*)c->parent)->tag == T::style && c->connected) { c->parent->ref(); inserted_.push_back((Element*)c->parent); }
  wake(); if (observing && js) hook("mutation", {jsStr(js, "characterData"), wrap(c), JSValueMakeNull(js), JSValueMakeNull(js), JSValueMakeNull(js), JSValueMakeNull(js), JSValueMakeNull(js), jsStr(js, old)});
}

// ---------------------------------------------------------------- frames
void Page::hurtBox(Node* n, bool own) {  // own: only the box itself has changed, not what is in it
  Box* b = n->box; if (!b) return; if (!own || b->kind == Box::Inline || b->br) {
    Rect r = Layout::screenInk(b); hurt(r, b); if (own || !layout->list.box) return;
    for (const Box* k = layout->list.box; k; k = k->parent) if (k == b) { const Rect& s = layout->list.see; hurtAt({s.x, s.y - 3 * vh, s.w, 7 * vh}, 2); hurtAt(r, 1); break; }  // the list is in it
    return; }
  float g = Layout::reach(*b->s) + b->soft; hurt(Layout::toScreen(b, {b->ax - g, b->ay - g, b->w + 2 * g, b->h + 2 * g}, true), b);
}
void Page::markPaint(Node* n, bool own) { if (!n->connected) return; if (n == doc->root() || n == doc->body()) full_ = true; hurtBox(n, own); if (auto [it, fresh] = dirty_.try_emplace(n, own); !fresh) it->second &= own; wake(); }
static void hashIn(uint64_t& h, uint64_t v) { h = (h ^ v) * 0x9E3779B97F4A7C15ull; h ^= h >> 29; }
// Finds what moved, came or went since the last layout, and repaints only that. Places are kept in page coordinates, so scrolling the window changes nothing.
void Page::hurt(Rect r, const Box* b) { hurtAt(r, !layout ? 0 : doc->fullscreen ? 1 : !b ? 0 : b->space); }
void Page::hurtAt(Rect r, int space) {  // r: where it is in the window
  if (r.empty() || !layout) return; auto& at = damage_.at;
  if (space == 1) { at[Layout::Front].push_back(r); if (layout->list.box) at[Layout::Under].push_back(r); return; }
  if (space == 2) { if (layout->list.box) at[Layout::OnList].push_back(layout->toPlane(r, Layout::OnList)); return; }
  at[Layout::OnPage].push_back(layout->toPlane(r, Layout::OnPage)); uint8_t told = 0; for (auto& l : layout->lifts) if (!(told >> l.plane & 1) && l.r.intersects(r)) { at[l.plane].push_back(r); told |= 1 << l.plane; }
}
// (What scrolls in front of the page is compared by both places: with something fixed in it, its outline on screen can stay the same.)
// Boxes have new places: whatever changed planes, or stays put under the page, is drawn again where it was and where it is.
void Page::moved() {
  auto& now = layout->pins; auto& list = layout->list; auto put = [&](const Layout::Pin& p) { damage_.at[p.plane].push_back(p.plane == Layout::OnPage ? p.page : p.plane == Layout::OnList ? p.list : p.view); };
  auto same = [](const Rect& a, const Rect& b) { return std::fabs(a.x - b.x) < .01f && std::fabs(a.y - b.y) < .01f && std::fabs(a.w - b.w) < .01f && std::fabs(a.h - b.h) < .01f; };
  auto still = [&](const Layout::Pin& a, const Layout::Pin& b) { return a.kind == b.kind && a.plane == b.plane && (b.plane == Layout::OnList ? same(a.list, b.list) : (b.kind == 1 || same(a.page, b.page)) && (b.plane == Layout::OnPage || same(a.view, b.view))); };
  for (auto& [k, p] : now) { auto it = pins_.find(k); const bool had = it != pins_.end(); if (had && still(it->second, p)) continue; if (had) put(it->second); else if (p.kind == 3) damage_.at[0].push_back(p.page); put(p); }
  for (auto& [k, p] : pins_) if (!now.count(k)) { put(p); if (p.kind == 3) damage_.at[0].push_back(p.page); }
  pins_ = now; if (list.want && !list.box && *list.why && !sv(list.why).starts_with("no") && list.why != sv("out of view")) log("compat", Str("a list scrolls at the page's pace: ") + list.why);
  if (listGen_ != list.gen) {  // another list, or none: where it was and where it is, everything has changed planes
    listGen_ = list.gen; auto redo = [&] { for (int p : {(int)Layout::OnPage, (int)Layout::Under, (int)Layout::Front}) if (Rect r = p == Layout::OnPage ? listAt_ : listSee_; !r.empty()) damage_.at[p].push_back({r.x - 1, r.y - 1, r.w + 2, r.h + 2}); }; redo(); listSee_ = list.box ? list.see : Rect{}; listAt_ = list.box ? layout->toPlane(list.see, Layout::OnPage) : Rect{}; redo();
  } else if (list.box) { listSee_ = list.see; listAt_ = layout->toPlane(list.see, Layout::OnPage); }
  for (Box* b : layout->washes) if (b->node) { const Rect v = b->rect(); if (v.y > 2.5f * vh || v.y + v.h < -1.5f * vh) continue; float& y = washed_.try_emplace(b->node, 1e9f).first->second; if (std::fabs(y - v.y) > vh * .02f) { y = v.y; hurt(v, b); } }  // colours that belong to the window, not to the box
}
// Older messages were added above, or a picture above has loaded: what the list shows was pushed along, not changed. Its plane is moved instead, and nothing has to be drawn again.
void Page::settleList() {
  auto& list = layout->list; if (!list.box || list.gen != listSeen_ || seen_.empty()) return; std::unordered_map<int, int> by; int all = 0; const float y0 = list.see.y + list.y, y1 = y0 + list.see.h;
  for (const Box& b : layout->boxes()) { if (b.space != 2 || !b.node || b.pseudo || b.kind == Box::Text || b.kind == Box::Inline) continue; uint64_t h = 1; hashIn(h, (uint64_t)b.node); hashIn(h, 2); hashIn(h, 0); auto it = seen_.find(h); if (it == seen_.end()) continue; const Rect& was = it->second.at; const float y = b.ay + list.y; if (std::min(was.y + was.h, y + b.h) < y0 - vh || std::max(was.y, y) > y1 + vh) continue; all++; by[(int)std::lround((y - was.y) * dpr)]++; }
  int best = 0, n = 0; for (auto& [d, k] : by) if (k > n) best = d, n = k; if (best && n > 2 && n * 2 > all) layout->shiftList(best / dpr);
}
void Page::diffLayout(bool quiet) {
  std::unordered_map<uint64_t, Sig> now; now.reserve(sigs_.size() + 64); int changes = 0; const float sx = layout->scrollX, sy = layout->scrollY; const Rect view{0, 0, vw, vh}, near{-vw, -2 * vh, 3 * vw, 5 * vh}; const auto& list = layout->list; const float OX[3] = {sx, 0, list.x}, OY[3] = {sy, 0, list.y};
  auto slid = std::move(slid_); slid_.clear(); std::vector<bool> told(slid.size());
  auto push = [&](const Sig& s) { if (quiet) return;
    for (size_t i = 0; i < slid.size(); i++) if (const Rect &r = slid[i].r, &q = s.r; slid[i].space == s.space && q.x >= r.x && q.y >= r.y && q.x + q.w <= r.x + r.w && q.y + q.h <= r.y + r.h) { if (told[i]) return; told[i] = true; hurtAt({r.x - OX[s.space], r.y - OY[s.space], r.w, r.h}, s.space); return; }  // a list that has scrolled: everything in it has moved
    if (s.space == 1 && !s.r.intersects(view)) return; hurtAt({s.r.x - OX[s.space], s.r.y - OY[s.space], s.r.w, s.r.h}, s.space); changes++; };
  // Nothing is known about places far from where the last look was taken.
  const float y0 = sy + near.y, y1 = y0 + near.h; if (!quiet && (!sigs_.empty() || !seen_.empty())) { if (y0 < known0_) damage_.at[0].push_back({sx - vw, y0, 3 * vw, std::min(y1, known0_) - y0}); if (y1 > known1_) { float a = std::max(y0, known1_); damage_.at[0].push_back({sx - vw, a, 3 * vw, y1 - a}); } } known0_ = y0; known1_ = y1;
  if (list.box) { const float a = near.y + list.y, b = a + near.h, x = list.see.x + list.x - 1, w = list.see.w + 2; if (!quiet && listSeen_ == list.gen) { if (a < klo_) damage_.at[Layout::OnList].push_back({x, a, w, std::min(b, klo_) - a}); if (b > khi_) damage_.at[Layout::OnList].push_back({x, std::max(a, khi_), w, b - std::max(a, khi_)}); } klo_ = a; khi_ = b; } listSeen_ = list.gen;
  float soft = 0; auto add = [&](uint64_t h, Rect r, uint8_t space) { if (soft) r = {r.x - soft, r.y - soft, r.w + 2 * soft, r.h + 2 * soft}; Sig s{{r.x + OX[space], r.y + OY[space], r.w, r.h}, space}; now.emplace(h, s); if (!sigs_.count(h)) push(s); };
  auto at = [](uint64_t& h, float v) { hashIn(h, (uint64_t)std::llround(v * 8)); };
  auto blank = [&](const Box& b) { const Style& s = *b.s; const Element* e = b.el(); return b.kind != Box::Replaced && b.pseudo != 3 && !s.bg.a() && s.bgLayers.empty() && s.shadows.empty() && !s.outlineS && !s.clips() && !s.masked() && !s.clipShape && s.clipPathUrl.empty() && s.filter.empty() && !s.backdrop && b.edgeW() + b.edgeH() - b.p[0] - b.p[1] - b.p[2] - b.p[3] <= 0 && !(e && (e->isTextControl() || e->tag == T::input || e->tag == T::select)); };
  // How far up from its lower edge a box looks different when that edge moves; below 0: all of it may.
  auto foot = [&](const Box& b, bool plain) { const Style& s = *b.s; if (!plain || b.kind == Box::Replaced || !s.bgLayers.empty() || s.masked() || s.clipShape || !s.clipPathUrl.empty() || !s.filter.empty() || s.backdrop || b.soft) return -1.f; float g = 0; for (auto& r : s.radius) { if (r.k != Length::Fixed || r.pct) return -1.f; g = std::max(g, r.px); } for (auto& k : s.shadows) if (k.inset) return -1.f; return g + Layout::reach(s) + s.border(2) + 1; };
  std::unordered_map<uint64_t, Seen> seen; seen.reserve(seen_.size() + 64);
  for (const Box& b : layout->boxes()) {
    const Box* cut = b.clip && b.clip != layout->root() && !(b.space == 2 && b.clip == list.box) ? b.clip : nullptr; soft = b.soft; uint8_t st = b.space; float ox = OX[st], oy = OY[st]; auto head = [&](uint64_t h, const void* n) { hashIn(h, (uint64_t)n); hashIn(h, st); return h; };
    Rect r = b.rect(); float xm[6]; bool xf = b.inXf || Layout::xform(&b, xm);
    if (b.kind != Box::Text && b.kind != Box::Inline) { Rect k = r; if (float g = Layout::reach(*b.s)) k = {r.x - g, r.y - g, r.w + 2 * g, r.h + 2 * g}; if (xf) k = Layout::toScreen(&b, k, true); else if (cut) k = k.inter(cut->padRect()); if (!k.empty() && k.intersects(near) && !blank(b)) {
        if (b.soft) k = {k.x - b.soft, k.y - b.soft, k.w + 2 * b.soft, k.h + 2 * b.soft}; uint64_t h = head(1, b.node); hashIn(h, b.pseudo); const Seen q{{r.x + ox, r.y + oy, r.w, r.h}, {{k.x + ox, k.y + oy, k.w, k.h}, st}, foot(b, !xf)}; auto it = seen_.find(h); seen.emplace(h, q); if (it == seen_.end()) push(q.sig);
        else { const Seen& p = it->second; auto eq = [](float x, float y) { return std::fabs(x - y) < .06f; }; const bool top = eq(p.at.x, q.at.x) && eq(p.at.y, q.at.y) && eq(p.at.w, q.at.w); it->second.met = true; if (top && eq(p.at.h, q.at.h)) { if (!eq(p.sig.r.y, q.sig.r.y) || !eq(p.sig.r.h, q.sig.r.h) || !eq(p.sig.r.x, q.sig.r.x) || !eq(p.sig.r.w, q.sig.r.w)) { push(p.sig); push(q.sig); } }
          else if (top && p.foot >= 0 && q.foot >= 0) { Rect u = p.sig.r; u.unite(q.sig.r); float from = std::min(p.at.y + p.at.h, q.at.y + q.at.h) - std::max(p.foot, q.foot); if (from > u.y) { u.h -= from - u.y; u.y = from; } if (u.h > 0) push({u, st}); }
          else { push(p.sig); push(q.sig); } }
      } }
    if (b.scroller() && b.ch > b.padRect().h + 1 && &b != list.box) { Rect p = b.padRect(), k{p.x + p.w - 14, p.y, 14, p.h}; if (xf) k = Layout::toScreen(&b, k, true); if (k.intersects(near)) { uint64_t h = head(3, b.node); at(h, b.ch); at(h, b.el()->scrollY); at(h, p.h); add(h, k, st); } }  // the scrollbar
    if (&b == list.box) st = 2, ox = OX[2], oy = OY[2];
    for (auto& f : b.frags) { if (f.k == Frag::Atomic) continue; soft = std::max(b.soft, f.box->soft); const float g = 2 + (f.k == Frag::BoxRect ? Layout::reach(*f.box->s) : 0); Rect q{b.ax + f.x - g, b.ay + f.y - g, f.w + 2 * g + (sel_.text.empty() ? 0 : f.box->s->fontSize), f.h + 2 * g};  // a selection shows one space more than the text
      if (xf) q = Layout::toScreen(&b, q, true); uint64_t h = head(2, f.box->node); hashIn(h, (uint64_t)f.s.get()); if (f.k == Frag::Text) { uint64_t lines = 0; for (const Box* p = f.box; p; p = p->parent) { lines |= p->s->underline | p->s->lineThrough << 1; if (p->kind == Box::Block) break; } hashIn(h, lines); hashIn(h, f.box->parent ? (uint64_t)f.box->parent->node : 0); } at(h, q.x + ox); at(h, q.y + oy); at(h, q.w); at(h, q.h); if (!xf) for (const Box* c : {cut, b.s->clips() && &b != layout->root() && &b != list.box ? &b : nullptr}) if (c) q = q.inter(c->padRect()); if (q.empty() || !q.intersects(near)) continue; add(h, q, st); }
  }
  soft = 0;
  for (auto& [h, s] : sigs_) if (!now.count(h)) push(s);
  for (auto& [h, p] : seen_) if (!p.met) push(p.sig); seen_ = std::move(seen);
  sigs_ = std::move(now); if (changes > 400) full_ = true;
}
void Page::flush() {
  if (!doc || !doc->root()) return;
  if (doc->needsStyle) { if (styles->restyle(doc, clockMs())) doc->needsLayout = true; }
  if (doc->needsLayout) {
    restyled_ = false; laidOut_ = geom_ = true;
    doc->needsLayout = false; layout->dpr = dpr; float before = layout->scrollY; layout->run(vw, vh);
    if (restore_ > 0) { if (clockMs() < restoreBy_) layout->scrollY = std::min(restore_, layout->maxScrollY()); if (clockMs() >= restoreBy_ || layout->scrollY >= restore_ - 1) restore_ = 0; }
    layout->scrollY = std::clamp(layout->scrollY, 0.f, layout->maxScrollY()); if (layout->scrollY != before) winScrolled_ = true;
    layout->updatePositions(); posDirty_ = false; settleList(); moved(); diffLayout();
    if (hover_) wake();
    if (resnap_) {
      resnap_ = false;
      if (Element *e = snap_.e, *c = snap_.child; e && c && snap_.settled && e->box && c->box && e->box->scroller()) {
        bool v = e->box->s->snapAxis & 2; Rect p = e->box->padRect(); int align = c->box->s->snapAlign;
        float d = v ? c->box->ay - p.y : c->box->ax - p.x;
        float spare = v ? c->box->h - p.h : c->box->w - p.w;
        if (align == 2) d += spare / 2; else if (align == 3) d += spare;
        if (align) scrollTo(e, e->scrollX + (v ? 0 : d), e->scrollY + (v ? d : 0), false);
      }
    }
  } else if (restyled_ || posDirty_) { laidOut_ |= posDirty_; geom_ = true; if (restyled_) layout->refreshStyles(); restyled_ = false; posDirty_ = false; layout->dpr = dpr; layout->updatePositions(); moved(); if (sigs_.empty() && seen_.empty()) return; if (layout->list.gen != listSeen_ || (slid_.empty() && (std::fabs(layout->scrollY - 2 * vh - known0_) > vh * .6f || (layout->list.box && std::fabs(layout->list.y - 2 * vh - klo_) > vh * .6f)))) diffLayout(true); }
}
static float glidePosition(float a, float b, float velocity, double duration, double t) {
  double t2 = t * t, t3 = t2 * t;
  return (float)((2 * t3 - 3 * t2 + 1) * a + (t3 - 2 * t2 + t) * duration * velocity + (-2 * t3 + 3 * t2) * b);
}
static float glideVelocity(float a, float b, float velocity, double duration, double t) {
  return (float)(((6 * t * t - 6 * t) * a + (3 * t * t - 4 * t + 1) * duration * velocity + (-6 * t * t + 6 * t) * b) / duration);
}
bool Page::frame() {
  wakeQ_ = false; if (!doc || modal_) return false; drainFinalizers(group); double now = clockMs(); uint64_t g = gen; bool more = false;
  // Applying a scroll can flush layout and change the set of glides. Work
  // from a snapshot and check the id before applying each step.
  auto glides = smooth_;
  for (auto& s : glides) {
    auto it = std::find_if(smooth_.begin(), smooth_.end(), [&](auto& q) { return q.id == s.id; });
    if (it == smooth_.end()) continue;
    double t = styles->still ? 1 : std::clamp((now - s.t0) / s.duration, 0.0, 1.0);
    float x = glidePosition(s.x0, s.x1, s.vx, s.duration, t), y = glidePosition(s.y0, s.y1, s.vy, s.duration, t);
    if (t >= 1) smooth_.erase(it);
    if (s.e) scrollTo(s.e, x, y, false, true); else scrollWindow(x, y, false, true);
    if (t < 1) more = true;
  }
  if (winScrolled_) { winScrolled_ = false; settling_[nullptr] = clockMs(); dispatch(doc, "scroll", true, false); if (g != gen) return true; }
  if (!scrolled_.empty()) { auto s = std::move(scrolled_); scrolled_.clear(); for (Element* e : s) e->ref(); for (Element* e : s) if (g == gen && e->connected) { settling_[e] = clockMs(); dispatch(e, "scroll", false, false); } for (Element* e : s) e->deref(); if (g != gen) return true; }
  if (!settling_.empty()) { scrollEnds(); if (g != gen) return true; }
  if (hookBool("raf", {JSValueMakeNumber(js, now)})) more = true; if (g != gen) return true; runInserted(); if (g != gen) return true;
  if ((held_ = (sheetsPending_ > 0 || (!doc->body() && !parsed_)) && clockMs() - commitT_ < 3000)) return true;  // no blank or unstyled flash: the previous page stays up until there is something to show
  if (styles->moving()) {
    bool lay = false; more |= styles->animating = styles->tick(doc, now, [&](Element* e) { Element* p = e; while (p && !p->box) p = p->ns == NS::SVG ? p->parentElement() : nullptr; return !p ? 0 : e->style->visible && Layout::screenInk(p->box).intersects({-60, -60, vw + 120, vh + 120}) ? 2 : 1; }, lay); if (lay) doc->needsLayout = true;
  }
  flush();
  // Only consider connected, visible frames. A full document walk here used to
  // run at display frequency even on a feed without a single iframe.
  Str banner;
  bool checkpoint = false;
  for (Element* e : frames_) {
    if (!e->box || !e->style || !e->style->visible || e->style->opacity == 0 || e->attrOr(T::src).empty()) continue;
    Rect visible = Layout::boundingRect(e).inter({0, 0, vw, vh});
    if (visible.w < 40 || visible.h < 24) continue;
    Str u = resolve(e->attrOr(T::src));
    if (!sv(u).starts_with("http://") && !sv(u).starts_with("https://")) continue;
    Str lo = toLower(u);
    bool cp = false;
    for (sv kw : {"checkpoint", "captcha", "challenge", "recaptcha", "arkose", "hcaptcha", "turnstile", "two_step", "2fa", "verify"}) if (contains(lo, kw)) { cp = true; break; }
    if (banner.empty() || (cp && !checkpoint) || (cp == checkpoint && u < banner)) { banner = u; checkpoint = cp; }
  }
  if (banner != bannerUrl_) {
    bannerUrl_ = banner;
    if (!banner.empty()) log("compat", checkpoint ? "iframe.checkpoint" : "iframe.blocked");
    client->iframeBlocked(banner, checkpoint);
  }
  if (geom_) { for (int i = 0; i < 4 && hookBool("observers", {}); i++) { if (g != gen) return true; flush(); } geom_ = false; hook("intersections", {}); if (g != gen) return true; }  // nothing moved: nothing to measure
  if (styles->animating || (laidOut_ && styles->moving())) more = true; laidOut_ = false;
  if (mx_ >= 0 && !down_) { auto h = layout->hitTest(mx_, my_); Element* e = h.node ? (h.node->isElement() ? (Element*)h.node : h.node->parentElement()) : nullptr; if (e != hover_) setHover(e, mx_, my_, 0, 0); if (g != gen) return true; }
  for (auto [n, own] : dirty_) hurtBox(n, own); dirty_.clear();
  std::vector<Element*> open; for (auto& [e, m] : medias) { bool vis = e->connected && e->box && e->tag == T::video; Rect r; if (vis) { r = e->box->rect(); r = {r.x + e->box->innerX(), r.y + e->box->innerY(), r.w - e->box->edgeW(), r.h - e->box->edgeH()}; vis = r.intersects({0, 0, vw, vh}) && e->style && e->style->visible; }
    m->shown = vis; m->rest(); if ((m->lazy || (m->parked && m->started)) && !m->far(1.5f)) open.push_back(e); else if (e->connected && m->player && m->paused && m->far(3)) m->park();
    static const Atom kAuto = intern("autoplay"); if (vis && !m->autoDone && m->paused && m->ready >= 1 && e->hasAttr(kAuto)) { m->autoDone = true; auto a = alive_; uint64_t g = gen; Element* el = e; retainPending(el); soon(^{ if (!*a || g != gen) return; if (Media* q = media(el, false); q && q->paused && !q->ended) q->play(nullptr); releasePending(el); }); } const int fr = fullscreenEl ? (int)Layout::Front : e->box ? e->box->plane : 0; r = layout->toPlane(r, fr);
    if (m->mse) {
      client->placeVideo(m.get(), nil, {}, Fit::Fill, false, fr);
      client->placeSampleLayer(m.get(), m->started && m->mse->videoLayer ? m->mse->videoLayer : nil, r, e->style ? e->style->fit : Fit::Contain, vis && m->started, fr);
    } else {
      client->placeSampleLayer(m.get(), nil, {}, Fit::Fill, false, fr);
      client->placeVideo(m.get(), m->started ? m->player : nil, r, e->style ? e->style->fit : Fit::Contain, vis && m->started, fr);
    }
  }
  for (Element* e : open) if (Media* m = media(e, false)) { m->ensure(); if (g != gen) return true; } if (!open.empty()) mediaTick();
  if (dragScroll()) more = true; if (g != gen) return true;
  if (Str t = title(); t != lastTitle_ && !(t.empty() && loading_)) { lastTitle_ = t; client->titleChanged(t); }
  if (more) wake(); return more;
}
bool Page::takeDamage(Damage& d) {
  if (held_) return false; d = std::move(damage_); damage_ = {}; d.all = full_; full_ = false; return true;
}
void Page::paintPlane(CGContextRef c, float scale, int plane, Rect r) {
  if (!layout || !layout->root()) { if (!plane) paint(c, scale, {r}); return; }
  const Rect o = layout->toPlane({}, plane); CGContextTranslateCTM(c, o.x, o.y); sel_.caretOn = caretOn_ && client->focused(); images.still = styles->still;
  Painter(c, scale, *layout, images, *this, doc).paint({r.x - o.x, r.y - o.y, r.w, r.h}, &sel_, (Painter::Pass)plane);
}
void Page::listRange(float& least, float& most) const {
  least = most = 0; const Box* b = layout ? layout->list.box : nullptr; if (!b) return; const float r = std::max(0.f, b->ch - b->padRect().h), k = layout->list.y - b->el()->scrollY; const bool up = b->s->column && b->s->reverse; least = k - (up ? r : 0); most = k + (up ? 0 : r);
}
void Page::paint(CGContextRef c, float scale, const std::vector<Rect>& rects) { if (!layout || !layout->root()) { float k = dark ? .11f : 1; CGContextSetRGBFillColor(c, k, k, k, 1); for (auto& r : rects) CGContextFillRect(c, CGRectMake(r.x, r.y, r.w, r.h)); return; } sel_.caretOn = caretOn_ && client->focused(); Painter p(c, scale, *layout, images, *this, doc); images.still = styles->still; for (auto& r : rects) p.paint(r, &sel_); images.evict(); }
void Page::resize(float w, float h, float d, bool dk) {
  const bool resized = w != vw || h != vh || d != dpr;
  MediaEnv next{w, h, dk, d, client->lessMotion(), client->contrastPreference(), client->lessTransparency()};
  if (!resized && dk == dark && doc && styles->still == next.still &&
      styles->env.contrast == next.contrast && styles->env.reducedTransparency == next.reducedTransparency) return;
  vw = w; vh = h; dpr = d; dark = dk; full_ = true;
  if (!doc) return;
  if (resized) resnap_ = true;
  styles->still = next.still; styles->setEnv(next);
  layout->vw = w; layout->vh = h;
  doc->needsStyle = doc->needsLayout = true;
  hook(resized ? "resized" : "preferencesChanged", {}); wake();
}
void Page::focusChanged(bool on) { if (!js) return; dispatch(nullptr, on ? "focus" : "blur", false, false); restartCaret(); if (doc->focused) markPaint(doc->focused); if (sel_.caretNode) markPaint(sel_.caretNode); wake(); }
void Page::visibilityChanged() { bool v = client->visible(); if (v == (hiddenAt_ == 0)) return; hiddenAt_ = v ? 0 : clockMs(); arm(); if (js) dispatch(doc, "visibilitychange", true, false); wakeQ_ = false; wake(); }
void Page::idle() { wakeQ_ = false; if (!doc) return; drainFinalizers(group); uint64_t g = gen; runInserted(); if (g != gen) return; if (Str t = title(); t != lastTitle_ && !(t.empty() && loading_)) { lastTitle_ = t; client->titleChanged(t); } }
void Page::slim(bool hard) {
  images.trim(hard);
  if (js) {
    if (hard) {
      using SyncGCFn = void (*)(JSContextRef);
      static auto syncGC = (SyncGCFn)dlsym(RTLD_DEFAULT, "JSSynchronousGarbageCollectForDebugging");
      if (syncGC) syncGC(js); else JSGarbageCollect(js);
    } else {
      JSGarbageCollect(js);
    }
    drainFinalizers(group);
  }
  if (hard) malloc_zone_pressure_relief(nullptr, 0);
}
// ---- scrollbars that fade
void Page::damageBar() { if (!layout) return; Element* e = layout->barEl; if (e && e->box) { Rect p = e->box->padRect(); hurt(Layout::toScreen(e->box, {p.x + p.w - 14, p.y, 14, p.h}, true), e->box); } }
void Page::showBar(Element* e) { if (!layout || layout->steadyBars) return; if (layout->barEl != e) { damageBar(); layout->barEl = e; } if (layout->bar < 1) { layout->bar = 1; damageBar(); wake(); } barT_ = clockMs(); if (!barQ_) { barQ_ = true; fadeBar(); } }
void Page::fadeBar() {
  double left = barT_ + 900 - clockMs(); auto a = alive_;
  later(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(std::max(35.0, left) * NSEC_PER_MSEC)), ^{ if (!*a) return; if (!layout || !doc || layout->bar <= 0) { barQ_ = false; return; } if (barDrag_) barT_ = clockMs(); if (clockMs() - barT_ >= 890) { layout->bar = std::max(0.f, layout->bar - .25f); damageBar(); wake(); } if (layout->bar > 0) fadeBar(); else barQ_ = false; });
}
bool Page::pans(float x, float y, float dx) { if (!doc) return false; flush(); auto h = layout->hitTest(x, y); Element *e = elOf(h.node), *o; return e && (scrollerAt(e, dx, 0, o) || (dx < 0 ? layout->scrollX > 0 : layout->scrollX < layout->docW() - vw - 1)); }
Str Page::linkAt(float x, float y, Str& image, ImageRef* imageRef) {
  image.clear(); if (imageRef) imageRef->reset(); if (!doc) return ""; flush(); auto h = layout->hitTest(x, y); Element* n = elOf(h.node); Str href; for (Element* a = n; a && href.empty(); a = a->parentElement()) if (a->tag == T::a && a->hasAttr(T::href)) href = resolve(a->attrOr(T::href));
  std::function<Element*(Element*)> pic = [&](Element* e) -> Element* { if (e->tag == T::img && e->box && e->box->w > 60) { Rect r = Layout::boundingRect(e); if (x >= r.x && x < r.x + r.w && y >= r.y && y < r.y + r.h) return e; } for (Element* c = e->firstElementChild(); c; c = c->nextElement()) if (Element* f = pic(c)) return f; return nullptr; };
  Element* i = nullptr; int up = 0; for (Element* a = n; a && !i && up < 4; a = a->parentElement(), up++) i = pic(a); if (i) { image = imageUrlFor(i).first; if (imageRef) *imageRef = cachedImage(i); } return href;
}
int Page::find(const Str& q, int dir, int& at) {
  at = 0; if (!doc || !js || !doc->body()) return 0; flush(); NSString* want = ns(q); if (!want.length) { if (findAt_ >= 0) hook("select", {}); findQ_.clear(); findAt_ = -1; return 0; }
  struct Seg { NSUInteger at, len; Node* n; }; std::vector<Seg> segs; NSMutableString* all = [NSMutableString new]; Element* block = nullptr;
  for (Node* k = doc->body(); k; k = k->nextInTree(doc->body())) {
    if (!k->isText() || !k->box) continue; Element* p = k->parentElement(); if (!p || !p->style || !p->style->visible) continue; Element* b = p; while (b && b->style && b->style->display == Display::Inline) b = b->parentElement();
    if (b != block) { [all appendString:@"\n"]; block = b; } NSString* s = [[ns(((CharData*)k)->data) stringByReplacingOccurrencesOfString:@"\n" withString:@" "] stringByReplacingOccurrencesOfString:@"\u00a0" withString:@" "]; segs.push_back({all.length, s.length, k}); [all appendString:s];
  }
  std::vector<NSRange> hits; NSRange r{0, all.length}; while (hits.size() < 5000) { NSRange f = [all rangeOfString:want options:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch range:r]; if (f.location == NSNotFound || !f.length) break; hits.push_back(f); r = {NSMaxRange(f), all.length - NSMaxRange(f)}; }
  int n = (int)hits.size(); if (!n) { if (findAt_ >= 0) hook("select", {}); findQ_ = q; findAt_ = -1; return 0; }
  auto seg = [&](NSUInteger p, bool end) { size_t i = std::upper_bound(segs.begin(), segs.end(), p, [&](NSUInteger v, const Seg& s) { return end ? v <= s.at : v < s.at; }) - segs.begin(); return i ? i - 1 : 0; };
  if (dir && q == findQ_ && findAt_ >= 0) at = ((findAt_ + dir) % n + n) % n; else { while (at < n - 1 && Layout::boundingRect(segs[seg(hits[at].location, false)].n).y < 0) at++; if (Layout::boundingRect(segs[seg(hits[at].location, false)].n).y < 0) at = 0; }
  findQ_ = q; auto &a = segs[seg(hits[at].location, false)], &z = segs[seg(NSMaxRange(hits[at]), true)]; Node* an = a.n; an->ref(); uint64_t g = gen;
  hook("select", {wrap(an), JSValueMakeNumber(js, hits[at].location - a.at), wrap(z.n), JSValueMakeNumber(js, NSMaxRange(hits[at]) - z.at)});
  if (g == gen) findAt_ = at;
  if (g == gen && an->box) { Rect t = Layout::boundingRect(an); if (t.y < 70 || t.y + t.h > vh - 40) scrollIntoView(an, "center", false); } an->deref(); wake(); return n;
}

// ---------------------------------------------------------------- timers and tasks
uint32_t Page::addTimer(double ms, bool rep) { uint32_t id = nextTimer_++; Timer t{clockMs() + ms, rep ? std::max(ms, 4.0) : -1, id}; timers_[id] = t; queue_.insert({t.due, id}); arm(); return id; }
void Page::clearTimer(uint32_t id) { auto it = timers_.find(id); if (it == timers_.end()) return; queue_.erase({it->second.due, id}); timers_.erase(it); }
void Page::arm() {
  if (!clock_) { CFRunLoopTimerContext x{0, this, nullptr, nullptr, nullptr}; clock_ = CFRunLoopTimerCreate(nullptr, 1e12, 1e10, 0, 0, [](CFRunLoopTimerRef, void* p) { @autoreleasepool { ((Page*)p)->onTimer(); } }, &x); CFRunLoopAddTimer(loop_, clock_, kCFRunLoopCommonModes); }
  if (queue_.empty()) return; double now = clockMs(), due = queue_.begin()->first; if (hiddenAt_ && now - hiddenAt_ > 10000 && std::none_of(medias.begin(), medias.end(), [](auto& m) { return !m.second->paused; })) due = std::max(due, lastFire_ + 1000);  // out of sight: once a second is enough
  CFRunLoopTimerSetNextFireDate(clock_, CFAbsoluteTimeGetCurrent() + std::max(0.0, due - now) / 1000);
}
void Page::onTimer() {
  if (modal_) return;
  double t0 = lastFire_ = clockMs(); uint64_t g = gen; uint32_t last = nextTimer_;
  while (!queue_.empty() && queue_.begin()->first <= t0 && clockMs() - t0 < 12) {
    auto [due, id] = *queue_.begin(); if (id >= last) break; queue_.erase(queue_.begin()); Timer& t = timers_[id];
    if (t.every >= 0) { t.due = std::max(due + t.every, t0 + 1); queue_.insert({t.due, id}); } else timers_.erase(id);
    hook("timer", {JSValueMakeNumber(js, id)}); if (g != gen) return; runInserted(); if (g != gen) return;
  }
  arm();
}
void Page::task(JSObjectRef f) { JSValueProtect(js, f); tasks_.push_back(f); if (!taskQ_) { taskQ_ = true; auto a = alive_; post(^{ if (*a) this->drainTasks(); }); } }
void Page::drainTasks() {
  taskQ_ = false; if (modal_) return; double t0 = clockMs(); uint64_t g = gen; size_t n = tasks_.size();
  while (n-- && !tasks_.empty() && clockMs() - t0 < 10) { JSObjectRef f = tasks_.front(); tasks_.pop_front(); JSValueRef ex = nullptr; JSObjectCallAsFunction(js, f, nullptr, 0, nullptr, &ex); if (g != gen) return; JSValueUnprotect(js, f); if (ex) hook("error", {ex}); runInserted(); if (g != gen) return; }
  if (!tasks_.empty() && !taskQ_) { taskQ_ = true; auto a = alive_; post(^{ if (*a) this->drainTasks(); }); }
}

// ---------------------------------------------------------------- calling script
JSValueRef Page::hook(const char* name, std::initializer_list<JSValueRef> args) {
  if (!js) return nullptr; auto it = hooks.find(name); if (it == hooks.end()) return JSValueMakeUndefined(js); JSValueRef ex = nullptr;
  JSValueRef r = JSObjectCallAsFunction(js, it->second, nullptr, args.size(), args.begin(), &ex);
  if (ex) { log("error", Str("engine hook ") + name + ": " + toStr(js, ex)); return JSValueMakeUndefined(js); } return r;
}
bool Page::hookBool(const char* n, std::initializer_list<JSValueRef> a) { JSValueRef r = hook(n, a); return r && js && JSValueToBoolean(js, r); }
bool Page::dispatch(Node* n, const char* type, bool b, bool c) { if (!js) return true; return hookBool("event", {n ? wrap(n) : JSValueMakeNull(js), jsStr(js, type), JSValueMakeBoolean(js, b), JSValueMakeBoolean(js, c)}); }
JSValueRef Page::eval(const Str& s, Str* out) { if (!js) { if (out) *out = "No document loaded"; return nullptr; } JSValueRef ex = nullptr; JSStringRef c = JSStringCreateWithUTF8CString(s.c_str()); JSValueRef r = JSEvaluateScript(js, c, nullptr, nullptr, 1, &ex); JSStringRelease(c); if (out) *out = toStr(js, ex ? ex : r); runInserted(); return ex ? nullptr : r; }

// ---------------------------------------------------------------- storage
Storage& Page::storage(bool l) { return l ? local_ : session_; }
void Page::storageDirty() { if (local_.file.empty() || saveQ_) return; saveQ_ = true; auto a = alive_; later(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), ^{ if (*a) saveStorage(); }); }
void Page::saveStorage() {
  if (!saveQ_) return; saveQ_ = false; if (local_.file.empty()) return; [NSFileManager.defaultManager createDirectoryAtPath:ns(dir_) withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @0700} error:nil];
  NSMutableDictionary* d = [NSMutableDictionary new]; for (auto& [k, v] : local_.kv) d[ns(k)] = ns(v); NSError* e = nil; NSData* j = [NSJSONSerialization dataWithJSONObject:d options:0 error:&e];
  if (!j || ![j writeToFile:ns(local_.file) options:NSDataWritingAtomic | NSDataWritingFileProtectionComplete error:&e]) log("error", "Could not save site storage: " + str(e.localizedDescription)); [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions: @0600} ofItemAtPath:ns(local_.file) error:nil];
}
// Each site has storage of its own; the one being left is put aside for when the window comes back to it.
void Page::openStorage(const Str& o) {
  if (o == storeOrigin_) return; saveStorage(); if (!storeOrigin_.empty()) parked_[storeOrigin_] = {std::move(local_), std::move(session_)}; local_ = {}; session_ = {}; storeOrigin_ = o;
  if (auto it = parked_.find(o); it != parked_.end()) { local_ = std::move(it->second.first); session_ = std::move(it->second.second); parked_.erase(it); return; }
  if (dir_.empty() || o == "null") return; Str f = o; for (char& c : f) if (!isalnum(c)) c = '_'; local_.file = dir_ + "/" + f + ".store"; NSData* d = [NSData dataWithContentsOfFile:ns(local_.file)];
  if (NSDictionary* k = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil) for (NSString* x in k) { Str a = str(x), b = str(k[x]); local_.size += a.size() + b.size(); local_.kv[a] = b; local_.order.push_back(a); }
}
Str Page::tempDir() { if (dir_.empty()) return str(NSTemporaryDirectory()); Str d = dir_ + "/tmp"; [NSFileManager.defaultManager createDirectoryAtPath:ns(d) withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @0700} error:nil]; return d; }

// ---------------------------------------------------------------- scrolling
void Page::startSmooth(Element* e, float x0, float y0, float x1, float y1) {
  double now = clockMs(), duration = std::clamp(180.0 + 2.5 * std::sqrt(std::hypot(x1 - x0, y1 - y0)), 180.0, 380.0);
  float vx = (float)(3 * (x1 - x0) / duration), vy = (float)(3 * (y1 - y0) / duration);
  for (auto& old : smooth_) if (old.e == e) {
    if (old.x1 == x1 && old.y1 == y1) return;
    double t = std::clamp((now - old.t0) / old.duration, 0.0, 1.0);
    auto carry = [&](float a, float b, float v, float delta) {
      float speed = glideVelocity(a, b, v, old.duration, t);
      float limit = (float)(3 * delta / duration);
      return std::clamp(speed, std::min(0.f, limit), std::max(0.f, limit));
    };
    vx = carry(old.x0, old.x1, old.vx, x1 - x0); vy = carry(old.y0, old.y1, old.vy, y1 - y0);
    break;
  }
  std::erase_if(smooth_, [e](auto& s) { return s.e == e; });
  if (x0 == x1 && y0 == y1) return;
  smooth_.push_back({e, x0, y0, x1, y1, vx, vy, now, duration, ++smoothId_}); wake();
}
void Page::scrollWindow(float x, float y, bool smooth, bool tick) {
  flush(); restore_ = 0; y = std::clamp(FACET_ISNAN(y) ? 0 : y, 0.f, layout->maxScrollY()); y = std::round(y * dpr) / dpr;
  float most = std::max(0.f, layout->docW() - vw); x = std::round(std::clamp(FACET_ISNAN(x) ? layout->scrollX : x, 0.f, most > 1 ? most : 0.f) * dpr) / dpr;
  if (smooth && !styles->still) { startSmooth(nullptr, layout->scrollX, layout->scrollY, x, y); return; }
  if (!tick) halt(nullptr);
  if (y == layout->scrollY && x == layout->scrollX) return; layout->scrollX = x; layout->scrollY = y; posDirty_ = true; winScrolled_ = true; showBar(nullptr); wake();
}
void Page::scrollTo(Element* e, float x, float y, bool smooth, bool tick) {
  if (e == doc->root() || (e == doc->body() && !(e->box && e->box->scroller()))) { if (e == doc->root()) scrollWindow(x, y, smooth, tick); return; }
  flush(); Box* b = e->box;
  if ((!smooth || styles->still) && !tick) halt(e);
  if (b && e->tag == T::textarea && e->ns == NS::HTML) {
    y = std::round(std::clamp(y, 0.f, std::max(0.f, textHeight(e) - b->padRect().h)) * dpr) / dpr;
    if (smooth && !styles->still) { startSmooth(e, e->scrollX, e->scrollY, e->scrollX, y); return; }
    if (y != e->scrollY) { e->scrollY = y; scrolled_.insert(e); markPaint(e); wake(); } return;
  }
  if (!b || !b->scroller()) return; Rect p = b->padRect(); float mxX = std::max(0.f, b->cw - p.w), mxY = std::max(0.f, b->ch - p.h);
  x = b->rtl ? std::clamp(x, -mxX, 0.f) : std::clamp(x, 0.f, mxX); y = e->style && e->style->column && e->style->reverse ? std::clamp(y, -mxY, 0.f) : std::clamp(y, 0.f, mxY); y = std::round(y * dpr) / dpr; x = std::round(x * dpr) / dpr;
  if (smooth && !styles->still) { if (snap_.e == e) snap_.settled = true; startSmooth(e, e->scrollX, e->scrollY, x, y); return; }
  if (x == e->scrollX && y == e->scrollY) return; e->scrollX = x; e->scrollY = y; posDirty_ = true; scrolled_.insert(e); if (b != layout->list.box) { Rect k = Layout::toScreen(b, p, true); hurt(k, b); const Rect o = layout->toPlane({}, b->space == 1 ? Layout::Front : b->space); slid_.push_back({{k.x + o.x, k.y + o.y, k.w, k.h}, b->space}); } showBar(e); wake();
}
void Page::scrollIntoView(Node* n, const Str& block, bool smooth) {
  flush(); Rect r = Layout::boundingRect(n);
  for (Box* b = n->box ? n->box->parent : nullptr; b; b = b->parent) if (b != layout->root() && b->scroller() && b->el()) {
    Rect p = b->padRect(); float d = block == "start" ? r.y - p.y : block == "end" ? r.y + r.h - p.y - p.h : block == "center" ? r.y + r.h / 2 - p.y - p.h / 2 : r.y < p.y ? r.y - p.y : r.y + r.h > p.y + p.h ? r.y + r.h - p.y - p.h : 0;
    Element* e = b->el(); float o = e->scrollY; scrollTo(e, e->scrollX, o + d, smooth);
    // Project the inner destination when calculating the outer destination.
    // The inner scroll may still be moving.
    r.y -= aim(e) - o; flush(); if (!n->box) return;
  }
  float d = block == "start" ? r.y : block == "end" ? r.y + r.h - vh : block == "center" ? r.y + r.h / 2 - vh / 2 : r.y < 60 ? r.y - 60 : r.y + r.h > vh ? r.y + r.h - vh : 0; if (d) scrollWindow(kNaN, layout->scrollY + d, smooth);
}
bool Page::scrollerAt(Element* e, float dx, float dy, Element*& out) {
  for (Box *b = e ? e->box : nullptr, *was = nullptr; b; was = b, b = b->parent) { if (was && fullscreenEl && was->el() == fullscreenEl) break; Element* k = b->el(); if (k && k->tag == T::textarea && k->ns == NS::HTML) { float m = dy ? textHeight(k) - b->padRect().h : 0; if ((dy < 0 && k->scrollY > 0) || (dy > 0 && k->scrollY < m - .5f)) { out = k; return true; } continue; } if (!k || !b->scroller()) continue; auto ok = [](Overflow o) { return o == Overflow::Auto || o == Overflow::Scroll; }; Rect p = b->padRect(); if (dy && ok(b->s->oy) && b->ch > p.h + 1) { bool rev = b->s->column && b->s->reverse; float lo = rev ? p.h - b->ch : 0, hi = rev ? 0 : b->ch - p.h; if ((dy < 0 && k->scrollY > lo) || (dy > 0 && k->scrollY < hi - .5f)) { out = k; return true; } if (b->s->holdY) { out = k; return true; } } if (dx && ok(b->s->ox) && b->cw > p.w + 1) { out = k; return true; } }
  return false;
}
bool Page::snapStops(Element* e) { for (const Box& b : layout->boxes()) if (b.s->snapStop && b.s->snapAlign && b.el()) { const Box* p = b.pos; while (p && !p->scroller()) p = p->pos; if (p && p->el() == e) return true; } return false; }
// Finds where a scroll that began at (x0, y0) should come to rest and stores it in (x, y). With clampOnly, just keeps it between the neighbouring stops.
Element* Page::snapFind(Element* e, float x0, float y0, float& x, float& y, bool clampOnly) {
  flush(); Box* c = e->box; if (!c || !c->s->snapAxis) return nullptr; Rect port = c->padRect(); bool vert = c->s->snapAxis & 2; float &cur = vert ? y : x, start = vert ? y0 : x0, size = vert ? port.h : port.w, most = std::max(0.f, vert ? c->ch - port.h : c->cw - port.w);
  std::vector<std::pair<float, Element*>> l;
  for (const Box& b : layout->boxes()) if (b.s->snapAlign && b.kind != Box::Text && b.el()) { const Box* p = b.pos; while (p && !p->scroller()) p = p->pos; if (p != c) continue; float a = vert ? b.ay - port.y + e->scrollY : b.ax - port.x + e->scrollX, n = vert ? b.h : b.w; if (b.s->snapAlign == 2) a += (n - size) / 2; if (b.s->snapAlign == 3) a += n - size; l.push_back({std::clamp(a, 0.f, most), b.el()}); }
  if (l.empty()) return nullptr; std::stable_sort(l.begin(), l.end(), [](auto& a, auto& b) { return a.first < b.first; });
  float lo = l.front().first, hi = l.back().first; for (auto& q : l) if (q.first < start - 1) lo = q.first; for (size_t i = l.size(); i-- > 0;) if (l[i].first > start + 1) hi = l[i].first;
  if (clampOnly) { cur = std::clamp(cur, std::min(lo, start), std::max(hi, start)); return nullptr; }
  float d = cur - start; auto best = l[0]; for (auto& q : l) if (std::fabs(q.first - cur) < std::fabs(best.first - cur) - .5f) best = q;
  if ((best.first - start) * (d > 0 ? 1 : -1) <= 1 && std::fabs(d) > std::min(48.f, size * .08f)) for (auto& q : l) if (std::fabs(q.first - (d > 0 ? hi : lo)) < .5f) { best = q; break; }
  if (!c->s->snapMust && std::fabs(best.first - cur) > size * .3f) return nullptr;
  cur = best.first; return best.second;
}
// The list under the pointer, or the one being scrolled, gets a plane of its own if it can have one.
void Page::tryList(Element* e) { auto& l = layout->list; if (l.want == e && (l.box || !e)) return; if (l.want != e) { l.want = e; posDirty_ = true; wake(); } }
int Page::wheelWould(float x, float y) {
  if (!doc || !layout || vetoed_ || fullscreenEl || x < 0 || doc->needsLayout || doc->needsStyle || posDirty_) return 0; auto h = layout->hitTest(x, y); Element* e = elOf(h.node); if (!e) return 0; Element *a = nullptr, *b = nullptr; const bool down = scrollerAt(e, 0, 1, a), up = scrollerAt(e, 0, -1, b);
  Element* s = down ? a : up ? b : nullptr; if (!s && !(windowRoom(1) || windowRoom(-1))) s = listAtEnd(e); if (s != over_) { over_ = s; calm_ = clockMs(); }
  if (s && layout->list.want != s && !overQ_) { overQ_ = true; auto z = alive_; later(dispatch_time(DISPATCH_TIME_NOW, 90 * NSEC_PER_MSEC), ^{ if (!*z) return; overQ_ = false; if (over_ && over_->box && layout && clockMs() - calm_ > 80 && clockMs() - lastWheel_ > 300) tryList(over_); }); }  // the pointer rests on a list: get it ready
  auto goes = [&](Element* in, float dy) { if (!in && !windowRoom(dy)) in = listAtEnd(e); return in ? (layout->list.box && layout->list.want == in ? 2 : 0) : layout->maxScrollY() > 0 && (windowRoom(1) || windowRoom(-1)) ? 1 : 0; };
  return goes(up ? b : nullptr, -1) | goes(down ? a : nullptr, 1) << 2;
}
void Page::snapEnd() { Element* e = snap_.e; snap_.settled = true; if (!e || !e->box) return; float x = e->scrollX, y = e->scrollY; if ((snap_.child = snapFind(e, snap_.x0, snap_.y0, x, y, false))) scrollTo(e, x, y, true); }
void Page::nudge(int goes, float dy) { if (!doc) return; if (goes == 1) scrollWindow(kNaN, layout->scrollY + dy, false); else if (Element* e = layout->list.want) scrollTo(e, e->scrollX, e->scrollY + dy, false); }
uint32_t Page::canvas() const { for (Element* e : {doc ? doc->root() : nullptr, doc ? doc->body() : nullptr}) if (e && e->style && e->style->bg.a() == 255) return 0xff000000u | e->style->bg.r() << 16 | e->style->bg.g() << 8 | e->style->bg.b(); return 0; }
// Can the window scroll that way? And if nothing can: the list there that has come to its end, so that it can say so.
bool Page::windowRoom(float dy) const { if (fullscreenEl || (doc->body() && doc->body()->style && doc->body()->style->oy == Overflow::Hidden)) return false; return dy < 0 ? layout->scrollY > 0 : layout->scrollY < layout->maxScrollY() - .5f; }
Element* Page::listAtEnd(Element* e) const { for (Box* b = e ? e->box : nullptr; b; b = b->parent) if (b != layout->root() && b->scroller() && (b->s->oy == Overflow::Auto || b->s->oy == Overflow::Scroll) && b->ch > b->padRect().h + 1 && !b->s->snapAxis) return b->el(); return nullptr; }
// by: how far it moves the window or the list, when the app knows (it keeps to itself what goes past the end).
void Page::wheel(float x, float y, float dx, float dy, int mods, int phase, float by) {
  if (!doc) return; flush(); restore_ = 0; mx_ = x; my_ = y; auto h = layout->hitTest(x, y); Element* e = h.node ? (h.node->isElement() ? (Element*)h.node : h.node->parentElement()) : nullptr; if (!e) return; uint64_t g = gen;
  if (!hookBool("wheel", {wrap(e), JSValueMakeNumber(js, x), JSValueMakeNumber(js, y), JSValueMakeNumber(js, dx), JSValueMakeNumber(js, dy), JSValueMakeNumber(js, mods)}) || g != gen) { if (g == gen) vetoed_ = true; return; }
  double now = clockMs(); bool fresh = phase == 4 || (phase != 3 && now - lastWheel_ > 180) || (phase == 0 && std::fabs(x - wheelX_) + std::fabs(y - wheelY_) > 6); lastWheel_ = now; wheelX_ = x; wheelY_ = y; if (phase == 4) phase = 1;
  if (phase == 3 && snap_.e && snap_.settled) return;  // the swipe already chose where to land
  if (phase == 2) { if (snap_.e && !snap_.settled && snapStops(snap_.e)) snapEnd(); else if (snap_.e && !snap_.settled) phase = 0; else return; }
  Element* s = nullptr; if (fresh || !latched_) { latched_ = false; latch_ = nullptr; bool in = scrollerAt(e, dx, dy, s); if (!in && dy && std::fabs(dy) > std::fabs(dx) && !fullscreenEl && !windowRoom(dy)) in = (s = listAtEnd(e)) != nullptr; if (dx || dy) { latched_ = true; latch_ = in ? s : nullptr; } } else s = latch_;  // one gesture scrolls one thing
  smooth_.clear();
  if (s && s->box && s->box->s->snapAxis) {
    if (snap_.e != s || snap_.settled || fresh) snap_ = {s, nullptr, s->scrollX, s->scrollY, false, snap_.seq};
    float x = s->scrollX + dx, y = s->scrollY + dy; if (snapStops(s)) snapFind(s, snap_.x0, snap_.y0, x, y, true); scrollTo(s, x, y, false);
    snap_.seq = ++snapSeq_;
    if (phase != 1) { uint64_t q = snap_.seq; auto a = alive_; uint64_t g0 = gen; later(dispatch_time(DISPATCH_TIME_NOW, 110 * NSEC_PER_MSEC), ^{ if (*a && g0 == gen && snap_.e && !snap_.settled && snap_.seq == q) snapEnd(); }); }
    return;
  }
  if (std::fabs(dx) < std::fabs(dy) * 1.5f && !s) dx = 0;
  if (!FACET_ISNAN(by)) dy = by; if (s && s->box && s->box->scroller() && !s->box->s->snapAxis && std::fabs(dx) <= std::fabs(dy)) tryList(s); if (s) scrollTo(s, s->scrollX + dx, s->scrollY + dy, false); else if ((dx || dy) && !fullscreenEl && !(doc->body() && doc->body()->style && doc->body()->style->oy == Overflow::Hidden)) scrollWindow(layout->scrollX + dx, layout->scrollY + dy, false);
}

// ---------------------------------------------------------------- pointer
bool Page::mouse(Node* t, const char* type, float x, float y, int b, int bs, int d, int m, Node* rel, bool bub) {
  if (!t || !js) return true; Rect r = t->box ? t->box->rect() : Rect{}; auto N = [&](double v) { return JSValueMakeNumber(js, v); };
  return hookBool("mouse", {wrap(t), jsStr(js, type), N(x), N(y), N(b), N(bs), N(d), N(m), rel ? wrap(rel) : JSValueMakeNull(js), JSValueMakeBoolean(js, bub), N(x - r.x), N(y - r.y)});
}
void Page::setHover(Element* e, float x, float y, int mods, int bs) {
  if (e == hover_) return; Element* old = hover_; std::vector<Element*> a, b; for (Element* p = old; p; p = p->parentElement()) a.push_back(p); for (Element* p = e; p; p = p->parentElement()) b.push_back(p);
  while (!a.empty() && !b.empty() && a.back() == b.back()) { a.pop_back(); b.pop_back(); }
  auto mark = [&](Element* k, bool on) { k->hovered = on; if (Box* s = k->box; s && s->scroller() && s->s->oy != Overflow::Hidden && s->s->scrollsY()) { Rect p = s->padRect(); if (s->ch > p.h + 1) hurt(Layout::toScreen(s, {p.x + p.w - 14, p.y, 14, p.h}, true), s); } bool d = styles->affectsDescendants(k, StyleEngine::Hover); if (d || styles->affects(k, StyleEngine::Hover)) doc->markStyle(k, d); };
  for (auto* k : a) mark(k, false); for (auto* k : b) mark(k, true); hover_ = e; uint64_t g = gen; for (auto* k : a) k->ref(); for (auto* k : b) k->ref(); if (old) old->ref(); if (e) e->ref();
  auto ok = [&] { return g == gen; };
  if (old) for (const char* t : {"pointerout", "mouseout"}) if (ok()) mouse(old, t, x, y, 0, bs, 0, mods, e); for (auto* k : a) for (const char* t : {"pointerleave", "mouseleave"}) if (ok()) mouse(k, t, x, y, 0, bs, 0, mods, e, false);
  if (e) for (const char* t : {"pointerover", "mouseover"}) if (ok()) mouse(e, t, x, y, 0, bs, 0, mods, old); for (size_t i = b.size(); i--;) for (const char* t : {"pointerenter", "mouseenter"}) if (ok()) mouse(b[i], t, x, y, 0, bs, 0, mods, old, false);
  for (auto* k : a) k->deref(); for (auto* k : b) k->deref(); if (old) old->deref(); if (e) e->deref(); if (!ok()) return; runInserted();
  Cursor c = Cursor::Default; if (hover_ && hover_->style) { c = hover_->style->cursor; if (c == Cursor::Auto) { c = hover_->isTextControl() || editableRoot(hover_) ? Cursor::Text : Cursor::Default; for (Element* p = hover_; p && c == Cursor::Default; p = p->parentElement()) if (p->tag == T::a && p->hasAttr(T::href)) c = Cursor::Pointer; if (c == Cursor::Default && layout) { auto h = layout->hitTest(x, y); if (h.text && hover_->style->userSelect) c = Cursor::Text; } } } client->cursor(c); wake();
}
void Page::mouseLeave() { if (selecting_ || barDrag_) return; mx_ = my_ = -1; if (doc) setHover(nullptr, -1, -1, 0, 0); }
// The word at an offset; just past its last letter still counts. Offsets are in UTF-16 units, as in scripts.
static std::pair<uint32_t, uint32_t> wordAt(const Str& d, uint32_t o) {
  NSString* s = ns(d); CFIndex n = (CFIndex)s.length; if (!n) return {0, 0}; CFStringTokenizerRef t = CFStringTokenizerCreate(nullptr, (__bridge CFStringRef)s, CFRangeMake(0, n), kCFStringTokenizerUnitWordBoundary, nullptr);
  auto at = [&](CFIndex i) { CFStringTokenizerGoToTokenAtIndex(t, i); CFRange r = CFStringTokenizerGetCurrentTokenRange(t); return r.location == kCFNotFound ? CFRangeMake(i, 1) : r; }; auto letter = [&](CFRange r) { return [NSCharacterSet.alphanumericCharacterSet characterIsMember:[s characterAtIndex:r.location]]; };
  o = std::min<uint32_t>(o, (uint32_t)n); CFRange r = at(std::min<CFIndex>(o, n - 1)); if (o && !letter(r)) if (CFRange q = at(o - 1); letter(q)) r = q; CFRelease(t); return {(uint32_t)r.location, (uint32_t)(r.location + r.length)};
}
static void span(Element* e, int from, int to) { e->selStart = std::min(from, to); e->selEnd = std::max(from, to); e->selBack = to < from; }
static bool precedes(Node* a, Node* b) { std::vector<Node*> A, B; for (Node* k = a; k; k = k->parent) A.push_back(k); for (Node* k = b; k; k = k->parent) B.push_back(k); size_t i = A.size(), j = B.size(); while (i && j && A[i - 1] == B[j - 1]) { i--; j--; } if (!i || !j) return !i; for (Node* k = A[i - 1]; k; k = k->next) if (k == B[j - 1]) return true; return false; }
// A picture is ready, or shows its next frame: repaint only where it is used.
void Page::imageChanged(const Str& u) {
  if (layout && doc && !full_) for (const Box& b : layout->boxes()) {
    if (b.kind == Box::Text) continue; Element* e = b.el(); bool hit = b.s->contentUrl.size() && resolve(b.s->contentUrl) == u;
    if (e && !hit) { if (e->tag == T::img && e->ns == NS::HTML) hit = imageUrlFor(e).first == u; else if (e->tag == T::video) if (sv p = e->attrOr(T::poster); !p.empty()) hit = resolve(p) == u; }
    for (auto* l : {&b.s->bgLayers, &b.s->maskLayers}) if (!hit) for (auto& k : *l) if (!k.url.empty() && (k.url == u || resolve(k.url) == u)) hit = true;
    if (e && !hit && e->tag == T::svg && e->ns == NS::SVG) for (Node* n = e->first; n && !hit; n = n->nextInTree(e)) if (Element* k = n->asElement()) for (auto& at : k->attrs) if (sv v = at.value; v.size() > 4 && (v == u || resolve(v) == u)) hit = true;
    if (hit) hurt(Layout::screenInk(&b), &b);
  }
  wake();  // a picture nothing shows needs no drawing
}
// Keeps the moving end of a field's selection in view.
void Page::reveal(Element* e) {
  Box* b = e->box; if (!b || !e->style) return; int at = e->selBack ? e->selStart : e->selEnd; float w = b->w - b->edgeW(); const Font* f = fontFor(*e->style);
  if (e->tag == T::textarea) { auto l = controlLines(e, w); size_t k = 0; while (k + 1 < l.size() && (int)l[k + 1].start <= at) k++; float lh = lineHeightOf(*e->style, f), h = b->h - b->edgeH(); if (k * lh < e->scrollY) e->scrollY = k * lh; else if ((k + 1) * lh > e->scrollY + h) e->scrollY = (k + 1) * lh - h; return; }
  float x = caretX(f, ieq(e->attrOr(T::type), "password") ? sv(Str(e->value.size(), '*')) : sv(e->value), at, e->style->letterSpacing); if (x - e->scrollX > w - 2) e->scrollX = x - w + 2; else if (x < e->scrollX) e->scrollX = x;
}
// Tells the page that a scroll has come to rest, a moment after the last movement.
void Page::scrollEnds() {
  double t = clockMs(); uint64_t g = gen; std::vector<Element*> done; for (auto& [e, at] : settling_) if (t - at >= 90 && std::none_of(smooth_.begin(), smooth_.end(), [e = e](auto& s) { return s.e == e; })) done.push_back(e);
  for (Element* e : done) { if (!settling_.erase(e)) continue; dispatch(e ? (Node*)e : (Node*)doc, "scrollend", !e, false); if (g != gen) return; }
  if (settling_.empty() && !slid_.empty() && layout && !posDirty_ && !doc->needsLayout && !doc->needsStyle) diffLayout(true);  // an inner scroll moved things: take stock again now that it is over
  if (settling_.empty() || endQ_) return; endQ_ = true; auto a = alive_; later(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), ^{ if (!*a) return; endQ_ = false; wake(); });
}
// The list whose visible scroll bar is at a point, and where that bar starts.
Element* Page::barAt(float x, float y, float& top) {
  flush(); bool all = layout->steadyBars;
  for (Element* e = all ? hover_ : layout->bar > 0 ? layout->barEl : nullptr; e; e = all ? e->parentElement() : nullptr) {
    Box* b = e->box; if (!b || e->noBar || !b->scroller() || b->s->oy == Overflow::Hidden || !b->s->scrollsY()) continue; Rect r = b->padRect(); if (b->ch <= r.h + 1 || x <= r.x + r.w - 12 || x > r.x + r.w) continue;
    float th = std::max(24.f, r.h * r.h / b->ch); top = r.y + (r.h - th) * e->scrollY / (b->ch - r.h); if (y >= top && y < top + th) return e;
  }
  return nullptr;
}
void Page::extendSelection(float x, float y) {
  if (Element* c = anchorN_->asElement(); c && c->isTextControl()) { if (c->box) { auto ls = controlLines(c, c->box->w - c->box->edgeW()); float ly = y - c->box->ay - c->box->innerY() + c->scrollY, lh = lineHeightOf(*c->style, fontFor(*c->style)); size_t i = ls.empty() ? 0 : std::clamp<int>(c->tag == T::textarea ? (int)(ly / lh) : 0, 0, (int)ls.size() - 1); if (!ls.empty()) { size_t p = ls[i].start + caretIndex(fontFor(*c->style), sv(c->value).substr(ls[i].start, ls[i].len), x - c->box->ax - c->box->innerX() + c->scrollX, c->style->letterSpacing); int to = (int)p, from = (int)anchorO_; if (wordZ_) { auto q = wordAt(c->value, u8to16(c->value, to)); bool back = to < from; to = (int)u16to8(c->value, back ? q.first : q.second); if (back) from = (int)wordZ_; else to = std::max(to, (int)wordZ_); } span(c, from, to); reveal(c); markPaint(c); } } }
    else { Node* n; uint32_t o, from = anchorO_; if (!caretFrom(x, y, n, o)) return; if (wordZ_ && n->isText()) { auto q = wordAt(((CharData*)n)->data, o); bool back = n == anchorN_ ? o < anchorO_ : precedes(n, anchorN_); if (back) from = wordZ_; o = back ? q.first : n == anchorN_ ? std::max(q.second, wordZ_) : q.second; } hook("select", {wrap(anchorN_), JSValueMakeNumber(js, from), wrap(n), JSValueMakeNumber(js, o)}); }
}
// Selecting past the edge of the window, or of the list the selection began in, scrolls it along.
bool Page::dragScroll() {
  if (!selecting_ || !anchorN_ || !down_) return false; Element* c = elOf(anchorN_); if (c && c->isTextControl()) return false; Element* s = nullptr; Rect port{0, 0, vw, vh};
  for (Box* b = c ? c->box : nullptr; b && !s; b = b->parent) if (b->scroller() && b->el() && b->s->oy != Overflow::Hidden && b->ch > b->h + 1) { s = b->el(); port = b->padRect().inter(port); }
  float d = my_ < port.y ? my_ - port.y : my_ > port.y + port.h ? my_ - port.y - port.h : 0; if (!d) return false; d = std::clamp(d * .3f, -28.f, 28.f); float was = s ? s->scrollY : layout->scrollY;
  if (s) scrollTo(s, s->scrollX, was + d, false); else scrollWindow(kNaN, was + d, false); if ((s ? s->scrollY : layout->scrollY) == was) return false; flush(); extendSelection(mx_, std::clamp(my_, port.y + 1, port.y + port.h - 2)); return true;
}
void Page::mouseMove(float x, float y, int bs, int mods) {
  if (!doc) return; if (barDrag_ && barOn_) { flush(); Box* k = barOn_ ? barOn_->box : nullptr; if (!k) return; Rect r = k->padRect(); float th = std::max(24.f, r.h * r.h / k->ch); scrollTo(barOn_, barOn_->scrollX, (y - barOff_ - r.y) / std::max(1.f, r.h - th) * (k->ch - r.h), false); return; }
  if (barDrag_) { float th = std::max(30.f, vh * vh / layout->docH()); scrollWindow(kNaN, (y - barOff_) / std::max(1.f, vh - th) * layout->maxScrollY(), false); return; }
  flush(); float ox = mx_, oy = my_; mx_ = x; my_ = y; auto h = layout->hitTest(x, y); Element* e = elOf(h.node); uint64_t g = gen; if (!bs || !down_) { setHover(e, x, y, mods, bs); if (g != gen) return; }
  Element* t = capture ? capture : bs && down_ ? (e ? e : down_) : hover_; if (!t || (ox == x && oy == y)) return; t->ref(); mouse(t, "pointermove", x, y, -1, bs, 0, mods); if (g == gen) mouse(t, "mousemove", x, y, 0, bs, 0, mods); t->deref(); if (g != gen) return;
  if (bs && selecting_ && anchorN_) extendSelection(x, y);
  runInserted(); wake();
}
bool Page::mouseDown(float x, float y, int b, int clicks, int mods) {
  if (!doc) return true; input(); restore_ = 0; keyInput_ = false; float top; if (Element* s = b == 0 && !fullscreenEl ? barAt(x, y, top) : nullptr) { barOn_ = s; barDrag_ = true; barOff_ = y - top; return true; }
  if (b == 0 && x > vw - 12 && layout->docH() > vh + 1 && !fullscreenEl && !hidesBar(doc) && (layout->steadyBars || (layout->bar > 0 && !layout->barEl))) { float th = std::max(30.f, vh * vh / layout->docH()), ty = (vh - th) * layout->scrollY / std::max(1.f, layout->maxScrollY()); barDrag_ = true; barOff_ = y >= ty && y < ty + th ? y - ty : th / 2; if (y < ty || y >= ty + th) mouseMove(x, y, 1, mods); return true; }
  mouseMove(x, y, 0, mods); if (!doc) return true; flush(); auto h = layout->hitTest(x, y); Element* e = elOf(h.node); if (!e) return true; bool texty = h.text || (h.box && h.box->inlineCtx); uint64_t g = gen; if (down_) down_->deref(); down_ = e; e->ref(); int bs = b == 0 ? 1 : b == 2 ? 2 : 4;
  if (e) styles->noteHas(e, true); for (Element* p = e; p; p = p->parentElement()) { p->active = true; bool d = styles->affectsDescendants(p, StyleEngine::Active); if (d || styles->affects(p, StyleEngine::Active)) doc->markStyle(p, d); }
  mouse(e, "pointerdown", x, y, b, bs, 0, mods); bool ok = g == gen && mouse(e, "mousedown", x, y, b, bs, clicks, mods); if (g != gen) return true; bool menu = b != 2 || mouse(e, "contextmenu", x, y, b, bs, 0, mods); if (g != gen) return true;
  if (ok && b == 0) {
    Element* f = e; while (f && !f->isFocusable()) f = f->parentElement(); setFocus(f, f && (f->isTextControl() || editableRoot(f)), false); if (g != gen) return true; flush();
    selecting_ = false; anchorN_ = nullptr; wordZ_ = 0; bool link = false; for (Element* p = e; p && !link; p = p->parentElement()) link = (p->tag == T::a && p->hasAttr(T::href)) || p->tag == T::button;
    if (f && f->isTextControl() && f->box) { auto ls = controlLines(f, f->box->w - f->box->edgeW()); float lh = lineHeightOf(*f->style, fontFor(*f->style)), ly = y - f->box->ay - f->box->innerY() + f->scrollY; size_t p = 0; if (!ls.empty()) { size_t i = std::clamp<int>(f->tag == T::textarea ? (int)(ly / lh) : 0, 0, (int)ls.size() - 1); p = ls[i].start + caretIndex(fontFor(*f->style), sv(f->value).substr(ls[i].start, ls[i].len), x - f->box->ax - f->box->innerX() + f->scrollX, f->style->letterSpacing); }
      const Str& v = f->value; int at = (int)std::min(p, v.size()); selecting_ = true; anchorN_ = f;
      if (mods & Shift) { anchorO_ = f->selBack ? f->selEnd : f->selStart; span(f, (int)anchorO_, at); }
      else { span(f, at, at); if (clicks == 2 && !ieq(f->attrOr(T::type), "password")) { auto q = wordAt(v, u8to16(v, at)); span(f, (int)u16to8(v, q.first), (int)u16to8(v, q.second)); wordZ_ = f->selEnd; } else if (clicks >= 2) { size_t a = 0, z = v.size(); if (f->tag == T::textarea) { a = at ? v.rfind('\n', at - 1) : Str::npos; a = a == Str::npos ? 0 : a + 1; z = std::min(v.find('\n', at), v.size()); } span(f, (int)a, (int)z); selecting_ = false; } anchorO_ = f->selStart; }
      markPaint(f); }
    else if (Node* n; (editableRoot(e) || (texty && e->style && e->style->userSelect && (!link || clicks > 1))) && caretFrom(x, y, n, anchorO_)) { anchorN_ = n; selecting_ = true; if (clicks >= 2 && n->isText()) { Node* last = n; uint32_t z; if (clicks == 2) { auto q = wordAt(((CharData*)n)->data, anchorO_); anchorO_ = q.first; wordZ_ = z = q.second; } else { selecting_ = false; Element* p = n->parentElement(); while (p && !(p->box && p->box->blockLevel())) p = p->parentElement(); Node* first = nullptr; if (p) for (Node* k = p; k; k = k->nextInTree(p)) if (k->isText() && k->box) { if (!first) first = k; last = k; } if (first) n = anchorN_ = first; anchorO_ = 0; auto& d = ((CharData*)last)->data; z = u8to16(d, (uint32_t)d.size()); } hook("select", {wrap(n), JSValueMakeNumber(js, anchorO_), wrap(last), JSValueMakeNumber(js, z)}); } else if (mods & Shift && selFocus_) { JSValueRef s = hook("selection", {}); if (s && JSValueIsObject(js, s)) { JSObjectRef o = (JSObjectRef)s; JSValueRef an = JSObjectGetPropertyAtIndex(js, o, 0, nullptr); hook("select", {an, JSObjectGetPropertyAtIndex(js, o, 1, nullptr), wrap(n), JSValueMakeNumber(js, anchorO_)}); } } else hook("select", {wrap(n), JSValueMakeNumber(js, anchorO_), wrap(n), JSValueMakeNumber(js, anchorO_)}); }
    else hook("select", {JSValueMakeNull(js)});
    restartCaret();
  }
  runInserted(); wake(); return menu;
}
void Page::mouseUp(float x, float y, int b, int clicks, int mods) {
  if (barDrag_) { barDrag_ = false; barOn_ = nullptr; return; } if (!doc) return; flush(); auto h = layout->hitTest(x, y); Element* e = elOf(h.node); Element* d = down_; down_ = nullptr; selecting_ = false; uint64_t g = gen; Element* t = capture ? capture : e; capture = nullptr; if (!e) e = t; if (!t) return; e->ref(); t->ref();
  if (d) styles->noteHas(d, true); for (Element* p = d; p; p = p->parentElement()) { p->active = false; bool k = styles->affectsDescendants(p, StyleEngine::Active); if (k || styles->affects(p, StyleEngine::Active)) doc->markStyle(p, k); }
  mouse(t, "pointerup", x, y, b, 0, 0, mods); if (g == gen) mouse(t, "mouseup", x, y, b, 0, clicks, mods);
  if (g == gen && d) { Element* c = e; while (c && !c->containsNode(d)) c = c->parentElement(); if (c && c->connected) { if (b == 0) { click(c, x, y, clicks, mods); if (clicks == 2 && g == gen) mouse(c, "dblclick", x, y, 0, 0, 2, mods); } else mouse(c, "auxclick", x, y, b, 0, 1, mods); } }
  if (g != gen) return; if (d) d->deref(); e->deref(); t->deref(); runInserted(); wake();
}
void Page::click(Element* e, float x, float y, int detail, int mods) {
  if (e->isDisabled()) return; uint64_t g = gen; e->ref(); Element* c = e;
  while (c && !(c->tag == T::input && (ieq(c->attrOr(T::type), "checkbox") || ieq(c->attrOr(T::type), "radio")))) c = c->parentElement();
  bool was = c && c->checked, radio = c && ieq(c->attrOr(T::type), "radio"); std::vector<Element*> group;
  if (c) { if (radio) { for (Node* n = doc; n; n = n->nextInTree(doc)) if (Element* k = n->asElement(); k && k != c && k->tag == T::input && k->checked && ieq(k->attrOr(T::type), "radio") && k->attrOr(T::name) == c->attrOr(T::name)) { k->checked = false; group.push_back(k); doc->markStyle(k); } c->checked = true; } else c->checked = !was; doc->markStyle(c, styles->affectsDescendants(c, StyleEngine::Structural)); styles->noteHas(c, true); markPaint(c); }
  bool ok = mouse(e, "click", x, y, 0, 0, detail, mods); if (g != gen) return;
  if (c) { if (!ok) { c->checked = was; for (auto* k : group) k->checked = true; doc->markStyle(c); styles->noteHas(c, true); } else if (c->checked != was) { dispatch(c, "input", true, false); if (g == gen) dispatch(c, "change", true, false); } if (g != gen) return; }
  else activate(e, !ok, mods);
  if (g == gen) { e->deref(); runInserted(); wake(); }
}
void Page::activate(Element* e, bool prevented, int mods) {
  if (prevented) return; bool ctl = false;  // clicked a field or button: its label has nothing to add
  for (Element* p = e; p; p = p->parentElement()) {
    if (p->tag == T::iframe && p->hasAttr(T::src)) { Str u = resolve(p->attrOr(T::src)); if (sv(u).starts_with("http://") || sv(u).starts_with("https://")) { client->openExternal(u); return; } }
    if (p->tag == T::a && p->hasAttr(T::href)) { Str u = resolve(p->attrOr(T::href)); if (sv(u).starts_with("javascript:")) return; if (p->hasAttr(intern("download"))) { Str name(p->attrOr(intern("download"))), mime; NSData* d = nil; if (sv(u).starts_with("data:")) parseDataUrl(u, mime, d); else if (auto q = blob(u)) d = q->first; if (d) { if (gesture()) client->saveFile(d, name); return; } } navigate(u, false); return; }
    bool btn = p->tag == T::button, in = p->tag == T::input; sv ty = p->attrOr(T::type, btn ? "submit" : "");
    if ((btn || in) && (ieq(ty, "submit") || ieq(ty, "image"))) { Element* f = p; Str form(p->attrOr(intern("form"))); if (!form.empty()) { auto it = doc->ids.find(intern(form)); f = it == doc->ids.end() ? nullptr : it->second[0]; } else while (f && f->tag != T::form) f = f->parentElement(); if (f) hook("submit", {wrap(f), wrap(p)}); return; }
    if (in && ieq(ty, "file")) { if (!gesture()) return; p->ref(); uint64_t g = gen; client->pickFiles(p->hasAttr(T::multiple), Str(p->attrOr(intern("accept"))), [=, this](std::vector<Str> l) { if (g == gen && !l.empty()) { hook("files", {wrap(p), fileArray(l)}); } if (g == gen) p->deref(); }); return; }
    if (p->tag == T::select) { flush(); std::vector<Str> items; std::vector<Element*> os; int cur = 0; for (Node* n = p; n; n = n->nextInTree(p)) if (Element* o = n->asElement(); o && o->tag == T::option) { if (o->checked || (!os.size() && 0)) cur = (int)os.size(); else if (o->hasAttr(T::selected) && !p->valueDirty) cur = (int)os.size(); os.push_back(o); items.push_back(Str(trim(o->textContent()))); } p->ref(); for (auto* o : os) o->ref(); uint64_t g = gen; client->popupMenu(items, cur, p->box ? p->box->rect() : Rect{}, [=, this](int i) { if (g != gen) return; if (i >= 0 && i < (int)os.size() && p->connected && p->containsNode(os[i])) { for (auto* o : os) o->checked = false; os[i]->checked = true; p->valueDirty = true; doc->needsLayout = true; markPaint(p); dispatch(p, "input", true, false); if (g == gen) dispatch(p, "change", true, false); if (g != gen) return; } for (auto* o : os) o->deref(); p->deref(); }); return; }
    if (p->tag == T::summary && p->parentElement() && p->parentElement()->tag == T::details) { Element* d = p->parentElement(); Atom o = intern("open"); if (d->hasAttr(o)) d->removeAttr(o); else d->setAttr(o, ""); return; }
    if (in || btn || p->tag == T::textarea) ctl = true; if (p->tag == T::label) { if (!ctl) hook("label", {wrap(p)}); return; }
  }
}

// ---------------------------------------------------------------- focus and keyboard
void Page::setFocus(Element* e, bool vis, bool scroll) {
  if (e && (!e->connected || !e->isFocusable())) return; Element* old = doc->focused; if (old == e) return; uint64_t g = gen; if (old) old->ref(); if (e) e->ref();
  auto mark = [&](Element* t) { if (t) styles->noteHas(t, true); for (Element* p = t; p; p = p->parentElement()) { bool d = styles->affectsDescendants(p, StyleEngine::Focus); if (d || styles->affects(p, StyleEngine::Focus)) doc->markStyle(p, d); } if (t) markPaint(t); };
  doc->focused = e; doc->focusVisible = vis || !userActivated || keyInput_; undo_.clear(); redo_.clear(); mark(old); mark(e);
  auto fire = [&](Element* t, const char* ty, Element* r, bool b) { if (g == gen && t) hook("focus", {wrap(t), jsStr(js, ty), r ? wrap(r) : JSValueMakeNull(js), JSValueMakeBoolean(js, b)}); };
  if (old && old->isTextControl() && old->value != valueAtFocus_ && old->valueDirty) dispatch(old, "change", true, false);
  fire(old, "blur", e, false); fire(old, "focusout", e, true); if (g == gen && doc->focused == e) { if (e && e->isTextControl()) valueAtFocus_ = e->value; fire(e, "focus", old, false); fire(e, "focusin", old, true); }
  if (g != gen) return; if (e && scroll) scrollIntoView(e, "nearest", false);
  if (e && editableRoot(e) == e && (!selFocus_ || !e->containsNode(selFocus_))) hook("select", {wrap(e), JSValueMakeNumber(js, 0), wrap(e), JSValueMakeNumber(js, 0)});
  if (old) old->deref(); if (e) e->deref(); composing_ = false; compText_.clear(); restartCaret(); client->editingChanged(); wake();
}
void Page::focusStep(bool back) {
  flush(); std::vector<Element*> l; for (Node* n = doc; n; n = n->nextInTree(doc)) if (Element* e = n->asElement(); e && e->isFocusable() && e->box && e->attrOr(T::tabindex, "0")[0] != '-' && e->style->visible) l.push_back(e); if (l.empty()) return;
  auto it = std::find(l.begin(), l.end(), doc->focused); size_t i = it == l.end() ? (back ? l.size() - 1 : 0) : ((it - l.begin()) + (back ? l.size() - 1 : 1)) % l.size(); setFocus(l[i], true, true); if (l[i]->isTextControl()) { l[i]->selStart = 0; l[i]->selEnd = (int)l[i]->value.size(); }
}
void Page::restartCaret() { caretOn_ = true; caretT_ = clockMs(); if (blinkQ_) return; blinkQ_ = true; auto a = alive_; later(dispatch_time(DISPATCH_TIME_NOW, 530 * NSEC_PER_MSEC), ^{ if (!*a) return; blinkQ_ = false; if (!doc || !isEditing() || !client->focused()) { caretOn_ = true; return; } bool on = clockMs() - caretT_ < 500 || !caretOn_; if (on != caretOn_) { caretOn_ = on; Rect r = this->caretRect(); hurt({r.x - 2, r.y - 2, 5, r.h + 4}, caretBox()); wake(); } double keep = caretT_; restartCaret(); caretT_ = keep; caretOn_ = on; }); }
Element* Page::editableRoot(Node* n) {
  Element* r = nullptr;
  for (Element* e = elOf(n); e; e = e->parentElement()) if (auto* a = e->attr(T::contenteditable)) {
    if (ieq(*a, "false")) return r;
    if (a->empty() || ieq(*a, "true") || ieq(*a, "plaintext-only")) r = e;
  }
  return r;
}
bool Page::isEditing() { return doc && doc->focused && (doc->focused->isTextControl() || editableRoot(doc->focused)); }
bool Page::canEdit() {
  if (!isEditing()) return false;
  auto* e = doc->focused;
  return !e->isDisabled() && !(e->isTextControl() && e->hasAttr(T::readonly));
}
const Box* Page::caretBox() const { Element* e = !doc ? nullptr : doc->focused && doc->focused->isTextControl() ? doc->focused : elOf(sel_.caretNode); return e ? e->box : nullptr; }
Rect Page::caretRect() { flush(); Rect r; if (!doc || !doc->focused) return r; if (doc->focused->isTextControl()) return Painter::controlCaret(doc->focused); if (sel_.caretNode) Painter::caretRect(sel_.caretNode, sel_.caretOff, r); return r; }
void Page::setSelection(PaintSelection s, Node* f, uint32_t off) {
  // A later user or script selection must survive dismissal of the Find field.
  findAt_ = -1;
  auto mark = [&] { for (auto& [n, r] : sel_.text) if (n->box) { Rect k = Layout::boundingRect(n); k.w += n->box->s->fontSize; hurt(k, n->box); } }; mark(); if (sel_.caretNode) hurt(this->caretRect(), caretBox()); sel_ = std::move(s); selFocus_ = f; selOff_ = off; mark(); restartCaret(); if (sel_.caretNode) { doc->needsStyle |= false; if (Element* c = elOf(sel_.caretNode)) dirty_[c] = false; } client->editingChanged(); wake(); }
bool Page::caretFrom(float x, float y, Node*& n, uint32_t& off) {
  flush(); auto h = layout->hitTest(x, y); if (!h.node) return false;
  if (!h.text) {  // nearest text fragment inside the hit element
    float best = 1e9; const Frag* bf = nullptr; const Box* bb = nullptr; for (const Box& b : layout->boxes()) for (auto& f : b.frags) if (f.k == Frag::Text && f.box->node && f.box->node->isText() && f.box->s->userSelect && h.node->containsNode(f.box->node)) { float fy = b.ay + f.y, fx = b.ax + f.x; float dy = y < fy ? fy - y : y > fy + f.h ? y - fy - f.h : 0, dx = x < fx ? fx - x : x > fx + f.w ? x - fx - f.w : 0, d = dy * 1000 + dx; if (d < best) { best = d; bf = &f; bb = &b; } }
    if (!bf) { n = h.node; off = 0; return true; } Str& d = ((CharData*)bf->box->node)->data; size_t o = bf->start + caretIndex(fontFor(*bf->box->s), sv(d).substr(std::min<size_t>(bf->start, d.size()), bf->len), x - bb->ax - bf->x, bf->box->s->letterSpacing); n = bf->box->node; off = u8to16(d, (uint32_t)o); return true;
  }
  n = h.text; off = u8to16(((CharData*)n)->data, h.offset); return true;
}
static Node* textStep(Node* n, Node* root, bool fwd) { std::vector<Node*> l; for (Node* k = root; k; k = k->nextInTree(root)) if (k->isText() && k->box) l.push_back(k); if (l.empty()) return nullptr; auto it = std::find(l.begin(), l.end(), n); if (it == l.end()) return fwd ? l.front() : l.back(); if (fwd) return ++it == l.end() ? nullptr : *it; return it == l.begin() ? nullptr : *--it; }
std::pair<Node*, uint32_t> Page::moveCaret(Node* n, uint32_t off, const Str& dir, const Str& gran) {
  flush(); if (!n) return {nullptr, 0}; bool fwd = dir == "forward" || dir == "right" || dir == "down"; Node* root = editableRoot(n); if (!root) root = doc->body(); 
  if (gran == "documentboundary") { Node* t = nullptr; for (Node* k = root; k; k = k->nextInTree(root)) if (k->isText()) { t = k; if (!fwd) break; } return t ? std::pair{t, fwd ? u8to16(((CharData*)t)->data, (uint32_t)((CharData*)t)->data.size()) : 0u} : std::pair{(Node*)root, 0u}; }
  if (gran == "line" || gran == "lineboundary") { Rect c; uint32_t o8 = n->isText() ? u16to8(((CharData*)n)->data, off) : off; if (!Painter::caretRect(n, o8, c)) return {n, off}; Rect rr = root->box ? root->box->rect() : Rect{0, 0, vw, vh}; float y = gran == "line" ? (fwd ? c.y + c.h * 1.6f : c.y - c.h * .6f) : c.y + c.h / 2, x = gran == "line" ? (goalX_ >= 0 ? goalX_ : c.x) : fwd ? rr.x + rr.w - 2 : rr.x + 1; if (gran == "line") goalX_ = x; if (y < rr.y || y > rr.y + rr.h) return moveCaret(n, off, dir, "documentboundary"); Node* m; uint32_t o; if (caretFrom(x, y, m, o) && root->containsNode(m)) return {m, o}; return {n, off}; }
  if (!n->isText()) { Node* k = n->first; for (uint32_t i = 0; k && i < off; i++) k = k->next; Node* t = nullptr; if (k) for (Node* q = k; q; q = q->nextInTree(k)) if (q->isText()) { t = q; break; } if (!t) return {n, off}; n = t; off = 0; }
  Str& d = ((CharData*)n)->data; NSString* s = ns(d); bool word = gran == "word";
  if (fwd ? off >= s.length : off == 0) {
    Node* t = textStep(n, root, fwd); if (!t) return {n, off};
    NSString* v = ns(((CharData*)t)->data); uint32_t L = (uint32_t)v.length;
    bool same = elOf(t)->box && n->box && t->box && t->box->parent == n->box->parent;
    uint32_t o = fwd ? (same && L ? (uint32_t)NSMaxRange([v rangeOfComposedCharacterSequenceAtIndex:0]) : 0)
                     : (same && L ? (uint32_t)[v rangeOfComposedCharacterSequenceAtIndex:L - 1].location : L);
    return {t, o};
  }
  if (!word) { NSRange r = [s rangeOfComposedCharacterSequenceAtIndex:fwd ? off : off - 1]; return {n, (uint32_t)(fwd ? NSMaxRange(r) : r.location)}; }
  NSCharacterSet* A = NSCharacterSet.alphanumericCharacterSet; uint32_t i = off; if (fwd) { while (i < s.length && ![A characterIsMember:[s characterAtIndex:i]]) i++; while (i < s.length && [A characterIsMember:[s characterAtIndex:i]]) i++; } else { while (i > 0 && ![A characterIsMember:[s characterAtIndex:i - 1]]) i--; while (i > 0 && [A characterIsMember:[s characterAtIndex:i - 1]]) i--; } return {n, i};
}
bool Page::key(bool down, const Str& key, const Str& code, int kc, int mods, bool rep) {
  if (!doc) return false; if (down) input(); restore_ = 0; Element* t = doc->focused ? doc->focused : doc->body(); if (!t) return false; uint64_t g = gen; auto N = [&](double v) { return JSValueMakeNumber(js, v); };
  auto send = [&](const char* ty, int k) { return hookBool("key", {wrap(t), jsStr(js, ty), jsStr(js, key), jsStr(js, code), N(k), JSValueMakeBoolean(js, rep), N(mods), JSValueMakeBoolean(js, composing_)}); };
  if (down && key.size() && key != "Shift" && key != "Meta" && key != "Control" && key != "Alt" && !(mods & Meta)) keyInput_ = true;
  if (!down) { send("keyup", kc); if (g == gen) runInserted(); return true; }
  bool ok = send("keydown", composing_ ? 229 : kc); if (g != gen) return true; runInserted(); wake(); if (!ok) return true; if (composing_) return false; if (key == "Escape" && fullscreenEl) { setFullscreen(nullptr); return true; }
  t = doc->focused ? doc->focused : doc->body(); bool printable = [ns(key) length] == 1 && !(mods & (Meta | Ctrl)); if ((printable || key == "Enter") && !(mods & Meta)) { if (!send("keypress", key == "Enter" ? 13 : (int)[ns(key) characterAtIndex:0])) return true; if (g != gen) return true; }
  bool ed = isEditing(); if (key == "Tab" && !(mods & (Meta | Ctrl | Alt))) { focusStep(mods & Shift); return true; }
  if (ed) { if (key == "Enter" && t->tag == T::input) { Element* f = t; while (f && f->tag != T::form) f = f->parentElement(); if (t->value != valueAtFocus_) { valueAtFocus_ = t->value; dispatch(t, "change", true, false); } if (g == gen && f) { Element* sb = nullptr; for (Node* n = f; n; n = n->nextInTree(f)) if (Element* e = n->asElement(); e && ((e->tag == T::button && ieq(e->attrOr(T::type, "submit"), "submit")) || (e->tag == T::input && ieq(e->attrOr(T::type), "submit")))) { sb = e; break; } if (sb) click(sb); else hook("submit", {wrap(f), JSValueMakeNull(js)}); } return true; } return false; }
  if ((key == "Enter" || key == " ") && doc->focused) { sv role = doc->focused->attrOr(T::role); if (doc->focused->tag == T::button || doc->focused->tag == T::select || (doc->focused->tag == T::a && key == "Enter") || (doc->focused->tag == T::input) || doc->focused->tag == T::summary) { click(doc->focused); return true; } if (!role.empty() && key == "Enter") return true; }
  bool up = key == "ArrowUp", arrow = up || key == "ArrowDown", ends = arrow && mods & Meta; if (mods & (Meta | Ctrl) && !ends) return false; float page = vh * .85f; Element* s = nullptr; float dy = ends ? (up ? -1e7 : 1e7) : arrow && mods & Alt ? (up ? -page : page) : arrow ? (up ? -60 : 60) : key == "PageDown" || (key == " " && !(mods & Shift)) ? page : key == "PageUp" || key == " " ? -page : key == "End" ? 1e7 : key == "Home" ? -1e7 : 0; if (!dy) return false;
  const bool in = scrollerAt(hover_ ? hover_ : t, 0, dy, s); if (in && s->box && s->box->scroller() && !s->box->s->snapAxis) { tryList(s); flush(); }
  if (const int goes = in ? (layout->list.box && layout->list.want == s ? 2 : 0) : fullscreenEl ? 0 : 1; goes && std::fabs(dy) < 2.5f * vh && !styles->still && smooth_.empty() && client->coast(goes, dy)) return true;
  if (in) scrollTo(s, s->scrollX, aim(s) + dy, true); else if (!fullscreenEl) scrollWindow(kNaN, aim(nullptr) + dy, true); return true;
}
float Page::aim(Element* e) { for (auto& s : smooth_) if (s.e == e) return s.y1; return e ? e->scrollY : layout->scrollY; }  // where a scroll already under way will end
bool Page::setFullscreen(Element* e) {
  if (e == fullscreenEl) return true; if (e && (!e->connected || !gesture())) return false; Element* t = e ? e : fullscreenEl; if (Element* o = fullscreenEl) doc->markStyle(o, true);
  fullscreenEl = doc->fullscreen = e; if (e) doc->markStyle(e, true); doc->needsLayout = full_ = true; client->fullscreen(e != nullptr); uint64_t g = gen; t->ref(); dispatch(t, "fullscreenchange", true, false); if (g == gen) { runInserted(); wake(); } t->deref(); return true;
}

// ---------------------------------------------------------------- editing
bool Page::editValue(Element* e, int a, int b, const Str& s, const char* type, const EditState* restore) {
  if (e->hasAttr(T::readonly) || e->isDisabled()) return false; uint64_t g = gen; auto nul = JSValueMakeNull(js); JSValueRef data = s.empty() || Str(type).starts_with("history") ? nul : jsStr(js, s); bool ok = hookBool("input", {wrap(e), jsStr(js, "beforeinput"), jsStr(js, type), data, nul}); if (!ok || g != gen || doc->focused != e) return false;
  int L = (int)e->value.size(); a = std::clamp(a, 0, L); b = std::clamp(b, a, L); Str t = s;
  if (e->tag == T::input) std::erase_if(t, [](char c) { return c == '\n' || c == '\r'; });
  else { size_t p = 0; while ((p = t.find("\r\n", p)) != Str::npos) t.replace(p++, 2, "\n"); std::replace(t.begin(), t.end(), '\r', '\n'); }
  if (!restore) if (auto* m = e->attr(T::maxlength)) {
    int mx = (int)toFloat(*m, 1e9), have = (int)u8to16(e->value, L) - (int)(u8to16(e->value, b) - u8to16(e->value, a)); NSString* n = ns(t);
    if (mx >= 0 && have + (int)n.length > mx) { NSUInteger end = std::min<NSUInteger>(n.length, std::max(0, mx - have)); if (end && end < n.length) { NSRange r = [n rangeOfComposedCharacterSequenceAtIndex:end]; if (r.location < end) end = r.location; } t = str([n substringToIndex:end]); }
  }
  EditState previous{e->value, e->selStart, e->selEnd, e->selBack};
  if (!restore) {
    if (!(Str(type) == "insertCompositionText" && composing_ && !compText_.empty())) {
      undo_.push_back(std::move(previous)); if (undo_.size() > 200) undo_.erase(undo_.begin()); redo_.clear();
    }
  }
  else {
    auto& from = Str(type) == "historyUndo" ? undo_ : redo_; auto& to = Str(type) == "historyUndo" ? redo_ : undo_;
    if (from.empty()) return false; from.pop_back(); to.push_back(std::move(previous)); if (to.size() > 200) to.erase(to.begin());
  }
  e->value.replace(a, b - a, t); e->selStart = e->selEnd = a + (int)t.size(); e->selBack = false;
  if (restore) { e->selStart = std::clamp(restore->start, 0, (int)e->value.size()); e->selEnd = std::clamp(restore->end, e->selStart, (int)e->value.size()); e->selBack = restore->back; }
  e->valueDirty = true; doc->markStyle(e); doc->needsLayout |= e->tag == T::textarea; markPaint(e); restartCaret();
  reveal(e);
  hook("input", {wrap(e), jsStr(js, "input"), jsStr(js, type), data, nul}); if (g == gen) { runInserted(); wake(); } return true;
}
void Page::insertText(const Str& s, const char* type) {
  if (!isEditing() || (s.empty() && Str(type) == "insertText")) return; Element* e = doc->focused; goalX_ = -1; if (e->isTextControl()) { editValue(e, e->selStart, e->selEnd, s, type); return; }
  uint64_t g = gen; auto nul = JSValueMakeNull(js); bool ok = hookBool("input", {wrap(e), jsStr(js, "beforeinput"), jsStr(js, type), jsStr(js, s), nul}); if (!ok || g != gen) { runInserted(); wake(); return; }
  hook("insertText", {jsStr(js, s)}); if (g == gen) hook("input", {wrap(e), jsStr(js, "input"), jsStr(js, type), jsStr(js, s), nul}); if (g == gen) { runInserted(); wake(); }
}
void Page::setComposition(const Str& s) {
  if (!isEditing()) return; Element* e = doc->focused; uint64_t g = gen; e->ref();
  if (!composing_) {
    if (s.empty()) { e->deref(); return; } composing_ = true; compText_.clear(); compStart_ = e->selStart;
    hook("composition", {wrap(e), jsStr(js, "compositionstart"), jsStr(js, "")});
  }
  if (g != gen || doc->focused != e) { e->deref(); return; }
  if (e->isTextControl()) {
    if (!editValue(e, compStart_, e->selEnd, s, "insertCompositionText")) { e->deref(); return; }
  } else { if (!compText_.empty()) { NSUInteger n = ns(compText_).length; Node* f = selFocus_; uint32_t o = selOff_; if (f && f->isText()) { o = u8to16(((CharData*)f)->data, o); if (o >= n) hook("select", {wrap(f), JSValueMakeNumber(js, o - n), wrap(f), JSValueMakeNumber(js, o)}); } } if (g == gen && doc->focused == e) insertText(s, "insertCompositionText"); }
  if (g != gen || doc->focused != e) { e->deref(); return; }
  compText_ = s; if (js) hook("composition", {wrap(e), jsStr(js, "compositionupdate"), jsStr(js, s)}); if (s.empty()) { composing_ = false; hook("composition", {wrap(e), jsStr(js, "compositionend"), jsStr(js, "")}); }
  e->deref();
}
void Page::commitComposition(const Str& s) {
  if (!composing_) { insertText(s); return; }
  if (Element* e = doc ? doc->focused : nullptr; e && e->isTextControl() && s == compText_) {
    composing_ = false; compText_.clear(); hook("composition", {wrap(e), jsStr(js, "compositionend"), jsStr(js, s)}); return;
  }
  if (Element* e = doc ? doc->focused : nullptr; e && !e->isTextControl() && isEditing() && !s.empty()) {
    // WebKit's order, which Facebook's editor relies on for this engine family: drop the marked text, insert the result, end, then keydown 229.
    uint64_t g = gen; e->ref(); auto nul = JSValueMakeNull(js); NSUInteger n = ns(compText_).length; Node* f = selFocus_;
    if (n && f && f->isText()) if (uint32_t o = u8to16(((CharData*)f)->data, selOff_); o >= n) {
      hook("select", {wrap(f), JSValueMakeNumber(js, o - n), wrap(f), JSValueMakeNumber(js, o)});
      hook("input", {wrap(e), jsStr(js, "beforeinput"), jsStr(js, "deleteCompositionText"), nul, nul}); if (g == gen) hook("insertText", {jsStr(js, "")}); if (g == gen) hook("input", {wrap(e), jsStr(js, "input"), jsStr(js, "deleteCompositionText"), nul, nul}); if (g == gen) runInserted();
    }
    if (g == gen) insertText(s, "insertFromComposition");
    if (g == gen) { composing_ = false; compText_.clear(); hook("composition", {wrap(e), jsStr(js, "compositionend"), jsStr(js, s)}); }
    if (g == gen) hook("key", {wrap(e), jsStr(js, "keydown"), jsStr(js, "Enter"), jsStr(js, "Enter"), JSValueMakeNumber(js, 229), JSValueMakeBoolean(js, false), JSValueMakeNumber(js, 0), JSValueMakeBoolean(js, false)});
    e->deref(); if (g == gen) { runInserted(); wake(); } return;
  }
  setComposition(s); if (composing_) { composing_ = false; compText_.clear(); if (doc && doc->focused) hook("composition", {wrap(doc->focused), jsStr(js, "compositionend"), jsStr(js, s)}); } }
bool Page::command(const Str& c) {
  if (c == "selectAll") { selectAll(); return true; }
  if (!isEditing()) return false; Element* e = doc->focused; bool del = c.starts_with("delete"), sel = c.ends_with("AndModifySelection"); Str m = sel ? c.substr(0, c.size() - 18) : c; auto has = [&](const char* k) { return m.find(k) != Str::npos; };
  bool back = has("Backward") || has("Left") || has("Up") || has("Beginning"); Str gran = has("Word") ? "word" : has("ToBeginningOfDocument") || has("ToEndOfDocument") ? "documentboundary" : has("Line") || has("Paragraph") ? "lineboundary" : has("Up") || has("Down") ? "line" : "character"; if (gran != "line") goalX_ = -1;
  if (c == "insertNewline" || c == "insertLineBreak" || c == "insertNewlineIgnoringFieldEditor") {
    if (e->tag == T::textarea) { editValue(e, e->selStart, e->selEnd, "\n", "insertLineBreak"); return true; } if (e->isTextControl()) return true; bool br = c != "insertNewline"; uint64_t g = gen; auto nul = JSValueMakeNull(js); const char* t = br ? "insertLineBreak" : "insertParagraph";
    if (hookBool("input", {wrap(e), jsStr(js, "beforeinput"), jsStr(js, t), nul, nul}) && g == gen) { hook("insertText", {jsStr(js, "\n")}); hook("input", {wrap(e), jsStr(js, "input"), jsStr(js, t), nul, nul}); } if (g == gen) { runInserted(); wake(); } return true; }
  if (e->isTextControl()) {
    NSString* v = ns(e->value); auto to16 = [&](int o) { return (NSUInteger)u8to16(e->value, o); }; auto to8 = [&](NSUInteger o) { return (int)u16to8(e->value, (uint32_t)o); };
    auto step = [&](int from) -> int { NSUInteger i = to16(from); if (gran == "character") { if (back) return i ? to8([v rangeOfComposedCharacterSequenceAtIndex:i - 1].location) : 0; return i < v.length ? to8(NSMaxRange([v rangeOfComposedCharacterSequenceAtIndex:i])) : from; } if (gran == "word") { NSCharacterSet* A = NSCharacterSet.alphanumericCharacterSet; auto al = [&](NSUInteger k) { return [A characterIsMember:[v characterAtIndex:k]]; }; if (back) { while (i && !al(i - 1)) i--; while (i && al(i - 1)) i--; } else { while (i < v.length && !al(i)) i++; while (i < v.length && al(i)) i++; } return to8(i); }
      if (e->tag == T::input || gran == "documentboundary") return back ? 0 : (int)e->value.size(); if (gran == "lineboundary") { size_t p = back ? e->value.rfind('\n', from ? from - 1 : 0) : e->value.find('\n', from); return back ? (p == Str::npos || (int)p >= from ? 0 : (int)p + 1) : p == Str::npos ? (int)e->value.size() : (int)p; }
      auto ls = controlLines(e, e->box ? e->box->w - e->box->edgeW() : 300); size_t k = 0; for (size_t i = 0; i < ls.size(); i++) if ((int)ls[i].start <= from) k = i; if (ls.empty() || (back && !k)) return 0; if (!back && k + 1 >= ls.size()) return (int)e->value.size(); const Font* f = fontFor(*e->style); float x = caretX(f, sv(e->value).substr(ls[k].start, ls[k].len), from - ls[k].start, e->style->letterSpacing); if (goalX_ >= 0) x = goalX_; else goalX_ = x; k += back ? -1 : 1; return (int)(ls[k].start + caretIndex(f, sv(e->value).substr(ls[k].start, ls[k].len), x, e->style->letterSpacing)); };
    if (del) { int a = e->selStart, b = e->selEnd; if (a == b) { if (back) a = step(a); else b = step(b); } if (a != b) editValue(e, a, b, "", back ? (gran == "word" ? "deleteWordBackward" : gran == "character" ? "deleteContentBackward" : "deleteSoftLineBackward") : (gran == "word" ? "deleteWordForward" : gran == "lineboundary" ? "deleteSoftLineForward" : "deleteContentForward")); return true; }
    if (c == "undo" || c == "redo") {
      const auto& stack = c == "undo" ? undo_ : redo_;
      if (!stack.empty()) { EditState p = stack.back(); editValue(e, 0, (int)e->value.size(), p.value, c == "undo" ? "historyUndo" : "historyRedo", &p); }
      return true;
    }
    if (!m.starts_with("move")) return false; if (sel) { int from = e->selBack ? e->selEnd : e->selStart; span(e, from, step(e->selBack ? e->selStart : e->selEnd)); } else { if (e->selStart != e->selEnd && gran == "character") e->selStart = e->selEnd = back ? e->selStart : e->selEnd; else e->selStart = e->selEnd = step(back ? e->selStart : e->selEnd); e->selBack = false; }
    reveal(e); markPaint(e); restartCaret(); return true;
  }
  JSValueRef sr = hook("selection", {}); if (!sr || !JSValueIsObject(js, sr)) return false; JSObjectRef so = (JSObjectRef)sr; JSValueRef R[7]; for (unsigned i = 0; i < 7; i++) R[i] = JSObjectGetPropertyAtIndex(js, so, i, nullptr); bool collapsed = JSValueIsStrictEqual(js, R[0], R[2]) && JSValueIsStrictEqual(js, R[1], R[3]);
  Node* fn = selFocus_; uint32_t fo = fn ? (fn->isText() ? u8to16(((CharData*)fn)->data, selOff_) : selOff_) : 0; if (!fn) return false;
  if (c == "undo" || c == "redo") { uint64_t g = gen; hookBool("input", {wrap(e), jsStr(js, "beforeinput"), jsStr(js, c == "undo" ? "historyUndo" : "historyRedo"), JSValueMakeNull(js), JSValueMakeNull(js)}); if (g == gen) runInserted(); return true; }
  if (del) {
    JSValueRef range; if (collapsed) { auto [n2, o2] = moveCaret(fn, fo, back ? "backward" : "forward", gran); JSValueRef a[2] = {wrap(fn), JSValueMakeNumber(js, fo)}, b[2] = {n2 ? wrap(n2) : wrap(fn), JSValueMakeNumber(js, o2)}; JSValueRef r[4]; if (back) { r[0] = b[0]; r[1] = b[1]; r[2] = a[0]; r[3] = a[1]; } else { r[0] = a[0]; r[1] = a[1]; r[2] = b[0]; r[3] = b[1]; } range = JSObjectMakeArray(js, 4, r, nullptr); } else range = JSObjectMakeArray(js, 4, R, nullptr); JSValueProtect(js, range);
    const char* t = back ? (gran == "word" ? "deleteWordBackward" : gran == "character" ? "deleteContentBackward" : "deleteSoftLineBackward") : gran == "word" ? "deleteWordForward" : "deleteContentForward"; uint64_t g = gen; auto nul = JSValueMakeNull(js); bool ok = hookBool("input", {wrap(e), jsStr(js, "beforeinput"), jsStr(js, t), nul, range}); if (g != gen) return true;
    if (ok) { hook("deleteRange", {range}); hook("input", {wrap(e), jsStr(js, "input"), jsStr(js, t), nul, range}); } if (g == gen) { JSValueUnprotect(js, range); runInserted(); wake(); } return true;
  }
  if (!m.starts_with("move")) return false; if (!sel && !collapsed && gran == "character") { int k = back ? 0 : 2; hook("select", {R[k], R[k + 1], R[k], R[k + 1]}); return true; }
  float keep = goalX_; auto [n2, o2] = moveCaret(fn, fo, back ? "backward" : "forward", gran); if (gran != "line") goalX_ = -1; else if (keep >= 0) goalX_ = keep; if (n2) { JSValueRef a = wrap(n2), o = JSValueMakeNumber(js, o2); if (sel) { bool fEnd = JSValueIsStrictEqual(js, R[4], R[2]) && JSValueIsStrictEqual(js, R[5], R[3]); hook("select", {fEnd ? R[0] : R[2], fEnd ? R[1] : R[3], a, o}); } else hook("select", {a, o, a, o}); } return true;
}
Str Page::copy(bool cut) {
  if (!doc) return ""; Element* t = doc->focused ? doc->focused : doc->body(); if (!t) return ""; Str text; Element* f = doc->focused; bool ctl = f && f->isTextControl(); if (ctl) { if (ieq(f->attrOr(T::type), "password")) return ""; text = f->value.substr(f->selStart, f->selEnd - f->selStart); } else { JSValueRef s = hook("selection", {}); if (s && JSValueIsObject(js, s)) text = toStr(js, JSObjectGetPropertyAtIndex(js, (JSObjectRef)s, 6, nullptr)); }
  JSValueRef r = hook("clipboard", {wrap(t), jsStr(js, cut ? "cut" : "copy"), jsStr(js, text), JSValueMakeNull(js)}); if (r && JSValueIsString(js, r)) return toStr(js, r); if (r && JSValueIsBoolean(js, r) && JSValueToBoolean(js, r)) return ""; if (cut && isEditing() && !text.empty()) command("deleteBackward"); return text;
}
void Page::paste(const Str& text, const Str& html) { if (!doc) return; Element* t = doc->focused ? doc->focused : doc->body(); uint64_t g = gen; if (hookBool("clipboard", {wrap(t), jsStr(js, "paste"), jsStr(js, text), html.empty() ? JSValueMakeNull(js) : jsStr(js, html)}) || g != gen) { if (g == gen) { runInserted(); wake(); } return; } insertText(text, "insertFromPaste"); }
bool Page::canCopy() { if (!doc) return false; if (Element* f = doc->focused; f && f->isTextControl()) return f->selStart != f->selEnd && !(f->tag == T::input && ieq(f->attrOr(T::type), "password")); return !sel_.text.empty(); }
void Page::selectAll() { if (!doc) return; if (Element* f = doc->focused; f && f->isTextControl()) { f->selStart = 0; f->selEnd = (int)f->value.size(); f->selBack = false; reveal(f); markPaint(f); restartCaret(); return; } Node* r = isEditing() ? (Node*)editableRoot(doc->focused) : doc->body(); auto a = moveCaret(r, 0, "backward", "documentboundary"), b = moveCaret(r, 0, "forward", "documentboundary"); if (a.first && b.first) hook("select", {wrap(a.first), JSValueMakeNumber(js, a.second), wrap(b.first), JSValueMakeNumber(js, b.second)}); }
JSValueRef Page::fileArray(const std::vector<Str>& l) { Vals v(js); for (auto& f : l) { NSData* d = [NSData dataWithContentsOfFile:ns(f)]; void* mem = malloc(d.length ?: 1); memcpy(mem, d.bytes, d.length); NSString* x = ns(f).pathExtension.lowercaseString; NSDictionary* M = @{@"jpg": @"image/jpeg", @"jpeg": @"image/jpeg", @"png": @"image/png", @"gif": @"image/gif", @"heic": @"image/heic", @"webp": @"image/webp", @"mp4": @"video/mp4", @"mov": @"video/quicktime", @"pdf": @"application/pdf", @"m4a": @"audio/mp4", @"mp3": @"audio/mpeg"}; JSValueRef it[3] = {jsStr(js, str(ns(f).lastPathComponent)), jsStr(js, str(M[x] ?: @"application/octet-stream")), JSObjectMakeArrayBufferWithBytesNoCopy(js, mem, d.length, [](void* b, void*) { free(b); }, nullptr, nullptr)}; v.push_back(JSObjectMakeArray(js, 3, it, nullptr)); } return JSObjectMakeArray(js, v.size(), v.data(), nullptr); }
void Page::pasteFiles(const std::vector<Str>& l) { if (!doc || l.empty()) return; Element* t = doc->focused ? doc->focused : doc->body(); if (!t) return; uint64_t g = gen; hook("transfer", {wrap(t), jsStr(js, "paste"), fileArray(l), JSValueMakeNumber(js, 0), JSValueMakeNumber(js, 0)}); if (g == gen) { runInserted(); wake(); } }
void Page::dropFiles(float x, float y, const std::vector<Str>& l) { if (!doc || l.empty()) return; flush(); auto h = layout->hitTest(x, y); Element* t = h.node ? (h.node->isElement() ? (Element*)h.node : h.node->parentElement()) : nullptr; if (!t) return; input(); uint64_t g = gen; hook("transfer", {wrap(t), jsStr(js, "drop"), fileArray(l), JSValueMakeNumber(js, x), JSValueMakeNumber(js, y)}); if (g == gen) { runInserted(); wake(); } }
// Explicit sign-out is a single operation under the page lock. Tear down
// script execution before clearing data so a pagehide handler cannot rewrite it.
bool Page::resetSession() {
  ++nav_; net->cancel(docReq_); docReq_ = 0; held_nav_ = nullptr;
  teardown(); net->clearSession();
  saveQ_ = false; parked_.clear(); local_ = {}; session_ = {}; storeOrigin_.clear();
  history_.clear(); hist_ = -1; want_.clear(); url_.clear();
  bool ok = platformClear(dir_);
  loadHtml("", "about:blank");
  history_.clear(); hist_ = -1; client->urlChanged(url_);
  return ok;
}

// ---------------------------------------------------------------- dumps
Str Page::dumpText() { Str o; flush(); if (!layout) return o; for (const Box& b : layout->boxes()) if (!b.frags.empty()) { Str l; for (auto& f : b.frags) if (f.k == Frag::Text && f.box->s->visible) { sv t = textOf(f.box); l += Str(t.substr(std::min<size_t>(f.start, t.size()), f.len)) + " "; }; if (!l.empty()) o += l + "\n"; } return o; }
Str Page::dumpLayout(int md) { flush(); Str o; std::function<void(Box*, int)> f = [&](Box* b, int d) { if (d > md) return; char t[200]; Str name = b->el() ? atomStr(b->el()->tag) : b->kind == Box::Text ? "#text" : b->pseudo == 3 ? "anon" : "pseudo"; snprintf(t, 200, "%*s%s [%g,%g %gx%g]", d, "", name.c_str(), b->ax, b->ay, b->w, b->h); o += t; if (b->kind == Box::Text) o += " \"" + Str(textOf(b).substr(0, 40)) + "\""; if (Element* e = b->el()) { if (e->attr(T::id)) o += " #" + *e->attr(T::id); if (e->attr(T::role)) o += " role=" + *e->attr(T::role); } o += "\n"; for (Box* k : b->kids) f(k, d + 1); }; if (layout && layout->root()) f(layout->root(), 0); return o; }
}  // namespace facet
