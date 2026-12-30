// Facet page: one tab. Owns the document, script context, layout, loading, input and editing.
#pragma once
#include "css.h"
#include "html.h"
#include "layout.h"
#include "net.h"
#include "paint.h"
#include <JavaScriptCore/JavaScriptCore.h>
#include <array>
#include <atomic>
#include <deque>
#include <map>
#include <mutex>
#include <optional>
#include <set>
#include <tuple>
@class AVPlayer;
@class CALayer;
namespace facet {
struct MseSource;
enum Mod { Ctrl = 1, Shift = 2, Alt = 4, Meta = 8 };
struct PageClient {
  virtual ~PageClient() = default;
  virtual void scheduleFrame() = 0;                       // call Page::frame() soon
  virtual void titleChanged(const Str&) {}
  virtual void urlChanged(const Str&) {}
  virtual void loading(bool) {}
  virtual void openExternal(const Str&) {}
  virtual void iframeBlocked(const Str& url, bool checkpoint) {}
  virtual void console(const Str& level, const Str& msg) {}
  virtual void cursor(Cursor) {}
  virtual bool dialog(const Str& kind, const Str& msg) { return kind == "leave"; }
  virtual Str notify(const Str& op, const std::vector<Str>& args, std::function<void(Str)> cb) { return "default"; }
  virtual void saveFile(NSData*, const Str& name) {}
  virtual void setClipboard(const Str&) {}
  virtual void pickFiles(bool multiple, const Str& accept, std::function<void(std::vector<Str>)> cb) { cb({}); }
  virtual void popupMenu(const std::vector<Str>& items, int sel, Rect at, std::function<void(int)> cb) {}
  virtual void placeVideo(void* key, AVPlayer* p, Rect r, Fit fit, bool shown, int plane) {}  // r: a place on that plane, see Layout
  virtual void placeSampleLayer(void* key, CALayer* layer, Rect r, Fit fit, bool shown, int plane) {}
  virtual bool hasVideoLayers() { return false; }
  virtual void fullscreen(bool) {}
  virtual bool coast(int goes, float dy) { return false; }  // scroll the window (1) or the list (2) smoothly by so much; false: the page does it
  virtual void editingChanged() {}
  virtual bool lessMotion() { return false; }
  virtual int contrastPreference() { return 0; }
  virtual bool lessTransparency() { return false; }
  virtual bool steadyBars() { return true; }  // false: scrollbars fade when not in use
  virtual bool visible() { return true; }
  virtual bool focused() { return true; }
  virtual void screenSize(float& w, float& h) { w = 1512; h = 982; }
};
struct Media;
struct Canvas { CGContextRef ctx = nullptr; int w = 0, h = 0; CGImageRef snap = nullptr; Color fill{0xff}, stroke{0xff}; Str align, base; float font = 10; CTFontRef ct = nullptr; Str fontSpec, gspec[2]; CGGradientRef grad[2] = {}; double gp[2][6]; CGMutablePathRef path = nullptr, held = nullptr; bool originClean = true; void reset(int w, int h); ~Canvas(); };
class Page;
struct WrapRec { Node* n; JSObjectRef obj; void* weak; bool prot; JSContextGroupRef group; Page* page; };
struct Storage { std::map<Str, Str> kv; std::vector<Str> order; Str file; size_t size = 0; };

class Page : public DomObserver, public LayoutHost, public PaintHost {
 public:
  Node* selOther = nullptr;  // the selection's fixed end
  Page(PageClient* c, Net* n, Str profileDir, bool isWorker = false);
  ~Page() override;
  CFRunLoopRef loop() const { return loop_; }
  void post(dispatch_block_t b) const { postTo(loop_, b); }
  void after(dispatch_time_t t, dispatch_block_t b) const { laterOn(loop_, t, b); }
  // ---- navigation
  void load(const Str& url, const Str& post = "", bool replace = false, bool isPost = false, float restore = 0, int traversal = -1);
  void loadHtml(const Str& html, const Str& url);
  void reload(); void go(int delta); bool canGo(int d) const { int64_t i = int64_t(hist_) + d; return i >= 0 && i < (int64_t)history_.size(); }
  void stop(); bool resetSession();
  bool mayLeave();                                        // asks when the page has something unsaved
  bool online = true; void setOnline(bool on);
  const Str& url() const { return url_; }
  Str title();
  bool isLoading() const { return loading_; }
  std::function<bool(const Str& url)> allowNavigation;    // false: handed to openExternal
  // ---- view
  void resize(float w, float h, float dpr, bool dark);
  bool frame();                                           // true if another frame is wanted
  bool held() const { return held_; }                     // nothing worth showing yet: keep the previous picture
  // What has to be drawn again since the last call, on each plane (see Layout) and in its coordinates. False: nothing may be shown yet.
  struct Damage { std::vector<Rect> at[4]; bool all = false; }; bool takeDamage(Damage& d);
  int wheelGoes() const { return windowTakesWheel() ? 1 : latched_ && latch_ && layout && layout->list.box && layout->list.want == latch_ ? 2 : 0; }  // what the present gesture scrolls: 1 the window, 2 the list on its own plane, 0 something else
  int wheelWould(float x, float y);                       // the same for a gesture that would start there: upwards, plus 4 times downwards; 0: cannot say
  void nudge(int goes, float dy); uint32_t canvas() const;  // canvas: the colour behind the page
  bool listBar(Rect& r, float& strength) { return layout && layout->list.box && Painter::listBar(*layout, layout->list.box, r, strength); } void listRange(float& least, float& most) const;  // how far that list can go, on its plane
  bool windowTakesWheel() const { return latched_ && !latch_ && !fullscreenEl && !(doc && doc->body() && doc->body()->style && doc->body()->style->oy == Overflow::Hidden); }  // the present gesture scrolls the window
  bool simple() const { return layout && layout->lifts.empty() && std::none_of(layout->pins.begin(), layout->pins.end(), [](auto& p) { return p.second.kind == 2; }); }  // scrolling only slides the page plane
  bool windowBar(Rect& r, float& strength) { return layout && layout->root() && Painter::windowBar(*layout, doc, r, strength); }
  void paintPlane(CGContextRef c, float scale, int plane, Rect r); void painted() { images.evict(); }
  void paint(CGContextRef c, float scale, const std::vector<Rect>& rects);
  void wake() { if (!wakeQ_) { wakeQ_ = true; client->scheduleFrame(); } }
  double navT0 = 0; void focusChanged(bool); void visibilityChanged();
  void repaintAll() { full_ = true; wake(); }
  void idle();                                            // stands in for frame() while nobody can see the page
  void slim(bool hard);                                   // gives memory back
  int find(const Str& q, int dir, int& at);               // selects a match (0 nearest, 1 next, -1 previous); returns how many
  bool pans(float x, float y, float dx);                  // would something here scroll sideways?
  Str linkAt(float x, float y, Str& image, ImageRef* imageRef = nullptr);  // what a context menu needs
  // ---- input (viewport coordinates)
  void mouseMove(float x, float y, int buttons, int mods);
  bool mouseDown(float x, float y, int button, int clicks, int mods);  // false: the page shows its own context menu
  void mouseUp(float x, float y, int button, int clicks, int mods);
  void mouseLeave(); void pauseMedia();
  void wheel(float x, float y, float dx, float dy, int mods, int phase = 0, float by = kNaN);  // phase: 0 mouse wheel, 1 fingers down, 2 fingers lifted, 3 momentum, 4 fingers just put down
  bool key(bool down, const Str& key, const Str& code, int keyCode, int mods, bool repeat);  // true: handled, no default
  void insertText(const Str& s, const char* type = "insertText");
  void setComposition(const Str& s); void commitComposition(const Str& s); bool composing() const { return composing_; }
  bool command(const Str& name);                          // AppKit-style editing command
  bool canCopy(); Str copy(bool cut); void paste(const Str& text, const Str& html); void selectAll();
  bool isEditing(); bool isPassword() const; Rect caretRect();
  bool canEdit();
  bool canUndo() { return canEdit() && (!doc->focused->isTextControl() || !undo_.empty()); }
  bool canRedo() { return canEdit() && (!doc->focused->isTextControl() || !redo_.empty()); }
  void look() { geom_ = true; wake(); }  // something new to observe
  void halt(Element* e) { if (doc && e == doc->root()) e = nullptr; std::erase_if(smooth_, [e](auto& s) { return s.e == e; }); }  // a script that sets the position ends a glide
  void input() { userActivated = touched_ = true; lastInput_ = nowMs(); } bool gesture() const { return nowMs() - lastInput_ < 5000; }  // did a person just do something?
  void dropFiles(float x, float y, const std::vector<Str>& paths); void pasteFiles(const std::vector<Str>& paths); JSValueRef fileArray(const std::vector<Str>& paths);
  void getResource(const Request&, std::function<void(const Response&, NSData*, const Str&)>);
  // ---- workers: a page without a view
  Page* parent = nullptr; struct { Str url, name; uint64_t port = 0; bool shared = false, module = false; } worker; const Str& dir() const { return dir_; }
  void openWorker(const Str& base) { url_ = base; setup(); } void retire();
  std::optional<std::pair<NSData*, Str>> blob(const Str& u) { { std::lock_guard lk(blobsMx_); if (auto it = blobs.find(u); it != blobs.end()) return it->second; } return parent ? parent->blob(u) : std::nullopt; }
  void setBlob(const Str& u, NSData* d, const Str& m) { std::lock_guard lk(blobsMx_); blobs[u] = {d, m}; }
  void eraseBlob(const Str& u) { std::lock_guard lk(blobsMx_); blobs.erase(u); }
  void clearBlobs() { std::lock_guard lk(blobsMx_); blobs.clear(); }
  // ---- inspection
  Str dumpText(); Str dumpLayout(int maxDepth = 60); JSValueRef eval(const Str& js, Str* out = nullptr);
  size_t pendingRequests() const { return fetches_.size() + resources_.size(); }

