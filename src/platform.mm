// Facet platform services shared by a page and its workers: workers, message ports, broadcast, web locks,
// IndexedDB storage (SQLite) and elliptic-curve keys. The script half lives in platform.js.
// Workers have their own JavaScript heap but run on the main thread, so they never race with the page.
#include "page.h"
#import <Security/Security.h>
#include <sqlite3.h>
#include <sys/stat.h>
#include <unistd.h>
#include <deque>
namespace facet {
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
struct PortEnd { Page* owner = nullptr; std::deque<Msg> q; bool scheduled = false; };
static std::unordered_map<uint64_t, PortEnd> gPorts; static uint64_t gNextPort = 2;
static std::vector<Page*> gFamily;  // every live page and worker
static bool alive(Page* p) { return std::find(gFamily.begin(), gFamily.end(), p) != gFamily.end() && p->js; }
static void flushPort(uint64_t id) {
  auto it = gPorts.find(id); if (it == gPorts.end() || it->second.scheduled || !it->second.owner || it->second.q.empty()) return; it->second.scheduled = true;
  soon(^{
    auto it = gPorts.find(id); if (it == gPorts.end()) return; it->second.scheduled = false;
    for (size_t k = it->second.q.size(); k--;) { it = gPorts.find(id); if (it == gPorts.end() || !it->second.owner || it->second.q.empty()) return; Page* p = it->second.owner; if (!alive(p)) return; Msg m = std::move(it->second.q.front()); it->second.q.pop_front(); JSContextRef c = p->js; p->hook("port", {NUM((double)id), jsStr(c, m.s), buffersOut(c, m.b)}); if (alive(p)) { p->runInserted(); p->wake(); } }
    flushPort(id); });
}
FN(portNew) { uint64_t id = gNextPort; gNextPort += 2; gPorts[id]; gPorts[id + 1]; return NUM((double)id); }
FN(portOwn) { uint64_t id = (uint64_t)D(c, n, a, 0); auto it = gPorts.find(id); if (it != gPorts.end()) { it->second.owner = B(c, n, a, 1) ? pageOf(c) : nullptr; flushPort(id); } return UNDEF; }
FN(portPost) { uint64_t id = (uint64_t)D(c, n, a, 0) ^ 1; auto it = gPorts.find(id); if (it != gPorts.end()) { it->second.q.push_back({S(c, n, a, 1), buffersArg(c, n, a, 2)}); flushPort(id); } return UNDEF; }
FN(portClose) { gPorts.erase((uint64_t)D(c, n, a, 0)); return UNDEF; }
FN(bcast) { Page* me = pageOf(c); Str name = S(c, n, a, 0), org = originOf(me->url()); Msg m{S(c, n, a, 1), buffersArg(c, n, a, 2)}; for (Page* p : gFamily) if (p != me && p->js && originOf(p->url()) == org) soon(^{ if (!alive(p)) return; JSContextRef c = p->js; p->hook("bcast", {jsStr(c, name), jsStr(c, m.s), buffersOut(c, m.b)}); if (alive(p)) p->runInserted(); }); return UNDEF; }

// ---------------------------------------------------------------- workers
struct WorkerClient : PageClient { Page* parent; void scheduleFrame() override {} void console(const Str& l, const Str& m) override { if (parent && alive(parent)) parent->client->console(l, "worker: " + m); } bool hasVideoLayers() override { return true; } Str notify(const Str&, const std::vector<Str>&, std::function<void(Str)>) override { return "denied"; } };
struct WorkerRec { uint64_t id; Page* parent; Str key; std::unique_ptr<WorkerClient> client; Page* page = nullptr; std::vector<uint64_t> connects; bool dead = false, module = false, ready = false; };
static std::vector<std::shared_ptr<WorkerRec>> gWorkers; static uint64_t gNextWorker = 1;
static void workerFailed(std::shared_ptr<WorkerRec> w, const Str& m) { if (!w->dead && alive(w->parent)) { JSContextRef c = w->parent->js; w->parent->hook("workerError", {NUM((double)w->id), jsStr(c, m)}); } }
static void endWorker(std::shared_ptr<WorkerRec> w) {
  if (w->dead) return; w->dead = true; std::erase(gWorkers, w); if (!w->page) return; Page* p = w->page; w->page = nullptr;
  // The heap goes away once no worker code is on the stack. The small shell object stays, since late callbacks may still hold its address.
  soon(^{ (void)w; p->retire(); });
}
static void connectShared(std::shared_ptr<WorkerRec> w) { if (!w->ready || !w->page || !alive(w->page)) return; for (auto l = std::move(w->connects); uint64_t id : l) if (w->page) { JSContextRef c = w->page->js; w->page->hook("connect", {NUM((double)id)}); } }
static void startWorker(std::shared_ptr<WorkerRec> w, const Str& code, const Str& url, const Str& name, uint64_t port) {
  if (w->dead || !alive(w->parent)) return; w->client = std::make_unique<WorkerClient>(); w->client->parent = w->parent; auto fonts = onWebFontNeeded; Page* p = w->page = new Page(w->client.get(), w->parent->net, w->parent->dir()); onWebFontNeeded = fonts;  // fonts stay with the visible page
  p->parent = w->parent; p->worker = {url, name, port, !w->key.empty(), w->module}; p->openWorker(sv(url).starts_with("http") ? url : w->parent->url());
  if (w->module) { p->runModule(url, code, [w, p](JSValueRef e) { if (e) p->hook("error", {e}); if (w->dead || !alive(p)) return; w->ready = true; p->hook("workerStart", {}); if (alive(p)) connectShared(w); }); return; }
  JSContextRef c = p->js; JSValueRef e = nullptr; JSStringRef s = JSStringCreateWithCFString((__bridge CFStringRef)ns(code)), u = JSStringCreateWithUTF8CString(url.c_str()); JSEvaluateScript(p->js, s, nullptr, u, 1, &e); JSStringRelease(s); JSStringRelease(u);
  if (e) { p->hook("error", {e}); } w->ready = true; if (alive(p)) connectShared(w);
}
FN(workerNew) {  // url, name, port, shared, module -> id
  Page* me = pageOf(c); Page* owner = me; Str url = S(c, n, a, 0), name = S(c, n, a, 1), key; uint64_t port = (uint64_t)D(c, n, a, 2); bool shared = B(c, n, a, 3);
  if (shared) { key = url + "|" + name; for (auto& w : gWorkers) if (w->key == key && w->parent == owner) { w->connects.push_back(port); auto q = w; soon(^{ connectShared(q); }); return NUM((double)w->id); } }
  auto w = std::make_shared<WorkerRec>(); w->id = gNextWorker++; w->parent = owner; w->key = key; w->module = B(c, n, a, 4); if (shared) w->connects.push_back(port); gWorkers.push_back(w);
  if (sv(url).starts_with("blob:") || sv(url).starts_with("data:")) { NSData* d = nil; Str mime; if (sv(url).starts_with("data:")) parseDataUrl(url, mime, d); else if (auto* b = me->blob(url)) d = b->first; soon(^{ if (!d) workerFailed(w, "The worker script was not found."); else startWorker(w, Str((const char*)d.bytes, d.length), url, name, port); }); return NUM((double)w->id); }
  Request r; r.url = url; r.dest = shared ? "sharedworker" : "worker"; r.mode = "same-origin"; r.referrer = me->url(); r.origin = originOf(me->url());
  if (originOf(url) != r.origin) { soon(^{ workerFailed(w, "Workers must come from the page's own origin."); }); return NUM((double)w->id); }
  me->net->get(r, [w, url, name, port](const Response& x, NSData* d, const Str& err) { if (!err.empty() || !x.ok()) workerFailed(w, "The worker script could not be loaded (" + (err.empty() ? std::to_string(x.status) : err) + ")."); else startWorker(w, Str((const char*)d.bytes, d.length), url, name, port); });
  return NUM((double)w->id);
}
FN(workerEnd) { uint64_t id = (uint64_t)D(c, n, a, 0); Page* me = pageOf(c); for (auto& w : std::vector(gWorkers)) if (id ? w->id == id : w->page == me) endWorker(w); return UNDEF; }  // 0: a worker closing itself
FN(workerError) { Page* me = pageOf(c); Str m = S(c, n, a, 0); for (auto w : std::vector(gWorkers)) if (w->page == me) soon(^{ workerFailed(w, m); }); return UNDEF; }
FN(importScript) {  // synchronous by definition; runs at worker start-up
  Page* me = pageOf(c); Str url = me->resolve(S(c, n, a, 0)); __block NSData* d = nil; Str mime; if (sv(url).starts_with("data:")) { NSData* q = nil; parseDataUrl(url, mime, q); d = q; } else if (sv(url).starts_with("blob:")) { if (auto* b = me->blob(url)) d = b->first; }
  else if (sv(url).starts_with("http")) { static NSURLSession* ses = [] { auto* k = NSURLSessionConfiguration.defaultSessionConfiguration; k.HTTPAdditionalHeaders = @{@"User-Agent": ns(kUserAgent)}; k.HTTPShouldSetCookies = NO; k.URLCache = nil; k.timeoutIntervalForRequest = 10; k.timeoutIntervalForResource = 10; return [NSURLSession sessionWithConfiguration:k]; }(); dispatch_semaphore_t sem = dispatch_semaphore_create(0); [[ses dataTaskWithURL:[NSURL URLWithString:ns(url)] completionHandler:^(NSData* x, NSURLResponse* r, NSError*) { if ([(NSHTTPURLResponse*)r statusCode] == 200) d = x; dispatch_semaphore_signal(sem); }] resume]; dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 11 * NSEC_PER_SEC)); }
  if (!d) return JSValueMakeBoolean(c, false); JSStringRef s = JSStringCreateWithCFString((__bridge CFStringRef)ns(sv((const char*)d.bytes, d.length))), u = JSStringCreateWithUTF8CString(url.c_str()); JSEvaluateScript(c, s, nullptr, u, 1, ex); JSStringRelease(s); JSStringRelease(u); return JSValueMakeBoolean(c, true);
}

