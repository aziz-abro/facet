// Facet.app: an AppKit window around one facet::Page.
#include "../src/media.h"
#include "../src/tiles.h"
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <UserNotifications/UserNotifications.h>
#include <Carbon/Carbon.h>
#include <Network/Network.h>
#include <dlfcn.h>
#include <mach/mach.h>
#include <malloc/malloc.h>
#include <sys/resource.h>
#include <atomic>
#include <mutex>
using namespace facet;

static NSString* const kHome = @"https://www.facebook.com/";
static NSString* resolveTestPath(const char* p, NSString* bucket, bool perPid = false) {
  if (!p) return nil;
  NSString* s = @(p);
  if ([s isEqual:@"@temp"] || [s hasPrefix:@"@temp/"]) {
    NSString* base = [NSTemporaryDirectory() stringByAppendingPathComponent:perPid ? [NSString stringWithFormat:@"%@-%d", bucket, getpid()] : bucket];
    NSString* sub = s.length > 6 ? [s substringFromIndex:6] : @"";
    NSString* full = sub.length ? [base stringByAppendingPathComponent:sub] : base;
    NSString* dir = [full.pathExtension length] && !perPid ? [full stringByDeletingLastPathComponent] : full;
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @0700} error:nil];
    return full;
  }
  return s;
}
static NSString* supportDir() {
  static NSString* d;
  if (!d) {
    const char* p = getenv("FACET_PROFILE");
    d = p ? resolveTestPath(p, @"facet-profile", true) : [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject stringByAppendingPathComponent:@"Facet"];
    [NSFileManager.defaultManager createDirectoryAtPath:d withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @0700} error:nil];
  }
  return d;
}

// Test aids work only together with a throwaway profile, so they can never touch the real one.
static bool testing() { static bool t = getenv("FACET_PROFILE") != nullptr; return t; }
static const char* aid(const char* name) { return testing() ? getenv(name) : nullptr; }
// Facet only browses Facebook's own sites; anything else belongs in the default browser.
static bool isHome(const Str& url) {
  if (url == "about:blank") return true;
  if (url.find_first_of("\\\r\n\t") != Str::npos) return false;
  NSURL* x = [NSURL URLWithString:ns(url)]; if (!x || x.user || x.password) return false;  // read the way the network will read it
  Str h = str(x.host.lowercaseString), s = str(x.scheme.lowercaseString); if (aid("FACET_ALLOW_LOCAL") && ((s == "http" && h == "127.0.0.1") || s == "file")) return true;
  if (s != "https" || (x.port && x.port.intValue != 443)) return false;
  if (h == "l.facebook.com" || h == "lm.facebook.com") return false;  // link shims lead elsewhere
  for (sv d : {sv("facebook.com"), sv("messenger.com"), sv("fb.com"), sv("m.me"), sv("fb.me"), sv("fb.watch"), sv("meta.com")}) if (h == d || (h.size() > d.size() && h.ends_with(d) && h[h.size() - d.size() - 1] == '.')) return true;
  return false;
}

// The location sheet accepts copied links and Facebook-relative paths. Keep
// test-only file URLs and arbitrary URL schemes out of this entry point.
static NSString* facebookLink(NSString* input) {
  NSString* s = [input stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
  if (!s.length || [s hasPrefix:@"//"] || [s rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].length || [s containsString:@"\\"]) return nil;
  if ([s hasPrefix:@"/"]) s = [@"https://www.facebook.com" stringByAppendingString:s];
  else if (![s containsString:@"://"]) s = [@"https://" stringByAppendingString:s];
  NSURLComponents* c = [NSURLComponents componentsWithString:s];
  if (![c.scheme.lowercaseString isEqual:@"https"] || !c.host.length || c.user || c.password) return nil;
  c.scheme = @"https";
  if (!c.path.length) c.path = @"/";
  NSString* url = c.URL.absoluteString;
  return url && isHome(str(url)) ? url : nil;
}

// Facebook wraps many outbound links. Show the destination host in the
// preview, without changing the URL used when the link is opened.
static NSString* linkPreview(NSString* url) {
  NSURLComponents* c = [NSURLComponents componentsWithString:url];
  NSString* host = c.host.lowercaseString;
  if (([host isEqual:@"l.facebook.com"] || [host isEqual:@"lm.facebook.com"]) && [c.path isEqual:@"/l.php"]) {
    for (NSURLQueryItem* item in c.queryItems) if ([item.name isEqual:@"u"] && item.value.length) {
      NSURLComponents* dest = [NSURLComponents componentsWithString:item.value];
      if (dest.host.length && [@[@"https", @"http"] containsObject:dest.scheme.lowercaseString ?: @""])
        return [NSString stringWithFormat:@"%@ → %@", host, dest.host.lowercaseString];
    }
  }
  if (!host.length) return @"";
  if (c.port) host = [host stringByAppendingFormat:@":%@", c.port];
  NSString* path = c.percentEncodedPath;
  return !path.length || [path isEqual:@"/"] ? host : [host stringByAppendingString:path];
}

static int selectedPlace(NSString* address) {
  NSURLComponents* url = [NSURLComponents componentsWithString:address];
  NSString* host = url.host.lowercaseString;
  if ([host isEqual:@"messenger.com"] || [host hasSuffix:@".messenger.com"] || [host isEqual:@"m.me"]) return 2;
  NSString* p = url.path;
  if (!host.length || !p) return -1;
  if ([p isEqual:@"/"] || [p isEqual:@"/home.php"]) return 0;
  NSArray* parts = [p componentsSeparatedByString:@"/"];
  NSString* first = parts.count > 1 ? parts[1] : @"";
  if ([first isEqual:@"reel"] || [first isEqual:@"reels"]) return 1;
  if ([first isEqual:@"messages"]) return 2;
  if ([first isEqual:@"notifications"]) return 3;
  return -1;
}

// ---- compatibility log: which web features were missing and which script errors occurred. Never page text, addresses' queries, ids or tokens.
struct CompatLog {
  NSString* path = [supportDir() stringByAppendingPathComponent:@"compatibility.log"]; std::map<Str, int> seen;
  // Logs from early versions could quote page text: one without this first line is thrown away.
  static NSData* head() { return [@"Facet compatibility log 2\n" dataUsingEncoding:NSUTF8StringEncoding]; }
  CompatLog() { NSFileHandle* h = [NSFileHandle fileHandleForReadingAtPath:path]; if (h && ![[h readDataOfLength:head().length] isEqual:head()]) forget(); [h closeFile]; }
  // Error messages and stack frames belong to the website. Even a normal
  // TypeError can quote the contents of a message, so retain categories only.
  static Str plain(sv m) {
    m = m.substr(0, 1500);
    auto numeric = [](sv s, size_t limit) {
      size_t n = s.find_first_not_of("0123456789");
      if (n == sv::npos) n = s.size();
      return n && n <= limit ? Str(s.substr(0, n)) : Str();
    };
    constexpr sv react = "Minified React error #";
    if (size_t n = m.find(react); n != sv::npos) {
      Str code = numeric(m.substr(n + react.size()), 4);
      if (!code.empty()) return Str(react) + code;
    }
    if (m.starts_with("HTTP ")) {
      Str code = numeric(m.substr(5), 3);
      if (code.size() == 3) return "HTTP " + code;
    }
    if (m.starts_with("Failed to load ")) return "Resource load failed";
    if (m.starts_with("Blocked by CORS")) return "Blocked by CORS";
    constexpr sv rejection = "Unhandled rejection: ";
    bool rejected = m.starts_with(rejection);
    if (rejected) m.remove_prefix(rejection.size());
    Str kind = rejected ? "Unhandled rejection" : "Error";
    for (sv type : {"TypeError", "ReferenceError", "SyntaxError", "RangeError", "URIError", "DOMException",
                    "SecurityError", "NetworkError", "NotSupportedError", "InvalidStateError", "AbortError"}) {
      if (m.starts_with(type) && m.substr(type.size()).starts_with(':')) {
        kind = (rejected ? "Unhandled rejection: " : "") + Str(type);
        break;
      }
    }
    for (sv detail : {"is not a function", "is not an object", "is not a constructor", "is not iterable",
                      "Can't find variable", "Maximum call stack", "Unexpected token", "Attempted to assign to readonly"})
      if (contains(m, detail)) return kind + " (" + Str(detail) + ")";
    return kind;
  }
  static Str feature(sv m) {
    if (m.starts_with("canvas.webgl")) return m == "canvas.webgl2" ? "canvas.webgl2" : "canvas.webgl";
    if (m.starts_with("crypto.subtle.")) return "crypto.subtle";
    if (m.starts_with("a list scrolls at the page's pace")) return "list scrolling";
    for (sv name : {"attachShadow", "media.srcObject", "adoptedStyleSheets", "EventSource", "iframe.checkpoint", "iframe.blocked", "script type=importmap"})
      if (m == name) return Str(name);
    return "unsupported API";
  }
  bool forget() {
    seen.clear(); NSError* error = nil;
    if ([NSFileManager.defaultManager removeItemAtPath:path error:&error]) return true;
    return [error.domain isEqual:NSCocoaErrorDomain] && error.code == NSFileNoSuchFileError;
  }
  void add(const Str& lvl, const Str& m) {
    if (lvl != "compat" && lvl != "error") return; Str k = lvl + " " + (lvl == "error" ? plain(m) : feature(m)); if (seen.size() > 800 || seen[k]++) return;
    static NSDateFormatter* f = [] { auto* x = [NSDateFormatter new]; x.dateFormat = @"yyyy-MM-dd HH:mm:ss"; return x; }();
    NSData* d = [[NSString stringWithFormat:@"%@ %@\n", [f stringFromDate:NSDate.date], ns(k)] dataUsingEncoding:NSUTF8StringEncoding]; NSFileHandle* h = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!h) { NSMutableData* all = [head() mutableCopy]; [all appendData:d]; [all writeToFile:path options:0 error:nil]; [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions: @0600} ofItemAtPath:path error:nil]; return; }
    if ([h seekToEndOfFile] > 512 * 1024) { [h truncateFileAtOffset:0]; [h writeData:head()]; } [h writeData:d]; [h closeFile];
  }
};

@class FTView;
@interface FTController : NSObject <NSApplicationDelegate, NSWindowDelegate, NSToolbarDelegate, NSMenuItemValidation, NSTextFieldDelegate, NSSharingServicePickerToolbarItemDelegate, NSToolbarItemValidation, UNUserNotificationCenterDelegate>
- (void)pageActions:(NSButton*)sender; - (void)zoomReset:(id)sender; - (void)openLocation:(id)sender; - (void)submitLocation:(id)sender; - (void)closeControl:(id)sender;
- (void)cancelLocation;
- (void)clearFind:(id)sender;
- (void)findPrevious:(id)sender; - (void)findNext:(id)sender;
@property NSWindow* window; @property FTView* view; @property NSMutableDictionary* noteCallbacks;
- (void)syncState; - (void)open:(NSString*)url; - (void)tint:(uint32_t)rgb; - (void)goBack:(id)s; - (void)goForward:(id)s; - (void)reload:(id)s; - (void)showIframeBanner:(NSString*)url checkpoint:(BOOL)cp; - (void)hoverLink:(NSString*)url external:(BOOL)ext;
@end

static BOOL reducedMotion() { return NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion || aid("FACET_REDUCE_MOTION"); }
static BOOL reducedTransparency() { return NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceTransparency || aid("FACET_REDUCE_TRANSPARENCY"); }
static BOOL increasedContrast() { return NSWorkspace.sharedWorkspace.accessibilityDisplayShouldIncreaseContrast || aid("FACET_INCREASE_CONTRAST"); }

// Reusable Liquid Glass surface: NSGlassEffectView on macOS 26+ (interactive on 27+), NSVisualEffectView + specular rim fallback on macOS 14-15.
// Callers always add subviews into `body`, never directly onto NSGlassEffectView.
@interface FTGlassSurface : NSView {
 @public
  BOOL passthrough;
  NSView* glass_;
  NSView* body_;
  CALayer* fallbackTint_;
  CGFloat radius_;
}
@property (readonly) NSView* body;
- (instancetype)initWithFrame:(NSRect)f radius:(CGFloat)r interactive:(BOOL)inter clear:(BOOL)clr;
- (void)setGlassTint:(NSColor*)c;
@end
@implementation FTGlassSurface
- (NSView*)body { return body_; }
- (instancetype)initWithFrame:(NSRect)f radius:(CGFloat)r interactive:(BOOL)inter clear:(BOOL)clr {
  if ((self = [super initWithFrame:f])) {
    self.wantsLayer = YES;
    radius_ = r;
    body_ = [[NSView alloc] initWithFrame:self.bounds];
    body_.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    if (@available(macOS 26.0, *)) {
      NSGlassEffectView* g = [[NSGlassEffectView alloc] initWithFrame:self.bounds];
      g.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
      g.cornerRadius = r;
      g.style = clr ? NSGlassEffectViewStyleClear : NSGlassEffectViewStyleRegular;
      if (@available(macOS 27.0, *)) g.effectIsInteractive = inter;
      g.contentView = body_;
      glass_ = g;
      [self addSubview:g];
    } else {
      self.layer.shadowColor = NSColor.blackColor.CGColor;
      self.layer.shadowOpacity = clr ? 0.14 : 0.2;
      self.layer.shadowRadius = clr ? 8 : 12;
      self.layer.shadowOffset = CGSizeMake(0, -4);
      NSVisualEffectView* v = [[NSVisualEffectView alloc] initWithFrame:self.bounds];
      v.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
      v.material = clr ? NSVisualEffectMaterialHUDWindow : NSVisualEffectMaterialPopover;
      v.blendingMode = NSVisualEffectBlendingModeWithinWindow;
      v.state = NSVisualEffectStateFollowsWindowActiveState;
      v.wantsLayer = YES;
      v.layer.cornerRadius = r;
      v.layer.masksToBounds = YES;
      v.layer.cornerCurve = kCACornerCurveContinuous;
      fallbackTint_ = [CALayer layer];
      fallbackTint_.frame = v.bounds;
      fallbackTint_.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
      [v.layer addSublayer:fallbackTint_];
      [v addSubview:body_];
      glass_ = v;
      [self addSubview:v];
    }
    body_.wantsLayer = YES;
    [self refreshMaterial];
    [NSWorkspace.sharedWorkspace.notificationCenter addObserver:self selector:@selector(displayOptions:)
      name:NSWorkspaceAccessibilityDisplayOptionsDidChangeNotification object:nil];
  }
  return self;
}
- (void)displayOptions:(NSNotification*)n { [self refreshMaterial]; }
- (void)viewDidChangeEffectiveAppearance { [super viewDidChangeEffectiveAppearance]; [self refreshMaterial]; }
- (void)refreshMaterial {
  if (!body_) return;
  [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    self->body_.layer.cornerRadius = self->radius_;
    self->body_.layer.cornerCurve = kCACornerCurveContinuous;
    self->body_.layer.backgroundColor = reducedTransparency() ? NSColor.windowBackgroundColor.CGColor : nil;
    self->body_.layer.borderWidth = increasedContrast() ? 1 : 0;
    self->body_.layer.borderColor = NSColor.secondaryLabelColor.CGColor;
    if (self->fallbackTint_) self.layer.shadowOpacity = reducedTransparency() ? 0 : .14;
    [CATransaction commit];
  }];
}
- (void)setGlassTint:(NSColor*)c {
  if (@available(macOS 26.0, *)) {
    ((NSGlassEffectView*)glass_).tintColor = c;
  } else {
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    fallbackTint_.backgroundColor = c ? c.CGColor : nil;
    [CATransaction commit];
  }
}
- (NSView*)hitTest:(NSPoint)p { return passthrough ? nil : [super hitTest:p]; }
@end

// A small round arrow that follows a two-finger swipe.
@interface FTHint : NSView { @public FTGlassSurface* glass; NSImageView* icon; }
@end
@implementation FTHint
- (instancetype)initWithSize:(NSSize)s {
  if ((self = [super initWithFrame:NSMakeRect(0, 0, s.width, s.height)])) {
    self.wantsLayer = YES;
    self.alphaValue = 0;
    glass = [[FTGlassSurface alloc] initWithFrame:self.bounds radius:s.height / 2 interactive:NO clear:NO];
    glass.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    glass->passthrough = YES;
    [self addSubview:glass];
    icon = [[NSImageView alloc] initWithFrame:self.bounds];
    icon.symbolConfiguration = [NSImageSymbolConfiguration configurationWithPointSize:17 weight:NSFontWeightSemibold];
    [glass.body addSubview:icon];
  }
  return self;
}
- (NSView*)hitTest:(NSPoint)p { return nil; }
@end

// The page, held for as long as this object lives: meanwhile the engine's thread waits. Empty while a message box of the page is open.
struct Held { Page* p = nullptr; Held() = default; explicit Held(Page* q) { if (q && takePage()) p = q; } Held(Held&& o) : p(o.p) { o.p = nullptr; } ~Held() { if (p) givePage(); } Page* operator->() const { return p; } explicit operator bool() const { return p; } };
#define TELL(x) do { if (auto held_ = self.page) held_->x; } while (0)
// What the window needs to know about the page at any time, without waiting for it.
struct State { Str url, title; bool loading = false, back = false, fwd = false, editing = false, copyable = false, password = false; float cx = 0, cy = 0, cw = 0, ch = 0; uint64_t generation = 0; bool writable = false, undo = false, redo = false; bool operator==(const State&) const = default; };
// Scrolling does not wait for the page either: the window slides the squares that are already drawn, and the page catches up. All in screen pixels.
struct Wheel { NSPoint p; float dx, dy; int mods, phase, ahead, spot; float by; int only; };  // ahead: 1 the window has moved already, 2 the list has; by: how far; only: no wheel, just move that
// A plane that slides: where the page last put it, which rows are ready, how far it can go, and what was sent to the page and what has arrived there.
struct Slide { bool on = false; int x = 0, at = 0, from = 0, to = 0, least = 0, most = 0, high = 0; long sent = 0, done = 0; double barY = 0, barK = 0;
  int now(long& shorts) const { if (!on || sent == done) return at; int want = (int)std::clamp<long>(at + sent - done, std::min(least, at), std::max(most, at)), y = std::clamp(want, std::min(from, at), std::max(to - high, at)); if (y != want) shorts++; return y; } };