  // ---- shared with the bindings
  PageClient* client; Net* net; Document* doc = nullptr;
  // Only nodes currently exposed to assistive technologies have a token.
  // Disconnection invalidates it even if the address is reused by a new node.
  std::unordered_map<Node*, uint64_t> accessibleNodes;
  uint64_t nextAccessibleToken = 0;
  std::unique_ptr<StyleEngine> styles; std::unique_ptr<Layout> layout; ImageCache images;
  JSContextGroupRef group = nullptr; JSGlobalContextRef js = nullptr; uint64_t gen = 0;
  std::unordered_set<WrapRec*> wraps;
  std::unordered_map<Str, JSObjectRef> hooks;
  std::unordered_map<Atom, JSObjectRef> tagProtos; std::map<Str, JSObjectRef> protos; std::unordered_map<Atom, JSClassRef> tagKinds; std::map<Str, JSClassRef> kinds;
  bool observing = false; Str referrer;
  void flush();                                           // style + layout
  Str resolve(sv u);
  JSValueRef hook(const char* name, std::initializer_list<JSValueRef> args);
  bool hookBool(const char* name, std::initializer_list<JSValueRef> args);
  JSValueRef wrap(Node* n); void log(const Str& lvl, const Str& m) { client->console(lvl, m); }
  bool dispatch(Node* n, const char* type, bool bubbles, bool cancelable);
  void scrollTo(Element* e, float x, float y, bool smooth, bool tick = false); void scrollWindow(float x, float y, bool smooth, bool tick = false); void scrollIntoView(Node* n, const Str& block, bool smooth);
  void setFocus(Element* e, bool visible, bool scroll); void click(Element* e, float x = 0, float y = 0, int detail = 0, int mods = 0);
  void runInserted();                                     // scripts inserted by DOM calls
  void task(JSObjectRef f); uint32_t addTimer(double ms, bool rep); void clearTimer(uint32_t id);
  Str readyState = "loading"; Element* currentScript = nullptr; Element* capture = nullptr; Element* fullscreenEl = nullptr; bool setFullscreen(Element* e);
  void navigate(const Str& u, bool replace); int pushState(const Str& u, bool replace); int historyLength() const { return (int)history_.size(); }
  void fragment(const Str& url, bool replace);
  bool manualScroll() const { return hist_ >= 0 && history_[hist_].manual; }
  void setManualScroll(bool v) { if (hist_ >= 0) history_[hist_].manual = v; }
  void documentWrite(const Str& s) { if (parser_) parser_->write(s); }
  Element* editableRoot(Node* n); void setSelection(PaintSelection s, Node* focus, uint32_t off);
  std::pair<Node*, uint32_t> moveCaret(Node* n, uint32_t off, const Str& dir, const Str& gran); bool caretFrom(float x, float y, Node*& n, uint32_t& off);
  Storage& storage(bool local); void storageDirty(); void saveStorage(); Str tempDir(); std::unordered_set<uint64_t> sockets_; void inert(Node* parsed); void inert(Node* from, Node* copy);
  mutable std::mutex blobsMx_; std::unordered_map<Str, std::pair<NSData*, Str>> blobs;
  std::unordered_map<uint64_t, uint64_t> fetches_;
  std::unordered_map<uint64_t, std::array<JSObjectRef, 3>> fetchFns_;
  inline static std::atomic<uint64_t> nextFetch{1};
  struct PreflightEntry { double expires = 0; std::set<Str> methods, headers; bool starMethods = false, starHeaders = false; };
  std::unordered_map<Str, PreflightEntry> preflights;
  std::unordered_map<uint32_t, std::unique_ptr<Canvas>> canvases; Canvas* canvas(Element* e, bool make);
  Media* media(Element* e, bool make); JSValueRef mediaCall(Element* e, const Str& op, const Str& key, JSValueRef v); std::unordered_map<Element*, std::unique_ptr<Media>> medias;
  std::unordered_map<uint64_t, std::shared_ptr<MseSource>> mseSources; std::unordered_map<Str, uint64_t> mseUrls; uint64_t nextMseId_ = 1;
  void mediaTick(); void markPaint(Node* n, bool own = false); void hurtBox(Node* n, bool own); std::unordered_map<Node*, Str> sheetText;
  std::shared_ptr<bool> alive_ = std::make_shared<bool>(true); bool userActivated = false; bool ask(const Str& kind, const Str& text); std::set<Str> missing; void setSheet(Element* style, const Str& text);
  float vw = 1280, vh = 800, dpr = 2; bool dark = false;
  std::pair<Str, Str> imageUrlFor(Element* e);            // resolved URL
  ImageRef cachedImage(Element* e) { auto [cors, creds] = imageRequestMode(e); return images.peek(imageUrlFor(e).first, cors, creds); }
  // DomObserver / LayoutHost / PaintHost
  void childList(Node*, const std::vector<Node*>&, const std::vector<Node*>&, Node*, Node*) override; void attributeChanged(Element*, Atom, const Str*) override; void characterData(CharData*, const Str&) override;
  void connected(Node*) override; void disconnected(Node*) override; void destroyed(Node*) override;
  bool intrinsicSize(Element* e, float& w, float& h) override; CGImageRef elementImage(Element* e, bool& flipped) override; bool paintVideo(Element* e, Rect r) override; bool videoSize(Element* e, float& w, float& h) override { return intrinsicSize(e, w, h); } Str resolveUrl(sv u) override { return resolve(u); }

