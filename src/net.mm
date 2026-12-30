#include "net.h"
#include <mutex>
using namespace facet;
namespace facet { const char* const kUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.5 Safari/605.1.15 Facet/0.1"; }

// URLSession has no page-initiator context for SameSite. Keep its automatic
// cookie handling disabled and select cookies explicitly for each hop.
static bool domainMatches(sv host, sv domain) {
  return host == domain || (host.size() > domain.size() && host.ends_with(domain) && host[host.size() - domain.size() - 1] == '.');
}
static Str cookieDomain(NSHTTPCookie* c) {
  Str d = toLower(str(c.domain)); if (d.starts_with('.')) d.erase(0, 1); return d;
}
static bool cookiePathMatches(NSURL* u, NSHTTPCookie* c) {
  Str p = str(u.path), d = str(c.path); if (p.empty()) p = "/"; if (d.empty()) d = "/";
  return p == d || (p.starts_with(d) && (d.ends_with('/') || (p.size() > d.size() && p[d.size()] == '/')));
}
static bool secureUrl(NSURL* u) { return [u.scheme.lowercaseString isEqual:@"https"]; }
static bool cookiePolicyAllows(NSHTTPCookie* c, bool sameSiteRequest, bool topSafe) {
  if ([c.sameSitePolicy isEqual:@"none"] && !c.secure) return false;
  if (sameSiteRequest) return true;
  if ([c.sameSitePolicy isEqual:NSHTTPCookieSameSiteStrict]) return false;
  if ([c.sameSitePolicy isEqual:@"none"]) return c.secure;
  return topSafe;  // unspecified policies default to Lax
}
static void addRequestCookies(NSHTTPCookieStorage* jar, NSMutableURLRequest* q, bool sameSiteRequest, bool topSafe) {
  [q setValue:nil forHTTPHeaderField:@"Cookie"];
  NSURL* u = q.URL; if (!u || !([u.scheme.lowercaseString isEqual:@"https"] || [u.scheme.lowercaseString isEqual:@"http"])) return;
  Str host = toLower(str(u.host)); NSMutableArray<NSHTTPCookie*>* selected = [NSMutableArray new];
  for (NSHTTPCookie* c in [jar cookiesForURL:u]) {
    if (!(host == cookieDomain(c) || ([c.domain hasPrefix:@"."] && domainMatches(host, cookieDomain(c)))) || !cookiePathMatches(u, c) || (c.secure && !secureUrl(u)) ||
        (c.expiresDate && [c.expiresDate timeIntervalSinceNow] <= 0) || !cookiePolicyAllows(c, sameSiteRequest, topSafe)) continue;
    [selected addObject:c];
  }
  // RFC 6265 sends longer paths first when names are duplicated.
  [selected sortUsingComparator:^NSComparisonResult(NSHTTPCookie* a, NSHTTPCookie* b) {
    if (a.path.length > b.path.length) return NSOrderedAscending;
    if (a.path.length < b.path.length) return NSOrderedDescending;
    return NSOrderedSame;
  }];
  if (selected.count) [q setValue:[NSHTTPCookie requestHeaderFieldsWithCookies:selected][@"Cookie"] forHTTPHeaderField:@"Cookie"];
}
static void storeCookieHeader(NSHTTPCookieStorage* jar, NSURL* u, NSString* header, bool sameSiteRequest, bool topLevel, bool script) {
  if (!u || !([u.scheme.lowercaseString isEqual:@"https"] || [u.scheme.lowercaseString isEqual:@"http"])) return;
  if (!header.length) return;
  Str host = toLower(str(u.host));
  for (NSHTTPCookie* c in [NSHTTPCookie cookiesWithResponseHeaderFields:@{@"Set-Cookie": header} forURL:u]) {
    Str d = cookieDomain(c), name = str(c.name);
    if (d.empty() || !domainMatches(host, d)) continue;
    // A domain cookie may only widen scope to a known registrable site.
    // Unknown suffixes remain host-scoped until a public suffix list is available.
    if (d != host && !sameSite("https://" + d, "https://" + host)) continue;
    if (c.secure && !secureUrl(u)) continue;
    if (script && c.HTTPOnly) continue;
    bool protectedCookie = false;
    if (script || !secureUrl(u)) for (NSHTTPCookie* old in jar.cookies) {
      if (![old.name isEqual:c.name]) continue;
      if (script && old.HTTPOnly && cookieDomain(old) == d && [old.path isEqual:c.path]) { protectedCookie = true; break; }
      // An insecure response must not overlay an existing Secure cookie.
      Str oldDomain = cookieDomain(old), path = str(c.path), oldPath = str(old.path);
      if (!secureUrl(u) && old.secure && (domainMatches(d, oldDomain) || domainMatches(oldDomain, d)) &&
          (path == oldPath || (path.starts_with(oldPath) && (oldPath.ends_with('/') || (path.size() > oldPath.size() && path[oldPath.size()] == '/'))))) {
        protectedCookie = true; break;
      }
    }
    if (protectedCookie) continue;
    if ([c.sameSitePolicy isEqual:@"none"] && !c.secure) continue;
    if (!sameSiteRequest && !topLevel && ![c.sameSitePolicy isEqual:@"none"]) continue;
    if (name.starts_with("__Secure-") && (!c.secure || !secureUrl(u))) continue;
    if (name.starts_with("__Host-") && (!c.secure || !secureUrl(u) || ![c.path isEqual:@"/"] || [c.domain hasPrefix:@"."])) continue;
    [jar setCookie:c];
  }
}
static void storeCookies(NSHTTPCookieStorage* jar, NSHTTPURLResponse* response, bool sameSiteRequest, bool topLevel) {
  NSString* header = nil;
  for (NSString* k in response.allHeaderFields) if ([k caseInsensitiveCompare:@"Set-Cookie"] == NSOrderedSame) { header = [response.allHeaderFields[k] description]; break; }
  storeCookieHeader(jar, response.URL, header, sameSiteRequest, topLevel, false);
}
static bool safeMethod(NSString* m) { return [m isEqual:@"GET"] || [m isEqual:@"HEAD"] || [m isEqual:@"OPTIONS"] || [m isEqual:@"TRACE"]; }
static bool requestCookiesAllowed(const NetClient& c, sv url) {
  return c.cookies || (c.sameOriginOnly && !c.crossOrigin && (c.origin.empty() || originOf(url) == c.origin));
}

// Use a conservative strict-origin-when-cross-origin policy. The caller can
// pass the previous hop's result to ensure redirects never restore removed
// information.
Str facet::referrerFor(sv from, sv to) {
  if (from.empty() || to.empty()) return "";
  NSURLComponents* src = [NSURLComponents componentsWithString:ns(from)];
  NSURLComponents* dst = [NSURLComponents componentsWithString:ns(to)];
  NSString* a = src.scheme.lowercaseString, *b = dst.scheme.lowercaseString;
  auto web = [](NSString* s) { return [s isEqual:@"https"] || [s isEqual:@"http"]; };
  if (!web(a) || !web(b) || !src.host.length || !dst.host.length || ([a isEqual:@"https"] && [b isEqual:@"http"])) return "";
  src.user = nil; src.password = nil; src.fragment = nil;
  if (!src.URL || !dst.URL) return "";
  Str source = str(src.URL.absoluteString), origin = originOf(source);
  if (origin != originOf(str(dst.URL.absoluteString))) return origin + "/";
  if (src.percentEncodedPath.length == 0) src.percentEncodedPath = @"/";
  return str(src.URL.absoluteString);
}

@interface FTNet : NSObject <NSURLSessionDataDelegate, NSURLSessionWebSocketDelegate> {
 @public
  NSURLSession* session; NSHTTPCookieStorage* jar; std::mutex mx;
  std::unordered_map<uint64_t, NetClient> clients; std::unordered_map<uint64_t, NSURLSessionTask*> tasks;
  std::unordered_map<uint64_t, SocketClient> sockets; std::unordered_map<uint64_t, NSURLSessionWebSocketTask*> socketTasks;
}
@end
@implementation FTNet
- (void)URLSession:(NSURLSession*)s dataTask:(NSURLSessionDataTask*)t didReceiveResponse:(NSURLResponse*)r completionHandler:(void (^)(NSURLSessionResponseDisposition))done {
  uint64_t id = t.taskIdentifier;
  Response x; std::function<void(const Response&)> cb; CFRunLoopRef target = nullptr;
  {
    std::lock_guard lk(mx);
    auto it = clients.find(id);
    if (it == clients.end()) { done(NSURLSessionResponseCancel); return; }
    const NetClient& c = it->second;
    if (c.navigation) x.referrer = c.referrer;
    if ([r isKindOfClass:NSHTTPURLResponse.class] && requestCookiesAllowed(c, str(r.URL.absoluteString)))
      storeCookies(jar, (NSHTTPURLResponse*)r, !c.crossSite, c.navigation);
    cb = it->second.onResponse; target = it->second.loop; if (target) CFRetain(target);
  }
  x.url = str(r.URL.absoluteString); x.name = str(r.suggestedFilename);
  if ([r isKindOfClass:NSHTTPURLResponse.class]) { auto* h = (NSHTTPURLResponse*)r; x.status = (int)h.statusCode; for (NSString* k in h.allHeaderFields) x.headers.push_back({toLower(str(k)), str([h.allHeaderFields[k] description])}); }
  else x.status = 200;
  postTo(target, ^{
    if (cb) cb(x);
    bool keep = false;
    { std::lock_guard lk(mx); keep = clients.count(id) > 0; }
    done(keep ? NSURLSessionResponseAllow : NSURLSessionResponseCancel);
    if (target) CFRelease(target);
  });
}
// A redirect to another site must not carry this page's address or headers along, and may not be allowed at all.
- (void)URLSession:(NSURLSession*)s task:(NSURLSessionTask*)t willPerformHTTPRedirection:(NSHTTPURLResponse*)r newRequest:(NSURLRequest*)q completionHandler:(void (^)(NSURLRequest*))done {
  uint64_t id = t.taskIdentifier;
  std::function<bool(const Str&)> onRedir; CFRunLoopRef target = nullptr; Str origin, mode; std::vector<Str> own;
  {
    std::lock_guard lk(mx);
    auto it = clients.find(id);
    if (it == clients.end()) { done(nil); return; }
    const NetClient& c = it->second;
    if (requestCookiesAllowed(c, str(r.URL.absoluteString))) storeCookies(jar, r, !c.crossSite, c.navigation);
    onRedir = it->second.onRedirect; target = it->second.loop; if (target) CFRetain(target);
    origin = it->second.origin; mode = it->second.mode; own = it->second.own;
  }
  Str to = str(q.URL.absoluteString);
  postTo(target, ^{
    if (mode == "same-origin" && originOf(to) != origin) {
      // Keep the completion callback so fetch and worker startup both settle.
      [t cancel]; done(nil); if (target) CFRelease(target); return;
    }
    if (onRedir && !onRedir(to)) {
      CFRunLoopRef rel = nullptr;
      {
        std::lock_guard lk(mx);
        if (auto it = clients.find(id); it != clients.end()) { rel = it->second.loop; clients.erase(it); }
        tasks.erase(id);
      }
      if (rel) CFRelease(rel);
      done(nil); [t cancel];
      if (target) CFRelease(target);
      return;
    }
    NSMutableURLRequest* m = [q mutableCopy]; m.HTTPShouldHandleCookies = NO;
    {
      std::lock_guard lk(mx);
      auto it = clients.find(id);
      if (it == clients.end()) { done(nil); if (target) CFRelease(target); return; }
      NetClient& c = it->second;
      if (!c.siteOrigin.empty() && !sameSite(c.siteOrigin, to)) c.crossSite = true;
      if (!c.origin.empty() && originOf(to) != c.origin) c.crossOrigin = true;
      if (!origin.empty() && originOf(to) != origin) {
        for (auto& k : own) [m setValue:nil forHTTPHeaderField:ns(k)];
        if (![[m valueForHTTPHeaderField:@"Sec-Fetch-Site"] isEqual:@"none"]) [m setValue:sameSite(origin, to) ? @"same-site" : @"cross-site" forHTTPHeaderField:@"Sec-Fetch-Site"];
        if (mode == "cors") [m setValue:ns(origin) forHTTPHeaderField:@"Origin"];
      }
      c.referrer = referrerFor(c.referrer, to);
      [m setValue:c.referrer.empty() ? nil : ns(c.referrer) forHTTPHeaderField:@"Referer"];
      addRequestCookies(requestCookiesAllowed(c, to) ? jar : nil, m, !c.crossSite, c.navigation && safeMethod(m.HTTPMethod));
    }
    done(m);
    if (target) CFRelease(target);
  });
}
- (void)URLSession:(NSURLSession*)s dataTask:(NSURLSessionDataTask*)t didReceiveData:(NSData*)d {
  uint64_t id = t.taskIdentifier;
  std::function<void(NSData*)> cb; CFRunLoopRef target = nullptr;
  {
    std::lock_guard lk(mx);
    auto it = clients.find(id); if (it == clients.end() || !it->second.onData) return;
    cb = it->second.onData; target = it->second.loop; if (target) CFRetain(target);
  }
  postTo(target, ^{ cb(d); if (target) CFRelease(target); });
}
- (void)URLSession:(NSURLSession*)s task:(NSURLSessionTask*)t didCompleteWithError:(NSError*)e {
  uint64_t id = t.taskIdentifier;
  std::function<void(const Str&)> dcb; CFRunLoopRef dt = nullptr;
  std::function<void(int, Str, bool)> scb; CFRunLoopRef st = nullptr;
  {
    std::lock_guard lk(mx);
    if (auto it = clients.find(id); it != clients.end()) { dcb = it->second.onDone; dt = it->second.loop; clients.erase(it); tasks.erase(id); }
    if (auto it = sockets.find(id); it != sockets.end()) { scb = it->second.onClose; st = it->second.loop; sockets.erase(it); socketTasks.erase(id); }
  }
  Str err = e ? str(e.localizedDescription) : Str();
  if (dt) { if (dcb) postTo(dt, ^{ dcb(err); CFRelease(dt); }); else CFRelease(dt); } else if (dcb) soon(^{ dcb(err); });
  if (st) { if (scb) postTo(st, ^{ scb(1006, err, false); CFRelease(st); }); else CFRelease(st); } else if (scb) soon(^{ scb(1006, err, false); });
}
- (void)pump:(NSURLSessionWebSocketTask*)t {
  uint64_t id = t.taskIdentifier; __weak FTNet* w = self;
  [t receiveMessageWithCompletionHandler:^(NSURLSessionWebSocketMessage* m, NSError* e) {
    FTNet* me = w; if (!me || !m) return;
    std::function<void(NSData*, bool)> cb; CFRunLoopRef target = nullptr;
    {
      std::lock_guard lk(me->mx);
      auto it = me->sockets.find(id); if (it == me->sockets.end()) return;
      cb = it->second.onMessage; target = it->second.loop; if (target) CFRetain(target);
    }
    if (cb) postTo(target, ^{
      if (m.type == NSURLSessionWebSocketMessageTypeString) cb([m.string dataUsingEncoding:NSUTF8StringEncoding], true);
      else cb(m.data, false);
      if (target) CFRelease(target);
    });
    else if (target) CFRelease(target);
    [me pump:t];
  }];
}
- (void)URLSession:(NSURLSession*)s webSocketTask:(NSURLSessionWebSocketTask*)t didOpenWithProtocol:(NSString*)p {
  uint64_t id = t.taskIdentifier;
  std::function<void(Str)> cb; CFRunLoopRef target = nullptr;
  {
    std::lock_guard lk(mx);
    auto it = sockets.find(id); if (it == sockets.end()) return;
    cb = it->second.onOpen; target = it->second.loop; if (target) CFRetain(target);
  }
  Str pr = str(p);
  postTo(target, ^{ if (cb) cb(pr); if (target) CFRelease(target); });
  [self pump:t];
}
- (void)URLSession:(NSURLSession*)s webSocketTask:(NSURLSessionWebSocketTask*)t didCloseWithCode:(NSURLSessionWebSocketCloseCode)c reason:(NSData*)r {
  uint64_t id = t.taskIdentifier;
  std::function<void(int, Str, bool)> cb; CFRunLoopRef target = nullptr;
  {
    std::lock_guard lk(mx);
    auto it = sockets.find(id); if (it == sockets.end()) return;
    cb = it->second.onClose; target = it->second.loop; sockets.erase(it); socketTasks.erase(id);
  }
  Str why = r ? Str((const char*)r.bytes, r.length) : "";
  if (target) { if (cb) postTo(target, ^{ cb((int)c, why, true); CFRelease(target); }); else CFRelease(target); } else if (cb) soon(^{ cb((int)c, why, true); });
}
@end

namespace facet {
Str Response::header(sv n) const { for (auto& [k, v] : headers) if (k == n) return v; return ""; }
Net::Net(bool eph) {
  FTNet* n = [FTNet new];
  NSURLSessionConfiguration* c = eph ? NSURLSessionConfiguration.ephemeralSessionConfiguration : NSURLSessionConfiguration.defaultSessionConfiguration;
  c.HTTPAdditionalHeaders = @{@"User-Agent": ns(kUserAgent), @"Accept-Language": [[NSLocale.preferredLanguages firstObject] stringByAppendingString:@",en;q=0.8"]};
  c.HTTPMaximumConnectionsPerHost = 8;
  if (!eph) c.URLCache = [[NSURLCache alloc] initWithMemoryCapacity:1 << 20 diskCapacity:128 << 20 directoryURL:nil];
  c.HTTPCookieAcceptPolicy = NSHTTPCookieAcceptPolicyOnlyFromMainDocumentDomain;
  n->jar = c.HTTPCookieStorage;
  c.HTTPCookieStorage = nil; c.HTTPShouldSetCookies = NO;
  n->session = [NSURLSession sessionWithConfiguration:c delegate:n delegateQueue:netQueue()];
  impl_ = n;
}
size_t Net::active() const { FTNet* n = impl_; std::lock_guard lk(n->mx); return n->clients.size(); }
void Net::clearSession() {
  FTNet* n = impl_; NSMutableArray<NSURLSessionTask*>* pending = [NSMutableArray new]; std::vector<CFRunLoopRef> loops;
  {
    std::lock_guard lk(n->mx);
    for (auto& [k, t] : n->tasks) [pending addObject:t];
    for (auto& [k, t] : n->socketTasks) [pending addObject:t];
    for (auto& [k, c] : n->clients) if (c.loop) loops.push_back(c.loop);
    for (auto& [k, c] : n->sockets) if (c.loop) loops.push_back(c.loop);
    n->tasks.clear(); n->clients.clear(); n->socketTasks.clear(); n->sockets.clear();
    for (NSHTTPCookie* c in n->jar.cookies.copy) [n->jar deleteCookie:c];
    [n->session.configuration.URLCache removeAllCachedResponses];
  }
  for (CFRunLoopRef loop : loops) CFRelease(loop);
  for (NSURLSessionTask* task in pending) [task cancel];
}
uint64_t Net::start(const Request& r, NetClient c) {
  FTNet* n = impl_; NSURL* u = [NSURL URLWithString:ns(r.url)];
  CFRunLoopRef cur = currentLoop();
  if (!u || !([u.scheme isEqual:@"https"] || [u.scheme isEqual:@"http"] || ([u.scheme isEqual:@"file"] && (r.origin.empty() || r.origin == "null" || r.referrer.starts_with("file:"))))) { postTo(cur, ^{ if (c.onDone) c.onDone("Blocked or invalid URL"); }); return 0; }
  NSMutableURLRequest* q = [NSMutableURLRequest requestWithURL:u];
  q.HTTPMethod = ns(r.method); q.HTTPBody = r.body; q.timeoutInterval = r.dest == "document" ? 40 : 120;
  bool same = r.origin.empty() || originOf(r.url) == r.origin;
  q.HTTPShouldHandleCookies = NO;
  if (!r.referrer.empty() && r.mode != "navigate") q.mainDocumentURL = [NSURL URLWithString:ns(r.referrer)]; else q.mainDocumentURL = u;
  for (auto& [k, v] : r.headers) [q setValue:ns(v) forHTTPHeaderField:ns(k)];
  auto set = [&](NSString* k, NSString* v) { if (![q valueForHTTPHeaderField:k]) [q setValue:v forHTTPHeaderField:k]; };
  set(@"Accept", r.dest == "document" ? @"text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8" : r.dest == "image" ? @"image/avif,image/webp,image/png,image/svg+xml,image/*;q=0.8,*/*;q=0.5" : r.dest == "style" ? @"text/css,*/*;q=0.1" : @"*/*");
  set(@"Sec-Fetch-Dest", ns(r.dest)); set(@"Sec-Fetch-Mode", ns(r.mode));
  set(@"Sec-Fetch-Site", r.userNavigation || r.origin.empty() ? @"none" : same ? @"same-origin" : sameSite(r.origin, r.url) ? @"same-site" : @"cross-site");
  if (r.userNavigation) set(@"Sec-Fetch-User", @"?1");
  if (r.dest == "document") set(@"Upgrade-Insecure-Requests", @"1");
  if (r.mode == "cors" && !r.origin.empty() && (!same || r.method != "GET")) set(@"Origin", ns(r.origin));
  if (r.mode == "navigate" && r.method == "POST" && !r.origin.empty()) set(@"Origin", ns(r.origin));
  c.referrer = referrerFor(r.referrer, r.url);
  [q setValue:c.referrer.empty() ? nil : ns(c.referrer) forHTTPHeaderField:@"Referer"];
  c.origin = r.origin == "null" ? "" : r.origin; c.siteOrigin = r.origin; c.mode = r.mode;
  c.navigation = r.mode == "navigate"; c.cookies = c.navigation || r.credentials == "include";
  c.sameOriginOnly = !c.cookies && r.credentials == "same-origin";
  c.crossOrigin = !r.origin.empty() && !same;
  c.crossSite = !r.origin.empty() && !sameSite(r.origin, r.url);
  c.loop = (CFRunLoopRef)CFRetain(cur);
  for (auto& [k, v] : r.headers) c.own.push_back(k);
  NSURLSessionDataTask* t = nil;
  {
    std::lock_guard lk(n->mx);
    addRequestCookies(requestCookiesAllowed(c, r.url) ? n->jar : nil, q, !c.crossSite, c.navigation && safeMethod(q.HTTPMethod));
    t = [n->session dataTaskWithRequest:q];
    t.priority = r.dest == "image" ? NSURLSessionTaskPriorityLow : NSURLSessionTaskPriorityHigh;
    n->clients[t.taskIdentifier] = std::move(c); n->tasks[t.taskIdentifier] = t;
  }
  [t resume];
  return t.taskIdentifier;
}
void Net::cancel(uint64_t id) {
  FTNet* n = impl_; NSURLSessionTask* t = nil; CFRunLoopRef rel = nullptr;
  {
    std::lock_guard lk(n->mx);
    auto it = n->tasks.find(id); if (it == n->tasks.end()) return;
    t = it->second; n->tasks.erase(it);
    if (auto c = n->clients.find(id); c != n->clients.end()) { rel = c->second.loop; n->clients.erase(c); }
  }
  if (rel) CFRelease(rel);
  [t cancel];
}
uint64_t Net::get(const Request& r, std::function<void(const Response&, NSData*, const Str&)> done, std::function<bool(const Str&)> hop) {
  if (sv(r.url).starts_with("data:")) { Str m; NSData* d = nil; bool ok = parseDataUrl(r.url, m, d); Response x; x.status = ok ? 200 : 0; x.url = r.url; x.headers = {{"content-type", m}}; done(x, d, ok ? "" : "bad data URL"); return 0; }
  auto resp = std::make_shared<Response>(); NSMutableData* buf = [NSMutableData new];
  bool keeps = r.dest == "image" || r.dest == "font";  // those are held on to, so without the buffer's spare room
  return start(r, {[resp](const Response& x) { *resp = x; }, [buf](NSData* d) { [buf appendData:d]; }, [=](const Str& e) { done(*resp, keeps ? [NSData dataWithBytes:buf.bytes length:buf.length] : buf, e); }, hop});
}
uint64_t Net::openSocket(const Str& url, const std::vector<Str>& ps, const Str& origin, SocketClient c) {
  FTNet* n = impl_; NSURL* u = [NSURL URLWithString:ns(url)]; if (!u || !([u.scheme.lowercaseString isEqual:@"ws"] || [u.scheme.lowercaseString isEqual:@"wss"])) return 0;
  NSMutableURLRequest* q = [NSMutableURLRequest requestWithURL:u];
  q.HTTPShouldHandleCookies = NO;
  [q setValue:ns(origin) forHTTPHeaderField:@"Origin"];
  NSURLComponents* k = [NSURLComponents componentsWithURL:u resolvingAgainstBaseURL:NO]; k.scheme = [u.scheme isEqual:@"wss"] ? @"https" : @"http";
  NSMutableURLRequest* cookieRequest = [NSMutableURLRequest requestWithURL:k.URL];
  if (!ps.empty()) { Str j; for (auto& p : ps) j += (j.empty() ? "" : ", ") + p; [q setValue:ns(j) forHTTPHeaderField:@"Sec-WebSocket-Protocol"]; }
  c.loop = (CFRunLoopRef)CFRetain(currentLoop());
  NSURLSessionWebSocketTask* t = nil;
  {
    std::lock_guard lk(n->mx);
    addRequestCookies(n->jar, cookieRequest, sameSite(origin, str(k.URL.absoluteString)), false);
    if (NSString* ck = [cookieRequest valueForHTTPHeaderField:@"Cookie"]) [q setValue:ck forHTTPHeaderField:@"Cookie"];
    t = [n->session webSocketTaskWithRequest:q]; t.maximumMessageSize = 64 << 20;
    n->sockets[t.taskIdentifier] = std::move(c); n->socketTasks[t.taskIdentifier] = t;
  }
  [t resume]; return t.taskIdentifier;
}
void Net::sendSocket(uint64_t id, NSData* d, bool text) {
  FTNet* n = impl_; NSURLSessionWebSocketTask* t = nil;
  { std::lock_guard lk(n->mx); auto it = n->socketTasks.find(id); if (it == n->socketTasks.end()) return; t = it->second; }
  NSURLSessionWebSocketMessage* m = text ? [[NSURLSessionWebSocketMessage alloc] initWithString:[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] ?: @""] : [[NSURLSessionWebSocketMessage alloc] initWithData:d];
  [t sendMessage:m completionHandler:^(NSError*) {}];
}
void Net::closeSocket(uint64_t id, int code, const Str& reason) {
  FTNet* n = impl_; NSURLSessionWebSocketTask* t = nil; std::function<void(int, Str, bool)> cb; CFRunLoopRef target = nullptr;
  {
    std::lock_guard lk(n->mx);
    auto it = n->socketTasks.find(id); if (it == n->socketTasks.end()) return;
    t = it->second; n->socketTasks.erase(it);
    if (auto c = n->sockets.find(id); c != n->sockets.end()) { cb = c->second.onClose; target = c->second.loop; n->sockets.erase(c); }
  }
  [t cancelWithCloseCode:(NSURLSessionWebSocketCloseCode)code reason:[ns(reason) dataUsingEncoding:NSUTF8StringEncoding]];
  Str why = reason;
  if (target) { if (cb) postTo(target, ^{ cb(code, why, true); CFRelease(target); }); else CFRelease(target); } else if (cb) soon(^{ cb(code, why, true); });
}
void Net::dropSocket(uint64_t id) {
  FTNet* n = impl_; NSURLSessionWebSocketTask* t = nil; CFRunLoopRef rel = nullptr;
  {
    std::lock_guard lk(n->mx);
    auto it = n->socketTasks.find(id); if (it == n->socketTasks.end()) return;
    t = it->second; n->socketTasks.erase(it);
    if (auto c = n->sockets.find(id); c != n->sockets.end()) { rel = c->second.loop; n->sockets.erase(c); }
  }
  if (rel) CFRelease(rel);
  [t cancelWithCloseCode:NSURLSessionWebSocketCloseCodeGoingAway reason:nil];
}
Str Net::cookies(const Str& url) {
  FTNet* n = impl_; NSURL* u = [NSURL URLWithString:ns(url)]; Str r;
  if (!u || !([u.scheme.lowercaseString isEqual:@"https"] || [u.scheme.lowercaseString isEqual:@"http"])) return r;
  std::lock_guard lk(n->mx);
  Str host = toLower(str(u.host));
  for (NSHTTPCookie* c in [n->jar cookiesForURL:u]) {
    if (c.HTTPOnly || !(host == cookieDomain(c) || ([c.domain hasPrefix:@"."] && domainMatches(host, cookieDomain(c)))) ||
        !cookiePathMatches(u, c) || (c.secure && !secureUrl(u))) continue;
    r += (r.empty() ? "" : "; ") + str(c.name) + "=" + str(c.value);
  }
  return r;
}
void Net::setCookie(const Str& url, sv h) {
  FTNet* n = impl_; NSURL* u = [NSURL URLWithString:ns(url)]; if (!u) return;
  std::lock_guard lk(n->mx);
  storeCookieHeader(n->jar, u, ns(h), true, true, true);
}

Str resolveUrl(sv base, sv rel) {
  rel = trim(rel);
  if (rel.starts_with("data:") || rel.starts_with("blob:") || rel.starts_with("javascript:") || rel.starts_with("about:")) return Str(rel);
  size_t sc = rel.find_first_of(":/?#\\"); bool own = sc != sv::npos && rel[sc] == ':'; Str scheme = own ? toLower(rel.substr(0, sc)) : ""; bool web = own ? scheme == "http" || scheme == "https" : base.starts_with("http"), tail = false;  // in web addresses \ means /
  Str clean; for (unsigned char c : rel) { if (c == '?' || c == '#') tail = true; if (c == '\\' && web && !tail) { clean += '/'; continue; } if (c == '\n' || c == '\r' || c == '\t') continue; if (c <= ' ' || c >= 0x7F || c == '"' || c == '<' || c == '>' || c == '`' || c == '{' || c == '}' || c == '|' || c == '\\' || c == '^') { char b[4]; snprintf(b, 4, "%%%02X", c); clean += b; } else clean += (char)c; }
  size_t fr = clean.find('#'); if (fr != Str::npos) for (size_t i = fr + 1; (i = clean.find('#', i)) != Str::npos;) clean.replace(i, 1, "%23");
  NSURL* b = [NSURL URLWithString:ns(base)], *u = [NSURL URLWithString:ns(clean) relativeToURL:b]; NSURL* a = u.absoluteURL;
  if (!a) return clean;
  if (a.host && !a.path.length && ([a.scheme isEqual:@"https"] || [a.scheme isEqual:@"http"])) { NSURLComponents* c = [NSURLComponents componentsWithURL:a resolvingAgainstBaseURL:NO]; c.percentEncodedPath = @"/"; return str(c.string); }
  return str(a.standardizedURL.absoluteString ?: a.absoluteString);
}
Str originOf(sv url) { size_t p = url.find("://"); if (p == sv::npos || url.starts_with("file:")) return "null"; size_t e = url.find_first_of("/?#", p + 3); Str o = toLower(url.substr(0, e));
  if (size_t a = o.rfind('@'); a != Str::npos && a > p) o.erase(p + 3, a - p - 2);  // a name and password are not part of it
  if (o.starts_with("https:") && o.ends_with(":443")) o.resize(o.size() - 4); if (o.starts_with("http:") && o.ends_with(":80")) o.resize(o.size() - 3); return o; }
Str hostOf(sv url) {
  Str o = originOf(url); size_t p = o.find("://"); if (p == Str::npos) return ""; o = o.substr(p + 3);
  if (o.starts_with('[')) { size_t end = o.find(']'); return end == Str::npos ? "" : o.substr(0, end + 1); }
  size_t c = o.rfind(':'); return c == Str::npos ? o : o.substr(0, c);
}
bool sameSite(sv a, sv b) {
  // Schemeful sites. Keep unknown suffixes host-scoped rather than assuming
  // that the last two labels identify a registrable domain (e.g. co.uk).
  auto site = [](sv u) -> Str {
    Str o = originOf(u), h = hostOf(u); size_t p = o.find("://");
    if (p == Str::npos || h.empty()) return "";
    static constexpr sv known[] = {"facebook.com", "facebook.net", "fb.com", "fbcdn.net", "fbsbx.com", "messenger.com", "instagram.com"};
    for (sv d : known) if (domainMatches(h, d)) { h = Str(d); break; }
    return o.substr(0, p) + "://" + h;
  };
  Str x = site(a); return !x.empty() && x == site(b);
}
bool parseDataUrl(sv u, Str& mime, NSData* __strong& out) {
  if (!u.starts_with("data:")) return false; size_t c = u.find(','); if (c == sv::npos) return false;
  sv meta = u.substr(5, c - 5), body = u.substr(c + 1); bool b64 = meta.ends_with(";base64"); if (b64) meta.remove_suffix(7); mime = meta.empty() ? "text/plain" : Str(meta);
  Str dec; if (body.find('%') != sv::npos) { for (size_t i = 0; i < body.size(); i++) { if (body[i] == '%' && i + 2 < body.size() && isxdigit(body[i + 1]) && isxdigit(body[i + 2])) { dec += (char)strtol(Str(body.substr(i + 1, 2)).c_str(), nullptr, 16); i += 2; } else dec += body[i]; } body = dec; }
  out = b64 ? [[NSData alloc] initWithBase64EncodedString:ns(body) options:NSDataBase64DecodingIgnoreUnknownCharacters] : [NSData dataWithBytes:body.data() length:body.size()]; return out != nil;
}
}  // namespace facet