// Past its end, what scrolls gives way a little and springs back, like everything else on a Mac.
struct Pull { int goes = 0; double raw = 0, x0 = 0, v0 = 0, t0 = 0; bool free = false;  // raw: how far the fingers went past the end; free: they have let go
  double shown(double room, double now) const { if (!goes) return 0; if (free) { const double t = (now - t0) / 1000; return (x0 + .31 * v0 * t) * std::exp(-12.5 * t); } const double d = room * .8, r = std::fabs(raw); return std::copysign(d * (1 - 1 / (r * .5 / d + 1)), raw); }
  void hold(double room, double now) { const double d = room * .8, x = std::clamp(shown(room, now), -d * .9, d * .9); raw = std::copysign(std::fabs(x) * d / (.5 * (d - std::fabs(x))), x); free = false; }
  void let(double room, double now, double v) { x0 = shown(room, now); v0 = v; t0 = now; free = true; } };
// What a key or a click of the mouse wheel asked for, still to be scrolled.
struct Coast { double left = 0, at = 0; int goes = 0, mods = 0; NSPoint p{}; };
struct Glide { std::mutex m; std::vector<Wheel> wheels; Slide win, list; int goes = 0; float ps = 2, points = 2; bool rides = false; CGPoint well{}; int spot = 0; Pull pull; Coast coast; double rx = 0, ry = 0, lastD = -1e9, speed = 0; bool deaf = false; long slides = 0, shorts = 0, wrong = 0; NSPoint where{}; double when = -1e9; NSPoint near{-1e9, -1e9}; int would = 0; bool move = false; NSPoint mp{}; int mb = 0, mm = 0; };

struct Client : PageClient {
  __weak FTView* view; __weak FTController* app; CompatLog compat; std::unique_ptr<Net> net; std::unique_ptr<Page> page; State told; uint64_t sequence = 0; void publish();
  std::atomic<bool> isFocused{false}, isStill{false}, highContrast{false}, opaqueMaterials{false}, isSteady{false}, allowed{false}, denied{false}; std::atomic<float> screenW{1512}, screenH{982};  // kept up to date by the window
  void scheduleFrame() override; void titleChanged(const Str&) override; void urlChanged(const Str&) override; void loading(bool) override; void openExternal(const Str&) override; void iframeBlocked(const Str&, bool) override; void console(const Str&, const Str&) override; void cursor(Cursor) override;
  int contrastPreference() override { return highContrast ? 1 : 0; }
  bool lessTransparency() override { return opaqueMaterials; }
  bool wasFull = false, askedFull = false; bool lessMotion() override { return isStill; } void saveFile(NSData*, const Str&) override;
  bool dialog(const Str&, const Str&) override; Str notify(const Str&, const std::vector<Str>&, std::function<void(Str)>) override; void setClipboard(const Str&) override; void pickFiles(bool, const Str&, std::function<void(std::vector<Str>)>) override; void popupMenu(const std::vector<Str>&, int, facet::Rect, std::function<void(int)>) override;
  struct Spot { AVPlayer* pl; facet::Rect r; Fit fit; bool shown; int plane; }; std::unordered_map<void*, Spot> spots;
  struct SampleSpot { CALayer* layer; facet::Rect r; Fit fit; bool shown; int plane; }; std::unordered_map<void*, SampleSpot> sampleSpots;
  bool coast(int, float) override; void placeVideo(void*, AVPlayer*, facet::Rect, Fit, bool, int) override; void placeSampleLayer(void*, CALayer*, facet::Rect, Fit, bool, int) override; bool hasVideoLayers() override { return true; } bool steadyBars() override { return isSteady; } void fullscreen(bool) override; void editingChanged() override; bool visible() override; bool focused() override; void screenSize(float&, float&) override;
};

@interface FTView : NSView <NSTextInputClient, NSMenuItemValidation> {
 @public
  std::unique_ptr<Client> client; NSString* marked; NSRange markedSel; bool keyHandled; CGFloat zoom; NSCursor* cur;
  CALayer *base, *movies[4], *planes[4], *rim, *well, *thumb, *thumb2, *cover; CAGradientLayer* coverGlow; CADisplayLink* flowLink; uint32_t canvas; bool stretchy; std::unique_ptr<Tiles> tiles; FTHint* arrow; bool swiping, idleQ, restQ, resizeQ, began; std::atomic<bool> covered, asked; State st; Glide glide; long applied[3]; CADisplayLink* rollLink; std::shared_ptr<std::pair<int, int>> rollN; NSPoint rollAt; int rollI, rollMoves; double rollT, rollLast, rollSeen, rollLag, rollEnd, rollWas; std::vector<double> rollGaps; double lastDraw, hiddenAt; std::atomic<uint32_t> topColor; bool uncoverQueued; Str lastHoverLink_; std::unordered_map<void*, AVPlayerLayer*> movie; std::unordered_map<void*, CALayer*> sampleLayers;
  uint64_t appliedState; std::atomic<bool> axInterested, axPending; bool resized; CADisplayLink* link; double frameDeadline, frameMs, worstMs; std::atomic<long> frames; int popupPick;
}
- (void)start; - (void)needFrame; - (void)draw; - (BOOL)seen; - (void)seenChanged; - (void)guess; - (void)slide; - (void)uncover; - (void)flow; - (void)coast:(double)by goes:(int)goes at:(NSPoint)p mods:(int)m; - (void)sync; - (void)syncChromeAppearance; - (Held)page; - (void)facts; - (void)roll:(NSString*)spec; - (void)scroll:(NSPoint)p x:(float)dx y:(float)dy mods:(int)m phase:(int)ph;
@end

