// Facet platform services shared by a page and its workers: workers, message ports, broadcast, web locks,
// IndexedDB storage (SQLite) and elliptic-curve keys. The script half lives in platform.js.
// Workers have their own JavaScript heap but run on the main thread, so they never race with the page.
#include "page.h"
#import <Security/Security.h>
#include <sqlite3.h>
#include <sys/stat.h>
#include <unistd.h>
#include <array>
#include <deque>
#include <mutex>
namespace facet {
extern "C" int facet_aes_gcm_128(bool, const uint8_t*, size_t, const uint8_t*, size_t, const uint8_t*, size_t, const uint8_t*, size_t, uint8_t*);
using Args = const JSValueRef*;
Page* pageOf(JSContextRef c);
#define FN(x) static JSValueRef p_##x(JSContextRef c, JSObjectRef, JSObjectRef, size_t n, Args a, JSValueRef* ex)
#define UNDEF JSValueMakeUndefined(c)
#define NUL JSValueMakeNull(c)
#define NUM(x) JSValueMakeNumber(c, x)
static Str S(JSContextRef c, size_t n, Args a, size_t i) { return i < n ? toStr(c, a[i]) : Str(); }
static double D(JSContextRef c, size_t n, Args a, size_t i) { double v = i < n ? JSValueToNumber(c, a[i], nullptr) : 0; return isfinite(v) ? v : 0; }
static bool B(JSContextRef c, size_t n, Args a, size_t i) { return i < n && JSValueToBoolean(c, a[i]); }
static NSData* bytesArg(JSContextRef c, JSValueRef v) { if (!JSValueIsObject(c, v)) return nil; auto o = (JSObjectRef)v; auto k = JSValueGetTypedArrayType(c, v, nullptr); if (k != kJSTypedArrayTypeArrayBuffer) return nil; size_t l = JSObjectGetArrayBufferByteLength(c, o, nullptr); return [NSData dataWithBytes:JSObjectGetArrayBufferBytesPtr(c, o, nullptr) length:l]; }
static JSValueRef bufferOf(JSContextRef c, const void* d, size_t l) { void* m = malloc(l ?: 1); if (l) memcpy(m, d, l); return JSObjectMakeArrayBufferWithBytesNoCopy(c, m, l, [](void* p, void*) { free(p); }, nullptr, nullptr); }
static JSValueRef bufferOf(JSContextRef c, NSData* d) { return bufferOf(c, d.bytes, d.length); }
static JSValueRef list(JSContextRef c, const Vals& v) { return JSObjectMakeArray(c, v.size(), v.data(), nullptr); }

// ---------------------------------------------------------------- messages
struct Msg { Str s; std::vector<NSData*> b; };
static std::vector<NSData*> buffersArg(JSContextRef c, size_t n, Args a, size_t i) { std::vector<NSData*> r; if (i < n && JSValueIsObject(c, a[i])) for (unsigned k = 0;; k++) { NSData* d = bytesArg(c, JSObjectGetPropertyAtIndex(c, (JSObjectRef)a[i], k, nullptr)); if (!d) break; r.push_back(d); } return r; }
static JSValueRef buffersOut(JSContextRef c, const std::vector<NSData*>& b) { Vals v(c); for (NSData* d : b) v.push_back(bufferOf(c, d)); return list(c, v); }
struct PortEnd { Page* owner = nullptr; CFRunLoopRef ownerLoop = nullptr; std::deque<Msg> q; bool scheduled = false; };
static std::mutex gPortsMx; static std::unordered_map<uint64_t, PortEnd> gPorts; static uint64_t gNextPort = 2;
struct FamilyRec { Page* page; CFRunLoopRef loop; Str origin; };
static std::mutex gFamilyMx; static std::vector<FamilyRec> gFamily;  // every live page and worker
static bool alive(Page* p) { std::lock_guard lk(gFamilyMx); return std::any_of(gFamily.begin(), gFamily.end(), [p](const FamilyRec& r) { return r.page == p; }); }
static void flushPort(uint64_t id) {
  Page* owner = nullptr; CFRunLoopRef target = nullptr;
  {
    std::lock_guard lk(gPortsMx);
    auto it = gPorts.find(id);
    if (it == gPorts.end() || it->second.scheduled || !it->second.owner || it->second.q.empty()) return;
    it->second.scheduled = true;
    owner = it->second.owner;
    target = it->second.ownerLoop;
    if (target) CFRetain(target);
  }
  Page* expectedOwner = owner;
  postTo(target, ^{
    for (;;) {
      Msg m; Page* p = nullptr; bool re = false; bool done = false;
      {
        std::lock_guard lk(gPortsMx);
        auto it = gPorts.find(id);
        if (it == gPorts.end()) { done = true; }
        else if (it->second.owner != expectedOwner || it->second.ownerLoop != target || it->second.q.empty()) {
          it->second.scheduled = false;
          re = it->second.owner && !it->second.q.empty();
          done = true;
        } else {
          p = it->second.owner;
          m = std::move(it->second.q.front());
          it->second.q.pop_front();
        }
      }
      if (done) { if (target) CFRelease(target); if (re) flushPort(id); return; }
      if (!alive(p)) { std::lock_guard lk(gPortsMx); if (auto it = gPorts.find(id); it != gPorts.end()) it->second.scheduled = false; if (target) CFRelease(target); return; }
      JSContextRef c = p->js;
      p->hook("port", {NUM((double)id), jsStr(c, m.s), buffersOut(c, m.b)});
      if (alive(p)) { p->runInserted(); p->wake(); }
    }
  });
}
FN(portNew) { std::lock_guard lk(gPortsMx); uint64_t id = gNextPort; gNextPort += 2; gPorts[id]; gPorts[id + 1]; return NUM((double)id); }
FN(portOwn) {
  uint64_t id = (uint64_t)D(c, n, a, 0); bool own = B(c, n, a, 1); Page* me = pageOf(c);
  CFRunLoopRef rel = nullptr;
  {
    std::lock_guard lk(gPortsMx);
    auto it = gPorts.find(id);
    if (it != gPorts.end()) {
      rel = it->second.ownerLoop;
      it->second.owner = own ? me : nullptr;
      it->second.ownerLoop = own ? (CFRunLoopRef)CFRetain(me->loop()) : nullptr;
    }
  }
  if (rel) CFRelease(rel);
  flushPort(id);
  return UNDEF;
}
FN(portPost) {
  uint64_t id = (uint64_t)D(c, n, a, 0) ^ 1;
  Msg m{S(c, n, a, 1), buffersArg(c, n, a, 2)};
  { std::lock_guard lk(gPortsMx); auto it = gPorts.find(id); if (it != gPorts.end()) it->second.q.push_back(std::move(m)); }
  flushPort(id);
  return UNDEF;
}
FN(portClose) {
  uint64_t id = (uint64_t)D(c, n, a, 0); CFRunLoopRef rel = nullptr;
  { std::lock_guard lk(gPortsMx); if (auto it = gPorts.find(id); it != gPorts.end()) { rel = it->second.ownerLoop; gPorts.erase(it); } }
  if (rel) CFRelease(rel);
  return UNDEF;
}
FN(bcast) {
  Page* me = pageOf(c); Str name = S(c, n, a, 0), org = originOf(me->url()); Msg m{S(c, n, a, 1), buffersArg(c, n, a, 2)};
  std::vector<std::pair<Page*, CFRunLoopRef>> targets;
  {
    std::lock_guard lk(gFamilyMx);
    for (const FamilyRec& r : gFamily) if (r.page != me && r.origin == org) targets.push_back({r.page, (CFRunLoopRef)CFRetain(r.loop)});
  }
  for (const auto& t : targets) {
    Page* p = t.first; CFRunLoopRef rl = t.second;
    postTo(rl, ^{
      if (alive(p)) { JSContextRef c = p->js; p->hook("bcast", {jsStr(c, name), jsStr(c, m.s), buffersOut(c, m.b)}); if (alive(p)) p->runInserted(); }
      CFRelease(rl);
    });
  }
  return UNDEF;
}

// ---------------------------------------------------------------- workers
struct WorkerClient : PageClient {
  Page* parent; CFRunLoopRef parentLoop;
  void scheduleFrame() override {}
  void console(const Str& l, const Str& m) override {
    Str lvl = l, msg = "worker: " + m; Page* pa = parent; CFRunLoopRef pl = parentLoop;
    if (!pl) return; CFRetain(pl);
    postTo(pl, ^{ if (pa && alive(pa)) pa->client->console(lvl, msg); CFRelease(pl); });
  }
  bool hasVideoLayers() override { return true; }
  Str notify(const Str&, const std::vector<Str>&, std::function<void(Str)>) override { return "denied"; }
};
struct WorkerRec {
  uint64_t id; Page* parent; CFRunLoopRef parentLoop = nullptr; Str key;
  std::unique_ptr<WorkerClient> client; std::shared_ptr<WorkerThread> thread;
  std::atomic<Page*> page{nullptr}; uint64_t port = 0; std::vector<uint64_t> connects;
  std::atomic<bool> dead{false}, ready{false}; bool module = false;
  ~WorkerRec() { if (parentLoop) CFRelease(parentLoop); }
};
static std::mutex gWorkersMx; static std::vector<std::shared_ptr<WorkerRec>> gWorkers; static uint64_t gNextWorker = 1;
static void endWorker(std::shared_ptr<WorkerRec> w, bool wait);
static void workerFailed(std::shared_ptr<WorkerRec> w, const Str& m, bool startup = false) {
  if (w->dead.load() || !w->parentLoop) return;
  CFRunLoopRef pl = (CFRunLoopRef)CFRetain(w->parentLoop); Str msg = m;
  postTo(pl, ^{
    if (!w->dead.load() && alive(w->parent)) {
      JSContextRef c = w->parent->js;
      // Remove a failed shared worker before dispatching its error. An error
      // handler may immediately retry the same URL and name.
      if (startup) endWorker(w, false);
      w->parent->hook("workerError", {NUM((double)w->id), jsStr(c, msg), JSValueMakeBoolean(c, startup)});
    }
    CFRelease(pl);
  });
}
static void endWorker(std::shared_ptr<WorkerRec> w, bool wait) {
  if (w->dead.exchange(true)) return;
  std::shared_ptr<WorkerThread> th; std::vector<uint64_t> connects;
  { std::lock_guard lk(gWorkersMx); std::erase(gWorkers, w); th = w->thread; connects = std::move(w->connects); }
  // Ports not yet attached to a worker have no page to release them.
  {
    std::lock_guard lk(gPortsMx);
    auto discard = [](uint64_t id) {
      auto it = gPorts.find(id);
      if (it != gPorts.end() && !it->second.owner) gPorts.erase(it);
    };
    if (w->port) discard(w->port);
    for (uint64_t id : connects) discard(id);
  }
  if (!th) return;
  th->stop(wait, ^{
    if (Page* p = w->page.exchange(nullptr)) { p->retire(); delete p; }
    w->client.reset();
    std::lock_guard lk(gWorkersMx);
    w->thread.reset();
  });
}
static void connectShared(std::shared_ptr<WorkerRec> w) {
  Page* p = w->page.load();
  if (!w->ready || !p || !alive(p)) return;
  std::vector<uint64_t> l;
  { std::lock_guard lk(gWorkersMx); l = std::move(w->connects); w->connects.clear(); }
  for (uint64_t id : l) if (alive(p)) p->hook("connect", {JSValueMakeNumber(p->js, (double)id)});
}
static void startWorker(std::shared_ptr<WorkerRec> w, Str code, Str url, Str name, uint64_t port) {
  if (w->dead.load() || !alive(w->parent)) return;
  auto th = WorkerThread::start();
  if (!th) { workerFailed(w, "The worker thread could not be started.", true); return; }
  {
    std::lock_guard lk(gWorkersMx);
    if (w->dead.load()) { th->stop(false); return; }
    w->thread = th;
  }
  Str baseUrl = sv(url).starts_with("http") ? url : w->parent->url();
  Str dir = w->parent->dir();
  Net* net = w->parent->net;
  postTo(th->loop, ^{
    if (w->dead.load()) return;
    w->client = std::make_unique<WorkerClient>(); w->client->parent = w->parent; w->client->parentLoop = w->parentLoop;
    Page* p = w->page = new Page(w->client.get(), net, dir, true);
    p->parent = w->parent; p->worker = {url, name, port, !w->key.empty(), w->module}; p->openWorker(baseUrl);
    if (w->module) {
      p->runModule(url, code, [w, p](JSValueRef e) { if (e) p->hook("error", {e}); if (w->dead.load() || !alive(p)) return; w->ready = true; p->hook("workerStart", {}); if (alive(p)) connectShared(w); });
      return;
    }
    JSValueRef e = nullptr; JSStringRef s = JSStringCreateWithCFString((__bridge CFStringRef)ns(code)), u = JSStringCreateWithUTF8CString(url.c_str());
    JSEvaluateScript(p->js, s, nullptr, u, 1, &e); JSStringRelease(s); JSStringRelease(u);
    if (e) p->hook("error", {e});
    w->ready = true;
    if (alive(p)) connectShared(w);
  });
}
FN(workerNew) {  // url, name, port, shared, module -> id
  Page* me = pageOf(c); Page* owner = me; Str url = S(c, n, a, 0), name = S(c, n, a, 1), key; uint64_t port = (uint64_t)D(c, n, a, 2); bool shared = B(c, n, a, 3);
  if (shared) {
    key = url + "|" + name;
    std::shared_ptr<WorkerRec> q; std::shared_ptr<WorkerThread> th; uint64_t wid = 0;
    {
      std::lock_guard lk(gWorkersMx);
      for (auto& w : gWorkers) if (w->key == key && w->parent == owner) {
        w->connects.push_back(port); q = w; th = w->thread; wid = w->id; break;
      }
    }
    if (q) {
      if (th) postTo(th->loop, ^{ connectShared(q); });
      return NUM((double)wid);
    }
  }
  auto w = std::make_shared<WorkerRec>();
  { std::lock_guard lk(gWorkersMx); w->id = gNextWorker++; }
  w->parent = owner; w->parentLoop = (CFRunLoopRef)CFRetain(owner->loop()); w->key = key; w->port = shared ? 0 : port; w->module = B(c, n, a, 4);
  if (shared) w->connects.push_back(port);
  { std::lock_guard lk(gWorkersMx); gWorkers.push_back(w); }
  if (sv(url).starts_with("blob:") || sv(url).starts_with("data:")) {
    NSData* d = nil; Str mime;
    if (sv(url).starts_with("data:")) parseDataUrl(url, mime, d);
    else if (auto b = me->blob(url)) d = b->first;
    me->post(^{ if (!d) workerFailed(w, "The worker script was not found.", true); else startWorker(w, Str((const char*)d.bytes, d.length), url, name, port); });
    return NUM((double)w->id);
  }
  Request r; r.url = url; r.dest = shared ? "sharedworker" : "worker"; r.mode = "same-origin"; r.referrer = me->url(); r.origin = originOf(me->url());
  if (originOf(url) != r.origin) { me->post(^{ workerFailed(w, "Workers must come from the page's own origin.", true); }); return NUM((double)w->id); }
  me->getResource(r, [w, url, name, port](const Response& x, NSData* d, const Str& err) { if (!err.empty() || !x.ok()) workerFailed(w, "The worker script could not be loaded (" + (err.empty() ? std::to_string(x.status) : err) + ").", true); else startWorker(w, Str((const char*)d.bytes, d.length), url, name, port); });
  return NUM((double)w->id);
}
FN(workerEnd) {
  uint64_t id = (uint64_t)D(c, n, a, 0); Page* me = pageOf(c);
  std::vector<std::shared_ptr<WorkerRec>> hit;
  { std::lock_guard lk(gWorkersMx); for (auto& w : gWorkers) if (id ? w->id == id : w->page == me) hit.push_back(w); }
  for (auto& w : hit) endWorker(w, id != 0);
  return UNDEF;
}  // 0: a worker closing itself
FN(workerError) {
  Page* me = pageOf(c); Str m = S(c, n, a, 0);
  std::vector<std::shared_ptr<WorkerRec>> hit;
  { std::lock_guard lk(gWorkersMx); for (auto& w : gWorkers) if (w->page == me) hit.push_back(w); }
  for (auto& w : hit) workerFailed(w, m);
  return UNDEF;
}
FN(importScript) {  // synchronous by definition; runs on the worker thread
  Page* me = pageOf(c); Str url = me->resolve(S(c, n, a, 0)); __block NSData* d = nil; Str mime;
  if (sv(url).starts_with("data:")) { NSData* q = nil; parseDataUrl(url, mime, q); d = q; }
  else if (auto b = sv(url).starts_with("blob:") ? me->blob(url) : std::nullopt) { d = b->first; }
  else if (sv(url).starts_with("http")) { static NSURLSession* ses = [] { auto* k = NSURLSessionConfiguration.defaultSessionConfiguration; k.HTTPAdditionalHeaders = @{@"User-Agent": ns(kUserAgent)}; k.HTTPShouldSetCookies = NO; k.URLCache = nil; k.timeoutIntervalForRequest = 10; k.timeoutIntervalForResource = 10; return [NSURLSession sessionWithConfiguration:k]; }(); dispatch_semaphore_t sem = dispatch_semaphore_create(0); [[ses dataTaskWithURL:[NSURL URLWithString:ns(url)] completionHandler:^(NSData* x, NSURLResponse* r, NSError*) { if ([(NSHTTPURLResponse*)r statusCode] == 200) d = x; dispatch_semaphore_signal(sem); }] resume]; dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 11 * NSEC_PER_SEC)); }
  if (!d) return JSValueMakeBoolean(c, false); JSStringRef s = JSStringCreateWithCFString((__bridge CFStringRef)ns(sv((const char*)d.bytes, d.length))), u = JSStringCreateWithUTF8CString(url.c_str()); JSEvaluateScript(c, s, nullptr, u, 1, ex); JSStringRelease(s); JSStringRelease(u); return JSValueMakeBoolean(c, true);
}