 private:
  struct Entry { Str url; uint64_t gen; int state; float scroll = 0; bool manual = false; };
  void hashChanged(const Str& from, const Str& to);
  struct Timer { double due; double every; uint32_t id; bool operator>(const Timer& o) const { return due != o.due ? due > o.due : id > o.id; } };
  struct Res { bool done = false, ok = false; Str key, text; std::vector<std::function<void()>> wait; };
  struct LinkSheet { std::shared_ptr<Res> res; uint32_t ord; bool on; }; std::unordered_map<Element*, LinkSheet> linkSheets_; void applyLink(Element* e); void pageFonts(const Sheet& s);
  std::vector<Entry> history_; int hist_ = -1, nextState_ = 1; Str url_, base_, dir_; bool loading_ = false, laidOut_ = false, wakeQ_ = false, composing_ = false, isWorker_ = false; CFRunLoopRef loop_ = nullptr;
  uint64_t nav_ = 0; int modal_ = 0; std::function<void()> held_nav_;  // a dialog is open: scripts, timers and navigation wait for it
  std::unordered_set<uint64_t> resources_;
  std::unique_ptr<HtmlParser> parser_; bool parsing_ = false; int sheetsPending_ = 0; uint32_t ordinal_ = 0; bool blocked_ = false;
  std::vector<std::pair<Element*, std::shared_ptr<Res>>> deferred_; std::vector<Element*> inserted_; std::unordered_set<Element*> started_;
  std::unordered_map<Str, std::shared_ptr<Res>> res_;
  std::map<uint32_t, Timer> timers_; std::set<std::pair<double, uint32_t>> queue_; uint32_t nextTimer_ = 1; bool timerNested_ = false; CFRunLoopTimerRef clock_ = nullptr; std::deque<JSObjectRef> tasks_; bool taskQ_ = false; int loadBlockers_ = 0; bool parsed_ = false, loadFired_ = false;
  Damage damage_; void hurt(Rect r, const Box* b); void hurtAt(Rect r, int space); void settleList(); void tryList(Element* e); bool windowRoom(float dy) const; Element* listAtEnd(Element* e) const; uint32_t listGen_ = 0, listSeen_ = 0; float klo_ = 0, khi_ = 0; std::unordered_map<Node*, float> washed_; bool vetoed_ = false; Element* over_ = nullptr; bool overQ_ = false; double calm_ = 0; Rect listSee_, listAt_; const Box* caretBox() const; void moved(); std::unordered_map<uintptr_t, Layout::Pin> pins_; float known0_ = 0, known1_ = 0; bool full_ = true, posDirty_ = false, restyled_ = false; struct Sig { Rect r; uint8_t space; }; struct Seen { Rect at; Sig sig; float foot; bool met = false; }; std::unordered_map<uint64_t, Seen> seen_; std::vector<Sig> slid_; std::unordered_map<uint64_t, Sig> sigs_; std::unordered_map<Node*, bool> dirty_;  // to repaint after the next layout; true: only the box itself
 