// ---------------------------------------------------------------- locks, shared by a page and its workers
struct Lock { uint64_t id; Page* page; bool excl; JSObjectRef cb; Str name; uint64_t gen; };
static std::map<Str, std::pair<std::vector<Lock>, std::deque<Lock>>> gLocks; static uint64_t gNextLock = 1;
static void answerLock(Lock l, bool got) { soon(^{ if (!alive(l.page) || l.page->gen != l.gen) return; JSContextRef c = l.page->js; JSValueRef v = NUM(got ? (double)l.id : 0), e = nullptr; JSObjectCallAsFunction(c, l.cb, nullptr, 1, &v, &e); JSValueUnprotect(c, l.cb); if (e) l.page->hook("error", {e}); if (alive(l.page)) l.page->runInserted(); }); }
static void pumpLocks(const Str& name) { auto it = gLocks.find(name); if (it == gLocks.end()) return; auto& [held, wait] = it->second; while (!wait.empty()) { Lock l = wait.front(); bool free = held.empty() || (!l.excl && std::none_of(held.begin(), held.end(), [](auto& h) { return h.excl; })); if (!free) break; wait.pop_front(); held.push_back(l); answerLock(l, true); } if (held.empty() && wait.empty()) gLocks.erase(it); }
FN(lock) { Lock l{gNextLock++, pageOf(c), B(c, n, a, 1), (JSObjectRef)a[4], originOf(pageOf(c)->url()) + "|" + S(c, n, a, 0), pageOf(c)->gen}; JSValueProtect(c, l.cb); auto& [held, wait] = gLocks[l.name]; if (B(c, n, a, 3)) held.clear(); bool free = wait.empty() && (held.empty() || (!l.excl && std::none_of(held.begin(), held.end(), [](auto& h) { return h.excl; }))); if (B(c, n, a, 2) && !free) { answerLock(l, false); return NUM((double)l.id); } wait.push_back(l); pumpLocks(l.name); return NUM((double)l.id); }
FN(unlock) { uint64_t id = (uint64_t)D(c, n, a, 0); for (auto& [k, v] : gLocks) { auto has = [&](auto& l) { return l.id == id; }; if (auto w = std::find_if(v.second.begin(), v.second.end(), has); w != v.second.end()) { JSValueUnprotect(c, w->cb); v.second.erase(w); } else if (!std::erase_if(v.first, has)) continue; Str name = k; pumpLocks(name); break; } return UNDEF; }
FN(locks) { Str o = originOf(pageOf(c)->url()) + "|"; Vals r(c); for (auto& [k, v] : gLocks) if (k.starts_with(o) && k[o.size()]) { for (auto& l : v.first) { Vals q(c, {jsStr(c, k.substr(o.size())), JSValueMakeBoolean(c, l.excl), JSValueMakeBoolean(c, true)}); r.push_back(list(c, q)); } for (auto& l : v.second) { Vals q(c, {jsStr(c, k.substr(o.size())), JSValueMakeBoolean(c, l.excl), JSValueMakeBoolean(c, false)}); r.push_back(list(c, q)); } } return list(c, r); }

