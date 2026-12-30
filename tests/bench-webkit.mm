// Minimal AppKit WKWebView harness for head-to-head benchmarking against Facet.app.
// Env: BENCH_URL, BENCH_WAIT (seconds, default 10), BENCH_CLICK (CSS selector),
//      BENCH_SCROLL ("1" to run 3s smooth scroll + rAF gap measurement),
//      BENCH_SCROLL_TARGET (optional CSS selector, defaults to window).
#import <AppKit/AppKit.h>
#import <WebKit/WebKit.h>
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <vector>

static double nowMs() {
  using namespace std::chrono;
  return duration_cast<duration<double, std::milli>>(steady_clock::now().time_since_epoch()).count();
}

@interface BenchDelegate : NSObject <NSApplicationDelegate, WKNavigationDelegate>
@property (strong) NSWindow* win;
@property (strong) WKWebView* web;
@property double navStart;
@property BOOL clicked;
@property BOOL scrolled;
@end

@implementation BenchDelegate
- (void)applicationDidFinishLaunching:(NSNotification*)n {
  printf("pid %d\n", getpid());
  fflush(stdout);

  const char* urlEnv = getenv("BENCH_URL");
  if (!urlEnv || !*urlEnv) {
    fprintf(stderr, "BENCH_URL is required\n");
    [NSApp terminate:nil];
    return;
  }
  double waitSec = getenv("BENCH_WAIT") ? atof(getenv("BENCH_WAIT")) : 10.0;

  WKWebViewConfiguration* cfg = [WKWebViewConfiguration new];
  cfg.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
  cfg.preferences.javaScriptCanOpenWindowsAutomatically = NO;

  NSRect frame = NSMakeRect(0, 0, 1280, 860);
  self.win = [[NSWindow alloc] initWithContentRect:frame
                                         styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable
                                           backing:NSBackingStoreBuffered
                                             defer:NO];
  self.win.title = @"WKWebView Bench";
  self.web = [[WKWebView alloc] initWithFrame:frame configuration:cfg];
  self.web.navigationDelegate = self;
  self.win.contentView = self.web;
  [self.win makeKeyAndOrderFront:nil];
  [NSApp activateIgnoringOtherApps:YES];

  self.navStart = nowMs();
  NSURL* u = [NSURL URLWithString:[NSString stringWithUTF8String:urlEnv]];
  [self.web loadRequest:[NSURLRequest requestWithURL:u]];

  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(waitSec * NSEC_PER_SEC)),
                 dispatch_get_main_queue(), ^{
                   printf("done\n");
                   fflush(stdout);
                   [NSApp terminate:nil];
                 });
}

- (void)webView:(WKWebView*)w didFinishNavigation:(WKNavigation*)nav {
  double elapsed = nowMs() - self.navStart;
  printf("load_ms %.1f\n", elapsed);
  fflush(stdout);

  const char* clickSel = getenv("BENCH_CLICK");
  if (clickSel && *clickSel && !self.clicked) {
    self.clicked = YES;
    NSString* js = [NSString stringWithFormat:
      @"(() => { const b = document.querySelector('%s'); if (b) { b.click(); return 'clicked'; } return 'missing'; })()",
      clickSel];
    [w evaluateJavaScript:js completionHandler:^(id res, NSError*) {
      printf("click %s\n", [[res description] UTF8String] ?: "none");
      fflush(stdout);
      self.navStart = nowMs();
    }];
    return;
  }

  const char* doScroll = getenv("BENCH_SCROLL");
  if (doScroll && strcmp(doScroll, "1") == 0 && !self.scrolled) {
    self.scrolled = YES;
    const char* targetEnv = getenv("BENCH_SCROLL_TARGET");
    NSString* targetExpr = (targetEnv && *targetEnv)
      ? [NSString stringWithFormat:@"document.querySelector('%s') || window", targetEnv]
      : @"window";
    double startDelay = getenv("BENCH_SCROLL_DELAY") ? atof(getenv("BENCH_SCROLL_DELAY")) : 1.0;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(startDelay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
      NSString* js = [NSString stringWithFormat:@"\
        return new Promise(resolve => {\
          const el = %@;\
          const gaps = [];\
          let last = performance.now();\
          const t0 = last;\
          const step = now => {\
            const dt = now - last;\
            if (gaps.length || dt > 0) gaps.push(dt);\
            last = now;\
            if (el === window) window.scrollBy(0, 10);\
            else el.scrollTop += 10;\
            if (now - t0 >= 3000) {\
              const s = gaps.slice().sort((a, b) => a - b);\
              const pick = p => s.length ? s[Math.min(s.length - 1, Math.floor(p * s.length))] : 0;\
              const gt = thr => gaps.filter(x => x > thr).length;\
              resolve({ n: gaps.length, fps: +(gaps.length / ((now - t0) / 1000)).toFixed(1), p50: +pick(0.5).toFixed(2), p95: +pick(0.95).toFixed(2), worst: +(s.at(-1) || 0).toFixed(2), gt17: gt(17), gt33: gt(33), gt50: gt(50) });\
              return;\
            }\
            requestAnimationFrame(step);\
          };\
          requestAnimationFrame(step);\
        });", targetExpr];
      [w callAsyncJavaScript:js arguments:@{} inFrame:nil inContentWorld:WKContentWorld.pageWorld completionHandler:^(id res, NSError* err) {
        if (err) {
          printf("scroll_err %s\n", err.localizedDescription.UTF8String);
        } else if ([res isKindOfClass:NSDictionary.class]) {
          NSDictionary* d = (NSDictionary*)res;
          printf("scroll n=%s fps=%s p50=%sms p95=%sms worst=%sms >17ms=%s >33ms=%s >50ms=%s\n",
                 [d[@"n"] description].UTF8String,
                 [d[@"fps"] description].UTF8String,
                 [d[@"p50"] description].UTF8String,
                 [d[@"p95"] description].UTF8String,
                 [d[@"worst"] description].UTF8String,
                 [d[@"gt17"] description].UTF8String,
                 [d[@"gt33"] description].UTF8String,
                 [d[@"gt50"] description].UTF8String);
        }
        fflush(stdout);
      }];
    });
  }
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication*)a { return YES; }
@end

int main(int argc, const char** argv) {
  @autoreleasepool {
    NSApplication* app = NSApplication.sharedApplication;
    app.activationPolicy = NSApplicationActivationPolicyRegular;
    BenchDelegate* del = [BenchDelegate new];
    app.delegate = del;
    [app run];
  }
  return 0;
}