  struct Snap { Element* e = nullptr; Element* child = nullptr; float x0 = 0, y0 = 0; bool settled = true; uint64_t seq = 0; } snap_; uint64_t snapSeq_ = 0; Element* latch_ = nullptr; bool latched_ = false, resnap_ = false; double lastWheel_ = 0, wheelX_ = 0, wheelY_ = 0;
  void snapEnd(); Element* snapFind(Element* e, float x0, float y0, float& x, float& y, bool clampOnly); bool snapStops(Element* e);
  std::set<Element*> scrolled_; bool winScrolled_ = false;
  struct Smooth { Element* e; float x0, y0, x1, y1, vx, vy; double t0, duration; uint64_t id; };
  std::vector<Smooth> smooth_; uint64_t smoothId_ = 0;
  void startSmooth(Element* e, float x0, float y0, float x1, float y1);
  Element *hover_ = nullptr, *down_ = nullptr; float mx_ = -1, my_ = -1; bool selecting_ = false; Node* anchorN_ = nullptr; uint32_t anchorO_ = 0; float goalX_ = -1; bool barDrag_ = false; float barOff_ = 0; Element* barOn_ = nullptr; uint32_t wordZ_ = 0; bool keyInput_ = false, endQ_ = false, geom_ = true; double tickDue_ = 0; std::unordered_map<Element*, double> settling_; void reveal(Element* e); void imageChanged(const Str& url); void scrollEnds(); Element* barAt(float x, float y, float& top);
  PaintSelection sel_; Node* selFocus_ = nullptr; bool selLost_ = false; uint32_t selOff_ = 0; bool caretOn_ = true; double caretT_ = 0; bool blinkQ_ = false; double barT_ = 0, hiddenAt_ = 0, lastFire_ = 0; bool barQ_ = false; void showBar(Element* e); void fadeBar(); void damageBar(); void extendSelection(float x, float y); bool dragScroll(); float aim(Element* e); int findAt_ = -1; Str findQ_; Str compText_; int compStart_ = 0; Str valueAtFocus_; Str lastTitle_;
  using ImageKey = std::tuple<Str, bool, bool>;
  std::map<ImageKey, std::vector<Element*>> imgWait_; std::unordered_map<Element*, ImageKey> imgPending_;
  std::unordered_map<Element*, int> imgState_;
  std::unordered_set<Element*> frames_;
  Str bannerUrl_;
  std::unordered_multiset<Element*> pendingElements_;
  void retainPending(Element* e) { e->ref(); pendingElements_.insert(e); }
  void releasePending(Element* e) { pendingElements_.erase(pendingElements_.find(e)); e->deref(); }
  Storage local_, session_; Str storeOrigin_; std::map<Str, std::pair<Storage, Storage>> parked_; void openStorage(const Str& origin); uint64_t docReq_ = 0; Str want_; float restore_ = 0; double restoreBy_ = 0, commitT_ = 0, lastInput_ = -1e9; bool failed_ = false, held_ = false, touched_ = false; bool saveQ_ = false;
  struct EditState { Str value; int start, end; bool back; };
  std::vector<EditState> undo_, redo_;