static void secureTyping(bool on);
@implementation FTView
- (BOOL)becomeFirstResponder {
  if (![super becomeFirstResponder]) return NO;
  secureTyping(client && client->focused() && st.password);
  return YES;
}
- (BOOL)resignFirstResponder {
  if (![super resignFirstResponder]) return NO;
  secureTyping(false);
  return YES;
}
- (BOOL)isFlipped { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent*)e { return NO; }
- (BOOL)wantsUpdateLayer { return YES; }
- (instancetype)initWithFrame:(NSRect)r {
  if ((self = [super initWithFrame:r])) {
    zoom = 1; cur = NSCursor.arrowCursor; self.layer = [CALayer layer]; self.wantsLayer = YES; self.layer.masksToBounds = YES; id off = @{@"contents": NSNull.null, @"bounds": NSNull.null, @"position": NSNull.null, @"hidden": NSNull.null, @"sublayers": NSNull.null, @"backgroundColor": NSNull.null};
    auto mk = [&] { CALayer* l = [CALayer layer]; l.anchorPoint = CGPointZero; l.actions = off; [self.layer addSublayer:l]; return l; }; auto into = [&](CALayer* in) { CALayer* l = mk(); [in addSublayer:l]; return l; }; base = mk(); for (int i = 0; i < 4; i++) { if (i == 2) { rim = mk(); rim.masksToBounds = NO; well = into(rim); well.masksToBounds = YES; rim.hidden = YES; } movies[i] = i == 2 ? into(well) : mk(); planes[i] = i == 2 ? into(well) : mk(); if (i == 2) { thumb2 = into(well); thumb2.cornerRadius = 4; thumb2.hidden = YES; } } self.layer.geometryFlipped = NO; thumb = mk(); thumb.cornerRadius = 4; thumb.hidden = YES;
    cover = mk();
    coverGlow = [CAGradientLayer layer]; coverGlow.type = kCAGradientLayerRadial; coverGlow.startPoint = CGPointMake(0.5, 0.5); coverGlow.endPoint = CGPointMake(1.0, 1.0);
    coverGlow.bounds = CGRectMake(0, 0, 260, 260); coverGlow.anchorPoint = CGPointMake(0.5, 0.5); coverGlow.actions = off;
    coverGlow.colors = @[(id)[NSColor colorWithSRGBRed:0.18 green:0.56 blue:1.0 alpha:0.24].CGColor, (id)[NSColor colorWithSRGBRed:0.18 green:0.56 blue:1.0 alpha:0.0].CGColor];
    [cover addSublayer:coverGlow];
    { CALayer* gem = into(cover); gem.name = @"gem"; gem.bounds = CGRectMake(0, 0, 88, 88); gem.anchorPoint = CGPointMake(.5, .5); }
    id soft = [NSUserDefaults.standardUserDefaults objectForKey:@"NSScrollViewRubberbanding"]; stretchy = !soft || [soft boolValue];
    [self syncChromeAppearance];
    [self registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
  }
  return self;
}
- (void)start {
  // A test profile (FACET_PROFILE) never shares cookies with the real app.
  [NSFileManager.defaultManager removeItemAtPath:[supportDir() stringByAppendingPathComponent:@"Profile/tmp"] error:nil]; client = std::make_unique<Client>(); client->view = self; [self facts]; startEngine();
  engineSync(^{  // the script engine belongs to the thread that starts it
    client->net = std::make_unique<Net>(testing()); client->page = std::make_unique<Page>(client.get(), client->net.get(), str([supportDir() stringByAppendingPathComponent:@"Profile"])); tiles = std::make_unique<Tiles>(client->page.get()); for (int i = 0; i < 4; i++) tiles->host[i] = planes[i]; tiles->movies = movies[0]; client->page->allowNavigation = isHome; client->page->userActivated = false;
    tiles->place = [self](const Tiles::Stand& a, const Tiles::Stand& b) {
      std::lock_guard l(glide.m); Page* p = client->page.get(); Layout* y = p->layout.get(); const float ps = p->dpr; auto& w = glide.win; w = {p->simple() && !p->fullscreenEl, a.x, a.y, a.from, a.to, 0, y ? (int)std::lround(y->maxScrollY() * ps) : 0, (int)std::lround(p->vh * ps), w.sent, applied[1], w.barY, w.barK};
      auto& i = glide.list; const bool had = i.on; i.on = y && y->list.box && b.to > b.from; if (!i.on) { if (had) rim.hidden = YES; i.sent = i.done = applied[2]; } else {
        const auto& li = y->list; auto px = [&](float v) { return std::lround(v * ps); }; const float W = p->vw * ps, H = p->vh * ps; const CGFloat k = 1 / glide.points; const long x0 = std::max(0l, px(li.see.x)), y0 = std::max(0l, px(li.see.y)), x1 = std::min((long)W, px(li.see.x + li.see.w)), y1 = std::min((long)H, px(li.see.y + li.see.h)); float least, most; p->listRange(least, most);
        i = {true, b.x, b.y, b.from, b.to, (int)(px(least) + y0), (int)(px(most) + y0), (int)(y1 - y0), had ? i.sent : applied[2], applied[2], i.barY, i.barK}; glide.rides = li.box->stuck != 1; const bool cut = li.corners; CGRect r = cut ? CGRectMake(li.rim.x * ps * k, li.rim.y * ps * k, li.rim.w * ps * k, li.rim.h * ps * k) : CGRectMake(x0 * k, y0 * k, (x1 - x0) * k, (y1 - y0) * k), in = CGRectMake(x0 * k - r.origin.x, y0 * k - r.origin.y, (x1 - x0) * k, (y1 - y0) * k);
        glide.well = r.origin; if (!CGRectEqualToRect(rim.bounds, CGRectMake(0, 0, r.size.width, r.size.height))) rim.bounds = CGRectMake(0, 0, r.size.width, r.size.height); if (!CGRectEqualToRect(well.frame, in)) well.frame = in; if (rim.masksToBounds != cut) rim.masksToBounds = cut; const CGFloat R = cut ? li.round * ps * k : 0; if (rim.cornerRadius != R) rim.cornerRadius = R;
        const CACornerMask m = (li.corners & 1 ? kCALayerMinXMinYCorner : 0) | (li.corners & 2 ? kCALayerMaxXMinYCorner : 0) | (li.corners & 4 ? kCALayerMaxXMaxYCorner : 0) | (li.corners & 8 ? kCALayerMinXMaxYCorner : 0); if (cut && rim.maskedCorners != m) rim.maskedCorners = m; if (rim.hidden) rim.hidden = NO; }
      [self slide]; };
  });
  [self sync];
}
- (Held)page { return Held(client ? client->page.get() : nullptr); }
// Puts the sliding planes where the scrolling fingers want them, as far as they are drawn. Called with `glide` locked, from either thread.
- (void)slide {
  auto& g = glide; const double k = 1 / g.points; const int y = g.win.now(g.shorts); auto move = [&](CALayer* l, CGFloat x, CGFloat y) { CGPoint p = CGPointMake(x, y); if (CGPointEqualToPoint(l.position, p)) return false; l.position = p; return true; };
  const double now = nowMs(), pull = g.pull.shown(g.pull.goes == 2 ? g.list.high : g.win.high, now), pw = g.pull.goes == 1 ? pull : 0, pl = g.pull.goes == 2 ? pull : 0;
  if (move(planes[0], -g.win.x * k, -(y + pw) * k)) { movies[0].position = planes[0].position; g.slides++; } if (!thumb.hidden) move(thumb, thumb.position.x, g.win.barY + (y - g.win.at) * g.win.barK);
  if (!g.list.on) return; const int v = g.list.now(g.shorts); move(rim, g.well.x, g.well.y - (g.rides ? (y - g.win.at + pw) * k : 0)); if (move(planes[2], -g.list.x * k, -(v + pl) * k)) { movies[2].position = planes[2].position; g.slides++; } if (!thumb2.hidden) move(thumb2, thumb2.position.x, g.list.barY + (v - g.list.at) * g.list.barK);
}
- (void)facts { if (!client) return; NSRect r = (self.window.screen ?: NSScreen.mainScreen).frame; client->screenW = r.size.width; client->screenH = r.size.height; client->isFocused = self.window.isKeyWindow && NSApp.isActive; client->isStill = reducedMotion(); client->opaqueMaterials = reducedTransparency(); client->highContrast = increasedContrast(); client->isSteady = NSScroller.preferredScrollerStyle == NSScrollerStyleLegacy; }
- (BOOL)dark { return [[NSApp.effectiveAppearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]] isEqual:NSAppearanceNameDarkAqua]; }
- (void)syncChromeAppearance {
  bool isDark = self.dark;
  if (uint32_t color = topColor.load()) {
    double r = (color >> 16 & 255) / 255., g = (color >> 8 & 255) / 255., b = (color & 255) / 255.;
    isDark = r * .3 + g * .59 + b * .11 < .55;
  }
  [CATransaction begin]; [CATransaction setDisableActions:YES];
  NSColor* fillCol = isDark ? [NSColor colorWithSRGBRed:0.88 green:0.92 blue:1.0 alpha:0.42] : [NSColor colorWithSRGBRed:0.15 green:0.18 blue:0.24 alpha:0.34];
  NSColor* edgeCol = isDark ? [NSColor colorWithSRGBRed:1.0 green:1.0 blue:1.0 alpha:0.24] : [NSColor colorWithSRGBRed:1.0 green:1.0 blue:1.0 alpha:0.42];
  for (CALayer* t : {thumb, thumb2}) {
    t.cornerRadius = 4;
    t.backgroundColor = (increasedContrast() ? [fillCol colorWithAlphaComponent:.78] : fillCol).CGColor;
    t.borderWidth = 0.5;
    t.borderColor = edgeCol.CGColor;
  }
  if (coverGlow) coverGlow.opacity = (reducedMotion() || reducedTransparency()) ? 0 : .26;
  [CATransaction commit];
}
- (void)sync {
  if (!client || !tiles) return; auto p = self.page; if (!p) return; [self facts]; [self syncChromeAppearance]; CGFloat s = self.window ? self.window.backingScaleFactor : 2; NSSize z = self.bounds.size; if (z.width < 1 || z.height < 1) return;
  [CATransaction begin]; [CATransaction setDisableActions:YES]; base.frame = self.bounds; base.backgroundColor = (self.dark ? [NSColor colorWithSRGBRed:.11 green:.114 blue:.118 alpha:1] : NSColor.whiteColor).CGColor; canvas = 0; if (cover) { cover.frame = self.bounds; cover.backgroundColor = base.backgroundColor; CGPoint mid = CGPointMake(NSMidX(self.bounds), NSMidY(self.bounds) - 20); coverGlow.position = mid; CALayer* gem = nil; for (CALayer* sub in cover.sublayers) if ([sub.name isEqual:@"gem"]) gem = sub; gem.position = mid; if (!gem.contents) { gem.contentsGravity = kCAGravityResizeAspect; if (NSString* f = [NSBundle.mainBundle pathForResource:@"Facet" ofType:@"icns"]) if (CGImageSourceRef o = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:f], nil)) { CGImageRef i = CGImageSourceCreateThumbnailAtIndex(o, 0, (__bridge CFDictionaryRef)@{(id)kCGImageSourceCreateThumbnailFromImageAlways: @YES, (id)kCGImageSourceThumbnailMaxPixelSize: @256}); gem.contents = (__bridge id)i; CGImageRelease(i); CFRelease(o); }  // not the app's own icon image: that keeps every size in memory
      if (!client->lessMotion()) {
        CABasicAnimation* fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
        fade.fromValue = @0; fade.toValue = @1; fade.duration = .18;
        fade.beginTime = CACurrentMediaTime() + .12; fade.fillMode = kCAFillModeBackwards;
        [gem addAnimation:fade forKey:@"fadeIn"];
      }
    } } [CATransaction commit];
  { std::lock_guard l(glide.m); glide.ps = s * zoom; glide.points = s; } tiles->points = s; tiles->reset(); if (p->layout) p->layout->steadyBars = client->steadyBars(); p->resize(z.width / zoom, z.height / zoom, s * zoom, self.dark); p->repaintAll();
}
- (void)setFrameSize:(NSSize)s { [super setFrameSize:s]; if (!self.inLiveResize || !tiles || !frames.load()) { [self sync]; return; } resized = YES; if (resizeQ) return; resizeQ = true; dispatch_async(dispatch_get_main_queue(), ^{ self->resizeQ = false; if (!self->resized) return; self->resized = NO; [self sync]; if (auto p = self.page) [self draw]; }); }  // while the edge is dragged, once per frame is enough
- (void)viewDidEndLiveResize { [super viewDidEndLiveResize]; if (resized) { resized = NO; [self sync]; if (auto p = self.page) [self draw]; } }
- (void)viewDidChangeBackingProperties { [super viewDidChangeBackingProperties]; [self sync]; }
- (void)viewDidMoveToWindow { [super viewDidMoveToWindow]; if (self.window && !link) { link = [self displayLinkWithTarget:self selector:@selector(tick:)]; [link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes]; link.paused = YES; } [self sync]; }
- (void)updateLayer {}
// Until there is a first picture, the window shows the gem; then the page fades in.
- (void)uncover {
  CALayer* c = cover; if (!c) return;
  cover = nil; coverGlow = nil;
  if (client->lessMotion()) { [c removeFromSuperlayer]; return; }
  [CATransaction begin]; [CATransaction setDisableActions:YES];
  [CATransaction setCompletionBlock:^{ [c removeFromSuperlayer]; }];
  CABasicAnimation* fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
  fade.fromValue = @1; fade.toValue = @0; fade.duration = .16;
  fade.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
  c.opacity = 0; [c addAnimation:fade forKey:@"fade"];
  [CATransaction commit];
}
// Nobody can see a covered or minimised window: no drawing, no animation frames, and one look a second for a new title.
- (BOOL)seen { static const bool forced = aid("FACET_SNAPSHOT") && !aid("FACET_COVERED"); return forced || (!aid("FACET_COVERED") && (self.window.occlusionState & NSWindowOcclusionStateVisible)); }
- (void)needFrame {
  if (!onEngine()) { soon(^{ [self needFrame]; }); return; } if (!covered) { if (!asked.exchange(true)) dispatch_async(dispatch_get_main_queue(), ^{ self->link.paused = NO; }); return; } if (idleQ) return; idleQ = true;
  later(dispatch_time(0, 1e9), ^{ self->idleQ = false; if (self->covered) { self->client->page->idle(); self->client->publish(); } });
}
- (void)seenChanged {
  bool c = !self.seen; if (c == covered || !client) return; covered = c; link.paused = YES;
  if (c) {
    flowLink.paused = YES;
    std::lock_guard l(glide.m);
    glide.coast = {}; glide.pull = {}; glide.rx = glide.ry = 0;
    [CATransaction begin]; [CATransaction setDisableActions:YES]; [self slide]; [CATransaction commit];
  }
  soon(^{ self->asked = false; self->client->page->visibilityChanged(); if (!c) { [self needFrame]; return; } double at = self->hiddenAt = nowMs(); later(dispatch_time(0, 8e9), ^{ if (self->covered && self->hiddenAt == at) { [CATransaction begin]; self->tiles->rest(); [CATransaction commit]; self->client->page->slim(true); } }); });
}
// What was drawn ahead of time is only needed while things move.
- (void)rest { if (restQ) return; restQ = true; later(dispatch_time(0, 3e9), ^{ self->restQ = false; if (nowMs() - self->lastDraw > 2500) { [CATransaction begin]; self->tiles->rest(); [CATransaction commit]; } else [self rest]; }); }
// The screen's beat reaches the main thread, which only passes it on.
- (void)tick:(CADisplayLink*)l {
  double deadline = l.targetTimestamp; l.paused = YES;
  soon(^{ self->asked = false; if (!self->covered) { self->frameDeadline = deadline; [self draw]; } });
}
// Runs one page frame, then brings the picture up to date. Needs the page held.
- (void)draw {
  if (!holdsPage()) { NSLog(@"draw without the page"); return; }
  Page* p = client->page.get(); double t0 = nowMs(); const double deadline = frameDeadline; frameDeadline = 0;
  std::vector<Wheel> l; { std::lock_guard g(glide.m); l.swap(glide.wheels); }
  [CATransaction begin]; [CATransaction setDisableActions:YES]; for (auto& w : l) { if (w.only) p->nudge(w.only, w.by); else p->wheel(w.p.x, w.p.y, w.dx, w.dy, w.mods, w.phase, w.ahead ? w.by : kNaN); if (w.ahead) applied[w.ahead] += std::lround(w.by * glide.ps); }
  p->frame(); const long had = tiles->drawn, went = glide.win.at, went2 = glide.list.at;
  // Visible tiles are always painted. The budget only limits work ahead of the viewport.
  const double budget = deadline > 0 ? std::clamp((deadline - CACurrentMediaTime()) * 1000 - 1.5, 2., 6.) : 6.;
  const bool more = tiles->update(budget);
  { std::lock_guard g(glide.m); if (!l.empty() && !l.back().only) { const int goes = p->wheelGoes(); if (l.back().spot == glide.spot) glide.goes = goes; if (l.back().ahead && l.back().ahead != goes) { glide.wrong++; if (glide.pull.goes && glide.pull.goes != goes) glide.pull = {}; } } [self guess];
    auto show = [&](CALayer* t, bool on, facet::Rect r, float k, float dx, float dy, Slide& s, float room) { if (!on) { if (!t.hidden) t.hidden = YES; return; } CGRect b = CGRectMake(0, 0, r.w * zoom, r.h * zoom); if (!CGRectEqualToRect(t.bounds, b)) t.bounds = b; if (std::fabs(t.opacity - k) > .01f) { CABasicAnimation* a = [CABasicAnimation animationWithKeyPath:@"opacity"]; a.fromValue = @(t.presentationLayer ? t.presentationLayer.opacity : t.opacity); a.duration = k > t.opacity ? .05 : .12; [t addAnimation:a forKey:@"fade"]; t.opacity = k; } s.barY = r.y * zoom - dy; s.barK = s.most > s.least ? (room - r.h) * zoom / (s.most - s.least) : 0; if (t.hidden || t.position.x != r.x * zoom - dx) { t.hidden = NO; t.position = CGPointMake(r.x * zoom - dx, s.barY); } };
    facet::Rect r; float k = 0; bool on = p->windowBar(r, k); show(thumb, on, r, k, 0, 0, glide.win, p->vh); on = glide.list.on && p->listBar(r, k); show(thumb2, on, r, k, glide.well.x + well.frame.origin.x, glide.well.y + well.frame.origin.y, glide.list, on ? p->layout->list.box->padRect().h : 0); [self slide]; }
  const bool slid = went != glide.win.at || went2 != glide.list.at, drew = had != tiles->drawn;
  if (const uint32_t c = p->canvas(); c && c != canvas) { canvas = c; CGColorRef q = CGColorCreateSRGB((c >> 16 & 255) / 255., (c >> 8 & 255) / 255., (c & 255) / 255., 1); base.backgroundColor = q; CGColorRelease(q); }  // shows when the page is pulled past its end
  if (drew && !uncoverQueued && !p->held() && p->doc && !p->url().empty() && !sv(p->url()).starts_with("about:")) {
    uncoverQueued = true; dispatch_async(dispatch_get_main_queue(), ^{ [self uncover]; });
  }
  if (slid || drew) {  // what colour is the page's top edge? The toolbar takes it on.
    int w = (int)std::lround(p->vw * p->dpr); uint32_t c[5]; for (int i = 0; i < 5; i++) c[i] = tiles->at((int)(w * (.02 + .23 * i)), 2); uint32_t top = canvas; for (int i = 0; i < 2; i++) if (c[i] >> 24 == 255 && std::count(c, c + 5, c[i]) >= 4) { top = c[i]; break; }  // a picture up there has no one colour: then the page's own
    if (top && !p->held()) { if (top != topColor) { uint32_t rgb = topColor = top; FTController* a = client->app; dispatch_async(dispatch_get_main_queue(), ^{ [a tint:rgb & 0xffffff]; }); } }
    lastDraw = nowMs(); [self rest];
  }
  client->publish(); [CATransaction commit]; if (more) [self needFrame]; if (!slid && !drew) return;
  if (axInterested && !axPending.exchange(true)) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 160 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
      self->axPending = false;
      if (!self->covered) NSAccessibilityPostNotification(self, NSAccessibilityLayoutChangedNotification);
    });
  }
  double ms = nowMs() - t0; frames++; frameMs += ms; worstMs = std::max(worstMs, ms);
}
// ---- mouse
static int mods(NSEvent* e) { auto f = e.modifierFlags; return (f & NSEventModifierFlagControl ? 1 : 0) | (f & NSEventModifierFlagShift ? 2 : 0) | (f & NSEventModifierFlagOption ? 4 : 0) | (f & NSEventModifierFlagCommand ? 8 : 0); }
- (NSPoint)at:(NSEvent*)e { NSPoint p = [self convertPoint:e.locationInWindow fromView:nil]; return {p.x / zoom, p.y / zoom}; }
- (void)updateTrackingAreas { [super updateTrackingAreas]; for (NSTrackingArea* a in self.trackingAreas.copy) [self removeTrackingArea:a]; [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect options:NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect | NSTrackingCursorUpdate owner:self userInfo:nil]]; }
- (void)cursorUpdate:(NSEvent*)e { [cur set]; }
// The pointer's way over the page is passed on when the page has time; only its latest place matters.
- (void)move:(NSEvent*)e buttons:(int)b { NSPoint p = [self at:e]; { std::lock_guard l(glide.m); glide.mp = p; glide.mb = b; glide.mm = mods(e); if (glide.move) return; glide.move = true; } soon(^{ [self moved]; }); }
- (void)moved {
  NSPoint p; int b, m; { std::lock_guard l(glide.m); if (!glide.move) return; glide.move = false; p = glide.mp; b = glide.mb; m = glide.mm; }
  client->page->mouseMove(p.x, p.y, b, m);
  Str img, href = client->page->linkAt(p.x, p.y, img);
  if (href != lastHoverLink_) {
    lastHoverLink_ = href;
    bool web = sv(href).starts_with("http://") || sv(href).starts_with("https://");
    NSString* u = web ? ns(href) : @"";
    BOOL ext = web && !isHome(href);
    FTController* c = client->app;
    onMain(^{ [c hoverLink:u external:ext]; });
  }
  std::lock_guard l(glide.m); [self guess];
}
// What would scrolling move from where the pointer is? With that known beforehand, the first movement need not wait for the page. Needs the page held and `glide` locked.
- (void)guess { auto& g = glide; g.near = g.mp; g.would = client->page->wheelWould(g.mp.x, g.mp.y); }
- (void)mouseMoved:(NSEvent*)e { [self move:e buttons:0]; }
- (void)mouseDragged:(NSEvent*)e { [self move:e buttons:1]; }
- (void)mouseExited:(NSEvent*)e { soon(^{ [self moved]; self->client->page->mouseLeave(); if (!self->lastHoverLink_.empty()) { self->lastHoverLink_.clear(); FTController* c = self->client->app; onMain(^{ [c hoverLink:@"" external:NO]; }); } }); }
- (void)mouseDown:(NSEvent*)e { { std::lock_guard l(glide.m); glide.coast.left = 0; } if (client) [client->app cancelLocation]; [self.window makeFirstResponder:self]; if (marked) [self unmarkText]; if (e.modifierFlags & NSEventModifierFlagControl) { [self rightMouseDown:e]; return; } NSPoint p = [self at:e]; if (auto g = self.page) { [self moved]; g->mouseDown(p.x, p.y, 0, (int)e.clickCount, mods(e)); client->publish(); } }
- (void)mouseUp:(NSEvent*)e { NSPoint p = [self at:e]; if (auto g = self.page) { [self moved]; g->mouseUp(p.x, p.y, 0, (int)e.clickCount, mods(e)); client->publish(); } }
- (BOOL)wantsScrollEventsForSwipeTrackingOnAxis:(NSEventGestureAxis)a { return a == NSEventGestureAxisHorizontal; }
// Two fingers sideways, where the page itself has nothing to scroll that way, goes back or forward.
- (BOOL)swipe:(NSEvent*)e {
  if (swiping) return YES; if (e.phase != NSEventPhaseBegan && e.phase != NSEventPhaseChanged) return NO; CGFloat dx = e.scrollingDeltaX, dy = e.scrollingDeltaY; if (std::fabs(dx) < 2 || std::fabs(dx) < std::fabs(dy) * 2 || !NSEvent.isSwipeTrackingFromScrollEventsEnabled) return NO;
  int dir = dx > 0 ? -1 : 1; NSPoint p = [self at:e]; if (!(dir < 0 ? st.back : st.fwd)) return NO; { auto g = self.page; if (!g || g->pans(p.x, p.y, -dx)) return NO; } swiping = true; __weak FTView* me = self; FTHint* h = arrow; h->icon.image = [NSImage imageWithSystemSymbolName:dir < 0 ? @"chevron.left" : @"chevron.right" accessibilityDescription:nil]; CGFloat W = self.bounds.size.width, y = (self.superview.bounds.size.height - 44) / 2;
  [e trackSwipeEventWithOptions:NSEventSwipeTrackingLockDirection dampenAmountThresholdMin:dir > 0 ? -1 : 0 max:dir < 0 ? 1 : 0 usingHandler:^(CGFloat a, NSEventPhase ph, BOOL done, BOOL*) {
    CGFloat k = std::min(1.0, std::fabs(a) * 2.2);
    BOOL primed = std::fabs(a) >= 0.5;
    BOOL still = reducedMotion();
    CGFloat distance = 60 * (still ? 1 : k);
    [h setFrameOrigin:NSMakePoint(dir < 0 ? -44 + distance : W - distance, y)];
    h.alphaValue = k;
    CGFloat sc = still ? 1 : 0.9 + 0.12 * k;
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    h.layer.sublayerTransform = CATransform3DTranslate(CATransform3DScale(CATransform3DIdentity, sc, sc, 1), 22 * (1 / sc - 1), 22 * (1 / sc - 1), 0);
    [CATransaction commit];
    h->icon.contentTintColor = primed ? NSColor.controlAccentColor : NSColor.labelColor;
    [h->glass setGlassTint:primed ? [NSColor.controlAccentColor colorWithAlphaComponent:0.20] : nil];
    if (ph == NSEventPhaseEnded) if (auto g = me.page) g->go(dir);
    if (done) {
      h.alphaValue = 0;
      h->icon.contentTintColor = NSColor.labelColor;
      [h->glass setGlassTint:nil];
      h.layer.sublayerTransform = CATransform3DIdentity;
      if (FTView* v = me) v->swiping = false;
    }
  }];
  return YES;
}
- (void)otherMouseDown:(NSEvent*)e { if (e.buttonNumber == 3) TELL(go(-1)); else if (e.buttonNumber == 4) TELL(go(1)); }
- (void)scrollWheel:(NSEvent*)e {
  if ([self swipe:e]) return; const bool fine = e.hasPreciseScrollingDeltas; int ph = e.momentumPhase != NSEventPhaseNone ? 3 : e.phase & NSEventPhaseBegan ? 4 : e.phase & (NSEventPhaseEnded | NSEventPhaseCancelled) ? 2 : e.phase != NSEventPhaseNone ? 1 : 0; const NSPoint p = [self at:e]; const float dx = -e.scrollingDeltaX / zoom, dy = -e.scrollingDeltaY / zoom;
  if (fine || client->lessMotion()) { { std::lock_guard l(glide.m); glide.coast.left = 0; } [self scroll:p x:dx * (fine ? 1 : 40) y:dy * (fine ? 1 : 40) mods:mods(e) phase:ph]; return; }
  if (dx) [self scroll:p x:dx * 40 y:0 mods:mods(e) phase:0]; if (dy) [self coast:dy * 40 goes:0 at:p mods:mods(e)];  // a wheel that clicks: each click is a smooth step
}
- (void)coast:(double)by goes:(int)goes at:(NSPoint)p mods:(int)m {
  { std::lock_guard l(glide.m); Coast& c = glide.coast; if (!c.left || c.goes != goes || (c.left > 0) != (by > 0)) { c.left = 0; c.at = nowMs() - 8; } c.left += by; c.goes = goes; c.p = p; c.mods = m; } [self flow];
}
- (void)flow { if (covered) return; if (!flowLink) { flowLink = [self displayLinkWithTarget:self selector:@selector(flowing:)]; [flowLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes]; } flowLink.paused = NO; }
// Beat by beat: the rest of a smooth step, and the way back from past the end.
- (void)flowing:(CADisplayLink*)k {
  if (covered) { k.paused = YES; return; }
  auto& g = glide; const double now = nowMs();
  // Project the display's next presentation time onto the clock used by input events.
  const double presentation = k.targetTimestamp > 0 ? now + (k.targetTimestamp - CACurrentMediaTime()) * 1000 : now;
  double by = 0; int goes = 0, m = 0; NSPoint p{}; bool more = false;
  { std::lock_guard l(g.m); Coast& c = g.coast; if (c.left) {
      const double dt = std::clamp(presentation - c.at, 0., 50.);
      if (dt > 0) {
        by = c.left * (1 - std::exp(-dt / 62)); const double px = 1 / g.ps;
        by = std::copysign(std::max(px, std::round(std::fabs(by) * g.ps) / g.ps), by);
        if (std::fabs(c.left) <= 2 * px) by = std::copysign(std::max(px, std::round(std::fabs(c.left) * g.ps) / g.ps), c.left);
        c.left -= by; if (std::fabs(c.left) < px || (c.left > 0) != (by > 0)) c.left = 0;
        c.at = std::max(c.at, presentation); goes = c.goes; p = c.p; m = c.mods;
      }
      more = c.left != 0;
    }
    if (goes) { Slide& s = goes == 1 ? g.win : g.list; Wheel w{p, 0, 0, 0, 0, 0, g.spot, (float)by, goes}; if (s.on) { const long at = s.at + s.sent - s.done, to = std::clamp<long>(at + std::lround(by * g.ps), std::min(s.least, s.at), std::max(s.most, s.at)); w.by = (to - at) / g.ps; w.ahead = goes; s.sent += to - at; if (to == at) c.left = 0, more = false; } if (w.by) g.wheels.push_back(w); }
    if (g.pull.goes && g.pull.free) { if (now - g.pull.t0 > 40 && std::fabs(g.pull.shown(g.win.high, now)) < .5) g.pull = {}; else more = true; }
    [CATransaction begin]; [CATransaction setDisableActions:YES]; [self slide]; [CATransaction commit]; }
  if (goes && by) [self needFrame]; else if (by) [self scroll:p x:0 y:by mods:m phase:0]; if (!more) k.paused = YES;
}
- (void)scroll:(NSPoint)p x:(float)dx y:(float)dy mods:(int)m phase:(int)ph {
  auto& g = glide; if (ph == 1 && began) ph = 4; began = ph == 4 && !dx && !dy;
  {
    std::lock_guard l(g.m);
    // Preserve subpixel trackpad deltas over a gesture, including at non-integer zoom.
    if (ph == 0 || ph == 4) g.rx = g.ry = 0;
    const double x = dx * g.ps + g.rx, y = dy * g.ps + g.ry;
    const double ix = dx ? std::round(x) : 0, iy = dy ? std::round(y) : 0;
    g.rx = ph && ph != 2 ? x - ix : 0; g.ry = ph && ph != 2 ? y - iy : 0;
    dx = ix / g.ps; dy = iy / g.ps;
  }
  const double now = nowMs();
  if (!dx && !dy && ph != 2) { if (began) { std::lock_guard l(g.m); g.deaf = false; if (g.pull.free) g.pull.hold(g.pull.goes == 2 ? g.list.high : g.win.high, now); } return; }  // a swipe starts with its first movement; fingers put down catch what springs back
  bool spring = false;
  { std::lock_guard l(g.m); if (ph == 3 && g.deaf) return; if (ph != 3) g.deaf = false;
    // What does this scroll? The page has the last word; until it says otherwise, the same place scrolls the same thing as just before.
    const bool near = std::fabs(p.x - g.near.x) + std::fabs(p.y - g.near.y) < 3, moved = now - g.when > 3000 || std::fabs(p.x - g.where.x) + std::fabs(p.y - g.where.y) > 6; if (moved || (ph == 4 && near)) { g.goes = !near ? 0 : dy < 0 ? g.would & 3 : dy > 0 ? g.would >> 2 : 0; g.spot++; g.where = p; } g.when = now;
    Slide* s = g.goes == 1 ? &g.win : g.goes == 2 ? &g.list : nullptr; const int ahead = s && s->on && dy && !m && std::fabs(dy) > std::fabs(dx) ? g.goes : 0; float by = dy; Pull& u = g.pull; if (u.goes && u.goes != ahead && ahead) u = {};
    if (ahead) {
      const long lo = std::min(s->least, s->at), hi = std::max(s->most, s->at), at = s->at + s->sent - s->done; long d = std::lround(dy * g.ps); const bool soft = stretchy && ph && hi > lo; g.speed = g.speed * .4 + .6 * d * 1000 / std::clamp(now - g.lastD, 4., 40.); g.lastD = now;
      if (soft && ph != 3 && u.goes) { if (u.free) u.hold(s->high, now); if (u.raw && (u.raw > 0) != (d > 0)) { const long back = std::min<long>(std::labs(d), std::lround(std::fabs(u.raw))); u.raw -= std::copysign((double)back, u.raw); d -= d > 0 ? back : -back; if (std::fabs(u.raw) < 1) u = {}; } else { u.raw += d; d = 0; } }
      const long to = std::clamp(at + d, lo, hi), past = d - (to - at); if (past && soft) { if (ph == 3) { u = {ahead}; u.let(s->high, now, std::clamp(g.speed, -9000., 9000.)); g.deaf = spring = true; } else { u.goes = ahead; u.raw += past; u.free = false; } }
      s->sent += to - at; by = (to - at) / g.ps; [CATransaction begin]; [CATransaction setDisableActions:YES]; [self slide]; [CATransaction commit]; }
    if (ph == 2 && u.goes && !u.free) { u.let(u.goes == 2 ? g.list.high : g.win.high, now, 0); g.deaf = spring = true; }
    if (!g.wheels.empty() && !g.wheels.back().only && g.wheels.back().phase == ph && g.wheels.back().mods == m && g.wheels.back().ahead == ahead && g.wheels.back().spot == g.spot && ph != 2 && ph != 4) { Wheel& w = g.wheels.back(); w.dx += dx; w.dy += dy; w.by += by; w.p = p; } else g.wheels.push_back({p, dx, dy, m, ph, ahead, g.spot, by, 0}); }
  if (spring) [self flow]; [self needFrame];
}
// Development aid, "pixels-per-tick ticks": scrolls steadily at 120 ticks a second and says how evenly the picture followed, screen refresh by screen refresh.
- (void)roll:(NSString*)spec {
  auto n = std::make_shared<std::pair<int, int>>(); rollAt = {self.bounds.size.width / 2, self.bounds.size.height / 2}; if (NSArray* a = [spec componentsSeparatedByString:@" "]; a.count > 3) rollAt = {[a[2] doubleValue], [a[3] doubleValue]}; sscanf(spec.UTF8String, "%d %d", &n->first, &n->second); rollT = nowMs(); rollN = n; rollI = 0; rollSeen = planes[0].position.y; rollGaps.clear(); rollLag = 0; { std::lock_guard l(glide.m); glide.shorts = glide.wrong = 0; }
  if (!rollLink) { rollLink = [self displayLinkWithTarget:self selector:@selector(rolling:)]; [rollLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes]; } rollLast = rollWas = rollT; rollEnd = 0; rollMoves = 0; rollLink.paused = NO;
}
- (void)rolling:(CADisplayLink*)k {
  if (!rollN) return; const double now = nowMs(); const int most = rollN->second, due = std::min(most, (int)((now - rollT) * .12) + 1); bool own; int goes; { std::lock_guard l(glide.m); goes = glide.goes; own = !goes; } CGFloat y = planes[goes == 2 ? 2 : 0].position.y; if (own) y -= 1e6 * (frames + 1);  // something inside the page scrolls: count the pictures
  if (y != rollSeen) { rollMoves++; rollGaps.push_back(now - rollLast); rollLast = now; rollSeen = y; } { std::lock_guard l(glide.m); const Slide& s = goes == 2 ? glide.list : glide.win; if (own) ; else if (rollN->first > 0 ? s.at >= s.most : s.at <= s.least) { rollEnd += now - rollWas; rollLast = now; } else rollLag = std::max(rollLag, std::fabs((s.at + s.sent - s.done) / glide.points + y)); rollWas = now; }
  if (due > rollI) { [self scroll:rollAt x:0 y:rollN->first * (due - rollI) mods:0 phase:rollI ? 1 : 4]; rollI = due; return; } if (rollI < most) return; [self scroll:rollAt x:0 y:0 mods:0 phase:2];
  k.paused = YES; rollN = nullptr; auto g = rollGaps; std::sort(g.begin(), g.end()); auto over = [&](double t) { return (int)(g.end() - std::upper_bound(g.begin(), g.end(), t)); }; double stuck = 0; for (double x : g) stuck += std::max(0., x - 16.7); long sh, wr; { std::lock_guard l(glide.m); sh = glide.shorts; wr = glide.wrong; }
  printf("roll: %.0f ms, picture moved %.0f times/s, still >17ms %d, >33ms %d, >50ms %d, >100ms %d, longest %.0f ms, stuck %.0f ms, furthest behind %.0f px, short of squares %ld, wrong guesses %ld, at the end of the page %.0f ms, screen %.0f/s\n", now - rollT, rollMoves * 1000. / (now - rollT), over(17), over(33), over(50), over(100), g.empty() ? 0 : g.back(), stuck, rollLag, sh, wr, rollEnd, 1 / std::max(.001, k.targetTimestamp - k.timestamp)); fflush(stdout);
}
- (void)rightMouseDown:(NSEvent*)e {
  NSPoint p = [self at:e]; Str pic, href; ImageRef im; { auto g = self.page; if (!g) return; [self moved]; bool ours = g->mouseDown(p.x, p.y, 2, 1, mods(e)); g->mouseUp(p.x, p.y, 2, 1, mods(e)); client->publish(); if (!ours) return; href = g->linkAt(p.x, p.y, pic, &im); } NSMenu* m = [NSMenu new];
  auto add = [&](NSString* s, SEL a, id target, id o = nil) { NSMenuItem* i = [m addItemWithTitle:s action:a keyEquivalent:@""]; i.target = target; i.representedObject = o; }; auto line = [&] { if (m.numberOfItems) [m addItem:NSMenuItem.separatorItem]; };
  if (sv(href).starts_with("http")) { add(@"Open Link in Default Browser", @selector(openLink:), self, ns(href)); add(@"Copy Link", @selector(copyLink:), self, ns(href)); }
  if (im && im->state == Image::Ready) { NSDictionary* info = @{@"url": ns(pic), @"cors": @(im->requestCors), @"creds": @(im->requestCreds)}; line(); add(@"Copy Image", @selector(copyImage:), self, info); add(@"Save Image…", @selector(saveImage:), self, info); }
  if (st.editing) { line(); add(@"Cut", @selector(cut:), self); add(@"Copy", @selector(copy:), self); add(@"Paste", @selector(paste:), self); add(@"Select All", @selector(selectAll:), self); } else if (st.copyable) { line(); add(@"Copy", @selector(copy:), self); }
  if (!m.numberOfItems) { FTController* c = client->app; add(@"Back", @selector(goBack:), c); add(@"Forward", @selector(goForward:), c); add(@"Reload", @selector(reload:), c); }
  [NSMenu popUpContextMenu:m withEvent:e forView:self];
}
- (BOOL)validateMenuItem:(NSMenuItem*)i {
  if (!client) return NO; SEL a = i.action; bool ed = st.writable; if (a == @selector(copy:)) return st.copyable; if (a == @selector(cut:)) return ed && st.copyable; if (a == @selector(undo:)) return st.undo; if (a == @selector(redo:)) return st.redo;
  if (a == @selector(paste:) || a == @selector(pasteAsPlainText:)) return ed && [NSPasteboard.generalPasteboard availableTypeFromArray:@[NSPasteboardTypeString, NSPasteboardTypeFileURL, NSPasteboardTypePNG, NSPasteboardTypeTIFF]] != nil; return YES;
}
- (void)copyImage:(NSMenuItem*)i {
  NSDictionary* info = i.representedObject;
  TELL(images.bytes(str(info[@"url"]), [](NSData* d) { onMain(^{ if (NSImage* x = d ? [[NSImage alloc] initWithData:d] : nil) { NSPasteboard* b = NSPasteboard.generalPasteboard; [b clearContents]; [b writeObjects:@[x]]; } else NSBeep(); }); }, [info[@"cors"] boolValue], [info[@"creds"] boolValue]));
}
- (void)saveImage:(NSMenuItem*)i {
  NSDictionary* info = i.representedObject; __weak FTView* me = self;
  TELL(images.bytes(str(info[@"url"]), [me](NSData* d) { if (!d) { onMain(^{ NSBeep(); }); return; } const uint8_t* q = (const uint8_t*)d.bytes; NSString* x = d.length > 12 && q[0] == 0x89 ? @"png" : d.length > 12 && q[0] == 'G' ? @"gif" : d.length > 12 && !memcmp(q + 8, "WEBP", 4) ? @"webp" : @"jpg";
  if (FTView* v = me) v->client->saveFile(d, str([@"Photo." stringByAppendingString:x])); }, [info[@"cors"] boolValue], [info[@"creds"] boolValue]));
}
- (void)openLink:(NSMenuItem*)i { [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:i.representedObject]]; }
- (void)copyLink:(NSMenuItem*)i { client->setClipboard(str((NSString*)i.representedObject)); }
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)s { return NSDragOperationCopy; }
- (BOOL)performDragOperation:(id<NSDraggingInfo>)s { std::vector<Str> l; for (NSURL* u in [s.draggingPasteboard readObjectsForClasses:@[NSURL.class] options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}]) l.push_back(str(u.path)); if (l.empty()) return NO; NSPoint p = [self convertPoint:s.draggingLocation fromView:nil]; TELL(dropFiles(p.x / zoom, p.y / zoom, l)); return YES; }
// ---- keyboard: the page sees keydown first; then macOS text input turns keys into text, marked text or editing commands
static void keyNames(NSEvent* e, Str& key, Str& code, int& kc) {
  struct K { int vk; const char* key; const char* code; int kc; }; static const K T_[] = {{36, "Enter", "Enter", 13}, {76, "Enter", "NumpadEnter", 13}, {48, "Tab", "Tab", 9}, {49, " ", "Space", 32}, {51, "Backspace", "Backspace", 8}, {117, "Delete", "Delete", 46}, {53, "Escape", "Escape", 27}, {123, "ArrowLeft", "ArrowLeft", 37}, {124, "ArrowRight", "ArrowRight", 39}, {125, "ArrowDown", "ArrowDown", 40}, {126, "ArrowUp", "ArrowUp", 38}, {115, "Home", "Home", 36}, {119, "End", "End", 35}, {116, "PageUp", "PageUp", 33}, {121, "PageDown", "PageDown", 34}, {56, "Shift", "ShiftLeft", 16}, {60, "Shift", "ShiftRight", 16}, {59, "Control", "ControlLeft", 17}, {58, "Alt", "AltLeft", 18}, {61, "Alt", "AltRight", 18}, {55, "Meta", "MetaLeft", 91}, {54, "Meta", "MetaRight", 93}, {57, "CapsLock", "CapsLock", 20}};
  for (auto& k : T_) if (k.vk == e.keyCode) { key = k.key; code = k.code; kc = k.kc; return; }
  static const char* L[] = {"KeyA", "KeyS", "KeyD", "KeyF", "KeyH", "KeyG", "KeyZ", "KeyX", "KeyC", "KeyV", "IntlBackslash", "KeyB", "KeyQ", "KeyW", "KeyE", "KeyR", "KeyY", "KeyT", "Digit1", "Digit2", "Digit3", "Digit4", "Digit6", "Digit5", "Equal", "Digit9", "Digit7", "Minus", "Digit8", "Digit0", "BracketRight", "KeyO", "KeyU", "BracketLeft", "KeyI", "KeyP", "", "KeyL", "KeyJ", "Quote", "KeyK", "Semicolon", "Backslash", "Comma", "Slash", "KeyN", "KeyM", "Period", "", "", "Backquote"};
  code = e.keyCode < 51 ? L[e.keyCode] : ""; key = str(e.modifierFlags & (NSEventModifierFlagControl | NSEventModifierFlagCommand) ? e.charactersIgnoringModifiers : e.characters); if (key.empty()) { key = "Dead"; kc = 229; return; }
  if (sv(code).starts_with("Key")) kc = code[3]; else if (sv(code).starts_with("Digit")) kc = code[5]; else { static const std::unordered_map<Str, int> O = {{"Minus", 189}, {"Equal", 187}, {"BracketLeft", 219}, {"BracketRight", 221}, {"Semicolon", 186}, {"Quote", 222}, {"Backslash", 220}, {"Comma", 188}, {"Period", 190}, {"Slash", 191}, {"Backquote", 192}}; auto i = O.find(code); kc = i == O.end() ? 0 : i->second; }
}
- (void)keyDown:(NSEvent*)e {
  Str k, c; int kc = 0; keyNames(e, k, c, kc); auto p = self.page; if (!p) return; p->input(); if (marked) { [self interpretKeyEvents:@[e]]; return; }
  if (p->key(true, k, c, kc, mods(e), e.isARepeat)) { client->publish(); return; } if (p->isEditing()) { client->publish(); [self interpretKeyEvents:@[e]]; client->publish(); }
}
- (void)keyUp:(NSEvent*)e { Str k, c; int kc = 0; keyNames(e, k, c, kc); TELL(key(false, k, c, kc, mods(e), false)); }
- (void)flagsChanged:(NSEvent*)e { Str k, c; int kc = 0; keyNames(e, k, c, kc); static const std::unordered_map<Str, NSEventModifierFlags> F = {{"Shift", NSEventModifierFlagShift}, {"Control", NSEventModifierFlagControl}, {"Alt", NSEventModifierFlagOption}, {"Meta", NSEventModifierFlagCommand}}; auto i = F.find(k); if (i != F.end()) TELL(key((e.modifierFlags & i->second) != 0, k, c, kc, mods(e), false)); }
- (void)insertText:(id)s replacementRange:(NSRange)r { NSString* t = [s isKindOfClass:NSAttributedString.class] ? [s string] : s; if (marked) { marked = nil; TELL(commitComposition(str(t))); } else TELL(insertText(str(t))); }
- (void)setMarkedText:(id)s selectedRange:(NSRange)sel replacementRange:(NSRange)r { NSString* t = [s isKindOfClass:NSAttributedString.class] ? [s string] : s; marked = t.length ? t : nil; markedSel = sel; TELL(setComposition(str(t))); }
- (void)unmarkText { if (!marked) return; NSString* t = marked; marked = nil; TELL(commitComposition(str(t))); [self.inputContext discardMarkedText]; }
- (BOOL)hasMarkedText { return marked != nil; }
- (NSRange)markedRange { return marked ? NSMakeRange(0, marked.length) : NSMakeRange(NSNotFound, 0); }
- (NSRange)selectedRange { return marked ? markedSel : st.editing ? NSMakeRange(0, 0) : NSMakeRange(NSNotFound, 0); }
- (NSArray*)validAttributesForMarkedText { return @[]; }
- (NSAttributedString*)attributedSubstringForProposedRange:(NSRange)r actualRange:(NSRangePointer)a { return nil; }
- (NSUInteger)characterIndexForPoint:(NSPoint)p { return NSNotFound; }
- (NSRect)firstRectForCharacterRange:(NSRange)r actualRange:(NSRangePointer)a { return [self.window convertRectToScreen:[self convertRect:NSMakeRect(st.cx * zoom, st.cy * zoom, std::max(1.f, st.cw) * zoom, st.ch * zoom) toView:nil]]; }
- (void)doCommandBySelector:(SEL)s { NSString* n = NSStringFromSelector(s); if ([n hasSuffix:@":"]) n = [n substringToIndex:n.length - 1]; TELL(command(str(n))); }
- (NSTextInputContext*)inputContext { return st.editing ? [super inputContext] : nil; }
- (void)copy:(id)s { Str t; if (auto p = self.page) t = p->copy(false); if (!t.empty()) client->setClipboard(t); }
- (void)cut:(id)s { Str t; if (auto p = self.page) t = p->copy(true); if (!t.empty()) client->setClipboard(t); }
- (void)paste:(id)s {
  NSPasteboard* b = NSPasteboard.generalPasteboard; NSString* t = [b stringForType:NSPasteboardTypeString]; std::vector<Str> files; NSString* mine = nil; auto p = self.page; if (!p) return; p->input();
  for (NSURL* u in [b readObjectsForClasses:@[NSURL.class] options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}]) files.push_back(str(u.path));
  if (files.empty() && !t) if (NSData* d = [b dataForType:NSPasteboardTypePNG] ?: [[NSBitmapImageRep imageRepWithData:[b dataForType:NSPasteboardTypeTIFF] ?: NSData.data] representationUsingType:NSBitmapImageFileTypePNG properties:@{}]) { mine = [ns(p->tempDir()) stringByAppendingPathComponent:@"image.png"]; [d writeToFile:mine atomically:YES]; files.push_back(str(mine)); }
  if (!files.empty()) { p->pasteFiles(files); if (mine) [NSFileManager.defaultManager removeItemAtPath:mine error:nil]; } else if (t) p->paste(str(t), str([b stringForType:NSPasteboardTypeHTML]));
}
- (void)pasteAsPlainText:(id)s { if (NSString* t = [NSPasteboard.generalPasteboard stringForType:NSPasteboardTypeString]) TELL(paste(str(t), "")); }
- (void)selectAll:(id)s { TELL(selectAll()); }
- (void)undo:(id)s { TELL(command("undo")); }
- (void)redo:(id)s { TELL(command("redo")); }
- (void)pick:(NSMenuItem*)i { popupPick = (int)i.tag; }
@end
#include "accessibility.h"

