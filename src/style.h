// Facet computed styles.
#pragma once
#include "dom.h"
#include "props.h"
namespace facet {
struct Color {
  uint32_t v = 0;  // 0xRRGGBBAA
  bool current = false;
  uint8_t r() const { return v >> 24; } uint8_t g() const { return v >> 16; } uint8_t b() const { return v >> 8; } uint8_t a() const { return v; }
  static Color rgba(int r, int g, int b, float a = 1) {
    auto c = [](float x) { return (uint32_t)std::clamp((int)std::lround(x), 0, 255); };
    return {c(r) << 24 | c(g) << 16 | c(b) << 8 | c(a * 255)};
  }
  bool operator==(const Color&) const = default;
};
struct MathExpr;
struct Length {
  enum K : uint8_t { Auto, Fixed, MinContent, MaxContent, FitContent, None, Expr } k = Auto;
  float px = 0, pct = 0;  // Fixed: px + pct * base
  const MathExpr* e = nullptr;
  static Length fixed(float p, float pc = 0) { return {Fixed, p, pc}; }
  bool isAuto() const { return k == Auto; }
  bool numeric() const { return k == Fixed || k == Expr; }
  bool usesPct() const { return (k == Fixed && pct != 0) || k == Expr; }
  float resolve(float base) const;  // NaN when it depends on an indefinite base or is a keyword
  float orZero(float base) const { float v = resolve(base); return FACET_ISNAN(v) ? 0 : v; }
  bool operator==(const Length&) const = default;
};
struct MathExpr { enum Op { Min, Max, Sum, Scale } op; std::vector<Length> a; float f = 1; };

enum class Display : uint8_t { None, Block, Inline, InlineBlock, Flex, InlineFlex, Grid, InlineGrid, Table, InlineTable, TableRow, TableCell, TableRowGroup, ListItem, Contents, FlowRoot };
enum class Position : uint8_t { Static, Relative, Absolute, Fixed, Sticky };
enum class Overflow : uint8_t { Visible, Hidden, Clip, Auto, Scroll };
enum class Align : uint8_t { Auto, Normal, Stretch, Start, End, Center, Baseline, Between, Around, Evenly };
enum class TextAlign : uint8_t { Start, End, Left, Right, Center, Justify };
enum class White : uint8_t { Normal, Nowrap, Pre, PreWrap, PreLine, BreakSpaces };
enum class VAlign : uint8_t { Baseline, Top, Middle, Bottom, TextTop, TextBottom, Sub, Super, Length };
enum class Fit : uint8_t { Fill, Contain, Cover, None, ScaleDown };
enum class Cursor : uint8_t { Auto, Default, Pointer, Text, NotAllowed, Grab, Grabbing, Move, ColResize, RowResize, None, Crosshair, ZoomIn, Wait };

struct ColorStop { Color c; float pos = kNaN; bool px = false; bool operator==(const ColorStop& o) const { return c == o.c && px == o.px && (pos == o.pos || (FACET_ISNAN(pos) && FACET_ISNAN(o.pos))); } };
struct Gradient { bool radial = false; float angle = 180; bool corner = false; float cx = .5f, cy = .5f; std::vector<ColorStop> stops; bool repeating = false; bool operator==(const Gradient&) const = default; };
struct BgLayer {
  Str url; std::shared_ptr<Gradient> grad;
  Length px = Length::fixed(0), py = Length::fixed(0), w, h;
  uint8_t size = 0;  // 0 explicit/auto, 1 cover, 2 contain
  bool repX = true, repY = true, fixed = false;  // fixed: laid out over the window, not the box
  bool operator==(const BgLayer& o) const { return url == o.url && (grad == o.grad || (grad && o.grad && *grad == *o.grad)) && px == o.px && py == o.py && w == o.w && h == o.h && size == o.size && repX == o.repX && repY == o.repY && fixed == o.fixed; }
};
struct Shadow { float x = 0, y = 0, blur = 0, spread = 0; Color c; bool inset = false; bool operator==(const Shadow&) const = default; };
struct TOp { enum T : uint8_t { Translate, Scale, Rotate, Matrix, Skew } t; Length x = Length::fixed(0), y = Length::fixed(0); float a = 1, b = 1, m[6] = {1, 0, 0, 1, 0, 0}; bool operator==(const TOp&) const = default; };
struct FilterOp { enum T : uint8_t { Blur, Brightness, Contrast, Grayscale, Invert, Opacity, Saturate, Sepia, HueRotate, DropShadow } t; float v = 0; Shadow sh; bool operator==(const FilterOp&) const = default; };
struct Track { enum T : uint8_t { Len, Fr, Auto, MinC, MaxC } t = Auto; Length l; float fr = 0; Length min; bool hasMin = false; bool operator==(const Track&) const = default; };
struct GridTemplate { std::vector<Track> tracks; int autoRepeatAt = -1; bool autoFit = false; std::vector<Track> autoTracks; std::vector<std::pair<Str, int>> names; bool operator==(const GridTemplate&) const = default; };
struct GridArea { Str name; int c0, r0, c1, r1; bool operator==(const GridArea&) const = default; };  // half-open, 0-based
struct GridAreas { std::vector<GridArea> list; int cols = 0, rows = 0; bool operator==(const GridAreas&) const = default; };
struct TransSpec { std::vector<Atom> props; std::vector<float> dur, delay; std::vector<uint8_t> timing; bool operator==(const TransSpec&) const = default; };  // CSS transitions; shorter lists repeat
struct AnimSpec { Atom name = 0; float dur = 0, delay = 0, iter = 1; bool fillF = false, fillB = false, alternate = false, reverse = false, paused = false; uint8_t timing = 0; bool operator==(const AnimSpec&) const = default; };
struct Paint { uint8_t k = 1; Color c; Str url; bool operator==(const Paint&) const = default; };  // 0 none, 1 color, 2 url(#id)

struct VarMap {
  struct Entry { Str raw, resolved; int8_t state = 0; };  // 0 raw, 1 resolving, 2 done, 3 invalid
  std::shared_ptr<VarMap> parent;
  std::unordered_map<Atom, Entry> map;
  int depth = 0;
};

struct RefCount { int n = 0; RefCount& operator=(int v) { n = v; return *this; } operator int&() { return n; } bool operator==(const RefCount&) const { return true; } };  // no part of the value
struct Style {
  RefCount refs; bool operator==(const Style&) const = default;
  // ---- inherited
  std::shared_ptr<VarMap> vars;
  Color color{0x000000ff};
  float fontSize = 16, lineHeight = 0;    // see lhKind
  uint8_t lhKind = 0;                     // 0 normal, 1 multiplier, 2 px
  uint16_t fontWeight = 400;
  bool italic = false, visible = true, rtl = false, pointerEvents = true, userSelect = true;
  Atom family = 0;
  float letterSpacing = 0;
  TextAlign textAlign = TextAlign::Start;
  White white = White::Normal;
  bool breakAll = false, breakWord = false;
  uint8_t transformText = 0;              // 1 upper, 2 lower, 3 capitalize
  Cursor cursor = Cursor::Auto;
  uint8_t listStyle = 1;                  // 0 none, 1 disc, 2 decimal
  uint8_t own = 0;  // set on this element, not inherited: 1 color, 2 fill, 4 stroke, 8 stroke width, 16 fill opacity
  bool basisPct = false;  // flex-basis is a percentage (flex: 1 means 0%)
  Paint fill{1, Color{0x000000ff}}, stroke{0};
  float strokeWidth = 1, fillOpacity = 1, strokeOpacity = 1, dashOffset = 0;
  std::vector<float> dash;
  uint8_t lineCap = 0, lineJoin = 0; bool evenOdd = false, clipEvenOdd = false;
  std::vector<Shadow> textShadow;
  // ---- not inherited
  bool ownVars = false;
  Display display = Display::Inline;
  Position position = Position::Static;
  uint8_t floatK = 0;  // 1 left, 2 right
  Overflow ox = Overflow::Visible, oy = Overflow::Visible;
  bool borderBox = false;
  Length width, height, minW = Length::fixed(0), minH = Length::fixed(0), maxW{Length::None}, maxH{Length::None};
  bool minWAuto = true, minHAuto = true;
  float aspect = 0;
  Length margin[4] = {Length::fixed(0), Length::fixed(0), Length::fixed(0), Length::fixed(0)};   // top right bottom left
  Length padding[4] = {Length::fixed(0), Length::fixed(0), Length::fixed(0), Length::fixed(0)};
  Length inset[4];
  float borderW[4] = {3, 3, 3, 3}; uint8_t borderS[4] = {0, 0, 0, 0};  // 0 none 1 solid 2 dashed 3 dotted
  Color borderC[4] = {{0, true}, {0, true}, {0, true}, {0, true}};
  Length radius[4] = {Length::fixed(0), Length::fixed(0), Length::fixed(0), Length::fixed(0)};   // tl tr br bl
  bool column = false, reverse = false, wrap = false, wrapReverse = false;
  float grow = 0, shrink = 1; Length basis; int order = 0;
  Align justify = Align::Normal, items = Align::Normal, self = Align::Auto, content = Align::Normal, justifyItems = Align::Normal, justifySelf = Align::Auto;
  Length rowGap = Length::fixed(0), colGap = Length::fixed(0);
  int z = 0; bool zAuto = true, isolate = false;
  float opacity = 1;
  Color bg{0};
  std::vector<BgLayer> bgLayers, maskLayers;
  bool bgClipText = false;
  std::vector<Shadow> shadows;
  std::vector<TOp> transform; Length originX = Length::fixed(0, .5f), originY = Length::fixed(0, .5f);
  TOp translate{TOp::Translate}, scale{TOp::Scale}, rotate{TOp::Rotate, {}, {}, 0};
  bool hasTranslate = false, hasScale = false, hasRotate = false;
  std::vector<FilterOp> filter; bool backdrop = false;
  uint8_t snapAxis = 0, snapAlign = 0; bool snapMust = false, snapStop = false, holdX = false, holdY = false, noBar = false;  // axis: 1 x, 2 y; align: 1 start, 2 center, 3 end; hold: overscroll stays here
  Fit fit = Fit::Fill; Length posX = Length::fixed(0, .5f), posY = Length::fixed(0, .5f);
  float outlineW = 3, outlineOff = 0; uint8_t outlineS = 0; Color outlineC{0, true};
  bool underline = false, lineThrough = false, ellipsis = false;
  int lineClamp = 0;
  VAlign valign = VAlign::Baseline; float valignPx = 0;
  bool hasContent = false, contentAttr = false; Str contentText, contentUrl;  // contentAttr: uses attr(), so it depends on the element
  Str clipPathUrl; uint8_t clipShape = 0; Length clipArgs[4];  // 1 inset, 2 circle
  std::shared_ptr<GridTemplate> gridCols, gridRows; Track gridAutoRow, gridAutoCol; std::shared_ptr<GridAreas> gridAreas; std::shared_ptr<std::array<Str, 4>> gridNames;  // names: column start/end, row start/end
  bool masked() const { return !maskLayers.empty() && (!maskLayers[0].url.empty() || maskLayers[0].grad); }
  int gcs = 0, gce = 0, grs = 0, gre = 0;                    // 0 auto, >0 line, <-1000 span n
  std::vector<AnimSpec> anims; std::shared_ptr<TransSpec> trans;
  bool willChange = false;
  Color stopColor{0x000000ff}; float stopOpacity = 1;