// ---------------------------------------------------------------- IndexedDB storage. Keys arrive as order-preserving hex strings.
struct Idb { sqlite3* db = nullptr; std::unordered_map<Str, sqlite3_stmt*> st; Str file; Page* writer = nullptr;
  bool exec(const char* q) { return sqlite3_exec(db, q, nullptr, nullptr, nullptr) == SQLITE_OK; }
  int64_t ask(const char* q) { sqlite3_stmt* s = nullptr; int64_t v = 0; if (sqlite3_prepare_v2(db, q, -1, &s, nullptr) == SQLITE_OK && sqlite3_step(s) == SQLITE_ROW) v = sqlite3_column_int64(s, 0); sqlite3_finalize(s); return v; }
  void tidy() { if (int64_t n = ask("PRAGMA freelist_count"); n > 256 && n * 4 > ask("PRAGMA page_count")) { exec("PRAGMA incremental_vacuum"); exec("PRAGMA wal_checkpoint(TRUNCATE)"); } }  // give deleted space back to the disk
  sqlite3_stmt* get(const Str& q) { auto& s = st[q]; if (!s && sqlite3_prepare_v2(db, q.c_str(), -1, &s, nullptr) != SQLITE_OK) { fprintf(stderr, "idb: %s in %s\n", sqlite3_errmsg(db), q.c_str()); return nullptr; } if (s) { sqlite3_reset(s); sqlite3_clear_bindings(s); } return s; }
  void close() { for (auto& [k, s] : st) sqlite3_finalize(s); st.clear(); if (db) sqlite3_close(db); db = nullptr; } };
