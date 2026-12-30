// Facet CSS: stylesheet parsing, selector matching and the rule index.
//
// Facebook ships ~1.5 MB of StyleX atomic CSS per page: ~20k rules, nearly all of the form
// `.xabc123{prop:value}`. So: rules are string_views into the sheet, single-class selectors
// never allocate, and a declaration body is only parsed the first time it matches something.
#pragma once
#include "dom.h"
#include "props.h"
namespace facet {
struct Decl { P prop; bool important, hasVar; Atom custom; sv value; };

struct DeclBlock {
  std::shared_ptr<const Str> owned;
  sv body;
  std::vector<Decl> decls;
  bool parsed = false, hasCustom = false;
  const std::vector<Decl>& get() { if (!parsed) parse(); return decls; }
  void parse();
  static DeclBlock parseOwned(sv text);
};

enum class Pseudo : uint8_t { None, Fullscreen, Hover, Active, Focus, FocusVisible, FocusWithin, FirstChild, LastChild, OnlyChild, FirstOfType, LastOfType,
  Empty, Disabled, Enabled, Checked, Root, Link, PlaceholderShown, Rtl, Ltr, ReadOnly, Never, Scope, Always };
enum class PseudoElt : uint8_t { None, Before, After, Placeholder, Scrollbar, Unsupported };

struct Selector;
struct Simple {
  enum K : uint8_t { Tag, Id, Class, Attr, Any, State, Not, Is, Where, Has, NthChild, NthLast, NthType } k;
  Pseudo ps = Pseudo::None;
  char op = 0;         // attribute operator: 0 (exists), '=', '~', '|', '^', '$', '*'
  bool ci = false;
  Atom a = 0;
  int A = 0, B = 0;    // An+B
  Str val;
  std::vector<Selector> subs;
};
struct Compound { char comb = 0; std::vector<Simple> parts; };  // comb: relation to the next (left) compound
struct Selector {
  std::vector<Compound> c;  // right to left
  uint32_t spec = 0;
  PseudoElt pe = PseudoElt::None;
  char lead = ' ';          // leading combinator inside :has()
};

struct Rule {
  Atom key;            // indexed class/id/tag
  int32_t sel;         // -1: a bare single-class selector, fully described by `key`
  uint32_t spec, idx;
  int32_t cond;
  uint32_t block;
};
struct Keyframes { std::vector<std::pair<float, uint32_t>> frames; };

struct Sheet {
  Str text;
  struct Slot { uint32_t off, len; std::unique_ptr<DeclBlock> b; }; std::vector<Slot> blocks;  // most rules never match anything, so a block is made when first needed
  DeclBlock* block(uint32_t i) { auto& s = blocks[i]; if (!s.b) { s.b = std::make_unique<DeclBlock>(); s.b->body = sv(text).substr(s.off, s.len); } return s.b.get(); }
  void addBlock(sv body) { blocks.push_back({(uint32_t)(body.data() - text.data()), (uint32_t)body.size(), nullptr}); }
  std::vector<Rule> rules;
  std::vector<Selector> selectors;
  std::unordered_map<Atom, Keyframes> keyframes;
  std::vector<std::pair<Atom, sv>> nonInherited;  // @property --x {inherits:false}
  std::vector<sv> fontFaces;  // @font-face bodies
  Node* owner = nullptr;
  uint32_t ordinal = 0;
  bool ua = false;
};

struct MediaEnv {
  float w = 1280, h = 800;
  bool dark = false;
  float dpr = 2;
  bool still = false;
  int contrast = 0;  // -1 less, 0 no preference, 1 more, 2 custom
  bool reducedTransparency = false;
};
bool evalMedia(sv q, const MediaEnv& env);
bool evalSupports(sv q);
std::vector<Selector> parseSelectorList(sv s, bool* ok = nullptr, bool relative = false);
bool matches(const Selector& s, const Element* e, const Element* scope = nullptr);
Str cssUnescape(sv s);

struct Match { uint64_t key; DeclBlock* block; };

struct StyleEngine {
  enum Kind { Hover, Active, Focus, Structural, Sibling, Has, KindCount };
  std::vector<std::unique_ptr<Sheet>> sheets;
  std::unordered_set<Atom> ancestorKeys, siblingKeys, attrKeys;
  std::unordered_set<Atom> keys[KindCount], ancKeys[KindCount];
  std::unordered_map<Atom, sv> nonInherited;
  MediaEnv env;
  uint32_t generation = 0;  // bumped whenever cached matches become stale

  StyleEngine();
  ~StyleEngine();
  void addSheet(Str text, Node* owner, uint32_t ordinal, bool ua = false);
  void removeSheet(Node* owner);
  void setEnv(const MediaEnv& e);
  bool affects(const Element* e, Kind k) const { return hits(keys[k], e); }
  bool affectsDescendants(const Element* e, Kind k) const { return hits(ancKeys[k], e); }
  void noteHas(Element* at, bool state = false);  // something changed at or below here: :has() may say otherwise further up
  bool hasState = false, hasSibling = false;
  void collect(const Element* e, PseudoElt pe, std::vector<Match>& out);
  const Keyframes* findKeyframes(Atom name, Sheet*& sheet);
  size_t ruleCount() const;

  // Recomputes dirty styles. Returns true when layout is affected.
  bool restyle(Document* doc, double now);
  bool animating = false;  // something needs tick()
  bool moving() const;     // animations exist, even if asleep
  bool still = false;      // the system asks for less motion: no transitions
  // Moves running animations and transitions on. shown: 0 not laid out, 1 off screen, 2 on screen. Endless ones sleep unless on screen. Returns true when another tick is needed.
  bool tick(Document* doc, double now, const std::function<int(Element*)>& shown, bool& layout);
  std::function<void(Element*, const char* type, Atom name)> onAnimationEvent; std::function<void(double ms)> onLater; uint32_t lastGen_ = ~0u; Document* lastDoc_ = nullptr; bool resume();  // a delayed animation asks to be woken, then resumed
  std::function<void(Element*, int)> onRepaint;   // style changed: how much of this element to repaint, see paintChange
  void forgetElement(Element* e);

 private:
  struct Ref { Sheet* s; uint32_t r; };
  struct Cond { int parent; char kind; Str text; int8_t cached; };
  std::unordered_map<Atom, std::vector<Ref>> byClass_, byId_, byTag_;
  std::vector<Ref> universal_;
  std::vector<Cond> conds_;
  struct Cache; std::unique_ptr<Cache> cache_;
  static bool hits(const std::unordered_set<Atom>& s, const Element* e) {
    if (s.empty()) return false;
    if (s.count(0) || s.count(e->tag)) return true;
    for (Atom c : e->classes) if (s.count(c)) return true;
    return false;
  }
  bool condOk(int c);
  void parseRules(Sheet& s, sv text, int cond);
  void index(Sheet* s, uint32_t r);
  void noteInvalidation(const Selector& s, bool nested, bool subject);
  void addRule(Sheet& s, sv prelude, uint32_t block, int cond);
  bool restyleTree(Element* e, Style* parent, bool force, bool parentChanged, double now);
  StyleRef compute(Element* e, PseudoElt pe, const Style* parent, double now);
  bool animate(Element* e, StyleRef& s, const Style* parent, double now);
  void startTransitions(Element* e, const StyleRef& shown, const Style& before, const Style& after, double now);
  friend struct Applier;
};
}  // namespace facet
