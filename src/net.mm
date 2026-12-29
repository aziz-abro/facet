#include "net.h"
using namespace facet;
namespace facet { const char* const kUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.5 Safari/605.1.15 Facet/0.1"; }

@interface FTNet : NSObject <NSURLSessionDataDelegate, NSURLSessionWebSocketDelegate> {
 @public
  NSURLSession* session; NSHTTPCookieStorage* jar;
  std::unordered_map<uint64_t, NetClient> clients; std::unordered_map<uint64_t, NSURLSessionTask*> tasks;
  std::unordered_map<uint64_t, SocketClient> sockets; std::unordered_map<uint64_t, NSURLSessionWebSocketTask*> socketTasks;
}
@end
@implementation FTNet
- (void)URLSession:(NSURLSession*)s dataTask:(NSURLSessionDataTask*)t didReceiveResponse:(NSURLResponse*)r completionHandler:(void (^)(NSURLSessionResponseDisposition))done {
  if (!onEngine()) { engineSync(^{ [self URLSession:s dataTask:t didReceiveResponse:r completionHandler:done]; }); return; }
  auto it = clients.find(t.taskIdentifier);
  if (it != clients.end()) {
    Response x; x.url = str(r.URL.absoluteString); x.name = str(r.suggestedFilename);
    if ([r isKindOfClass:NSHTTPURLResponse.class]) { auto* h = (NSHTTPURLResponse*)r; x.status = (int)h.statusCode; for (NSString* k in h.allHeaderFields) x.headers.push_back({toLower(str(k)), str([h.allHeaderFields[k] description])}); }
    else x.status = 200;
    auto cb = it->second.onResponse; if (cb) cb(x);
  }
  done(clients.count(t.taskIdentifier) ? NSURLSessionResponseAllow : NSURLSessionResponseCancel);
}
// A redirect to another site must not carry this page's address or headers along, and may not be allowed at all.
- (void)URLSession:(NSURLSession*)s task:(NSURLSessionTask*)t willPerformHTTPRedirection:(NSHTTPURLResponse*)r newRequest:(NSURLRequest*)q completionHandler:(void (^)(NSURLRequest*))done {
  if (!onEngine()) { engineSync(^{ [self URLSession:s task:t willPerformHTTPRedirection:r newRequest:q completionHandler:done]; }); return; }
  auto it = clients.find(t.taskIdentifier); if (it == clients.end()) { done(sockets.count(t.taskIdentifier) ? q : nil); return; } NetClient& c = it->second; Str to = str(q.URL.absoluteString);
  if (c.onRedirect) { auto cb = c.onRedirect; if (!cb(to)) { clients.erase(t.taskIdentifier); tasks.erase(t.taskIdentifier); done(nil); [t cancel]; return; } if (!clients.count(t.taskIdentifier)) { done(nil); return; } }
  if (c.origin.empty() || originOf(to) == c.origin) { done(q); return; }
  NSMutableURLRequest* m = [q mutableCopy]; for (auto& k : c.own) [m setValue:nil forHTTPHeaderField:ns(k)];
  if ([m valueForHTTPHeaderField:@"Referer"]) [m setValue:ns(c.origin + "/") forHTTPHeaderField:@"Referer"];
  if (![[m valueForHTTPHeaderField:@"Sec-Fetch-Site"] isEqual:@"none"]) [m setValue:sameSite(c.origin, to) ? @"same-site" : @"cross-site" forHTTPHeaderField:@"Sec-Fetch-Site"];
  if (c.mode == "cors") [m setValue:ns(c.origin) forHTTPHeaderField:@"Origin"]; if (!c.cookies) m.HTTPShouldHandleCookies = NO; done(m);
}
- (void)URLSession:(NSURLSession*)s dataTask:(NSURLSessionDataTask*)t didReceiveData:(NSData*)d {
  if (!onEngine()) { engineSync(^{ [self URLSession:s dataTask:t didReceiveData:d]; }); return; }
  auto it = clients.find(t.taskIdentifier); if (it != clients.end() && it->second.onData) { auto cb = it->second.onData; cb(d); }
}
- (void)URLSession:(NSURLSession*)s task:(NSURLSessionTask*)t didCompleteWithError:(NSError*)e {
  if (!onEngine()) { engineSync(^{ [self URLSession:s task:t didCompleteWithError:e]; }); return; }
  uint64_t id = t.taskIdentifier;
  if (auto it = clients.find(id); it != clients.end()) { auto cb = it->second.onDone; clients.erase(it); tasks.erase(id); if (cb) cb(e ? str(e.localizedDescription) : Str()); }
  if (auto it = sockets.find(id); it != sockets.end()) { auto cb = it->second.onClose; sockets.erase(it); socketTasks.erase(id); if (cb) cb(1006, e ? str(e.localizedDescription) : "", false); }
}
- (void)pump:(NSURLSessionWebSocketTask*)t {
  uint64_t id = t.taskIdentifier; __weak FTNet* w = self;
  [t receiveMessageWithCompletionHandler:^(NSURLSessionWebSocketMessage* m, NSError* e) {
    soon(^{ FTNet* me = w; if (!me || !m) return; auto it = me->sockets.find(id); if (it == me->sockets.end()) return; auto cb = it->second.onMessage;
      if (cb) { if (m.type == NSURLSessionWebSocketMessageTypeString) cb([m.string dataUsingEncoding:NSUTF8StringEncoding], true); else cb(m.data, false); } [me pump:t]; }); }];
}
- (void)URLSession:(NSURLSession*)s webSocketTask:(NSURLSessionWebSocketTask*)t didOpenWithProtocol:(NSString*)p {
  if (!onEngine()) { engineSync(^{ [self URLSession:s webSocketTask:t didOpenWithProtocol:p]; }); return; }
  auto it = sockets.find(t.taskIdentifier); if (it != sockets.end()) { auto cb = it->second.onOpen; if (cb) cb(str(p)); [self pump:t]; } }
- (void)URLSession:(NSURLSession*)s webSocketTask:(NSURLSessionWebSocketTask*)t didCloseWithCode:(NSURLSessionWebSocketCloseCode)c reason:(NSData*)r {
  if (!onEngine()) { engineSync(^{ [self URLSession:s webSocketTask:t didCloseWithCode:c reason:r]; }); return; }
  uint64_t id = t.taskIdentifier; auto it = sockets.find(id); if (it == sockets.end()) return; auto cb = it->second.onClose; sockets.erase(it); socketTasks.erase(id); if (cb) cb((int)c, r ? Str((const char*)r.bytes, r.length) : "", true);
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
  n->session = [NSURLSession sessionWithConfiguration:c delegate:n delegateQueue:netQueue()];
  impl_ = n;
}
size_t Net::active() const { return ((FTNet*)impl_)->clients.size(); }
void Net::clearSession() { FTNet* n = impl_; for (auto& [k, t] : std::unordered_map(n->socketTasks)) dropSocket(k); for (NSHTTPCookie* c in n->jar.cookies.copy) [n->jar deleteCookie:c]; [n->session.configuration.URLCache removeAllCachedResponses]; }
uint64_t Net::start(const Request& r, NetClient c) {
  FTNet* n = impl_; NSURL* u = [NSURL URLWithString:ns(r.url)];
  if (!u || !([u.scheme isEqual:@"https"] || [u.scheme isEqual:@"http"] || ([u.scheme isEqual:@"file"] && (r.origin.empty() || r.origin == "null" || r.referrer.starts_with("file:"))))) { soon(^{ if (c.onDone) c.onDone("Blocked or invalid URL"); }); return 0; }
  NSMutableURLRequest* q = [NSMutableURLRequest requestWithURL:u];
  q.HTTPMethod = ns(r.method); q.HTTPBody = r.body; q.timeoutInterval = r.dest == "document" ? 40 : 120;
  bool same = r.origin.empty() || originOf(r.url) == r.origin;
  q.HTTPShouldHandleCookies = r.mode == "navigate" || r.credentials == "include" || (r.credentials != "omit" && (same || r.mode == "no-cors"));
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
  if (!r.referrer.empty() && r.referrer.starts_with("http")) set(@"Referer", same ? ns(sv(r.referrer).substr(0, r.referrer.find('#'))) : ns(r.origin + "/"));
  NSURLSessionDataTask* t = [n->session dataTaskWithRequest:q];
  t.priority = r.dest == "image" ? NSURLSessionTaskPriorityLow : NSURLSessionTaskPriorityHigh;
  c.origin = r.origin == "null" ? "" : r.origin; c.mode = r.mode; c.cookies = r.mode != "cors" || r.credentials == "include"; for (auto& [k, v] : r.headers) c.own.push_back(k);
  n->clients[t.taskIdentifier] = std::move(c); n->tasks[t.taskIdentifier] = t; [t resume];
  return t.taskIdentifier;
}
void Net::cancel(uint64_t id) { FTNet* n = impl_; auto it = n->tasks.find(id); if (it == n->tasks.end()) return; NSURLSessionTask* t = it->second; n->tasks.erase(it); n->clients.erase(id); [t cancel]; }
uint64_t Net::get(const Request& r, std::function<void(const Response&, NSData*, const Str&)> done, std::function<bool(const Str&)> hop) {
  if (sv(r.url).starts_with("data:")) { Str m; NSData* d = nil; bool ok = parseDataUrl(r.url, m, d); Response x; x.status = ok ? 200 : 0; x.url = r.url; x.headers = {{"content-type", m}}; done(x, d, ok ? "" : "bad data URL"); return 0; }
  auto resp = std::make_shared<Response>(); NSMutableData* buf = [NSMutableData new];
  bool keeps = r.dest == "image" || r.dest == "font";  // those are held on to, so without the buffer's spare room
  return start(r, {[resp](const Response& x) { *resp = x; }, [buf](NSData* d) { [buf appendData:d]; }, [=](const Str& e) { done(*resp, keeps ? [NSData dataWithBytes:buf.bytes length:buf.length] : buf, e); }, hop});
}
uint64_t Net::openSocket(const Str& url, const std::vector<Str>& ps, const Str& origin, SocketClient c) {
  FTNet* n = impl_; NSURL* u = [NSURL URLWithString:ns(url)]; if (!u) return 0;
  NSMutableURLRequest* q = [NSMutableURLRequest requestWithURL:u];
  [q setValue:ns(origin) forHTTPHeaderField:@"Origin"];
  NSURLComponents* k = [NSURLComponents componentsWithURL:u resolvingAgainstBaseURL:NO]; k.scheme = [u.scheme isEqual:@"wss"] ? @"https" : @"http";
  if (NSString* ck = [NSHTTPCookie requestHeaderFieldsWithCookies:[n->jar cookiesForURL:k.URL] ?: @[]][@"Cookie"]) [q setValue:ck forHTTPHeaderField:@"Cookie"];
  if (!ps.empty()) { Str j; for (auto& p : ps) j += (j.empty() ? "" : ", ") + p; [q setValue:ns(j) forHTTPHeaderField:@"Sec-WebSocket-Protocol"]; }
  NSURLSessionWebSocketTask* t = [n->session webSocketTaskWithRequest:q]; t.maximumMessageSize = 64 << 20;
  n->sockets[t.taskIdentifier] = std::move(c); n->socketTasks[t.taskIdentifier] = t; [t resume]; return t.taskIdentifier;
}
void Net::sendSocket(uint64_t id, NSData* d, bool text) { FTNet* n = impl_; auto it = n->socketTasks.find(id); if (it == n->socketTasks.end()) return; NSURLSessionWebSocketMessage* m = text ? [[NSURLSessionWebSocketMessage alloc] initWithString:[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] ?: @""] : [[NSURLSessionWebSocketMessage alloc] initWithData:d]; [it->second sendMessage:m completionHandler:^(NSError*) {}]; }
void Net::closeSocket(uint64_t id, int code, const Str& reason) {
  FTNet* n = impl_; auto it = n->socketTasks.find(id); if (it == n->socketTasks.end()) return; [it->second cancelWithCloseCode:(NSURLSessionWebSocketCloseCode)code reason:[ns(reason) dataUsingEncoding:NSUTF8StringEncoding]];
  auto c = n->sockets.find(id); auto cb = c->second.onClose; n->sockets.erase(c); n->socketTasks.erase(id); Str why = reason; if (cb) soon(^{ cb(code, why, true); });  // a block would keep only the reference
}
void Net::dropSocket(uint64_t id) { FTNet* n = impl_; auto it = n->socketTasks.find(id); if (it == n->socketTasks.end()) return; NSURLSessionWebSocketTask* t = it->second; n->sockets.erase(id); n->socketTasks.erase(id); [t cancelWithCloseCode:NSURLSessionWebSocketCloseCodeGoingAway reason:nil]; }
Str Net::cookies(const Str& url) { FTNet* n = impl_; NSURL* u = [NSURL URLWithString:ns(url)]; Str r; for (NSHTTPCookie* c in u ? [n->jar cookiesForURL:u] : @[]) if (!c.HTTPOnly) r += (r.empty() ? "" : "; ") + str(c.name) + "=" + str(c.value); return r; }
void Net::setCookie(const Str& url, sv h) { FTNet* n = impl_; NSURL* u = [NSURL URLWithString:ns(url)]; if (!u) return; for (NSHTTPCookie* c in [NSHTTPCookie cookiesWithResponseHeaderFields:@{@"Set-Cookie": ns(h)} forURL:u]) if (!c.HTTPOnly) [n->jar setCookie:c]; }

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
Str hostOf(sv url) { Str o = originOf(url); size_t p = o.find("://"); if (p == Str::npos) return ""; o = o.substr(p + 3); size_t c = o.rfind(':'); return c == Str::npos ? o : o.substr(0, c); }
bool sameSite(sv a, sv b) { auto site = [](sv u) { Str h = hostOf(u); size_t d = h.rfind('.'); if (d == Str::npos || d == 0) return h; d = h.rfind('.', d - 1); return d == Str::npos ? h : h.substr(d + 1); }; return site(a) == site(b); }
bool parseDataUrl(sv u, Str& mime, NSData* __strong& out) {
  if (!u.starts_with("data:")) return false; size_t c = u.find(','); if (c == sv::npos) return false;
  sv meta = u.substr(5, c - 5), body = u.substr(c + 1); bool b64 = meta.ends_with(";base64"); if (b64) meta.remove_suffix(7); mime = meta.empty() ? "text/plain" : Str(meta);
  Str dec; if (body.find('%') != sv::npos) { for (size_t i = 0; i < body.size(); i++) { if (body[i] == '%' && i + 2 < body.size() && isxdigit(body[i + 1]) && isxdigit(body[i + 2])) { dec += (char)strtol(Str(body.substr(i + 1, 2)).c_str(), nullptr, 16); i += 2; } else dec += body[i]; } body = dec; }
  out = b64 ? [[NSData alloc] initWithBase64EncodedString:ns(body) options:NSDataBase64DecodingIgnoreUnknownCharacters] : [NSData dataWithBytes:body.data() length:body.size()]; return out != nil;
}
}  // namespace facet