// ---- Native page controls
#include "chrome.h"

// ---- PageClient: called with the page held, mostly on the engine's thread; whatever touches the window goes to the main one
static void putMovie(FTView* view, void* key, AVPlayer* pl, facet::Rect r, Fit fit, bool shown, int plane) {
  [CATransaction begin]; [CATransaction setDisableActions:YES]; struct End { ~End() { [CATransaction commit]; } } end; auto& m = view->movie; auto it = m.find(key); if (!pl) { if (it != m.end()) { it->second.player = nil; [it->second removeFromSuperlayer]; m.erase(it); } return; }
  AVPlayerLayer* l = it == m.end() ? nil : it->second; if (!l) { if (!shown) return; l = [AVPlayerLayer playerLayerWithPlayer:pl]; l.actions = @{@"bounds": NSNull.null, @"position": NSNull.null, @"hidden": NSNull.null}; m[key] = l; } if (CALayer* in = view->movies[plane]; l.superlayer != in) [in addSublayer:l]; if (l.player != pl) l.player = pl;
  CGFloat z = view->zoom; CGRect f = CGRectMake(r.x * z, r.y * z, r.w * z, r.h * z); if (!CGRectEqualToRect(l.frame, f)) l.frame = f; l.videoGravity = fit == Fit::Cover ? AVLayerVideoGravityResizeAspectFill : fit == Fit::Fill ? AVLayerVideoGravityResize : AVLayerVideoGravityResizeAspect; l.hidden = !shown;
}
static void putSampleLayer(FTView* view, void* key, CALayer* layer, facet::Rect r, Fit fit, bool shown, int plane) {
  [CATransaction begin]; [CATransaction setDisableActions:YES]; struct End { ~End() { [CATransaction commit]; } } end;
  auto& m = view->sampleLayers; auto it = m.find(key);
  if (!layer) { if (it != m.end()) { [it->second removeFromSuperlayer]; m.erase(it); } return; }
  if (it != m.end() && it->second != layer) { [it->second removeFromSuperlayer]; m.erase(it); it = m.end(); }
  if (!shown && it == m.end()) return;
  m[key] = layer;
  if (CALayer* in = view->movies[plane]; layer.superlayer != in) [in addSublayer:layer];
  CGFloat z = view->zoom; CGRect f = CGRectMake(r.x * z, r.y * z, r.w * z, r.h * z);
  if (!CGRectEqualToRect(layer.frame, f)) layer.frame = f;
  if ([layer isKindOfClass:AVSampleBufferDisplayLayer.class]) {
    ((AVSampleBufferDisplayLayer*)layer).videoGravity = fit == Fit::Cover ? AVLayerVideoGravityResizeAspectFill : fit == Fit::Fill ? AVLayerVideoGravityResize : AVLayerVideoGravityResizeAspect;
  }
  layer.hidden = !shown;
}
void Client::scheduleFrame() { [view needFrame]; }
// Called with the page held.
void Client::publish() {
  Page* p = page.get(); if (!p) return;
  State s{p->url(), p->title(), p->isLoading(), p->canGo(-1), p->canGo(1), p->isEditing(), p->canCopy(), p->isPassword()};
  s.generation = p->gen;
  if (s.editing) { s.writable = p->canEdit(); s.undo = p->canUndo(); s.redo = p->canRedo(); facet::Rect c = p->caretRect(); s.cx = c.x; s.cy = c.y; s.cw = c.w; s.ch = c.h; }
  if (s == told) return;
  const bool moved = s.url != told.url || s.generation != told.generation;
  const bool bar = moved || s.title != told.title || s.loading != told.loading || s.back != told.back || s.fwd != told.fwd;
  told = s; FTView* v = view; FTController* c = app;
  if (!v) return;
  if (moved) v->lastHoverLink_.clear();
  // An input event on the main thread can overtake an older queued update.
  uint64_t order = ++sequence;
  onMain(^{
    if (order <= v->appliedState) return;
    bool skipped = order > v->appliedState + 1;
    v->appliedState = order;
    if (s.generation != v->st.generation) objc_setAssociatedObject(v, &ftAXCacheKey, nil, OBJC_ASSOCIATION_ASSIGN);
    if (s.generation != v->st.generation && v->marked) { v->marked = nil; [v.inputContext discardMarkedText]; }
    v->st = s;
    secureTyping(s.password && this->focused() && v.window.firstResponder == v);
    if (moved || skipped) [c hoverLink:@"" external:NO];
    if (bar || skipped) [c syncState];
  });
}
void Client::titleChanged(const Str&) { publish(); } void Client::urlChanged(const Str&) { publish(); } void Client::loading(bool) { publish(); }
void Client::openExternal(const Str& u) { NSURL* x = [NSURL URLWithString:ns(u)]; if ([@[@"http", @"https", @"mailto"] containsObject:x.scheme.lowercaseString ?: @""]) onMain(^{ [NSWorkspace.sharedWorkspace openURL:x]; }); }
void Client::iframeBlocked(const Str& u, bool cp) { FTController* c = app; NSString* url = ns(u); onMain(^{ [c showIframeBanner:url checkpoint:cp]; }); }
void Client::console(const Str& l, const Str& m) { compat.add(l, m); if (aid("FACET_CONSOLE")) fprintf(stderr, "[%s] %s\n", l.c_str(), m.substr(0, 500).c_str()); }
void Client::cursor(Cursor k) { NSCursor* c = NSCursor.arrowCursor; switch (k) { case Cursor::Pointer: c = NSCursor.pointingHandCursor; break; case Cursor::Text: c = NSCursor.IBeamCursor; break; case Cursor::NotAllowed: c = NSCursor.operationNotAllowedCursor; break; case Cursor::Grab: case Cursor::Move: c = NSCursor.openHandCursor; break; case Cursor::Grabbing: c = NSCursor.closedHandCursor; break; case Cursor::ColResize: c = NSCursor.resizeLeftRightCursor; break; case Cursor::RowResize: c = NSCursor.resizeUpDownCursor; break; case Cursor::Crosshair: c = NSCursor.crosshairCursor; break; default: break; } FTView* v = view; onMain(^{ v->cur = c; [c set]; }); }
bool Client::dialog(const Str& kind, const Str& msg) {
  if (!NSThread.isMainThread) { __block bool r = false; Str a = kind, b = msg; askOnMain(^{ r = this->dialog(a, b); }); return r; } const Str &k = kind, &m = msg;
  if (k == "leave") { if (aid("FACET_SNAPSHOT")) return true; NSAlert* a = [NSAlert new]; a.messageText = @"Leave this page?"; a.informativeText = @"What you were writing or uploading here may be lost."; [a addButtonWithTitle:@"Stay"]; [a addButtonWithTitle:@"Leave"].hasDestructiveAction = YES; return [a runModal] == NSAlertSecondButtonReturn; }
  NSAlert* a = [NSAlert new]; a.messageText = ns(m); a.informativeText = @"Message from Facebook"; [a addButtonWithTitle:@"OK"]; if (k != "alert") [a addButtonWithTitle:@"Cancel"]; return [a runModal] == NSAlertFirstButtonReturn;
}
void Client::saveFile(NSData* d, const Str& file) {
  if (!NSThread.isMainThread) { Str f = file; onMain(^{ this->saveFile(d, f); }); return; } const Str& name = file;
  NSSavePanel* s = [NSSavePanel savePanel]; NSString* n = ns(name).lastPathComponent; s.nameFieldStringValue = n.length ? n : @"Download"; [s beginSheetModalForWindow:view.window completionHandler:^(NSModalResponse r) { if (r != NSModalResponseOK) return; NSError* er = nil; if (![d writeToURL:s.URL options:NSDataWritingAtomic error:&er]) { [[NSAlert alertWithError:er] runModal]; return; } [s.URL setResourceValue:@{(id)kLSQuarantineTypeKey: (id)kLSQuarantineTypeWebDownload} forKey:NSURLQuarantinePropertiesKey error:nil]; }];
}
void Client::setClipboard(const Str& s) { if (!NSThread.isMainThread) { Str t = s; onMain(^{ this->setClipboard(t); }); return; } NSPasteboard* b = NSPasteboard.generalPasteboard; [b clearContents]; [b setString:ns(s) forType:NSPasteboardTypeString]; }
void Client::pickFiles(bool multi, const Str& kinds, std::function<void(std::vector<Str>)> cb) {
  if (!NSThread.isMainThread) { Str k = kinds; onMain(^{ this->pickFiles(multi, k, cb); }); return; } const Str& accept = kinds;
  NSOpenPanel* o = [NSOpenPanel openPanel]; o.allowsMultipleSelection = multi; NSMutableArray* ty = [NSMutableArray new]; for (sv a : splitTop(accept, ',')) { a = trim(a); UTType* t = a == "image/*" ? UTTypeImage : a == "video/*" ? UTTypeMovie : a == "audio/*" ? UTTypeAudio : a.starts_with(".") ? [UTType typeWithFilenameExtension:ns(Str(a.substr(1)))] : [UTType typeWithMIMEType:ns(Str(a))]; if (t) [ty addObject:t]; } if (ty.count) o.allowedContentTypes = ty;
  [o beginSheetModalForWindow:view.window completionHandler:^(NSModalResponse r) { std::vector<Str> l; if (r == NSModalResponseOK) for (NSURL* u in o.URLs) l.push_back(str(u.path)); soon(^{ cb(l); }); }];
}
void Client::popupMenu(const std::vector<Str>& items, int sel, facet::Rect at, std::function<void(int)> cb) { if (!NSThread.isMainThread) { auto l = items; onMain(^{ this->popupMenu(l, sel, at, cb); }); return; } FTView* v = view; NSMenu* m = [NSMenu new]; m.autoenablesItems = NO; for (size_t i = 0; i < items.size(); i++) { NSMenuItem* x = [m addItemWithTitle:ns(items[i]) action:@selector(pick:) keyEquivalent:@""]; x.target = v; x.tag = (NSInteger)i; x.state = (int)i == sel; } v->popupPick = -1; dispatch_async(dispatch_get_main_queue(), ^{ [m popUpMenuPositioningItem:sel >= 0 && sel < m.numberOfItems ? [m itemAtIndex:sel] : nil atLocation:NSMakePoint(at.x * v->zoom, at.y * v->zoom) inView:v]; dispatch_async(dispatch_get_main_queue(), ^{ int k = v->popupPick; soon(^{ cb(k); }); }); }); }
bool Client::coast(int goes, float dy) { FTView* v = view; if (!v || isStill) return false; onMain(^{ [v coast:dy goes:goes at:NSZeroPoint mods:0]; }); return true; }
void Client::placeVideo(void* key, AVPlayer* pl, facet::Rect r, Fit fit, bool shown, int plane) {
  auto it = spots.find(key); if (!pl) { if (it == spots.end()) return; spots.erase(it); } else { if (it != spots.end()) { Spot& s = it->second; if (s.pl == pl && s.fit == fit && s.shown == shown && s.plane == plane && s.r.x == r.x && s.r.y == r.y && s.r.w == r.w && s.r.h == r.h) return; } else if (!shown) return; spots[key] = {pl, r, fit, shown, plane}; }
  FTView* v = view; onMain(^{ putMovie(v, key, pl, r, fit, shown, plane); });
}
void Client::placeSampleLayer(void* key, CALayer* layer, facet::Rect r, Fit fit, bool shown, int plane) {
  auto it = sampleSpots.find(key);
  if (!layer) { if (it == sampleSpots.end()) return; sampleSpots.erase(it); }
  else {
    if (it != sampleSpots.end()) {
      SampleSpot& s = it->second;
      if (s.layer == layer && s.fit == fit && s.shown == shown && s.plane == plane && s.r.x == r.x && s.r.y == r.y && s.r.w == r.w && s.r.h == r.h) return;
    } else if (!shown) return;
    sampleSpots[key] = {layer, r, fit, shown, plane};
  }
  FTView* v = view; onMain(^{ putSampleLayer(v, key, layer, r, fit, shown, plane); });
}
void Client::fullscreen(bool on) { if (!NSThread.isMainThread) { onMain(^{ this->fullscreen(on); }); return; } NSWindow* w = view.window; bool is = w.styleMask & NSWindowStyleMaskFullScreen; if (on && !askedFull) wasFull = is; askedFull = on; w.toolbar.visible = !on; if (testing()) return; if (on ? !is : is && !wasFull) [w toggleFullScreen:nil]; }
// While a password is being typed, other programs cannot read the keys.
static void secureTyping(bool on) { static bool now = false; if (on == now) return; now = on; on ? EnableSecureEventInput() : DisableSecureEventInput(); }
void Client::editingChanged() {
  publish(); FTView* v = view; if (!v) return;
  if (v->axInterested) dispatch_async(dispatch_get_main_queue(), ^{
    if (v.window.firstResponder == v) NSAccessibilityPostNotification(v, NSAccessibilityFocusedUIElementChangedNotification);
  }); onMain(^{ if (v->marked) { v->marked = nil; [v.inputContext discardMarkedText]; } secureTyping(v->st.password && this->focused() && v.window.firstResponder == v); }); }