static std::map<Str, Idb> gIdb;
static Idb* idbFor(Page* p) {
  Str o = originOf(p->url()); for (char& ch : o) if (!isalnum(ch)) ch = '_'; Str f = p->dir().empty() ? ":memory:" + o : p->dir() + "/" + o + ".sqlite"; Idb& d = gIdb[f]; if (d.db) return &d; d.file = f; bool mem = p->dir().empty(); if (!mem) [NSFileManager.defaultManager createDirectoryAtPath:ns(p->dir()) withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @0700} error:nil];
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
  if (op == "begin") { d->writer = p; return JSValueMakeBoolean(c, d->exec("BEGIN")); } if (op == "commit" || op == "rollback") { d->writer = nullptr; bool ok = d->exec(op == "commit" ? "COMMIT" : "ROLLBACK"); if (!ok && op == "commit") d->exec("ROLLBACK"); if (ok && op == "commit") d->tidy(); return JSValueMakeBoolean(c, ok); }
  if (op == "meta") { auto* s = d->get("SELECT meta FROM dbs WHERE name=?"); if (!s) return NUL; bindT(s, 1, S(c, n, a, 1)); JSValueRef r = sqlite3_step(s) == SQLITE_ROW ? jsStr(c, text(s, 0)) : NUL; sqlite3_reset(s); return r; }
  if (op == "names") { Vals r(c); auto* s = d->get("SELECT name, meta FROM dbs"); while (s && sqlite3_step(s) == SQLITE_ROW) { Vals q(c, {jsStr(c, text(s, 0)), jsStr(c, text(s, 1))}); r.push_back(list(c, q)); } if (s) sqlite3_reset(s); return list(c, r); }
  auto run = [&](sqlite3_stmt* s) { bool ok = s && sqlite3_step(s) == SQLITE_DONE; if (s) sqlite3_reset(s); return JSValueMakeBoolean(c, ok); };
  if (op == "setMeta") { auto* s = d->get("INSERT OR REPLACE INTO dbs VALUES(?,?)"); bindT(s, 1, S(c, n, a, 1)); bindT(s, 2, S(c, n, a, 2)); return run(s); } if (op == "dropMeta") { auto* s = d->get("DELETE FROM dbs WHERE name=?"); bindT(s, 1, S(c, n, a, 1)); return run(s); }
  int64_t id = (int64_t)D(c, n, a, 1);
  if (op == "put") { auto* s = d->get("INSERT OR REPLACE INTO recs VALUES(?,?,?)"); NSData* v = encodeMsg(S(c, n, a, 3), buffersArg(c, n, a, 4)); sqlite3_bind_int64(s, 1, id); bindT(s, 2, S(c, n, a, 2)); sqlite3_bind_blob64(s, 3, v.bytes, v.length, SQLITE_TRANSIENT); return run(s); }
  if (op == "ixPut") { auto* s = d->get("INSERT OR REPLACE INTO idx VALUES(?,?,?)"); sqlite3_bind_int64(s, 1, id); bindT(s, 2, S(c, n, a, 2)); bindT(s, 3, S(c, n, a, 3)); return run(s); }
  if (op == "ixDel") { auto* s = d->get("DELETE FROM idx WHERE ix=? AND pk>=? AND pk<=?"); sqlite3_bind_int64(s, 1, id); bindT(s, 2, S(c, n, a, 2)); bindT(s, 3, S(c, n, a, 3)); return run(s); }
  if (op == "del") { auto* s = d->get("DELETE FROM recs WHERE st=? AND key>=? AND key<=?"); sqlite3_bind_int64(s, 1, id); bindT(s, 2, S(c, n, a, 2)); bindT(s, 3, S(c, n, a, 3)); return run(s); }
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