// ---------------------------------------------------------------- locks, shared by a page and its workers
struct Lock { uint64_t id; Page* page; CFRunLoopRef loop; bool excl; JSObjectRef cb; Str name; uint64_t gen; };
static std::mutex gLocksMx; static std::map<Str, std::pair<std::vector<Lock>, std::deque<Lock>>> gLocks; static uint64_t gNextLock = 1;
static void answerLock(Lock l, bool got) {
  CFRunLoopRef target = l.loop;
  postTo(target, ^{
    if (alive(l.page) && l.page->gen == l.gen) {
      JSContextRef c = l.page->js; JSValueRef v = NUM(got ? (double)l.id : 0), e = nullptr;
      JSObjectCallAsFunction(c, l.cb, nullptr, 1, &v, &e);
      if (alive(l.page) && l.page->gen == l.gen) JSValueUnprotect(c, l.cb);
      if (e && alive(l.page)) l.page->hook("error", {e});
      if (alive(l.page)) l.page->runInserted();
    }
    if (target) CFRelease(target);
  });
}
static std::vector<Lock> pumpLocksLocked(const Str& name) {
  std::vector<Lock> out;
  auto it = gLocks.find(name); if (it == gLocks.end()) return out;
  auto& [held, wait] = it->second;
  while (!wait.empty()) {
    Lock l = wait.front();
    bool free = held.empty() || (!l.excl && std::none_of(held.begin(), held.end(), [](auto& h) { return h.excl; }));
    if (!free) break;
    wait.pop_front(); held.push_back(l);
    Lock ans = l; if (ans.loop) CFRetain(ans.loop);
    out.push_back(ans);
  }
  if (held.empty() && wait.empty()) gLocks.erase(it);
  return out;
}
FN(lock) {
  Page* me = pageOf(c);
  JSObjectRef cb = (JSObjectRef)a[4];
  JSValueProtect(c, cb);
  bool immDeny = false; uint64_t id = 0;
  std::vector<Lock> wake;
  Lock l{};
  {
    std::lock_guard lk(gLocksMx);
    id = gNextLock++;
    l = {id, me, (CFRunLoopRef)CFRetain(me->loop()), B(c, n, a, 1), cb, originOf(me->url()) + "|" + S(c, n, a, 0), me->gen};
    auto& [held, wait] = gLocks[l.name];
    if (B(c, n, a, 3)) { for (auto& h : held) if (h.loop) CFRelease(h.loop); held.clear(); }
    bool free = wait.empty() && (held.empty() || (!l.excl && std::none_of(held.begin(), held.end(), [](auto& h) { return h.excl; })));
    if (B(c, n, a, 2) && !free) immDeny = true;
    else { wait.push_back(l); wake = pumpLocksLocked(l.name); }
  }
  if (immDeny) answerLock(l, false);
  else for (auto& x : wake) answerLock(x, true);
  return NUM((double)id);
}
FN(unlock) {
  uint64_t id = (uint64_t)D(c, n, a, 0);
  std::vector<Lock> wake; JSObjectRef dropCb = nullptr; CFRunLoopRef dropLoop = nullptr; Page* dropPage = nullptr;
  {
    std::lock_guard lk(gLocksMx);
    for (auto& [k, v] : gLocks) {
      auto has = [&](auto& l) { return l.id == id; };
      if (auto w = std::find_if(v.second.begin(), v.second.end(), has); w != v.second.end()) {
        dropCb = w->cb; dropLoop = w->loop; dropPage = w->page; v.second.erase(w);
      } else {
        auto h = std::find_if(v.first.begin(), v.first.end(), has);
        if (h == v.first.end()) continue;
        if (h->loop) CFRelease(h->loop);
        v.first.erase(h);
      }
      wake = pumpLocksLocked(k);
      break;
    }
  }
  if (dropCb && dropLoop) postTo(dropLoop, ^{ if (alive(dropPage)) JSValueUnprotect(dropPage->js, dropCb); CFRelease(dropLoop); });
  for (auto& x : wake) answerLock(x, true);
  return UNDEF;
}
FN(locks) {
  Str o = originOf(pageOf(c)->url()) + "|"; Vals r(c);
  std::lock_guard lk(gLocksMx);
  for (auto& [k, v] : gLocks) if (k.starts_with(o) && k[o.size()]) {
    for (auto& l : v.first) { Vals q(c, {jsStr(c, k.substr(o.size())), JSValueMakeBoolean(c, l.excl), JSValueMakeBoolean(c, true)}); r.push_back(list(c, q)); }
    for (auto& l : v.second) { Vals q(c, {jsStr(c, k.substr(o.size())), JSValueMakeBoolean(c, l.excl), JSValueMakeBoolean(c, false)}); r.push_back(list(c, q)); }
  }
  return list(c, r);
}