bool Client::visible() { return view && !view->covered; } bool Client::focused() { return isFocused; }
void Client::screenSize(float& w, float& h) { w = screenW; h = screenH; }
Str Client::notify(const Str& op, const std::vector<Str>& a, std::function<void(Str)> cb) {
  // A test profile must never prompt for notification access or affect the real app.
  if (testing() || !NSBundle.mainBundle.bundleIdentifier) {
    if (op == "request") soon(^{ cb("denied"); });
    if (op == "show") soon(^{ cb("error"); });
    return op == "permission" ? "denied" : "";
  }
  FTController* c = app; UNUserNotificationCenter* u = UNUserNotificationCenter.currentNotificationCenter;
  if (op == "request") { [u requestAuthorizationWithOptions:UNAuthorizationOptionAlert | UNAuthorizationOptionSound | UNAuthorizationOptionBadge completionHandler:^(BOOL ok, NSError*) { this->allowed = ok; this->denied = !ok; soon(^{ cb(ok ? "granted" : "denied"); }); }]; return ""; }
  if (op == "show") {
    if (!allowed) { soon(^{ cb("error"); }); return ""; } NSString* id_ = NSUUID.UUID.UUIDString; UNMutableNotificationContent* n = [UNMutableNotificationContent new]; n.title = ns(a.size() > 0 ? a[0] : ""); n.body = ns(a.size() > 1 ? a[1] : ""); n.sound = UNNotificationSound.defaultSound; if (a.size() > 2 && !a[2].empty()) n.threadIdentifier = ns(a[2]);
    onMain(^{ if (c.noteCallbacks.count >= 200) [c.noteCallbacks removeObjectForKey:c.noteCallbacks.allKeys.firstObject]; c.noteCallbacks[id_] = ^{ soon(^{ cb("click"); }); }; }); [u addNotificationRequest:[UNNotificationRequest requestWithIdentifier:id_ content:n trigger:nil] withCompletionHandler:^(NSError* err) {
      if (err) onMain(^{ [c.noteCallbacks removeObjectForKey:id_]; });
      soon(^{ cb(err ? "error" : "show"); });
    }]; return str(id_); }
  if (op == "close" && !a.empty() && !a[0].empty()) {
    NSString* id_ = ns(a[0]);
    onMain(^{ [c.noteCallbacks removeObjectForKey:id_]; });
    [u removePendingNotificationRequestsWithIdentifiers:@[id_]];
    [u removeDeliveredNotificationsWithIdentifiers:@[id_]];
    return "";
  }
  return allowed ? "granted" : denied ? "denied" : "default";
}

// The four places people go. In-page links are used when the page has them, so moving around does not reload everything.
struct Place { NSString *title, *symbol, *path; }; static const Place kPlaces[] = {{@"Home", @"house", @"/"}, {@"Reels", @"play.rectangle", @"/reel/"}, {@"Messages", @"message", @"/messages/"}, {@"Notifications", @"bell", @"/notifications"}};
static NSString* cleanTitle(NSString* t) { NSRange r = [t rangeOfString:@"^\\(\\d+\\+?\\)\\s*" options:NSRegularExpressionSearch]; if (r.location == 0) t = [t substringFromIndex:r.length]; for (NSString* s in @[@" | Facebook", @" - Facebook", @" – Facebook"]) if ([t hasSuffix:s] && t.length > s.length) t = [t substringToIndex:t.length - s.length]; return t.length ? t : @"Facet"; }