// ---------------------------------------------------------------- lifecycle
void platformInstall(Page* p, JSObjectRef N) {
  JSContextRef c = p->js; if (std::find(gFamily.begin(), gFamily.end(), p) == gFamily.end()) gFamily.push_back(p);
  auto put = [&](const char* k, JSValueRef v) { JSStringRef s = JSStringCreateWithUTF8CString(k); JSObjectSetProperty(c, N, s, v, 0, nullptr); JSStringRelease(s); };
#define R(x) { JSStringRef s = JSStringCreateWithUTF8CString(#x); JSObjectSetProperty(c, N, s, JSObjectMakeFunctionWithCallback(c, s, p_##x), 0, nullptr); JSStringRelease(s); }
  R(portNew) R(portOwn) R(portPost) R(portClose) R(bcast) R(workerNew) R(workerEnd) R(workerError) R(importScript) R(lock) R(unlock) R(locks) R(idb) R(ec)
#undef R
  if (p->parent) { Vals v(c, {jsStr(c, p->worker.url), jsStr(c, p->worker.name), NUM((double)p->worker.port), JSValueMakeBoolean(c, p->worker.shared), JSValueMakeBoolean(c, p->worker.module)}); put("worker", list(c, v)); }
}
void platformTeardown(Page* p) {  // called while the script heap still exists
  for (auto& w : std::vector(gWorkers)) if (w->parent == p) endWorker(w);
  std::erase_if(gPorts, [&](auto& e) { return e.second.owner == p; }); std::vector<Str> names;
  for (auto& [k, v] : gLocks) { auto mine = [&](auto& l) { return l.page == p; }; std::erase_if(v.first, mine); std::erase_if(v.second, mine); names.push_back(k); }
  for (auto& [k, d] : gIdb) if (d.writer == p) { d.exec("ROLLBACK"); d.writer = nullptr; } for (auto& k : names) pumpLocks(k); std::erase(gFamily, p);
}
void platformClear() { for (auto& [k, d] : gIdb) { d.close(); if (!sv(d.file).starts_with(":")) for (const char* x : {"", "-wal", "-shm"}) unlink((d.file + x).c_str()); } gIdb.clear(); }
}  // namespace facet