// ---------------------------------------------------------------- IndexedDB storage. Keys arrive as order-preserving hex strings.
struct Idb { std::mutex mx; sqlite3* db = nullptr; std::unordered_map<Str, sqlite3_stmt*> st; Str file; Page* writer = nullptr;
  bool exec(const char* q) { return sqlite3_exec(db, q, nullptr, nullptr, nullptr) == SQLITE_OK; }
  int64_t ask(const char* q) { sqlite3_stmt* s = nullptr; int64_t v = 0; if (sqlite3_prepare_v2(db, q, -1, &s, nullptr) == SQLITE_OK && sqlite3_step(s) == SQLITE_ROW) v = sqlite3_column_int64(s, 0); sqlite3_finalize(s); return v; }
  void tidy() { if (int64_t n = ask("PRAGMA freelist_count"); n > 256 && n * 4 > ask("PRAGMA page_count")) { exec("PRAGMA incremental_vacuum"); exec("PRAGMA wal_checkpoint(TRUNCATE)"); } }  // give deleted space back to the disk
  sqlite3_stmt* get(const Str& q) { auto& s = st[q]; if (!s && sqlite3_prepare_v2(db, q.c_str(), -1, &s, nullptr) != SQLITE_OK) { fprintf(stderr, "idb: %s in %s\n", sqlite3_errmsg(db), q.c_str()); return nullptr; } if (s) { sqlite3_reset(s); sqlite3_clear_bindings(s); } return s; }
  void close() { for (auto& [k, s] : st) sqlite3_finalize(s); st.clear(); if (db) sqlite3_close(db); db = nullptr; } };