@implementation FTController { FTPageControl *control_, *detached_; NSToolbarItem *back_, *fwd_, *reload_, *share_; NSToolbarItemGroup* places_;  FTGlassSurface *iframeBar_, *linkPill_; NSImageView *iframeIcon_, *linkIcon_; NSTextField *iframeLabel_, *linkLabel_; NSString *iframeUrl_, *lastPageUrl_, *dismissedFrame_; uint64_t generation_; NSTextField* addressField_; NSButton* addressOpen_; NSView* host_; NSTextField* findField_; NSTextField* findCount_; dispatch_source_t pressure_; int wasLoading_, unread_, linkSeq_; nw_path_monitor_t paths_; NSString* first_; }
- (Held)page { return [self.view page]; }
- (void)applicationDidFinishLaunching:(NSNotification*)n {
  self.noteCallbacks = [NSMutableDictionary new];
  [self buildMenu]; int W = 1280, H = 860; if (const char* z = aid("FACET_SIZE")) sscanf(z, "%dx%d", &W, &H); NSRect f = NSMakeRect(0, 0, W, H);
  NSWindowStyleMask mask = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable;
  self.window = [[NSWindow alloc] initWithContentRect:f styleMask:mask backing:NSBackingStoreBuffered defer:NO];
  NSWindow* w = self.window; w.title = @"Facet"; w.releasedWhenClosed = NO; w.delegate = self; w.minSize = NSMakeSize(560, 400); w.tabbingMode = NSWindowTabbingModeDisallowed; w.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary; w.titlebarAppearsTransparent = YES; w.titlebarSeparatorStyle = NSTitlebarSeparatorStyleNone;
  control_ = [[FTPageControl alloc] initWithController:self];
  wasLoading_ = -1;
  w.titleVisibility = NSWindowTitleHidden;
  NSToolbar* t = [[NSToolbar alloc] initWithIdentifier:@"Facet.Toolbar"];
  t.delegate = self; t.displayMode = NSToolbarDisplayModeIconOnly;
  t.allowsUserCustomization = YES; t.autosavesConfiguration = !testing();
  t.centeredItemIdentifiers = [NSSet setWithObject:@"page"];
  if (@available(macOS 15.0, *)) t.allowsDisplayModeCustomization = NO;
  w.toolbarStyle = NSWindowToolbarStyleUnified; w.toolbar = t;
  host_ = [[NSView alloc] initWithFrame:f]; host_.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
  self.view = [[FTView alloc] initWithFrame:host_.bounds]; self.view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable; [host_ addSubview:self.view];
  self.view->arrow = [[FTHint alloc] initWithSize:NSMakeSize(44, 44)];
  [host_ addSubview:self.view->arrow];
  // Bottom-left Liquid Glass link preview pill.
  linkPill_ = [[FTGlassSurface alloc] initWithFrame:NSMakeRect(14, 14, 180, 26) radius:13 interactive:NO clear:NO];
  linkPill_->passthrough = YES; linkPill_.alphaValue = 0; linkPill_.hidden = YES; linkPill_.autoresizingMask = NSViewMaxXMargin | NSViewMaxYMargin;
  linkIcon_ = [[NSImageView alloc] initWithFrame:NSMakeRect(9, 6, 14, 14)];
  linkIcon_.symbolConfiguration = [NSImageSymbolConfiguration configurationWithPointSize:10 weight:NSFontWeightSemibold];
  linkIcon_.contentTintColor = NSColor.secondaryLabelColor;
  linkLabel_ = [NSTextField labelWithString:@""]; linkLabel_.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium]; linkLabel_.lineBreakMode = NSLineBreakByTruncatingTail;
  linkLabel_.frame = NSMakeRect(27, 5, 142, 16);
  [linkPill_.body addSubview:linkIcon_]; [linkPill_.body addSubview:linkLabel_]; [host_ addSubview:linkPill_];
  // The page is a custom flipped tile tree. Mirroring it into the title bar
  // can duplicate text and private imagery. Extend only its sampled edge color.
  w.contentView = host_;
  [w center]; if (!testing()) w.frameAutosaveName = @"main"; double z = testing() ? 1 : [NSUserDefaults.standardUserDefaults doubleForKey:@"zoom"]; if (z >= .5 && z <= 3) self.view->zoom = z;
  [control_ setZoomLevel:self.view->zoom];
  [self tint:self.view.dark ? 0x1c1d1e : 0xffffff]; self.view->topColor = 0; [self.view start]; self.view->client->app = self; if (!testing() && NSBundle.mainBundle.bundleIdentifier) { UNUserNotificationCenter* u = UNUserNotificationCenter.currentNotificationCenter; u.delegate = self; Client* k = self.view->client.get(); [u getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings* s) { k->allowed = s.authorizationStatus == UNAuthorizationStatusAuthorized; k->denied = s.authorizationStatus == UNAuthorizationStatusDenied; }]; }
  [w makeKeyAndOrderFront:nil]; [w makeFirstResponder:self.view]; [NSApp activate]; [self.view seenChanged];
  [NSApp addObserver:self forKeyPath:@"effectiveAppearance" options:0 context:nil]; [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(scrollersChanged:) name:NSPreferredScrollerStyleDidChangeNotification object:nil];
  pressure_ = dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE, 0, DISPATCH_MEMORYPRESSURE_WARN | DISPATCH_MEMORYPRESSURE_CRITICAL, dispatch_get_main_queue()); __weak FTController* me = self; dispatch_source_set_event_handler(pressure_, ^{ FTView* v = me.view; if (v) soon(^{ v->client->page->slim(true); }); }); dispatch_resume(pressure_);
  [NSWorkspace.sharedWorkspace.notificationCenter addObserver:self selector:@selector(scrollersChanged:) name:NSWorkspaceAccessibilityDisplayOptionsDidChangeNotification object:nil];
  paths_ = nw_path_monitor_create(); nw_path_monitor_set_queue(paths_, dispatch_get_main_queue()); nw_path_monitor_set_update_handler(paths_, ^(nw_path_t p) { const bool on = nw_path_get_status(p) != nw_path_status_unsatisfied; FTView* v = me.view; if (v) soon(^{ v->client->page->setOnline(on); }); }); nw_path_monitor_start(paths_);
  const char* u = aid("FACET_URL"); if (self.view->st.url.empty() && !self.view->st.loading) [self open:u ? @(u) : first_ ?: kHome]; if (aid("FACET_SNAPSHOT")) [self snapshots];
}
- (void)observeValueForKeyPath:(NSString*)k ofObject:(id)o change:(NSDictionary*)c context:(void*)x { [self.view sync]; }
- (void)scrollersChanged:(NSNotification*)n { [self.view sync]; }
// The title bar takes the colour of the page's top edge, so the two read as one surface.
- (void)tint:(uint32_t)c {
  double r = (c >> 16 & 255) / 255., g = (c >> 8 & 255) / 255., b = (c & 255) / 255.; bool dark = r * .3 + g * .59 + b * .11 < .55;
  NSColor* bg = [NSColor colorWithSRGBRed:r green:g blue:b alpha:1];
  if (![self.window.backgroundColor isEqual:bg]) {
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext* ctx) { ctx.duration = self.view->client && self.view->client->lessMotion() ? 0 : 0.22; self.window.animator.backgroundColor = bg; }];
  }
  NSAppearanceName n = dark ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua;
  if (![self.window.appearance.name isEqual:n]) self.window.appearance = [NSAppearance appearanceNamed:n];
  [self.view syncChromeAppearance]; [control_ updateFocus];
}
- (void)hoverLink:(NSString*)url external:(BOOL)ext {
  if (!linkPill_) return;
  int q = ++linkSeq_;
  if (!url.length) {
    if (linkPill_.hidden) return;
    __weak FTController* me = self;
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext* ctx) { ctx.duration = reducedMotion() ? 0 : 0.13; linkPill_.animator.alphaValue = 0; } completionHandler:^{
      FTController* s = me; if (s && s->linkSeq_ == q) s->linkPill_.hidden = YES;
    }];
    return;
  }
  NSString* display = linkPreview(url);
  if (!display.length) { [self hoverLink:@"" external:NO]; return; }
  if (display.length > 180) display = [[display substringWithRange:[display rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, 179)]] stringByAppendingString:@"…"];
  linkIcon_.image = [NSImage imageWithSystemSymbolName:ext ? @"arrow.up.right" : @"link" accessibilityDescription:nil];
  linkIcon_.contentTintColor = ext ? NSColor.controlAccentColor : NSColor.secondaryLabelColor;
  linkLabel_.stringValue = display;
  NSSize ts = [display sizeWithAttributes:@{NSFontAttributeName: linkLabel_.font}];
  CGFloat pw = std::clamp<CGFloat>(std::ceil(ts.width) + 40, 90, std::min<CGFloat>(420, host_.bounds.size.width - 28));
  [linkPill_ setFrameSize:NSMakeSize(pw, 26)];
  linkLabel_.frame = NSMakeRect(27, 5, pw - 36, 16);
  linkPill_.hidden = NO;
  [NSAnimationContext runAnimationGroup:^(NSAnimationContext* ctx) { ctx.duration = reducedMotion() ? 0 : 0.12; linkPill_.animator.alphaValue = 1; }];
}
// Development aid: writes the window to a PNG after FACET_WAIT seconds, then quits.
- (void)typeKeys:(NSString*)spec {  // "x,y,text": a real click and real key events through AppKit
  NSArray* a = [spec componentsSeparatedByString:@","]; NSPoint p = [self.view convertPoint:NSMakePoint([a[0] doubleValue], [a[1] doubleValue]) toView:nil]; NSInteger n = self.window.windowNumber;
  for (NSEventType t : {NSEventTypeLeftMouseDown, NSEventTypeLeftMouseUp}) { NSEvent* e = [NSEvent mouseEventWithType:t location:p modifierFlags:0 timestamp:0 windowNumber:n context:nil eventNumber:0 clickCount:1 pressure:1]; t == NSEventTypeLeftMouseDown ? [self.view mouseDown:e] : [self.view mouseUp:e]; }
  NSString* s = a[2]; for (NSUInteger i = 0; i < s.length; i++) { NSString* c = [s substringWithRange:NSMakeRange(i, 1)]; unsigned short k = [c isEqual:@"<"] ? 51 : [c isEqual:@"|"] ? 36 : 0; if (k) c = k == 51 ? @"\x7f" : @"\r"; for (NSEventType t : {NSEventTypeKeyDown, NSEventTypeKeyUp}) { NSEvent* e = [NSEvent keyEventWithType:t location:p modifierFlags:0 timestamp:0 windowNumber:n context:nil characters:c charactersIgnoringModifiers:c isARepeat:NO keyCode:k]; t == NSEventTypeKeyDown ? [self.view keyDown:e] : [self.view keyUp:e]; } }
}
- (void)shot:(NSString*)path {
  path = resolveTestPath(path.UTF8String, @"facet-snap");
  NSBitmapImageRep* rep = nil;
  if (NSView* sheet = self.window.attachedSheet.contentView) {
    rep = [sheet bitmapImageRepForCachingDisplayInRect:sheet.bounds];
    [sheet cacheDisplayInRect:sheet.bounds toBitmapImageRep:rep];
  } else {
    using F = CGImageRef (*)(CGRect, uint32_t, uint32_t, uint32_t);
    F cap = (F)dlsym(RTLD_DEFAULT, "CGWindowListCreateImage");
    CGImageRef i = cap ? cap(CGRectNull, 8, (uint32_t)self.window.windowNumber, 1) : nullptr;
    if (i) { rep = [[NSBitmapImageRep alloc] initWithCGImage:i]; CGImageRelease(i); }
  }
  [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:path atomically:YES];
}
// dispatch_after may be late by a tenth of the wait; steps have to be on time.
static void onTime(double s, dispatch_block_t f) { dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, DISPATCH_TIMER_STRICT, dispatch_get_main_queue()); dispatch_source_set_timer(t, dispatch_time(0, s * 1e9), DISPATCH_TIME_FOREVER, 0); dispatch_source_set_event_handler(t, ^{ dispatch_source_cancel(t); f(); }); dispatch_resume(t); }
// FACET_STEPS: one "seconds verb argument" per line. Verbs: click (selector or x,y), js, menu (item title), find, sound, shot, state.
- (void)steps:(NSString*)all {
  for (NSString* l in [all componentsSeparatedByString:@"\n"]) {
    NSArray* a = [l componentsSeparatedByString:@" "]; if (a.count < 2) continue; NSString *v = a[1], *arg = a.count > 2 ? [l substringFromIndex:[a[0] length] + v.length + 2] : @"";
    onTime([a[0] doubleValue], ^{
      Str o; float x = 0, y = 0;
      if ([v isEqual:@"click"]) { if (sscanf(arg.UTF8String, "%f,%f", &x, &y) != 2) { TELL(eval("(()=>{const e=document.querySelector(`" + str(arg) + "`);if(!e)return '';const r=e.getBoundingClientRect();return (r.left+r.width/2)+','+(r.top+r.height/2)})()", &o)); if (sscanf(o.c_str(), "%f,%f", &x, &y) != 2) { printf("no element %s\n", arg.UTF8String); fflush(stdout); return; } } [self typeKeys:[NSString stringWithFormat:@"%f,%f,", x, y]]; }
      else if ([v isEqual:@"reset-test-profile"] && [@(aid("FACET_PROFILE")) isEqual:@"@temp"] && aid("FACET_ALLOW_LOCAL") && aid("FACET_URL") && [@(aid("FACET_URL")) hasPrefix:@"http://127.0.0.1:"])
        [self removeProfileAndOpen:@(aid("FACET_URL"))];
      else if ([v isEqual:@"edit-address"] && self->addressField_) {
        NSTextField* field = self->addressField_;
        field.stringValue = arg;
        [NSNotificationCenter.defaultCenter postNotificationName:NSControlTextDidChangeNotification object:field];
        printf("link editor %s\n", self->addressOpen_.enabled ? "ready" : "disabled");
      }
      else if ([v isEqual:@"close-control"]) [self closeControl:nil];
      else if ([v isEqual:@"toolbar"]) self.window.toolbar.visible = [arg isEqual:@"show"];
      else if ([v isEqual:@"reset-zoom"]) [self->control_->zoomButton performClick:nil];
      else if ([v isEqual:@"control"]) {
        FTPageControl* b = self.activeControl;
        bool focused = b->mode == FTMode::Page ? self.window.firstResponder == self.view :
                       b->mode == FTMode::Find ? !!b->find.currentEditor : !!b->address.currentEditor;
        printf("control %s %s focused %d zoom %.0f history %d%d %s\n",
          b->mode == FTMode::Page ? "page" : b->mode == FTMode::Find ? "find" : "address",
          b.window != self.window ? "missing" : self->detached_ ? "floating" : "inline", focused,
          self.view->zoom * 100, self->back_.enabled, self->fwd_.enabled, b->mode == FTMode::Find ? b->count.stringValue.UTF8String :
          b->mode == FTMode::Address && b->go.enabled ? "ready" : "");
      }
      else if ([v isEqual:@"accessibility"]) {
        BOOL button = NO, link = NO, secure = NO, hidden = NO;
        for (FTAXElement* e in self.view.accessibilityChildren) {
          if ([e.accessibilityLabel isEqual:@"Show replies"] && [e.accessibilityRole isEqual:NSAccessibilityButtonRole])
            button = e.accessibilityEnabled && !NSIsEmptyRect(e.accessibilityFrame);
          if ([e.accessibilityRole isEqual:NSAccessibilityLinkRole]) link = YES;
          if ([e.accessibilitySubrole isEqual:NSAccessibilitySecureTextFieldSubrole]) secure = e.accessibilityValue == nil;
          if ([e.accessibilityLabel isEqual:@"Hidden control"]) hidden = YES;
        }
        printf("roles button %d link %d secure %d hidden %d\n", button, link, secure, hidden);
      }
      else if ([v isEqual:@"address"]) printf("address %s\n", (facebookLink(arg) ?: @"rejected").UTF8String);
      else if ([v isEqual:@"place"]) printf("place %d\n", selectedPlace(arg));
      else if ([v isEqual:@"preview"]) printf("preview %s\n", linkPreview(arg).UTF8String);
      else if ([v isEqual:@"home"]) printf("home %s: %s\n", arg.UTF8String, isHome(str(arg)) ? "yes" : "no"); else if ([v isEqual:@"js"]) { TELL(eval(str(arg), &o)); printf("%s\n", o.c_str()); } else if ([v isEqual:@"menu"]) { __block NSMenuItem* hit = nil; __block __weak void (^walk_)(NSMenu*); void (^walk)(NSMenu*); walk_ = walk = ^(NSMenu* m) { [m update]; for (NSMenuItem* i in m.itemArray) { if ([i.title isEqual:arg]) hit = i; if (i.submenu) walk_(i.submenu); } }; walk(NSApp.mainMenu); printf("menu %s: %s\n", arg.UTF8String, !hit ? "missing" : hit.enabled ? "done" : "greyed"); if (hit.enabled) [NSApp sendAction:hit.action to:hit.target from:hit]; } else if ([v isEqual:@"find"]) { [self showFind:nil]; self->findField_.stringValue = arg; [self findNow:0]; printf("find %s: %s\n", arg.UTF8String, self->findCount_.stringValue.UTF8String); } else if ([v isEqual:@"roll"]) [self.view roll:arg]; else if ([v isEqual:@"pull"]) { FTView* w = self.view; NSPoint c{w.bounds.size.width / 2, w.bounds.size.height / 2}; const float d = arg.floatValue; for (int i = 0; i < 12; i++) [w scroll:c x:0 y:d / 12 mods:0 phase:i ? 1 : 4]; if ([arg hasSuffix:@"!"]) [w scroll:c x:0 y:0 mods:0 phase:2]; } else if ([v isEqual:@"click-wheel"]) { FTView* w = self.view; [w coast:arg.doubleValue goes:0 at:NSMakePoint(w.bounds.size.width / 2, w.bounds.size.height / 2) mods:0]; } else if ([v isEqual:@"key"]) { FTView* w = self.view; Str k = str(arg); auto p = w.page; if (p) p->key(true, k, k, 0, 0, false); } else if ([v isEqual:@"at"]) { FTView* w = self.view; std::lock_guard l(w->glide.m); const int g = w->glide.goes == 2 ? 2 : 0; const Slide& q = g ? w->glide.list : w->glide.win; printf("at %s: %d, off by %.0f\n", arg.UTF8String, q.at, -w->planes[g].position.y * w->glide.points - q.at); } else if ([v isEqual:@"sound"]) printf("sound: %s\n", meterRead().c_str()); else if ([v isEqual:@"shot"]) [self shot:arg];
      else if ([v isEqual:@"state"]) { task_vm_info_data_t vi{}; mach_msg_type_number_t n = TASK_VM_INFO_COUNT; task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &n); rusage ru{}; getrusage(RUSAGE_SELF, &ru); malloc_statistics_t ms{}; malloc_zone_statistics(malloc_default_zone(), &ms); printf("memory %.1f MB (engine %.1f in use, JavaScript and system the rest) peak %.1f MB, cpu %.2f s\n", vi.phys_footprint / 1048576., ms.size_in_use / 1048576., vi.ledger_phys_footprint_peak / 1048576., ru.ru_utime.tv_sec + ru.ru_stime.tv_sec + (ru.ru_utime.tv_usec + ru.ru_stime.tv_usec) / 1e6); } if ([v isEqual:@"state"]) if (auto held_ = self.page) printf("window %s, %s, frames %ld, tiles %.1f MB (%d %d %d %d), link %s\n", self.view->covered ? "covered" : "visible", NSApp.isActive ? "active" : "inactive", self.view->frames.load(), self.view->tiles->bytes() / 1048576., self.view->tiles->held(0), self.view->tiles->held(1), self.view->tiles->held(2), self.view->tiles->held(3), self.view->link.paused ? "paused" : "running");
      fflush(stdout); });
  }
}
- (void)snapshots { if (const char* s = aid("FACET_STEPS")) [self steps:@(s)]; double d = atof(aid("FACET_WAIT") ?: "6"); if (const char* k = aid("FACET_KEYS")) { NSString* spec = @(k); dispatch_after(dispatch_time(0, d * .3e9), dispatch_get_main_queue(), ^{ for (NSString* x in [spec componentsSeparatedByString:@";"]) [self typeKeys:x]; }); } const char* js = aid("FACET_JS"); if (js) dispatch_after(dispatch_time(0, d * .5e9), dispatch_get_main_queue(), ^{ Str o; TELL(eval(js, &o)); printf("%s\n", o.c_str()); fflush(stdout); });
  dispatch_after(dispatch_time(0, d * 1e9), dispatch_get_main_queue(), ^{ using F = CGImageRef (*)(CGRect, uint32_t, uint32_t, uint32_t); F cap = (F)dlsym(RTLD_DEFAULT, "CGWindowListCreateImage"); CGImageRef i = cap ? cap(CGRectNull, 8, (uint32_t)self.window.windowNumber, 1) : nullptr; if (i) { NSString* sp = resolveTestPath(aid("FACET_SNAPSHOT"), @"facet-snap"); if (NSData* png = [[[NSBitmapImageRep alloc] initWithCGImage:i] representationUsingType:NSBitmapImageFileTypePNG properties:@{}]) [png writeToFile:sp atomically:YES]; } printf("badge %s title %s\n", (NSApp.dockTile.badgeLabel ?: @"-").UTF8String, self.window.title.UTF8String); printf("frames %ld avg %.1f ms worst %.1f ms capture %s\n", self.view->frames.load(), self.view->frames ? self.view->frameMs / self.view->frames : 0, self.view->worstMs, i ? "ok" : "failed"); fflush(stdout);
    if (self->addressField_) [self cancelLocation];
    [NSApp terminate:nil]; }); }