  float border(int i) const { return borderS[i] ? borderW[i] : 0; }
  bool isFlex() const { return display == Display::Flex || display == Display::InlineFlex; }
  bool isGrid() const { return display == Display::Grid || display == Display::InlineGrid; }
  bool positioned() const { return position != Position::Static; }
  bool floating() const { return floatK && !outOfFlow(); }
  bool outOfFlow() const { return position == Position::Absolute || position == Position::Fixed; }
  bool hasTransform() const { return !transform.empty() || hasTranslate || hasScale || hasRotate; }
  bool stacking() const { return (positioned() && !zAuto) || opacity < 1 || hasTransform() || !filter.empty() || isolate || position == Position::Fixed || position == Position::Sticky || backdrop || willChange || masked() || clipShape || !clipPathUrl.empty(); }
  bool scrollsY() const { return oy == Overflow::Auto || oy == Overflow::Scroll || oy == Overflow::Hidden; }
  bool scrollsX() const { return ox == Overflow::Auto || ox == Overflow::Scroll || ox == Overflow::Hidden; }
  bool clips() const { return ox != Overflow::Visible || oy != Overflow::Visible; }
  void inheritFrom(const Style& p);
};
bool sameStyle(const Style& was, Style& now);  // equal in every value; shares what is equal
bool inheritedEqual(const Style& a, const Style& b);  // would children come out the same?
int paintChange(const Style& a, const Style& b);  // what has to be drawn again, places aside: 0 nothing, 1 the box itself, 2 all in it
bool layoutEqual(const Style& a, const Style& b);  // may the layout tree be kept?
bool parseColor(sv s, Color& out);
struct LengthCtx { float em = 16, rem = 16, vw = 1280, vh = 800; };
bool parseLength(sv s, Length& out, const LengthCtx& c);
Str computedValue(const Style& s, const Element* e, P p);  // for getComputedStyle
Str colorToCss(Color c);
std::vector<TOp> parseTransform(sv v, const LengthCtx& c);
extern const char kUASheet[];
bool resolveVars(StyleEngine& se, sv in, const Style& s, Str& out);  // replaces var() with values seen from s
}  // namespace facet