static std::mutex gIdbMx; static std::map<Str, Idb> gIdb;
static Idb* idbFor(Page* p) {
  Str o = originOf(p->url()); for (char& ch : o) if (!isalnum(ch)) ch = '_'; Str f = p->dir().empty() ? ":memory:" + o : p->dir() + "/" + o + ".sqlite";
  std::lock_guard lk(gIdbMx);
  Idb& d = gIdb[f]; if (d.db) return &d; d.file = f; bool mem = p->dir().empty(); if (!mem) [NSFileManager.defaultManager createDirectoryAtPath:ns(p->dir()) withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @0700} error:nil];
  if (sqlite3_open_v2(mem ? ":memory:" : f.c_str(), &d.db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nullptr) != SQLITE_OK) { p->log("error", Str("indexedDB: ") + sqlite3_errmsg(d.db)); d.close(); return nullptr; }
  if (!mem) chmod(f.c_str(), 0600);
  // Version 1 kept records in a layout that took up to three times their size. Copy them over once.
  if (d.ask("SELECT count(*) FROM sqlite_master WHERE name='recs' AND sql LIKE '%WITHOUT ROWID%'")) { if (d.exec("BEGIN; CREATE TABLE recs2(st INTEGER, key TEXT, val BLOB, PRIMARY KEY(st, key)); INSERT INTO recs2 SELECT st, key, val FROM recs; DROP TABLE recs; ALTER TABLE recs2 RENAME TO recs; COMMIT;")) d.exec("PRAGMA auto_vacuum=INCREMENTAL; VACUUM;"); else d.exec("ROLLBACK"); }
  d.exec("PRAGMA auto_vacuum=INCREMENTAL; PRAGMA journal_mode=WAL; PRAGMA journal_size_limit=1048576; PRAGMA synchronous=NORMAL; PRAGMA secure_delete=ON; CREATE TABLE IF NOT EXISTS dbs(name TEXT PRIMARY KEY, meta TEXT) WITHOUT ROWID; CREATE TABLE IF NOT EXISTS recs(st INTEGER, key TEXT, val BLOB, PRIMARY KEY(st, key)); CREATE TABLE IF NOT EXISTS idx(ix INTEGER, key TEXT, pk TEXT, PRIMARY KEY(ix, key, pk)) WITHOUT ROWID; CREATE INDEX IF NOT EXISTS idxpk ON idx(ix, pk);"); return &d;
}
static NSData* encodeMsg(const Str& s, const std::vector<NSData*>& b) { NSMutableData* d = [NSMutableData new]; auto put = [&](const void* p, size_t l) { uint32_t k = (uint32_t)l; [d appendBytes:&k length:4]; [d appendBytes:p length:l]; }; put(s.data(), s.size()); for (NSData* x : b) put(x.bytes, x.length); return d; }
static JSValueRef decodeMsg(JSContextRef c, const char* p, size_t l) { Vals b(c); JSValueRef s = NUL; bool first = true; for (size_t i = 0; i + 4 <= l;) { uint32_t k; memcpy(&k, p + i, 4); i += 4; if (k > l - i) break; if (first) { s = jsStr(c, sv(p + i, k)); first = false; } else b.push_back(bufferOf(c, p + i, k)); i += k; } Vals r(c, {s, list(c, b)}); return list(c, r); }
static void bindT(sqlite3_stmt* s, int i, const Str& v) { sqlite3_bind_text(s, i, v.data(), (int)v.size(), SQLITE_TRANSIENT); }
FN(idb) {
  Page* p = pageOf(c); Str op = S(c, n, a, 0); Idb* d = idbFor(p); if (!d) return NUL; auto text = [](sqlite3_stmt* s, int i) { return Str((const char*)sqlite3_column_text(s, i) ?: "", sqlite3_column_bytes(s, i)); };
  std::lock_guard dlk(d->mx);
  if (op == "begin") {
    bool ok = !d->writer && d->exec("BEGIN");
    if (ok) d->writer = p;
    return JSValueMakeBoolean(c, ok);
  }
  if (op == "commit" || op == "rollback") {
    if (d->writer != p) return JSValueMakeBoolean(c, false);
    bool ok = d->exec(op == "commit" ? "COMMIT" : "ROLLBACK");
    if (!ok) d->exec("ROLLBACK");
    d->writer = nullptr;
    if (ok && op == "commit") d->tidy();
    return JSValueMakeBoolean(c, ok);
  }
  // SQLite connections are shared by pages and workers. Never let another
  // context modify a transaction that belongs to the current writer.
  if (d->writer && d->writer != p && (op == "setMeta" || op == "dropMeta" || op == "put" || op == "ixPut" || op == "ixDel" || op == "del"))
    return JSValueMakeBoolean(c, false);
  if (op == "meta") { auto* s = d->get("SELECT meta FROM dbs WHERE name=?"); if (!s) return NUL; bindT(s, 1, S(c, n, a, 1)); JSValueRef r = sqlite3_step(s) == SQLITE_ROW ? jsStr(c, text(s, 0)) : NUL; sqlite3_reset(s); return r; }
  if (op == "names") { Vals r(c); auto* s = d->get("SELECT name, meta FROM dbs"); while (s && sqlite3_step(s) == SQLITE_ROW) { Vals q(c, {jsStr(c, text(s, 0)), jsStr(c, text(s, 1))}); r.push_back(list(c, q)); } if (s) sqlite3_reset(s); return list(c, r); }
  auto run = [&](sqlite3_stmt* s) { bool ok = s && sqlite3_step(s) == SQLITE_DONE; if (s) sqlite3_reset(s); return JSValueMakeBoolean(c, ok); };
  if (op == "setMeta") { auto* s = d->get("INSERT OR REPLACE INTO dbs VALUES(?,?)"); if (!s) return JSValueMakeBoolean(c, false); bindT(s, 1, S(c, n, a, 1)); bindT(s, 2, S(c, n, a, 2)); return run(s); } if (op == "dropMeta") { auto* s = d->get("DELETE FROM dbs WHERE name=?"); if (!s) return JSValueMakeBoolean(c, false); bindT(s, 1, S(c, n, a, 1)); return run(s); }
  int64_t id = (int64_t)D(c, n, a, 1);
  if (op == "put") { auto* s = d->get("INSERT OR REPLACE INTO recs VALUES(?,?,?)"); if (!s) return JSValueMakeBoolean(c, false); NSData* v = encodeMsg(S(c, n, a, 3), buffersArg(c, n, a, 4)); sqlite3_bind_int64(s, 1, id); bindT(s, 2, S(c, n, a, 2)); sqlite3_bind_blob64(s, 3, v.bytes, v.length, SQLITE_TRANSIENT); return run(s); }
  if (op == "ixPut") { auto* s = d->get("INSERT OR REPLACE INTO idx VALUES(?,?,?)"); if (!s) return JSValueMakeBoolean(c, false); sqlite3_bind_int64(s, 1, id); bindT(s, 2, S(c, n, a, 2)); bindT(s, 3, S(c, n, a, 3)); return run(s); }
  if (op == "ixDel") { auto* s = d->get("DELETE FROM idx WHERE ix=? AND pk>=? AND pk<=?"); if (!s) return JSValueMakeBoolean(c, false); sqlite3_bind_int64(s, 1, id); bindT(s, 2, S(c, n, a, 2)); bindT(s, 3, S(c, n, a, 3)); return run(s); }
  if (op == "del") { auto* s = d->get("DELETE FROM recs WHERE st=? AND key>=? AND key<=?"); if (!s) return JSValueMakeBoolean(c, false); sqlite3_bind_int64(s, 1, id); bindT(s, 2, S(c, n, a, 2)); bindT(s, 3, S(c, n, a, 3)); return run(s); }
  if (op == "scan" || op == "count") {  // id, isIndex, lo, hi, reverse, limit (0: all), values, position key, position pk, mode (0: none, 1: after key+pk, 2: next different key), offset
    bool ix = B(c, n, a, 2), rev = B(c, n, a, 5), val = B(c, n, a, 7), cnt = op == "count"; int mode = (int)D(c, n, a, 10); Str q = cnt ? "SELECT COUNT(*)" : ix ? val ? "SELECT i.key, i.pk, r.val" : "SELECT i.key, i.pk" : val ? "SELECT i.key, i.key, i.val" : "SELECT i.key, i.key"; q += ix ? " FROM idx i" : " FROM recs i"; if (ix && val && !cnt) q += " JOIN recs r ON r.st=?6 AND r.key=i.pk"; q += ix ? " WHERE i.ix=?1" : " WHERE i.st=?1"; q += " AND i.key>=?2 AND i.key<=?3";
    if (mode == 2 || (mode == 1 && !ix)) q += rev ? " AND i.key<?4" : " AND i.key>?4"; else if (mode == 1) q += rev ? " AND (i.key,i.pk)<(?4,?5)" : " AND (i.key,i.pk)>(?4,?5)"; if (!cnt) { q += rev ? " ORDER BY i.key DESC" : " ORDER BY i.key"; if (ix) q += rev && mode != 2 && !B(c, n, a, 12) ? ", i.pk DESC" : ", i.pk"; q += " LIMIT ?7 OFFSET ?8"; }
    auto* s = d->get(q); if (!s) return NUL; sqlite3_bind_int64(s, 1, id); bindT(s, 2, S(c, n, a, 3)); bindT(s, 3, S(c, n, a, 4)); if (mode) { bindT(s, 4, S(c, n, a, 8)); if (mode == 1 && ix) bindT(s, 5, S(c, n, a, 9)); } if (ix && val && !cnt) sqlite3_bind_int64(s, 6, (int64_t)D(c, n, a, 13)); if (!cnt) { int64_t lim = (int64_t)D(c, n, a, 6); sqlite3_bind_int64(s, 7, lim ? lim : -1); sqlite3_bind_int64(s, 8, (int64_t)D(c, n, a, 11)); }
    if (cnt) { double r = sqlite3_step(s) == SQLITE_ROW ? (double)sqlite3_column_int64(s, 0) : 0; sqlite3_reset(s); return NUM(r); }
    Vals r(c); while (sqlite3_step(s) == SQLITE_ROW) { Vals e(c, {jsStr(c, text(s, 0)), jsStr(c, text(s, 1))}); if (val) e.push_back(decodeMsg(c, (const char*)sqlite3_column_blob(s, 2), sqlite3_column_bytes(s, 2))); r.push_back(list(c, e)); } sqlite3_reset(s); return list(c, r);
  }
  return NUL;
}