- (void)open:(NSString*)u { Str s = str(u); if (!isHome(s)) { self.view->client->openExternal(s); return; } [self showWindow:nil]; TELL(load(s)); }
- (void)showWindow:(id)s { if (!testing() || s) [self.window makeKeyAndOrderFront:nil]; }
- (void)application:(NSApplication*)a openURLs:(NSArray<NSURL*>*)l { if (!l.count) return; if (self.view && self.view->client) [self open:l[0].absoluteString]; else first_ = l[0].absoluteString; }
- (BOOL)applicationShouldHandleReopen:(NSApplication*)a hasVisibleWindows:(BOOL)v { [self.window makeKeyAndOrderFront:nil]; return YES; }
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication*)a { return NO; }  // stays open for messages and notifications, like other chat apps
- (BOOL)applicationSupportsSecureRestorableState:(NSApplication*)a { return YES; }
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication*)a { auto p = self.page; return !p || p->mayLeave() ? NSTerminateNow : NSTerminateCancel; }
- (void)applicationWillTerminate:(NSNotification*)n { [NSApp removeObserver:self forKeyPath:@"effectiveAppearance"]; secureTyping(false); if (auto p = self.page) { takePage(); p->saveStorage(); p->pauseMedia(); const char* ep = getenv("FACET_PROFILE"); if (ep && (!strcmp(ep, "@temp") || !strncmp(ep, "@temp/", 6))) [NSFileManager.defaultManager removeItemAtPath:supportDir() error:nil]; else [NSFileManager.defaultManager removeItemAtPath:[supportDir() stringByAppendingPathComponent:@"Profile/tmp"] error:nil]; } }  // and the page is never given back: nothing may run while the program ends
- (void)focus:(bool)on { FTView* v = self.view; if (!v || !v->client) return; [v facts]; soon(^{ v->client->page->focusChanged(on); v->client->editingChanged(); }); }
- (void)applicationDidBecomeActive:(NSNotification*)n { [self focus:true]; } - (void)applicationDidResignActive:(NSNotification*)n { [self focus:false]; }
- (void)windowDidBecomeKey:(NSNotification*)n { [self focus:true]; } - (void)windowDidResignKey:(NSNotification*)n { [self focus:false]; }
- (void)windowWillClose:(NSNotification*)n { TELL(pauseMedia()); secureTyping(false); }  // the app stays for messages, but nothing keeps playing
- (void)windowDidEnterFullScreen:(NSNotification*)n { Client* c = self.view->client.get(); if (c && !c->askedFull && !c->wasFull && !self.window.toolbar.visible) [self.window toggleFullScreen:nil]; }
- (void)windowDidChangeOcclusionState:(NSNotification*)n { [self.view seenChanged]; }
- (void)windowDidExitFullScreen:(NSNotification*)n { if (auto p = self.page; p && p->fullscreenEl) p->setFullscreen(nullptr); }
- (void)syncState {
  if (!self.view || !self.view->client) return;
  const State& p = self.view->st;
  NSString* t = ns(p.title) ?: @"";
  bool keep = !t.length && p.loading;
  NSRange prefix = [t rangeOfString:@"^\\([0-9]{1,9}\\+?\\)" options:NSRegularExpressionSearch];
  int unread = prefix.length ? [t substringFromIndex:1].intValue : 0;
  if (unread != unread_ && !keep) { unread_ = unread; if (places_.subitems.count > 3) places_.subitems[3].toolTip = unread ? [NSString stringWithFormat:@"Notifications, %d unread (⌘4)", unread] : @"Notifications (⌘4)"; NSApp.dockTile.badgeLabel = unread > 0 ? [NSString stringWithFormat:@"%d", unread] : nil; if (@available(macOS 26.0, *)) { if (places_.subitems.count > 3) places_.subitems[3].badge = unread > 0 ? [NSItemBadge badgeWithCount:unread] : nil; } }
  t = cleanTitle(t);
  Str u = p.url;
  if (!keep) {
    self.window.title = t;
    NSString* host = [NSURL URLWithString:ns(u)].host.lowercaseString;
    [control_ showPage:t host:host];
  }
  [control_ setLoading:p.loading];
  share_.enabled = sv(u).starts_with("http");
  back_.enabled = p.back; fwd_.enabled = p.fwd; int l = p.loading; if (l != wasLoading_) { wasLoading_ = l; reload_.image = [NSImage imageWithSystemSymbolName:l ? @"xmark" : @"arrow.clockwise" accessibilityDescription:l ? @"Stop" : @"Reload"]; reload_.label = reload_.toolTip = l ? @"Stop" : @"Reload"; }
  int at = selectedPlace(ns(u));
  if (places_.selectedIndex != at) places_.selectedIndex = at;
  if (generation_ != p.generation || ![lastPageUrl_ isEqual:ns(u)]) {
    if (generation_ != p.generation) {
      dismissedFrame_ = nil;
      iframeBar_.hidden = YES; iframeUrl_ = nil;
      [self.noteCallbacks removeAllObjects];
    }
    if (self.activeControl->mode == FTMode::Find) [self hideFind:nil];
    generation_ = p.generation; lastPageUrl_ = ns(u);
  }
}
- (void)showIframeBanner:(NSString*)url checkpoint:(BOOL)cp {
  if (!host_) return;
  if (!url.length || [url isEqual:dismissedFrame_]) {
    iframeBar_.hidden = YES; iframeUrl_ = nil;  return;
  }
  iframeUrl_ = url;
  if (!iframeBar_) {
    FTGlassSurface* b = iframeBar_ = [[FTGlassSurface alloc] initWithFrame:NSMakeRect(16, host_.bounds.size.height - 56, host_.bounds.size.width - 32, 44) radius:16 interactive:YES clear:NO];
    b.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
    iframeIcon_ = [[NSImageView alloc] initWithFrame:NSMakeRect(14, 12, 20, 20)];
    iframeIcon_.symbolConfiguration = [NSImageSymbolConfiguration configurationWithPointSize:14 weight:NSFontWeightSemibold];
    [b.body addSubview:iframeIcon_];
    iframeLabel_ = [NSTextField labelWithString:@""]; iframeLabel_.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
    iframeLabel_.lineBreakMode = NSLineBreakByTruncatingMiddle; iframeLabel_.frame = NSMakeRect(42, 13, b.bounds.size.width - 224, 18); iframeLabel_.autoresizingMask = NSViewWidthSizable; [b.body addSubview:iframeLabel_];
    NSButton* openBtn = [NSButton buttonWithTitle:@"Open in Browser" target:self action:@selector(openIframeExternal:)];
    openBtn.bordered = NO; openBtn.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
    openBtn.contentTintColor = NSColor.controlAccentColor;
    openBtn.frame = NSMakeRect(b.bounds.size.width - 176, 8, 134, 28); openBtn.autoresizingMask = NSViewMinXMargin; [b.body addSubview:openBtn];
    NSButton* dimBtn = toolButton(@"xmark", @"Dismiss", self, @selector(hideIframeBanner:));
    dimBtn.frame = NSMakeRect(b.bounds.size.width - 38, 7, 30, 30); dimBtn.autoresizingMask = NSViewMinXMargin; [b.body addSubview:dimBtn];
    b.hidden = YES;
    [host_ addSubview:b];
  }
  NSString* host = [NSURL URLWithString:url].host ?: @"external site";
  iframeIcon_.image = [NSImage imageWithSystemSymbolName:cp ? @"lock.shield.fill" : @"macwindow.badge.plus" accessibilityDescription:nil];
  iframeIcon_.contentTintColor = cp ? NSColor.systemOrangeColor : NSColor.controlAccentColor;

  iframeLabel_.stringValue = cp ? [NSString stringWithFormat:@"Open the security check from %@ in your browser.", host] : [NSString stringWithFormat:@"Content from %@ opens in your browser.", host];
  iframeLabel_.toolTip = iframeLabel_.stringValue;
  BOOL wasHidden = iframeBar_.hidden;
  iframeBar_.hidden = NO;
  if (wasHidden && !self.view->client->lessMotion()) {
    iframeBar_.alphaValue = 0;
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext* ctx) { ctx.duration = 0.2; iframeBar_.animator.alphaValue = 1; }];
    CASpringAnimation* slide = [CASpringAnimation animationWithKeyPath:@"transform.translation.y"];
    slide.fromValue = @12; slide.toValue = @0; slide.damping = 16; slide.stiffness = 280; slide.duration = slide.settlingDuration;
    [iframeBar_.layer addAnimation:slide forKey:@"dropIn"];
  } else {
    iframeBar_.alphaValue = 1;
  }
}
- (void)openIframeExternal:(id)s {
  if (iframeUrl_.length) self.view->client->openExternal(str(iframeUrl_));
  [self hideIframeBanner:s];
}
- (void)hideIframeBanner:(id)s {
  if (!iframeBar_ || iframeBar_.hidden) return;
  dismissedFrame_ = iframeUrl_; iframeUrl_ = nil;
  iframeBar_.hidden = YES;
}
- (NSArray*)toolbarAllowedItemIdentifiers:(NSToolbar*)t {
  return @[@"back", @"forward", @"reload", @"page", @"places", @"find", @"share", @"copy",
           @"browser", @"smaller", @"larger", NSToolbarSpaceItemIdentifier, NSToolbarFlexibleSpaceItemIdentifier];
}
- (NSArray*)toolbarDefaultItemIdentifiers:(NSToolbar*)t {
  return @[@"back", @"forward", @"reload", NSToolbarFlexibleSpaceItemIdentifier,
           @"page", NSToolbarFlexibleSpaceItemIdentifier, @"places", @"find"];
}
- (NSSet*)toolbarImmovableItemIdentifiers:(NSToolbar*)t { return [NSSet setWithObject:@"page"]; }
- (NSToolbarItem*)toolbar:(NSToolbar*)t itemForItemIdentifier:(NSString*)k willBeInsertedIntoToolbar:(BOOL)insert {
  if ([k isEqual:@"page"]) {
    NSToolbarItem* i = [[NSToolbarItem alloc] initWithItemIdentifier:k];
    i.label = i.paletteLabel = @"Page Address";
    i.visibilityPriority = NSToolbarItemVisibilityPriorityUser;
    i.bordered = NO; i.autovalidates = NO;
    i.view = insert ? control_ : [[FTPageControl alloc] initWithController:self];
    return i;
  }
  if ([k isEqual:@"places"]) {
    NSMutableArray *images = [NSMutableArray new], *names = [NSMutableArray new];
    for (auto& p : kPlaces) {
      [images addObject:[NSImage imageWithSystemSymbolName:p.symbol accessibilityDescription:p.title]];
      [names addObject:p.title];
    }
    NSToolbarItemGroup* group = [NSToolbarItemGroup groupWithItemIdentifier:k images:images selectionMode:NSToolbarItemGroupSelectionModeSelectOne labels:names target:self action:@selector(place:)];
    group.label = group.paletteLabel = @"Destinations";
    group.selectedIndex = self.view ? selectedPlace(ns(self.view->st.url)) : -1;
    for (size_t j = 0; j < 4; j++) group.subitems[j].toolTip = [NSString stringWithFormat:@"%@ (⌘%zu)", kPlaces[j].title, j + 1];
    if (insert) {
      places_ = group;
      if (@available(macOS 26.0, *)) if (unread_) group.subitems[3].badge = [NSItemBadge badgeWithCount:unread_];
    }
    return group;
  }
  if ([k isEqual:@"share"]) {
    NSSharingServicePickerToolbarItem* item = [[NSSharingServicePickerToolbarItem alloc] initWithItemIdentifier:k];
    item.delegate = self; item.label = item.paletteLabel = @"Share Page";
    if (insert) share_ = item;
    item.enabled = self.view && sv(self.view->st.url).starts_with("http");
    return item;
  }
  NSDictionary* buttons = @{
    @"back": @[@"Back", @"chevron.backward", @"goBack:", @"⌘["],
    @"forward": @[@"Forward", @"chevron.forward", @"goForward:", @"⌘]"],
    @"reload": @[@"Reload", @"arrow.clockwise", @"reloadOrStop:", @"⌘R"],
    @"find": @[@"Find on Page", @"magnifyingglass", @"showFind:", @"⌘F"],
    @"copy": @[@"Copy Page Address", @"link", @"copyAddress:", @"⇧⌘C"],
    @"browser": @[@"Open in Default Browser", @"safari", @"openInBrowser:", @"⇧⌘O"],
    @"smaller": @[@"Zoom Out", @"minus.magnifyingglass", @"zoomOut:", @"⌘−"],
    @"larger": @[@"Zoom In", @"plus.magnifyingglass", @"zoomIn:", @"⌘+"]
  };
  NSArray* a = buttons[k]; if (!a) return nil;
  NSToolbarItem* i = [[NSToolbarItem alloc] initWithItemIdentifier:k];
  i.label = i.paletteLabel = a[0]; i.toolTip = [NSString stringWithFormat:@"%@ (%@)", a[0], a[3]];
  i.target = self; i.action = NSSelectorFromString(a[2]); i.bordered = YES;
  i.image = [NSImage imageWithSystemSymbolName:a[1] accessibilityDescription:a[0]];
  BOOL back = [k isEqual:@"back"], forward = [k isEqual:@"forward"], reload = [k isEqual:@"reload"];
  i.navigational = back || forward || reload;
  i.autovalidates = !i.navigational;
  if ([k isEqual:@"find"]) i.visibilityPriority = NSToolbarItemVisibilityPriorityLow;
  if (insert) {
    if (back) { back_ = i; i.enabled = self.view && self.view->st.back; }
    if (forward) { fwd_ = i; i.enabled = self.view && self.view->st.fwd; }
    if (reload) { reload_ = i; wasLoading_ = -1; }
  }
  return i;
}
- (void)pageActions:(NSButton*)button {
  NSMenu* menu = [[NSMenu alloc] initWithTitle:@"Page"];
  auto action = [&](NSString* title, NSString* icon, SEL command) {
    NSMenuItem* item = [menu addItemWithTitle:title action:command keyEquivalent:@""];
    item.target = self; item.image = symbol(icon, nil);
  };
  action(@"Copy Page Address", @"link", @selector(copyAddress:));
  action(@"Open in Default Browser", @"safari", @selector(openInBrowser:));
  [menu addItem:NSMenuItem.separatorItem];
  action(@"Find on Page…", @"magnifyingglass", @selector(showFind:));
  action(@"Zoom In", @"plus.magnifyingglass", @selector(zoomIn:));
  action(@"Zoom Out", @"minus.magnifyingglass", @selector(zoomOut:));
  action(@"Actual Size", @"1.magnifyingglass", @selector(zoomReset:));
  [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, button.flipped ? NSHeight(button.bounds) + 6 : -6) inView:button];
}
- (void)customizeToolbar:(id)s { [self.window.toolbar runCustomizationPalette:s]; }
- (NSArray*)itemsForSharingServicePickerToolbarItem:(NSSharingServicePickerToolbarItem*)item {
  NSURL* url = [NSURL URLWithString:ns(self.view->st.url)];
  return url && [@[@"http", @"https"] containsObject:url.scheme] ? @[url] : @[];
}
- (BOOL)validateToolbarItem:(NSToolbarItem*)item {
  if ([item.itemIdentifier isEqual:@"copy"] || [item.itemIdentifier isEqual:@"browser"]) return self.view && sv(self.view->st.url).starts_with("http");
  if (!self.view) return NO;
  if ([item.itemIdentifier isEqual:@"back"]) return self.view->st.back;
  if ([item.itemIdentifier isEqual:@"forward"]) return self.view->st.fwd;
  if (item.action == @selector(zoomIn:)) return self.view->zoom < 3;
  if (item.action == @selector(zoomOut:)) return self.view->zoom > .5;
  return YES;
}
- (void)visit:(int)n {
  if (n < 0 || n >= (int)std::size(kPlaces)) return;
  [self showWindow:nil];
  NSString* path = kPlaces[n].path;
  NSURL* current = [NSURL URLWithString:ns(self.view->st.url)];
  NSString* host = current.host.lowercaseString;
  bool local = aid("FACET_ALLOW_LOCAL") && [host isEqual:@"127.0.0.1"];
  Str result;
  if ([host isEqual:@"www.facebook.com"] || [host isEqual:@"facebook.com"] || [host isEqual:@"m.facebook.com"] || local) {
    auto held = self.page; if (!held) return;
    if (held->js) {
      held->input();
      // Prefer the site's own router so the feed and chat can keep their state.
      held->eval(R"JS((path => {
        const normalize = p => p.replace(/\/$/, '').replace(/^\/reels$/, '/reel');
        const matches = a => a.host === location.host && a.protocol === location.protocol &&
          normalize(a.pathname) === normalize(path) && !a.search && !a.hash && a.getClientRects().length;
        const a = [...document.querySelectorAll('a[href]')].find(matches);
        if (!a) return '';
        a.click();
        return 'ok';
      })(')JS" + str(path) + "')", &result);
    }
  }
  if (result != "ok") {
    NSString* base = local ? ns(originOf(self.view->st.url)) : @"https://www.facebook.com";
    [self open:[base stringByAppendingString:path]];
  }
  [self.window makeFirstResponder:self.view]; [self syncState];
}
- (void)place:(NSToolbarItemGroup*)g { if (g.selectedIndex >= 0) [self visit:(int)g.selectedIndex]; } - (void)goPlace:(NSMenuItem*)i { [self visit:(int)i.tag]; }
// The same control stays under the pointer as the user switches tasks.
// When the toolbar is hidden or overflows, use a temporary floating copy.
- (FTPageControl*)activeControl { return detached_ ?: control_; }
- (BOOL)needsFloatingControl {
  return !control_.window || !self.window.toolbar.visible || control_.hiddenOrHasHiddenAncestor;
}
- (void)windowDidUpdate:(NSNotification*)n { [self reflowControl]; }
- (void)reflowControl {
  // A full-screen transition or toolbar customization can hide a field mid-edit.
  // Move its value, selection and navigation state without restarting the search.
  if (!control_ || !host_ || self.window.attachedSheet) return;
  FTPageControl* old = self.activeControl;
  FTMode mode = old->mode;
  if (mode == FTMode::Page || !!detached_ == [self needsFloatingControl]) return;
  NSTextField* source = mode == FTMode::Find ? old->find : old->address;
  NSString* value = source.stringValue;
  BOOL refocus = source.currentEditor || mode == FTMode::Address || self.window.firstResponder != self.view;
  NSRange range = source.currentEditor ? source.currentEditor.selectedRange : NSMakeRange(value.length, 0);
  NSString* matches = old->count.stringValue;
  [old showMode:FTMode::Page];
  [detached_ removeFromSuperview]; detached_ = nil;
  [self positionControl:mode];
  FTPageControl* bar = self.activeControl;
  NSTextField* target = mode == FTMode::Find ? bar->find : bar->address;
  target.stringValue = value;
  if (mode == FTMode::Address) {
    addressField_ = target; addressOpen_ = bar->go; source.stringValue = @"";
    [bar validateLink];
  } else {
    bar->count.stringValue = target.accessibilityHelp = matches;
    bar->previous.enabled = bar->next.enabled = old->next.enabled;
  }
  if (refocus && [self.window makeFirstResponder:target] && NSMaxRange(range) <= value.length)
    target.currentEditor.selectedRange = range;
  [bar updateFocus];
}
- (void)presentControl:(FTMode)mode {
  [self showWindow:nil];
  if (self.window.attachedSheet) return;
  if (addressField_ && mode != FTMode::Address) [self cancelLocation];
  if (self.activeControl->mode == FTMode::Find && mode != FTMode::Find) [self hideFind:nil];
  [self positionControl:mode];
}
- (void)positionControl:(FTMode)mode {
  if ([self needsFloatingControl]) {
    if (!detached_) {
      detached_ = [[FTPageControl alloc] initWithController:self];
      detached_.autoresizingMask = NSViewMinXMargin | NSViewMaxXMargin | NSViewMinYMargin;
      [detached_ setFrameOrigin:NSMakePoint(std::round(NSMidX(host_.bounds) - 205), host_.bounds.size.height - 48)];
      [host_ addSubview:detached_];
    }
  }
  FTPageControl* bar = self.activeControl;
  [bar showMode:mode];
  if (mode == FTMode::Find) {
    if (findField_ != bar->find) bar->find.stringValue = findField_.stringValue ?: @"";
    findField_ = bar->find; findCount_ = bar->count;
  }
}
- (void)showFind:(id)s {
  [self presentControl:FTMode::Find];
  if (self.activeControl->mode != FTMode::Find) return;
  [self.window makeFirstResponder:findField_]; [findField_ selectText:nil];
  if (findField_.stringValue.length) [self findNow:0];
  else [self.activeControl matches:0 position:0];
  [self.activeControl updateFocus];
}
- (void)clearFind:(id)sender {
  findField_.stringValue = @"";
  [self.window makeFirstResponder:findField_];
  [self findNow:0];
}
- (void)findNow:(int)dir {
  int at = 0, n = 0;
  if (auto p = self.page) n = p->find(str(findField_.stringValue), dir, at);
  [self.activeControl matches:n position:at];
  if (dir) [self.window makeFirstResponder:findField_];
}
- (void)findNext:(id)s { if (!findField_.stringValue.length || self.activeControl->mode != FTMode::Find) [self showFind:s]; else [self findNow:1]; }
- (void)findPrevious:(id)s { if (!findField_.stringValue.length || self.activeControl->mode != FTMode::Find) [self showFind:s]; else [self findNow:-1]; }
- (void)hideFind:(id)s {
  if (self.activeControl->mode != FTMode::Find) return;
  if (findField_.currentEditor) [self.window makeFirstResponder:self.view];
  if (findField_.stringValue.length) {
    int ignored;
    if (auto p = self.page) p->find("", 0, ignored);
  }
  [self.activeControl showMode:FTMode::Page];
  [detached_ removeFromSuperview]; detached_ = nil;
}
- (void)openLocation:(id)sender {
  [self presentControl:FTMode::Address];
  FTPageControl* bar = self.activeControl;
  if (bar->mode != FTMode::Address) return;
  addressField_ = bar->address; addressOpen_ = bar->go;
  addressField_.stringValue = facebookLink(ns(self.view->st.url)) ?: @"";
  [bar validateLink]; [self.window makeFirstResponder:addressField_]; [addressField_ selectText:nil]; [bar updateFocus];
}
- (void)cancelLocation {
  if (!addressField_) return;
  NSTextField* field = addressField_;
  addressField_ = nil; addressOpen_ = nil;
  if (field.currentEditor) [self.window makeFirstResponder:self.view];
  field.stringValue = @"";
  [self.activeControl showMode:FTMode::Page];
  [detached_ removeFromSuperview]; detached_ = nil;
}
- (void)submitLocation:(id)sender {
  NSString* url = facebookLink(addressField_.stringValue);
  if (!url) {
    NSAccessibilityPostNotificationWithUserInfo(self.window, NSAccessibilityAnnouncementRequestedNotification,
      @{NSAccessibilityAnnouncementKey:@"Enter a Facebook or Messenger link.", NSAccessibilityPriorityKey:@(NSAccessibilityPriorityHigh)});
    return;
  }
  [self cancelLocation]; [self.window makeFirstResponder:self.view]; [self open:url];
}
- (void)closeControl:(id)sender {
  NSResponder* r = self.window.firstResponder;
  BOOL onControl = [r isKindOfClass:NSView.class] && [(NSView*)r isDescendantOf:self.activeControl];
  if (addressField_) [self cancelLocation]; else [self hideFind:sender];
  if (onControl) [self.window makeFirstResponder:self.view];
}
- (void)controlTextDidChange:(NSNotification*)n {
  if (n.object == addressField_) [self.activeControl validateLink];
  else if (n.object == findField_) [self findNow:0];
}
- (void)controlTextDidBeginEditing:(NSNotification*)n { [self.activeControl updateFocus]; }
- (void)controlTextDidEndEditing:(NSNotification*)n {
  dispatch_async(dispatch_get_main_queue(), ^{
    [self reflowControl];
    [self.activeControl updateFocus];
    if (n.object == self->addressField_ && !self->addressField_.currentEditor) [self cancelLocation];
  });
}
- (BOOL)control:(NSControl*)c textView:(NSTextView*)v doCommandBySelector:(SEL)s {
  if (c != addressField_ && c != findField_) return NO;
  if (s == @selector(cancelOperation:)) { [self closeControl:c]; return YES; }
  if (s == @selector(insertNewline:) || s == @selector(insertNewlineIgnoringFieldEditor:)) {
    if (c == addressField_) [self submitLocation:c];
    else [self findNow:(NSEvent.modifierFlags & NSEventModifierFlagShift) ? -1 : 1];
    return YES;
  }
  return NO;
}
- (void)goBack:(id)s { TELL(go(-1)); } - (void)goForward:(id)s { TELL(go(1)); }
- (void)reload:(id)s { TELL(reload()); } - (void)reloadOrStop:(id)s { if (auto p = self.page) p->isLoading() ? p->stop() : p->reload(); [self syncState]; }
- (void)setZoom:(CGFloat)z {
  z = std::clamp(z, 0.5, 3.0); if (z == self.view->zoom) return;
  {
    auto held = self.page; if (!held) return;
    self.view->zoom = z;
    // Unchanged CSS rectangles still need their native video layers rescaled.
    for (auto& [key, spot] : self.view->client->spots) putMovie(self.view, key, spot.pl, spot.r, spot.fit, spot.shown, spot.plane);
    for (auto& [key, spot] : self.view->client->sampleSpots) putSampleLayer(self.view, key, spot.layer, spot.r, spot.fit, spot.shown, spot.plane);
    [self.view sync];
  } if (!testing()) [NSUserDefaults.standardUserDefaults setDouble:z forKey:@"zoom"];
  [control_ setZoomLevel:z];
  [self.window.toolbar validateVisibleItems];
}
- (CGFloat)zoomStep:(int)d { static const CGFloat Z[] = {.5, .67, .75, .8, .9, 1, 1.1, 1.25, 1.5, 1.75, 2, 2.5, 3}; CGFloat z = self.view->zoom; if (d > 0) { for (CGFloat k : Z) if (k > z + .01) return k; } else for (int i = 12; i >= 0; i--) if (Z[i] < z - .01) return Z[i]; return z; }
- (void)zoomIn:(id)s { [self setZoom:[self zoomStep:1]]; } - (void)zoomOut:(id)s { [self setZoom:[self zoomStep:-1]]; } - (void)zoomReset:(id)s { [self setZoom:1]; }
- (void)copyAddress:(id)s { self.view->client->setClipboard(self.view->st.url); } - (void)stop:(id)s { TELL(stop()); [self syncState]; }
- (void)openInBrowser:(id)s { [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:ns(self.view->st.url)]]; }
- (void)showLog:(id)s { NSString* p = self.view->client->compat.path; if (![NSFileManager.defaultManager fileExistsAtPath:p]) [NSFileManager.defaultManager createFileAtPath:p contents:CompatLog::head() attributes:@{NSFilePosixPermissions: @0600}]; [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[[NSURL fileURLWithPath:p]]]; }
- (void)clearData:(id)s {
  NSAlert* a = [NSAlert new];
  a.messageText = @"Sign out and remove Facebook data from Facet?";
  a.informativeText = @"This removes cookies, cached files, site storage and encrypted chat keys from this Mac. You may need your Messenger PIN to restore your chats. Your Facebook account stays active.";
  [a addButtonWithTitle:@"Cancel"];
  [a addButtonWithTitle:@"Remove Data"].hasDestructiveAction = YES;
  if ([a runModal] != NSAlertSecondButtonReturn) return;
  [self removeProfileAndOpen:kHome];
}
- (void)removeProfileAndOpen:(NSString*)url {
  NSFileManager* fm = NSFileManager.defaultManager;
  NSError* err = nil; BOOL keyRemoved = NO, logRemoved = NO;
  {
    auto p = self.page;
    if (!p) { NSAlert* a = [NSAlert new]; a.messageText = @"Close the open dialog and try signing out again."; [a runModal]; return; }
    keyRemoved = p->resetSession();
    logRemoved = self.view->client->compat.forget();
    [fm removeItemAtPath:[supportDir() stringByAppendingPathComponent:@"Profile"] error:&err];
    if ([err.domain isEqualToString:NSCocoaErrorDomain] && err.code == NSFileNoSuchFileError) err = nil;
  }
  [self cancelLocation]; [self hideFind:nil]; findField_.stringValue = @""; control_->find.stringValue = @"";
  [self.noteCallbacks removeAllObjects];
  NSApp.dockTile.badgeLabel = nil;
  if (!testing() && NSBundle.mainBundle.bundleIdentifier) {
    UNUserNotificationCenter* center = UNUserNotificationCenter.currentNotificationCenter;
    [center removeAllPendingNotificationRequests]; [center removeAllDeliveredNotifications];
  }
  if (err || !keyRemoved || !logRemoved) {
    NSAlert* a = [NSAlert new]; a.messageText = @"Some local data could not be removed.";
    a.informativeText = err.localizedDescription ?: (!keyRemoved ? @"Facet could not remove the local chat key from Keychain. Unlock your Mac and try again." : @"Facet could not remove the compatibility log. Check its file permissions and try again.");
    [a runModal]; return;
  }
  [self open:url];
}
- (BOOL)validateMenuItem:(NSMenuItem*)i {
  SEL a = i.action; bool shown = self.window.visible || self.window.miniaturized; if (!shown && (a == @selector(goBack:) || a == @selector(goForward:) || a == @selector(reload:) || a == @selector(openInBrowser:) || a == @selector(zoomIn:) || a == @selector(zoomOut:) || a == @selector(zoomReset:) || a == @selector(showFind:))) return NO; if (a == @selector(zoomIn:)) return [self zoomStep:1] != self.view->zoom; if (a == @selector(zoomOut:)) return [self zoomStep:-1] != self.view->zoom;
  if (i.action == @selector(goBack:)) return self.view->st.back; if (i.action == @selector(goForward:)) return self.view->st.fwd; if (i.action == @selector(stop:)) return self.view->st.loading; if (i.action == @selector(zoomReset:)) return self.view->zoom != 1; if (i.action == @selector(openInBrowser:) || i.action == @selector(copyAddress:)) return sv(self.view->st.url).starts_with("http"); return YES; }
