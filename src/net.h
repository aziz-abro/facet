// Facet networking on URLSession. Sends an honest user agent and truthful Sec-Fetch metadata.
#pragma once
#include "base.h"
#include "loop.h"
#import <Foundation/Foundation.h>
namespace facet {
extern const char* const kUserAgent;
struct Request {
  Str url, method = "GET", dest = "empty", mode = "cors", credentials = "same-origin", referrer, origin;
  std::vector<std::pair<Str, Str>> headers;
  NSData* body = nil;
  bool userNavigation = false;
};
struct Response { int status = 0; Str url, error, name, referrer; std::vector<std::pair<Str, Str>> headers; bool ok() const { return status >= 200 && status < 300; } Str header(sv name) const; };
struct NetClient {
  std::function<void(const Response&)> onResponse;
  std::function<void(NSData*)> onData;              // chunks, in order
  std::function<void(const Str& error)> onDone;     // empty = success
  std::function<bool(const Str& url)> onRedirect;   // false: do not go there
  CFRunLoopRef loop = nullptr;                      // retained by Net::start
  Str origin, mode, siteOrigin, referrer; bool cookies = true, sameOriginOnly = false, navigation = false, crossSite = false, crossOrigin = false; std::vector<Str> own;  // redirect cookie and header context
};
struct SocketClient { std::function<void(Str protocol)> onOpen; std::function<void(NSData*, bool text)> onMessage; std::function<void(int code, Str reason, bool clean)> onClose; CFRunLoopRef loop = nullptr; };
class Net {
 public:
  explicit Net(bool ephemeral);
  uint64_t start(const Request& r, NetClient c);
  void cancel(uint64_t id);
  uint64_t get(const Request& r, std::function<void(const Response&, NSData*, const Str& err)> done, std::function<bool(const Str&)> onRedirect = {});
  uint64_t openSocket(const Str& url, const std::vector<Str>& protocols, const Str& origin, SocketClient c);
  void sendSocket(uint64_t id, NSData* d, bool text);
  void closeSocket(uint64_t id, int code, const Str& reason); void dropSocket(uint64_t id);  // drop: without telling anyone
  Str cookies(const Str& url);                      // document.cookie (no HttpOnly)
  void setCookie(const Str& url, sv header);
  void clearSession();
  size_t active() const;
 private:
  id impl_;
};
Str resolveUrl(sv base, sv rel);
Str referrerFor(sv from, sv to);
Str originOf(sv url);
Str hostOf(sv url);
bool sameSite(sv a, sv b);
bool parseDataUrl(sv url, Str& mime, NSData* __strong& out);
inline NSString* ns(sv s) { NSString* r = [[NSString alloc] initWithBytes:s.data() length:s.size() encoding:NSUTF8StringEncoding]; return r ?: [[NSString alloc] initWithBytes:s.data() length:s.size() encoding:NSISOLatin1StringEncoding]; }
inline Str str(NSString* s) { return s ? Str(s.UTF8String ?: "", [s lengthOfBytesUsingEncoding:NSUTF8StringEncoding]) : Str(); }
}