// ---------------------------------------------------------------- elliptic-curve keys (P-256, P-384, P-521) in X9.63 form
static id ecKey(NSData* d, bool priv, int bits) { return CFBridgingRelease(SecKeyCreateWithData((__bridge CFDataRef)d, (__bridge CFDictionaryRef)@{(id)kSecAttrKeyType: (id)kSecAttrKeyTypeECSECPrimeRandom, (id)kSecAttrKeyClass: (id)(priv ? kSecAttrKeyClassPrivate : kSecAttrKeyClassPublic), (id)kSecAttrKeySizeInBits: @(bits)}, nullptr)); }
FN(ec) {
  Str op = S(c, n, a, 0); int bits = (int)D(c, n, a, 1); auto out = [&](CFDataRef d) { NSData* x = CFBridgingRelease(d); return x ? bufferOf(c, x) : NUL; };
  if (op == "gen") { id k = CFBridgingRelease(SecKeyCreateRandomKey((__bridge CFDictionaryRef)@{(id)kSecAttrKeyType: (id)kSecAttrKeyTypeECSECPrimeRandom, (id)kSecAttrKeySizeInBits: @(bits), (id)kSecPrivateKeyAttrs: @{(id)kSecAttrIsPermanent: @NO}}, nullptr)); return k ? out(SecKeyCopyExternalRepresentation((__bridge SecKeyRef)k, nullptr)) : NUL; }
  id k = ecKey(bytesArg(c, a[2]) ?: NSData.data, op != "verify" && op != "check", bits); if (!k) return NUL; SecKeyRef key = (__bridge SecKeyRef)k; if (op == "check") return JSValueMakeBoolean(c, true);
  if (op == "ecdh") { id q = ecKey(bytesArg(c, a[3]) ?: NSData.data, false, bits); return q ? out(SecKeyCopyKeyExchangeResult(key, kSecKeyAlgorithmECDHKeyExchangeStandard, (__bridge SecKeyRef)q, (__bridge CFDictionaryRef)@{}, nullptr)) : NUL; }
  Str h = S(c, n, a, 3); SecKeyAlgorithm alg = h == "SHA-1" ? kSecKeyAlgorithmECDSASignatureMessageRFC4754SHA1 : h == "SHA-384" ? kSecKeyAlgorithmECDSASignatureMessageRFC4754SHA384 : h == "SHA-512" ? kSecKeyAlgorithmECDSASignatureMessageRFC4754SHA512 : kSecKeyAlgorithmECDSASignatureMessageRFC4754SHA256; NSData* m = bytesArg(c, a[4]) ?: NSData.data;
  if (op == "sign") return out(SecKeyCreateSignature(key, alg, (__bridge CFDataRef)m, nullptr)); return JSValueMakeBoolean(c, SecKeyVerifySignature(key, alg, (__bridge CFDataRef)m, (__bridge CFDataRef)(bytesArg(c, a[5]) ?: NSData.data), nullptr));
}