- (void)userNotificationCenter:(UNUserNotificationCenter*)c didReceiveNotificationResponse:(UNNotificationResponse*)r withCompletionHandler:(void (^)(void))done { dispatch_async(dispatch_get_main_queue(), ^{ [self.window makeKeyAndOrderFront:nil]; [NSApp activate]; void (^b)(void) = self.noteCallbacks[r.notification.request.identifier]; [self.noteCallbacks removeObjectForKey:r.notification.request.identifier]; if (b) b(); done(); }); }
- (void)userNotificationCenter:(UNUserNotificationCenter*)c willPresentNotification:(UNNotification*)n withCompletionHandler:(void (^)(UNNotificationPresentationOptions))done { done(UNNotificationPresentationOptionBanner | UNNotificationPresentationOptionSound); }
- (void)buildMenu {
  NSMenu* bar = [NSMenu new]; auto menu = [&](NSString* t) { NSMenuItem* i = [bar addItemWithTitle:t action:nil keyEquivalent:@""]; i.submenu = [[NSMenu alloc] initWithTitle:t]; return i.submenu; };
  auto add = [&](NSMenu* m, NSString* t, SEL a, NSString* k, NSEventModifierFlags f = NSEventModifierFlagCommand, id target = nil) { NSMenuItem* i = [m addItemWithTitle:t action:a keyEquivalent:k]; i.keyEquivalentModifierMask = f; i.target = target; return i; }; auto line = [](NSMenu* m) { [m addItem:NSMenuItem.separatorItem]; }; const auto C = NSEventModifierFlagCommand, S = NSEventModifierFlagShift, O = NSEventModifierFlagOption, X = NSEventModifierFlagControl;
  NSMenu* m = menu(@"Facet"); add(m, @"About Facet", @selector(orderFrontStandardAboutPanel:), @""); line(m); add(m, @"Sign Out and Remove Data…", @selector(clearData:), @"", C, self); line(m); add(m, @"Hide Facet", @selector(hide:), @"h"); add(m, @"Hide Others", @selector(hideOtherApplications:), @"h", C | O); add(m, @"Show All", @selector(unhideAllApplications:), @""); line(m); add(m, @"Quit Facet", @selector(terminate:), @"q");
  m = menu(@"File"); add(m, @"Open Facebook Link…", @selector(openLocation:), @"l", C, self); add(m, @"Open Page in Default Browser", @selector(openInBrowser:), @"o", C | S, self); add(m, @"Copy Page Address", @selector(copyAddress:), @"c", C | S, self); line(m); add(m, @"Close Window", @selector(performClose:), @"w");
  m = menu(@"Edit"); add(m, @"Undo", @selector(undo:), @"z"); add(m, @"Redo", @selector(redo:), @"z", C | S); line(m); add(m, @"Cut", @selector(cut:), @"x"); add(m, @"Copy", @selector(copy:), @"c"); add(m, @"Paste", @selector(paste:), @"v"); add(m, @"Paste and Match Style", @selector(pasteAsPlainText:), @"v", C | O | S); add(m, @"Select All", @selector(selectAll:), @"a"); line(m); add(m, @"Find…", @selector(showFind:), @"f", C, self); add(m, @"Find Next", @selector(findNext:), @"g", C, self); add(m, @"Find Previous", @selector(findPrevious:), @"g", C | S, self);
  m = menu(@"View"); add(m, @"Reload", @selector(reload:), @"r", C, self); add(m, @"Stop", @selector(stop:), @".", C, self); line(m); add(m, @"Actual Size", @selector(zoomReset:), @"0", C, self); add(m, @"Zoom In", @selector(zoomIn:), @"+", C, self); { NSMenuItem* i = add(m, @"Zoom In", @selector(zoomIn:), @"=", C, self); i.hidden = YES; i.allowsKeyEquivalentWhenHidden = YES; } add(m, @"Zoom Out", @selector(zoomOut:), @"-", C, self); line(m); add(m, @"Customize Toolbar…", @selector(customizeToolbar:), @"", C, self); line(m); add(m, @"Enter Full Screen", @selector(toggleFullScreen:), @"f", C | X);
  m = menu(@"Go"); add(m, @"Back", @selector(goBack:), @"[", C, self); add(m, @"Forward", @selector(goForward:), @"]", C, self); line(m); for (int i = 0; i < 4; i++) add(m, kPlaces[i].title, @selector(goPlace:), [NSString stringWithFormat:@"%d", i + 1], C, self).tag = i;
  m = menu(@"Window"); add(m, @"Minimize", @selector(performMiniaturize:), @"m"); add(m, @"Zoom", @selector(performZoom:), @""); line(m); add(m, @"Show Facet", @selector(showWindow:), @"0", C | O, self); line(m); add(m, @"Bring All to Front", @selector(arrangeInFront:), @""); NSApp.windowsMenu = m; m = menu(@"Help"); add(m, @"Show Compatibility Log", @selector(showLog:), @"", C, self); NSApp.helpMenu = m; NSApp.mainMenu = bar;
}
@end
int main() { @autoreleasepool { NSApplication* a = NSApplication.sharedApplication; static FTController* c = [FTController new]; a.delegate = c; [a setActivationPolicy:NSApplicationActivationPolicyRegular]; [a run]; } }
