// Facet loop: where the engine runs. The headless shell keeps it on the main thread; the app gives it a thread of its own, so that
// a busy page cannot hold up the window. One lock guards the page: the engine holds it while it works, and the window takes it to pass on a click or a key.
#pragma once
#import <Foundation/Foundation.h>
#include <atomic>
#include <memory>
#include <pthread.h>
namespace facet {
void startEngine();                              // from now on the engine has its own thread
bool onEngine();                                 // is this the engine's thread?
void soon(dispatch_block_t b);                   // run it there, in order
void later(dispatch_time_t t, dispatch_block_t b);
void engineSync(dispatch_block_t b);             // run it there and wait; never while holding the page
CFRunLoopRef engineLoop();
CFRunLoopRef currentLoop();
void postTo(CFRunLoopRef loop, dispatch_block_t b);
void laterOn(CFRunLoopRef loop, dispatch_time_t t, dispatch_block_t b);
struct WorkerThread {
  pthread_t thread{};
  CFRunLoopRef loop = nullptr;
  dispatch_semaphore_t ready = nullptr;
  dispatch_group_t done = nullptr;
  std::atomic<bool> stopping{false}, stopped{false};
  static std::shared_ptr<WorkerThread> start();
  void stop(bool wait, dispatch_block_t cleanup = nil);
  ~WorkerThread();
};
NSOperationQueue* netQueue();                    // where the network reports to; what it says is then passed on with engineSync
void onMain(dispatch_block_t b);                 // at once on the main thread, else as soon as it is free
bool takePage();                                 // false: a message box of the page is open, and the page can do nothing until it closes
void givePage();
bool holdsPage();                                // does this thread hold it?
void askOnMain(dispatch_block_t b);              // the engine waits for an answer from the person; until then takePage() says no
}  // namespace facet