// ---------------------------------------------------------------- master key encryption at rest for persisted CryptoKeys
static std::mutex gKekMx;
static std::unordered_map<Str, std::pair<std::array<uint8_t, 32>, std::array<char, 4>>> gKeks;
static void idbKek(Page* p, uint8_t out[32], char magic[4]) {
  Str dir = p ? p->dir() : Str();
  std::lock_guard lk(gKekMx);
  if (auto it = gKeks.find(dir); it != gKeks.end()) {
    memcpy(out, it->second.first.data(), 32);
    memcpy(magic, it->second.second.data(), 4);
    return;
  }
  std::array<uint8_t, 32> key{};
  std::array<char, 4> mag{'F', 'K', 'F', '1'};
  bool got = false;
  if (dir.empty()) {
    arc4random_buf(key.data(), 32);
    got = true;
  } else if (getenv("FACET_PROFILE") == nullptr) {
    NSString* acct = ns(dir);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    NSDictionary* q = @{
      (id)kSecClass: (id)kSecClassGenericPassword,
      (id)kSecUseDataProtectionKeychain: @YES,
      (id)kSecUseAuthenticationUI: (id)kSecUseAuthenticationUIFail,
      (id)kSecAttrService: @"local.facet.browser.idb-kek",
      (id)kSecAttrAccount: acct,
      (id)kSecReturnData: @YES,
    };
#pragma clang diagnostic pop
    CFTypeRef res = nullptr;
    OSStatus st = SecItemCopyMatching((__bridge CFDictionaryRef)q, &res);
    if (st == errSecSuccess && res) {
      NSData* d = CFBridgingRelease(res);
      if (d.length == 32) { memcpy(key.data(), d.bytes, 32); mag = {'F', 'K', 'W', '1'}; got = true; }
    } else if (st == errSecItemNotFound) {
      arc4random_buf(key.data(), 32);
      NSDictionary* add = @{
        (id)kSecClass: (id)kSecClassGenericPassword,
        (id)kSecUseDataProtectionKeychain: @YES,
        (id)kSecAttrService: @"local.facet.browser.idb-kek",
        (id)kSecAttrAccount: acct,
        (id)kSecAttrAccessible: (id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        (id)kSecValueData: [NSData dataWithBytes:key.data() length:32],
      };
      if (SecItemAdd((__bridge CFDictionaryRef)add, nullptr) == errSecSuccess) { mag = {'F', 'K', 'W', '1'}; got = true; }
    }
  }
  if (!got) {
    Str f = dir + "/keystore.key";
    NSData* d = [NSData dataWithContentsOfFile:ns(f)];
    if (d.length == 32) {
      memcpy(key.data(), d.bytes, 32);
    } else {
      [NSFileManager.defaultManager createDirectoryAtPath:ns(dir) withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @0700} error:nil];
      arc4random_buf(key.data(), 32);
      [[NSData dataWithBytes:key.data() length:32] writeToFile:ns(f) options:NSDataWritingAtomic | NSDataWritingFileProtectionComplete error:nil];
      chmod(f.c_str(), 0600);
    }
    mag = {'F', 'K', 'F', '1'};
  }
  gKeks[dir] = {key, mag};
  memcpy(out, key.data(), 32);
  memcpy(magic, mag.data(), 4);
}
FN(sealKey) {
  NSData* raw = n > 0 ? bytesArg(c, a[0]) : nil;
  if (!raw) return NUL;
  uint8_t kek[32]; char mag[4]; idbKek(pageOf(c), kek, mag);
  size_t rlen = raw.length;
  Str out(16 + rlen + 16, 0);
  memcpy(out.data(), mag, 4);
  arc4random_buf(out.data() + 4, 12);
  if (!facet_aes_gcm_128(true, kek, 32, (const uint8_t*)out.data() + 4, 12, rlen ? (const uint8_t*)raw.bytes : nullptr, rlen, (const uint8_t*)mag, 4, (uint8_t*)out.data() + 16)) return NUL;
  return bufferOf(c, out.data(), out.size());
}
FN(openKey) {
  NSData* d = n > 0 ? bytesArg(c, a[0]) : nil;
  if (!d) return NUL;
  const uint8_t* p = (const uint8_t*)d.bytes; size_t len = d.length;
  bool wrapped = len >= 32 && (!memcmp(p, "FKW1", 4) || !memcmp(p, "FKF1", 4));
  if (!wrapped) return bufferOf(c, d);
  uint8_t kek[32]; char mag[4]; idbKek(pageOf(c), kek, mag);
  size_t plen = len - 32;
  Str out(plen, 0);
  if (!facet_aes_gcm_128(false, kek, 32, p + 4, 12, p + 16, len - 16, p, 4, plen ? (uint8_t*)out.data() : nullptr)) return NUL;
  return bufferOf(c, out.data(), out.size());
}

