#include "loop.h"
#include <condition_variable>
#include <mutex>
#include <pthread.h>
namespace facet {
namespace {
// Never destroyed: the engine is still there while the program ends.
struct Lock {
  std::mutex m; std::condition_variable cv; pthread_t owner = nullptr; int depth = 0, wanted = 0; bool asking = false;
  bool take() {
    std::unique_lock l(m); pthread_t me = pthread_self(); if (depth && owner == me) { depth++; return true; } const bool window = pthread_main_np();
    if (window) { wanted++; cv.wait(l, [&] { return !depth || asking; }); wanted--; if (asking) return false; } else cv.wait(l, [&] { return !depth && !wanted; });  // the window goes first
    owner = me; depth = 1; return true;
  }
  void give() { { std::lock_guard l(m); if (--depth) return; owner = nullptr; } cv.notify_all(); }
  void rest() { { std::lock_guard l(m); if (!wanted || depth != 1 || asking) return; } give(); take(); }
}& gLock = *new Lock;
CFRunLoopRef gLoop = nullptr; pthread_t gThread = nullptr; dispatch_semaphore_t gReady;
thread_local CFRunLoopRef tLoop = nullptr;
void* run(void*) {
  @autoreleasepool {
    pthread_setname_np("Facet page"); gThread = pthread_self(); gLoop = tLoop = (CFRunLoopRef)CFRetain(CFRunLoopGetCurrent());
    CFRunLoopSourceContext none{}; none.perform = [](void*) {}; CFRunLoopAddSource(gLoop, CFRunLoopSourceCreate(nullptr, 0, &none), kCFRunLoopCommonModes);  // a loop with nothing to wait for would end
    // Whatever runs in this loop, the script engine's own timers too, runs with the page held.
    CFRunLoopAddObserver(gLoop, CFRunLoopObserverCreateWithHandler(nullptr, kCFRunLoopAllActivities, true, -100, ^(CFRunLoopObserverRef, CFRunLoopActivity a) {
      if (a == kCFRunLoopEntry || a == kCFRunLoopAfterWaiting) gLock.take(); else if (a == kCFRunLoopExit) gLock.give(); else if (a == kCFRunLoopBeforeTimers || a == kCFRunLoopBeforeSources) gLock.rest(); }), kCFRunLoopCommonModes);
    CFRunLoopAddObserver(gLoop, CFRunLoopObserverCreateWithHandler(nullptr, kCFRunLoopBeforeWaiting, true, 10000000, ^(CFRunLoopObserverRef, CFRunLoopActivity) { gLock.give(); }), kCFRunLoopCommonModes);  // after everything else that happens then
    dispatch_semaphore_signal(gReady);
  }
  for (;;) @autoreleasepool { CFRunLoopRunInMode(kCFRunLoopDefaultMode, 1e9, false); }
}
}  // namespace
void startEngine() {
  if (gLoop) return; gReady = dispatch_semaphore_create(0); pthread_attr_t a; pthread_attr_init(&a); pthread_attr_setstacksize(&a, 8 << 20); pthread_attr_set_qos_class_np(&a, QOS_CLASS_USER_INTERACTIVE, 0); pthread_attr_setdetachstate(&a, PTHREAD_CREATE_DETACHED);
  pthread_t t; pthread_create(&t, &a, run, nullptr); pthread_attr_destroy(&a); dispatch_semaphore_wait(gReady, DISPATCH_TIME_FOREVER);
}
bool onEngine() { return gLoop ? pthread_equal(pthread_self(), gThread) : pthread_main_np() != 0; }
void soon(dispatch_block_t b) {
  if (!gLoop) { dispatch_async(dispatch_get_main_queue(), b); return; }
  CFRunLoopPerformBlock(gLoop, kCFRunLoopCommonModes, ^{ gLock.rest(); @autoreleasepool { b(); } }); CFRunLoopWakeUp(gLoop);
}
void later(dispatch_time_t t, dispatch_block_t b) { if (!gLoop) dispatch_after(t, dispatch_get_main_queue(), b); else dispatch_after(t, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{ soon(b); }); }
void engineSync(dispatch_block_t b) { if (onEngine()) { b(); return; } dispatch_semaphore_t s = dispatch_semaphore_create(0); soon(^{ b(); dispatch_semaphore_signal(s); }); dispatch_semaphore_wait(s, DISPATCH_TIME_FOREVER); }
CFRunLoopRef engineLoop() { return gLoop ? gLoop : CFRunLoopGetMain(); }
CFRunLoopRef currentLoop() { return tLoop ? tLoop : engineLoop(); }
void postTo(CFRunLoopRef loop, dispatch_block_t b) {
  if (!loop || loop == gLoop || (!gLoop && loop == CFRunLoopGetMain())) { soon(b); return; }
  CFRunLoopPerformBlock(loop, kCFRunLoopCommonModes, ^{ @autoreleasepool { b(); } });
  CFRunLoopWakeUp(loop);
}
void laterOn(CFRunLoopRef loop, dispatch_time_t t, dispatch_block_t b) {
  if (!loop || loop == gLoop || (!gLoop && loop == CFRunLoopGetMain())) { later(t, b); return; }
  CFRetain(loop);
  dispatch_after(t, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    postTo(loop, ^{ b(); CFRelease(loop); });
  });
}
static void* runWorker(void* arg) {
  std::unique_ptr<std::shared_ptr<WorkerThread>> hold((std::shared_ptr<WorkerThread>*)arg);
  std::shared_ptr<WorkerThread> w = *hold;
  hold.reset();
  @autoreleasepool {
    pthread_setname_np("Facet worker");
    CFRunLoopRef rl = (CFRunLoopRef)CFRetain(CFRunLoopGetCurrent());
    CFRunLoopSourceContext none{}; none.perform = [](void*) {};
    CFRunLoopSourceRef src = CFRunLoopSourceCreate(nullptr, 0, &none);
    CFRunLoopAddSource(rl, src, kCFRunLoopCommonModes);
    CFRelease(src);
    tLoop = w->loop = rl;
    dispatch_semaphore_signal(w->ready);
  }
  while (!w->stopped.load()) @autoreleasepool { CFRunLoopRunInMode(kCFRunLoopDefaultMode, 1e9, false); }
  tLoop = nullptr;
  dispatch_group_leave(w->done);
  return nullptr;
}
std::shared_ptr<WorkerThread> WorkerThread::start() {
  auto w = std::make_shared<WorkerThread>();
  w->ready = dispatch_semaphore_create(0);
  w->done = dispatch_group_create();
  dispatch_group_enter(w->done);
  pthread_attr_t a; pthread_attr_init(&a);
  pthread_attr_setstacksize(&a, 8 << 20);
  pthread_attr_set_qos_class_np(&a, QOS_CLASS_USER_INITIATED, 0);
  pthread_attr_setdetachstate(&a, PTHREAD_CREATE_DETACHED);
  auto* arg = new std::shared_ptr<WorkerThread>(w);
  int error = pthread_create(&w->thread, &a, runWorker, arg);
  pthread_attr_destroy(&a);
  if (error) { delete arg; dispatch_group_leave(w->done); return nullptr; }
  dispatch_semaphore_wait(w->ready, DISPATCH_TIME_FOREVER);
  return w;
}
void WorkerThread::stop(bool wait, dispatch_block_t cleanup) {
  if (!loop) return;
  if (!stopping.exchange(true)) {
    CFRunLoopRef l = (CFRunLoopRef)CFRetain(loop);
    CFRunLoopPerformBlock(l, kCFRunLoopCommonModes, ^{
      @autoreleasepool { if (cleanup) cleanup(); }
      this->stopped.store(true);
      CFRunLoopStop(CFRunLoopGetCurrent());
    });
    CFRunLoopWakeUp(l);
    CFRelease(l);
  }
  if (wait && !pthread_equal(pthread_self(), thread)) dispatch_group_wait(done, DISPATCH_TIME_FOREVER);
}
WorkerThread::~WorkerThread() {
  if (loop) { CFRelease(loop); loop = nullptr; }
}
NSOperationQueue* netQueue() { if (!gLoop) return NSOperationQueue.mainQueue; static NSOperationQueue* q = [] { NSOperationQueue* x = [NSOperationQueue new]; x.maxConcurrentOperationCount = 1; x.qualityOfService = NSQualityOfServiceUserInitiated; return x; }(); return q; }
void onMain(dispatch_block_t b) { if (pthread_main_np()) b(); else dispatch_async(dispatch_get_main_queue(), b); }
bool takePage() { return !gLoop || gLock.take(); }
bool holdsPage() { if (!gLoop) return true; std::lock_guard l(gLock.m); return gLock.depth && pthread_equal(gLock.owner, pthread_self()); }
void givePage() { if (gLoop) gLock.give(); }
void askOnMain(dispatch_block_t b) {
  if (pthread_main_np()) { b(); return; } auto set = [](bool on) { { std::lock_guard l(gLock.m); gLock.asking = on; } gLock.cv.notify_all(); }; set(true); dispatch_sync(dispatch_get_main_queue(), b); set(false);
}
}  // namespace facet