  void teardown(); void setup(); void commit(const Str& html, const Str& url, const Str& source = "", float restore = 0); void pump(); void finishParse(); void maybeLoaded(); void prefetch(const Str& html);
  enum class Access { Normal, Anonymous, Credentials };
  static Access accessFor(Element* e, bool module = false);
  std::unordered_set<Str> credentialedModules_;
  std::shared_ptr<Res> fetchRes(const Str& url, const char* dest, Access mode);
  void consumeScript(const std::shared_ptr<Res>& r);
  bool isModule(Element* e); void loadSources(Element* e); void loadModule(Element* e, std::function<void()> then); JSContext* moduleCtx_ = nil; id moduleHost_ = nil; int inlineModules_ = 0; public: void fetchModule(const Str& url, int id); void runModule(const Str& url, const Str& code, std::function<void(JSValueRef error)> then); private: void runScript(Element* e, const Str& text, const Str& src); bool isJs(Element* e); void startScript(Element* e, bool parserInserted); void loadLink(Element* e, bool parserInserted);
  void startImage(Element* e); void cancelImageWait(Element* e); void imageDone(const Str& url, bool cors, bool creds); void onTimer(); void arm(); void drainTasks(); void diffLayout(bool quiet = false); void setHover(Element* e, float x, float y, int mods, int buttons);
  bool mouse(Node* t, const char* type, float x, float y, int b, int bs, int detail, int mods, Node* rel = nullptr, bool bub = true); void activate(Element* e, bool prevented, int mods); void restartCaret(); bool editValue(Element* e, int a, int b, const Str& s, const char* type, const EditState* restore = nullptr); void focusStep(bool back); bool scrollerAt(Element* from, float dx, float dy, Element*& out);
  friend void installBindings(Page*);
};
void installBindings(Page* p);
void uninstallBindings(JSGlobalContextRef c);
void drainFinalizers(JSContextGroupRef g, bool heapGone = false); void platformInstall(Page* p, JSObjectRef N); void platformTeardown(Page* p); bool platformClear(const Str& dir); bool wrapAlive(Node* n);
// Script values kept on the C++ heap: the collector only scans the stack, so these are protected explicitly.
struct Vals {
  JSContextRef c; std::vector<JSValueRef> v; explicit Vals(JSContextRef x) : c(x) {}
  Vals(JSContextRef x, std::initializer_list<JSValueRef> l) : c(x) { for (auto q : l) push_back(q); }
  Vals(Vals&& o) : c(o.c), v(std::move(o.v)) { o.v.clear(); } Vals(const Vals&) = delete; ~Vals() { for (auto x : v) JSValueUnprotect(c, x); }
  void push_back(JSValueRef x) { JSValueProtect(c, x); v.push_back(x); } size_t size() const { return v.size(); } const JSValueRef* data() const { return v.data(); } bool empty() const { return v.empty(); }
};
JSValueRef jsStr(JSContextRef c, sv s); Str toStr(JSContextRef c, JSValueRef v);
uint32_t u8to16(sv s, uint32_t off); uint32_t u16to8(sv s, uint32_t off);
Canvas* canvasOp(Page* p, Element* e, const Str& op, JSContextRef c, size_t n, const JSValueRef a[], JSValueRef& out);
}  // namespace facet