// ---------------------------------------------------------------- lifecycle
void platformInstall(Page* p, JSObjectRef N) {
  JSContextRef c = p->js;
  {
    std::lock_guard lk(gFamilyMx);
    if (std::none_of(gFamily.begin(), gFamily.end(), [p](const FamilyRec& r) { return r.page == p; }))
      gFamily.push_back({p, (CFRunLoopRef)CFRetain(p->loop()), originOf(p->url())});
  }
  auto put = [&](const char* k, JSValueRef v) { JSStringRef s = JSStringCreateWithUTF8CString(k); JSObjectSetProperty(c, N, s, v, 0, nullptr); JSStringRelease(s); };
#define R(x) { JSStringRef s = JSStringCreateWithUTF8CString(#x); JSObjectSetProperty(c, N, s, JSObjectMakeFunctionWithCallback(c, s, p_##x), 0, nullptr); JSStringRelease(s); }
  R(portNew) R(portOwn) R(portPost) R(portClose) R(bcast) R(workerNew) R(workerEnd) R(workerError) R(importScript) R(lock) R(unlock) R(locks) R(idb) R(ec) R(sealKey) R(openKey)
#undef R
  if (p->parent) { Vals v(c, {jsStr(c, p->worker.url), jsStr(c, p->worker.name), NUM((double)p->worker.port), JSValueMakeBoolean(c, p->worker.shared), JSValueMakeBoolean(c, p->worker.module)}); put("worker", list(c, v)); }
}
void platformTeardown(Page* p) {  // called while the script heap still exists
  std::vector<CFRunLoopRef> famRels;
  {
    std::lock_guard lk(gFamilyMx);
    std::erase_if(gFamily, [&](const FamilyRec& r) {
      if (r.page == p) { famRels.push_back(r.loop); return true; }
      return false;
    });
  }
  for (auto rl : famRels) CFRelease(rl);
  std::vector<std::shared_ptr<WorkerRec>> kids;
  { std::lock_guard lk(gWorkersMx); for (auto& w : gWorkers) if (w->parent == p) kids.push_back(w); }
  for (auto& w : kids) endWorker(w, true);
  std::vector<CFRunLoopRef> portRels;
  {
    std::lock_guard lk(gPortsMx);
    std::erase_if(gPorts, [&](auto& e) {
      if (e.second.owner == p) { if (e.second.ownerLoop) portRels.push_back(e.second.ownerLoop); return true; }
      return false;
    });
  }
  for (auto rl : portRels) CFRelease(rl);
  std::vector<Lock> wake; std::vector<JSObjectRef> unprotCbs; std::vector<CFRunLoopRef> relLoops;
  {
    std::lock_guard lk(gLocksMx);
    std::vector<Str> names;
    for (auto& [k, v] : gLocks) {
      auto grab = [&](auto& vec, bool isWait) {
        for (auto it = vec.begin(); it != vec.end();) {
          if (it->page == p) { if (it->loop) relLoops.push_back(it->loop); if (isWait && it->cb) unprotCbs.push_back(it->cb); it = vec.erase(it); }
          else ++it;
        }
      };
      grab(v.first, false); grab(v.second, true);
      names.push_back(k);
    }
    for (auto& k : names) { auto w = pumpLocksLocked(k); wake.insert(wake.end(), w.begin(), w.end()); }
  }
  for (auto cb : unprotCbs) if (p->js) JSValueUnprotect(p->js, cb);
  for (auto rl : relLoops) CFRelease(rl);
  for (auto& x : wake) answerLock(x, true);
  {
    std::lock_guard lk(gIdbMx);
    for (auto& [k, d] : gIdb) { std::lock_guard dlk(d.mx); if (d.writer == p) { d.exec("ROLLBACK"); d.writer = nullptr; } }
  }
}
bool platformClear(const Str& dir) {
  std::lock_guard kl(gKekMx);
  {
    std::lock_guard lk(gIdbMx);
    for (auto it = gIdb.begin(); it != gIdb.end();) {
      Idb& d = it->second;
      if (dir.empty() ? !d.file.starts_with(":memory:") : !d.file.starts_with(dir + "/")) { ++it; continue; }
      { std::lock_guard dlk(d.mx); d.close(); }
      it = gIdb.erase(it);
    }
  }
  gKeks.erase(dir);
  // The app removes the whole profile directory, including file-backed keys.
  // A Keychain item, when present, is separate and scoped to this profile.
  if (dir.empty() || getenv("FACET_PROFILE")) return true;
  NSDictionary* query = @{
    (id)kSecClass: (id)kSecClassGenericPassword,
    (id)kSecUseDataProtectionKeychain: @YES,
    (id)kSecAttrService: @"local.facet.browser.idb-kek",
    (id)kSecAttrAccount: ns(dir),
  };
  OSStatus s = SecItemDelete((__bridge CFDictionaryRef)query);
  return s == errSecSuccess || s == errSecItemNotFound || s == errSecMissingEntitlement;
}
}  // namespace facet
