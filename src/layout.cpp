#include "layout.h"
namespace facet {
static inline bool def(float f) { return !FACET_ISNAN(f); }
bool radii(const Style& s, Rect r, float q[4], float inset);  // shared with the painter
static bool isReplaced(Element* e) {
  if (e->ns == NS::SVG) return e->tag == T::svg;
  return e->tag == T::img || e->tag == T::video || e->tag == T::canvas || e->tag == T::iframe || e->tag == T::input || e->tag == T::textarea || e->tag == T::select;
}
bool Box::blockLevel() const {
  if (kind == Text || kind == Inline || s->floating()) return false;
  switch (s->display) { case Display::Inline: case Display::InlineBlock: case Display::InlineFlex: case Display::InlineGrid: case Display::InlineTable: return pseudo == 3; default: return true; }
}
float lineHeightOf(const Style& s, const Font* f) { return s.lhKind == 0 ? std::round((f->ascent + f->descent) * 1.02f + .3f) : s.lhKind == 1 ? s.lineHeight * s.fontSize : s.lineHeight; }

// ---------------------------------------------------------------- box tree
Box* Layout::make(Box::Kind k, Node* n, Style* s, Box* parent) {
  pool_.emplace_back();
  Box* b = &pool_.back();
  if (n) { n->ref(); held_.push_back(n); }
  b->kind = k; b->node = n; b->s = s; b->hold = StyleRef(s); b->parent = parent; b->rtl = parent ? parent->rtl : false;
  if (parent) parent->kids.push_back(b);
  return b;
}
void Layout::addText(CharData* t, Box* into) {
  if (t->data.empty()) return;
  Element* pe = t->parentElement(); Box* b = make(Box::Text, t, pe && pe->style ? pe->style.p : into->s, into);
  switch (into->s->transformText) {
    case 1: b->text = t->data; for (auto& c : b->text) if (c >= 'a' && c <= 'z') c -= 32; break;
    case 2: b->text = toLower(t->data); break;
    case 3: { b->text = t->data; bool st = true; for (auto& c : b->text) { if (st && c >= 'a' && c <= 'z') c -= 32; st = isSpace(c); } break; }
    default: break;  // read straight from the node
  }
  t->box = b;
}
sv textOf(const Box* b) { return !b->text.empty() || !b->node || !b->node->isText() ? sv(b->text) : sv(((CharData*)b->node)->data); }

void Layout::buildPseudo(Element* e, StyleRef& st, int which, Box* into) {
  if (!st || st->display == Display::None) return;
  Box* b = make(st->display == Display::Inline ? Box::Inline : Box::Block, e, st.p, into);
  b->pseudo = which;
  if (!st->contentText.empty()) { Box* t = make(Box::Text, nullptr, st.p, b); t->text = st->contentText; }
  normalize(b);
}
void Layout::buildKids(Element* e, Box* into) {
  buildPseudo(e, e->before, 1, into);
  for (Node* n = e->first; n; n = n->next) {
    if (n->isText()) addText((CharData*)n, into);
    else if (n->isElement()) build((Element*)n, into);
  }
  buildPseudo(e, e->after, 2, into);
}
void Layout::build(Element* e, Box* parent) {
  Style* s = e->style.p;
  e->box = nullptr;
  if (!s || s->display == Display::None) return;
  if (e->ns == NS::SVG && e->tag != T::svg) return;
  if (s->display == Display::Contents) { buildKids(e, parent); return; }
  bool rep = isReplaced(e);
  Box* b = make(rep ? Box::Replaced : s->display == Display::Inline && !s->outOfFlow() && !(s->floating() && !(parent->s->isFlex() || parent->s->isGrid())) ? Box::Inline : Box::Block, e, s, parent);
  e->box = b;
  if (e->tag == T::br && e->ns == NS::HTML) { b->br = true; b->kind = Box::Inline; return; }
  if (auto* d = e->attr(T::dir)) {
    if (*d == "auto") { int r = strongDirection(e->isTextControl() ? sv(e->value) : sv(e->textContent())); b->rtl = r >= 0 ? r == 1 : false; }
    else b->rtl = *d == "rtl";
  } else if (s->rtl) b->rtl = true;
  if (rep) { if (host_) { b->iw = b->ih = 0; host_->intrinsicSize(e, b->iw, b->ih); if (b->iw > 0 && b->ih > 0) b->ratio = b->iw / b->ih; }
    if (e->tag == T::svg) if (auto* v = e->attr(T::viewBox)) { auto q = splitSpace(*v); std::vector<sv> c = q.size() == 4 ? q : splitTop(*v, ','); if (c.size() == 4) { float vw_ = toFloat(c[2]), vh_ = toFloat(c[3]); if (vw_ > 0 && vh_ > 0) b->ratio = vw_ / vh_; } }
    return; }
  b->vcenter = (e->tag == T::button && e->ns == NS::HTML) || (s->display == Display::TableCell && s->valign == VAlign::Middle);
  buildKids(e, b);
  if (s->display == Display::ListItem && s->listStyle) {
    int n = 1; if (s->listStyle == 2) for (auto* p = e->prevElement(); p; p = p->prevElement()) if (p->tag == T::li) n++;
    b->text = s->listStyle == 2 ? std::to_string(n) + "." : "•";
  }
  normalize(b);
}
// Gives every block container either all-block or all-inline children.
void Layout::normalize(Box* b) {
  bool flexish = b->kind == Box::Block && (b->s->isFlex() || b->s->isGrid());
  bool anyBlock = false, anyInline = false;
  auto wsOnly = [](Box* t) { if (t->kind != Box::Text) return false; auto w = t->s->white; if (w == White::Pre || w == White::PreWrap || w == White::BreakSpaces) return false; sv x = textOf(t); return std::all_of(x.begin(), x.end(), isSpace); };
  for (Box* k : b->kids) { if (k->outOfFlow()) continue; if (k->blockLevel()) anyBlock = true; else if (!wsOnly(k)) anyInline = true; }
  if (b->kind == Box::Inline) {
    if (!anyBlock) return;
    b->kind = Box::Block; b->hold = StyleRef(new Style(*b->s)); b->hold->refs = 1; b->s = b->hold.p; b->s->display = Display::Block;  // block-in-inline: promote
    if (b->pseudo == 0 && b->node) {}
  }
  auto isTable = [&] { auto d = b->s->display; return d == Display::Table || d == Display::InlineTable || d == Display::TableRow || d == Display::TableRowGroup; };
  if (!flexish && !anyBlock) { if (isTable()) std::erase_if(b->kids, wsOnly); b->inlineCtx = anyInline || std::any_of(b->kids.begin(), b->kids.end(), [](Box* k) { return !k->outOfFlow(); }); return; }
  std::vector<Box*> old = std::move(b->kids); b->kids.clear();
  Box* anon = nullptr;
  for (size_t i = 0; i < old.size(); i++) {
    Box* k = old[i];
    bool inl = !k->outOfFlow() && (flexish ? (k->kind == Box::Text) : !k->blockLevel());
    if (!inl) { if (!(k->outOfFlow() && anon && !flexish)) anon = nullptr; (anon ? anon : b)->kids.push_back(k); k->parent = anon ? anon : b; continue; }
    if (!anon) {
      size_t j = i; bool ws = true;
      for (; j < old.size() && (old[j]->outOfFlow() || (flexish ? old[j]->kind == Box::Text : !old[j]->blockLevel())); j++) if (!old[j]->outOfFlow() && !wsOnly(old[j])) { ws = false; break; }
      if (ws) continue;
      Style* as = new Style; as->inheritFrom(*b->s); as->display = Display::Block; as->ellipsis = false;
      anon = make(Box::Block, b->node, as, b); anon->pseudo = 3; anon->inlineCtx = true; anon->rtl = b->rtl;
    }
    anon->kids.push_back(k); k->parent = anon;
  }
}
// Resolves containing blocks, stacking contexts and clip chains in one pass.
void Layout::link(Box* b, Box* cbAbs, Box* cbFixed, Box* ctx, Box* clip) {
  Style& s = *b->s;
  bool own = b->kind != Box::Text && b->pseudo != 3;
  if (doc_->fullscreen && b->el() == doc_->fullscreen) { cbAbs = cbFixed = clip = nullptr; ctx = root_; }
  if (own && s.position == Position::Absolute) { b->cb = cbAbs; b->clip = cbAbs ? (cbAbs->s->clips() ? cbAbs : cbAbs->clip) : nullptr; }
  else if (own && s.position == Position::Fixed) { b->cb = cbFixed; b->clip = cbFixed ? (cbFixed->s->clips() ? cbFixed : cbFixed->clip) : nullptr; }
  else { b->cb = b->parent; b->clip = clip; }
  b->ctx = ctx;
  if (own && b->outOfFlow()) abs_.push_back(b);
  if (own && s.position == Position::Sticky) sticky_.push_back(b);
  if (own && std::any_of(s.bgLayers.begin(), s.bgLayers.end(), [](auto& l) { return l.fixed; })) washes.push_back(b);
  if (own && ctx && (s.positioned() || s.stacking() || (!s.zAuto && b->flexItem))) { ctx->layers.push_back(b); b->layered = true; }
  Box* myClip = own && s.clips() && b->kind == Box::Block && b != root_ ? b : b->clip;
  bool tf = own && (s.hasTransform() || !s.filter.empty() || s.willChange || s.backdrop);
  Box* nAbs = own && (s.positioned() || tf) ? b : cbAbs;
  Box* nFix = tf ? b : cbFixed;
  Box* nCtx = own && (s.stacking() || (!s.zAuto && b->flexItem)) ? b : ctx;
  bool fl = s.isFlex() || s.isGrid();
  for (Box* k : b->kids) {
    k->flexItem = fl && b->kind == Box::Block;
    link(k, nAbs, nFix, nCtx, myClip);
    if (k->kind != Box::Text && !k->outOfFlow() && (k->pctH || k->s->height.usesPct() || k->s->minH.usesPct() || k->s->maxH.usesPct())) b->pctH = true;
  }
}

// ---------------------------------------------------------------- box model
void Layout::edges(Box* b, float cw) {
  if (b->pseudo == 3) return;
  Style& s = *b->s;
  float base = def(cw) ? cw : 0;
  for (int i = 0; i < 4; i++) {
    b->mAuto[i] = s.margin[i].isAuto();
    b->m[i] = s.margin[i].orZero(base); b->p[i] = std::max(0.f, s.padding[i].orZero(base)); b->b[i] = s.border(i);
  }
}
float Layout::clampW(Box* b, float w, float cw) {
  Style& s = *b->s; float e = s.borderBox ? 0 : b->edgeW();
  auto lim = [&](const Length& l, float dflt) -> float { if (l.k == Length::MinContent || l.k == Length::MaxContent || l.k == Length::FitContent) { intrinsic(b); return l.k == Length::MinContent ? b->minC : b->maxC; } float v = l.resolve(cw); return def(v) ? std::max(v + e, 0.f) : dflt; };
  w = std::min(w, lim(s.maxW, INFINITY)); w = std::max(w, lim(s.minW, 0));
  return std::max(w, b->edgeW());
}
float Layout::clampH(Box* b, float h, float ch) {
  Style& s = *b->s; float e = s.borderBox ? 0 : b->edgeH();
  float mx = s.maxH.resolve(ch), mn = s.minH.resolve(ch);
  if (def(mx)) h = std::min(h, mx + e);
  if (def(mn)) h = std::max(h, mn + e);
  return std::max(h, b->edgeH());
}

void Layout::replacedSize(Box* b, float cw, float ch, float fw, float fh) {
  Style& s = *b->s;
  float ew = b->edgeW(), eh = b->edgeH(), bw = s.borderBox ? 0 : ew, bh = s.borderBox ? 0 : eh;
  if (Element* c = b->el(); c && c->ns == NS::HTML && (c->tag == T::textarea || ((c->tag == T::input || c->tag == T::select) && b->ih <= 0))) {
    const Font* f = fontFor(s); b->ih = lineHeightOf(s, f);
    if (c->tag == T::textarea) { b->ih *= std::max(1.f, toFloat(c->attrOr(intern("rows")), 2)); b->iw = std::round(std::max(1.f, toFloat(c->attrOr(intern("cols")), 20)) * shape(f, "0", 0)->width); }
    else if (c->tag == T::input) b->iw = std::round(toFloat(c->attrOr(intern("size")), 20) * f->size * .55f);
    else { for (Node* n = c; n; n = n->nextInTree(c)) if (Element* o = n->asElement(); o && o->tag == T::option) b->iw = std::max(b->iw, shape(f, trim(o->textContent()), 0)->width); b->iw += 18; }
  }
  float w = fw, h = fh, ratio = s.aspect > 0 ? s.aspect : b->ratio;
  if (!def(w) && s.width.numeric()) { w = s.width.resolve(cw); if (def(w)) w += bw; }
  if (!def(h) && s.height.numeric()) { h = s.height.resolve(ch); if (def(h)) h += bh; }
  bool svg = b->el() && b->el()->tag == T::svg;
  if (!def(w) && !def(h) && svg) { w = ratio > 0 && def(cw) ? cw : 300 + ew; w = clampW(b, w, cw); h = clampH(b, ratio > 0 ? (w - ew) / ratio + eh : 150 + eh, ch); }
  else if (!def(w) && !def(h)) {
    w = b->iw + ew;
    float cwid = clampW(b, w, cw);
    h = cwid != w && ratio > 0 ? (cwid - ew) / ratio + eh : s.aspect > 0 ? (cwid - ew) / ratio + eh : b->ih + eh;
    w = cwid;
    float chh = clampH(b, h, ch);
    if (chh != h && ratio > 0 && b->ratio > 0) { h = chh; w = clampW(b, (h - eh) * ratio + ew, cw); }
    h = chh;
  } else if (!def(w)) { h = clampH(b, h, ch); w = clampW(b, ratio > 0 ? (h - eh) * ratio + ew : b->iw + ew, cw); }
  else if (!def(h)) { if (!def(fw)) w = clampW(b, w, cw); h = clampH(b, ratio > 0 ? (w - ew) / ratio + eh : b->ih + eh, ch); }
  else { if (!def(fw)) w = clampW(b, w, cw); if (!def(fh)) h = clampH(b, h, ch); }
  b->w = std::max(w, ew); b->h = std::max(h, eh);
}

void Layout::layoutBox(Box* b, float cw, float ch, float fw, float fh) {
  Box::Args a{cw, ch, fw, fh};
  if (b->laid && b->last == a) return;
  edges(b, cw);
  Style& s = *b->s;
  if (b->kind == Box::Replaced) { replacedSize(b, cw, ch, fw, fh); b->last = a; b->laid = true; return; }
  // Changing only the forced height of a plain block flow needs no relayout of its content.
  if (b->laid && b->last.cw == cw && Box::Args{0, b->last.ch, b->last.fw, 0} == Box::Args{0, ch, fw, 0} && !b->pctH && !b->vcenter && !s.isFlex() && !s.isGrid() && def(fh) && s.display != Display::Table) {
    b->h = std::max(fh, b->edgeH()); b->last = a; return;
  }
  float ew = b->edgeW(), eh = b->edgeH(), w = fw;
  if (!def(w)) {
    if (s.width.numeric()) { w = s.width.resolve(cw); if (def(w) && !s.borderBox) w += ew; }
    else if (s.width.k == Length::MinContent || s.width.k == Length::MaxContent || s.width.k == Length::FitContent) {
      intrinsic(b); w = s.width.k == Length::MinContent ? b->minC : s.width.k == Length::MaxContent ? b->maxC : std::min(b->maxC, std::max(b->minC, cw - b->m[1] - b->m[3]));
    }
    if (!def(w) && s.aspect > 0) { float h = def(fh) ? fh : s.height.resolve(ch); if (def(h)) w = h * s.aspect; }
    if (!def(w)) {
      if (def(cw) && s.display != Display::Table) w = cw - b->m[1] - b->m[3];
      else { intrinsic(b); w = def(cw) ? std::min(b->maxC, std::max(b->minC, cw - b->m[1] - b->m[3])) : b->maxC; }
    }
    w = clampW(b, w, cw);
  }
  b->w = std::max(w, ew);
  float h = fh;
  if (!def(h)) {
    if (s.height.numeric() && !b->autoH) { h = s.height.resolve(ch); if (def(h)) { if (!s.borderBox) h += eh; h = clampH(b, h, ch); } }
    else if (s.aspect > 0) h = clampH(b, b->w / s.aspect, ch);
  }
  float ih = def(h) ? std::max(0.f, h - eh) : kNaN;
  b->mTopOut = b->mBotOut = 0;
  float content = layoutContent(b, b->w - ew, ih);
  if (def(h) && s.aspect > 0 && !def(fh) && !s.height.numeric() && s.minHAuto && !s.clips()) h = std::max(h, content + eh);
  b->h = def(h) ? std::max(h, eh) : clampH(b, content + eh, ch);
  if (!def(h) && b->h != content + eh && (s.isFlex() || b->pctH)) content = layoutContent(b, b->w - ew, b->h - eh);  // min/max-height made it definite
  if (b->vcenter && b->h - eh > content) {
    float d = (b->h - eh - content) / 2;
    for (auto& f : b->frags) { f.y += d; f.base += d; } for (auto& l : b->lines) { l.y += d; l.base += d; }
    for (Box* k : b->kids) if (k->kind != Box::Text && !k->outOfFlow() && !b->inlineCtx) k->y += d;
    if (b->inlineCtx) for (auto& f : b->frags) if (f.k == Frag::Atomic) f.box->y += d;
  }
  b->last = a; b->laid = true;
}
void Layout::measure(Box* b, float cw, float ch, float fw, float fh, float& w, float& h) {
  Box::Args a{cw, ch, fw, fh};
  if (b->laid && b->last == a) { w = b->w; h = b->h; return; }
  for (int i = 0; i < std::min<int>(b->memoN, 4); i++) if (b->memo[i].a == a) { w = b->memo[i].w; h = b->memo[i].h; return; }
  layoutBox(b, cw, ch, fw, fh);
  w = b->w; h = b->h;
  b->memo[b->memoN % 4] = {a, w, h}; b->memoN = b->memoN >= 7 ? 4 : b->memoN + 1;
}
float Layout::layoutContent(Box* b, float iw, float ih) {
  iw = std::max(0.f, iw);
  if (b->s->isFlex() && b->pseudo != 3) return layoutFlex(b, iw, ih);
  if (b->s->isGrid() && b->pseudo != 3) return layoutGrid(b, iw, ih);
  if ((b->s->display == Display::Table || b->s->display == Display::InlineTable) && b->pseudo != 3) return layoutTable(b, iw, ih);
  if (b->inlineCtx) return layoutInline(b, iw, ih);
  return layoutBlock(b, iw, ih);
}

// ---------------------------------------------------------------- block flow
static float collapse(float a, float b) { return a >= 0 && b >= 0 ? std::max(a, b) : a < 0 && b < 0 ? std::min(a, b) : a + b; }
float Layout::layoutBlock(Box* b, float iw, float ih) {
  Style& s = *b->s;
  bool bfc = s.clips() || s.outOfFlow() || b->flexItem || b == root_ || s.display == Display::InlineBlock || s.display == Display::FlowRoot || s.display == Display::TableCell;
  bool topOpen = !bfc && b->p[0] == 0 && b->b[0] == 0, botOpen = !bfc && b->p[2] == 0 && b->b[2] == 0 && !def(ih);
  float y = 0, prev = 0; bool first = true; b->mTopOut = b->mBotOut = 0;
  float x0 = b->innerX(), y0 = b->innerY();
  for (Box* k : b->kids) {
    if (k->outOfFlow()) { k->sParent = b; k->sx = x0; k->sy = y0 + y + (first && topOpen ? 0 : prev); continue; }
    if (k->kind == Box::Text) continue;
    layoutBox(k, iw, ih);
    float mt = collapse(k->m[0], k->mTopOut), mb = collapse(k->m[2], k->mBotOut);
    if (first && topOpen) { b->mTopOut = collapse(b->mTopOut, mt); mt = 0; prev = 0; }
    y += collapse(prev, mt);
    float x = k->m[3], room = iw - k->w - k->m[1] - k->m[3];
    if (k->mAuto[3] && k->mAuto[1]) x = std::max(0.f, room / 2); else if (k->mAuto[3]) x = std::max(0.f, room);
    else if (b->rtl && !k->mAuto[1]) x = iw - k->w - k->m[1];
    else if (s.textAlign == TextAlign::Center && b->el() && b->el()->tag == T::center) x = std::max(0.f, room / 2);
    k->x = x0 + x; k->y = y0 + y; k->pos = b;
    y += k->h; prev = mb;
    if (k->h > 0 || k->pseudo == 3) first = false; else if (first && topOpen) { b->mTopOut = collapse(b->mTopOut, mb); prev = 0; }
  }
  if (botOpen) b->mBotOut = prev; else y += std::max(prev, -y);
  return y;
}

// ---------------------------------------------------------------- inline flow
static bool isCJK(uint32_t c) { return (c >= 0x2E80 && c <= 0x9FFF) || (c >= 0xAC00 && c <= 0xD7A3) || (c >= 0xF900 && c <= 0xFAFF) || (c >= 0xFF00 && c <= 0xFFEF) || (c >= 0x20000 && c <= 0x3FFFF); }
void Layout::prepareItems(Box* b) {
  if (b->itemsReady) return;
  b->itemsReady = true;
  bool prevSpace = true, brkNext = false;  // leading collapsible space is dropped
  std::function<void(Box*)> walk = [&](Box* p) {
    for (Box* k : p->kids) {
      if (k->br) { b->items.push_back({InlineItem::Break, false, k}); prevSpace = true; continue; }
      if (k->kind != Box::Text) {
        if (k->outOfFlow()) { b->items.push_back({InlineItem::Abs, false, k}); continue; }
        if (k->s->floating()) { b->items.push_back({InlineItem::Float, false, k}); continue; }
        if (k->kind == Box::Inline) {
          edges(k, 0);
          b->items.push_back({InlineItem::Open, false, k, nullptr, 0, 0, k->m[3] + k->b[3] + k->p[3]});
          walk(k);
          b->items.push_back({InlineItem::Close, false, k, nullptr, 0, 0, k->m[1] + k->b[1] + k->p[1]});
        } else { b->items.push_back({InlineItem::Atomic, true, k}); prevSpace = false; brkNext = true; }
        continue;
      }
      Style& s = *k->s;
      const Font* f = fontFor(s);
      sv t = textOf(k);
      bool keepSp = s.white == White::Pre || s.white == White::PreWrap || s.white == White::BreakSpaces, keepNl = keepSp || s.white == White::PreLine;
      size_t i = 0;
      auto word = [&](size_t st, size_t e) {
        if (e <= st) return;
        InlineItem it{InlineItem::Word, brkNext, k, shape(f, t.substr(st, e - st), s.letterSpacing), (uint32_t)st, (uint32_t)(e - st)};
        it.w = it.s->width; b->items.push_back(std::move(it)); brkNext = false; prevSpace = false;
      };
      size_t st = 0;
      while (i < t.size()) {
        char c = t[i];
        if (isSpace(c)) {
          word(st, i);
          if (c == '\n' && keepNl) { b->items.push_back({InlineItem::Break, false, k, nullptr, (uint32_t)i, 1}); prevSpace = true; i++; st = i; continue; }
          size_t sb = i;
          if (keepSp) { i++; float w = c == '\t' ? f->space * 8 : f->space + s.letterSpacing; b->items.push_back({InlineItem::Space, false, k, nullptr, (uint32_t)sb, 1, w}); brkNext = true; prevSpace = false; }
          else {
            while (i < t.size() && isSpace(t[i]) && !(t[i] == '\n' && keepNl)) i++;
            if (!prevSpace) { b->items.push_back({InlineItem::Space, false, k, nullptr, (uint32_t)sb, (uint32_t)(i - sb), f->space + s.letterSpacing}); prevSpace = true; brkNext = true; }
          }
          st = i; continue;
        }
        size_t at = i; uint32_t cp = decodeUtf8(t, i);
        if (cp < 0x80) { if (cp == '-' && at > st && i < t.size() && isAlpha(t[i])) { word(st, i); st = i; brkNext = true; } }
        else if (isCJK(cp)) { word(st, at); if (at > st || !b->items.empty()) brkNext = true; word(at, i); st = i; brkNext = true; }
        else if (cp == 0x200B) { word(st, at); st = i; brkNext = true; }
      }
      word(st, t.size());
    }
  };
  walk(b);
}

float Layout::layoutInline(Box* b, const float fullW, float ih) {
  float iw = fullW, lo = 0;  // the current line's width and left offset beside floats
  prepareItems(b);
  b->frags.clear(); b->lines.clear();
  Style& bs = *b->s;
  const Font* bf = fontFor(bs);
  float strutLH = lineHeightOf(bs, bf), x0 = b->innerX(), y0 = b->innerY();
  auto& items = b->items;
  bool wrapOk = bs.white != White::Nowrap && bs.white != White::Pre;
  struct Open { Box* box; float shift; float x; bool first; };
  std::vector<Open> open;
  float y = 0; size_t i = 0;
  // A line is a list of placed pieces; vertical metrics are resolved when it closes.
  struct Piece { uint32_t item; float x, w; ShapedRef s; uint32_t start, len; float shift; };
  std::vector<Piece> line;
  struct Span { Box* box; float x0, x1; bool first, last; float shift; };
  std::vector<Span> spans;
  float x = 0, pendSpace = 0; bool clamped = false; int maxLines = bs.lineClamp > 0 ? bs.lineClamp : INT32_MAX;
  struct Fl { bool right; float x0, x1, y0, y1; };
  std::vector<Fl> floats;
  auto band = [&] { lo = 0; float hi = fullW; for (auto& f : floats) if (y >= f.y0 - .01f && y < f.y1 - .01f) { if (f.right) hi = std::min(hi, f.x0); else lo = std::max(lo, f.x1); } iw = std::max(0.f, hi - lo); };
  // Drops the line below the nearest float bottom; false when there is nothing to clear.
  auto dropBelow = [&] { float n = INFINITY; for (auto& f : floats) if (f.y1 > y + .01f && f.y0 <= y + .01f) n = std::min(n, f.y1); if (!std::isfinite(n)) return false; y = n; band(); return true; };
  auto placeFloat = [&](Box* k, float used) {
    edges(k, fullW); float w = kNaN; Style& ks = *k->s;
    if (k->kind != Box::Replaced && !ks.width.numeric()) { intrinsic(k); w = clampW(k, std::min(k->maxC, std::max(k->minC, fullW - k->m[1] - k->m[3])), fullW); }
    layoutBox(k, fullW, ih, w);
    float W = k->w + k->m[1] + k->m[3], H = k->h + k->m[0] + k->m[2], fy = y, keep = y;
    if (used + W > iw + .01f && used > 0) fy = y + strutLH;
    for (auto& f : floats) fy = std::max(fy, f.y0);
    y = fy; band(); while (W > iw + .01f && dropBelow()) {} fy = y;
    bool r = ks.floatK == 2; float fx = r ? lo + iw - W : lo;
    floats.push_back({r, fx, fx + W, fy, fy + H}); y = keep; band();
    k->x = x0 + fx + k->m[3]; k->y = y0 + fy + k->m[0]; k->pos = b;
    b->frags.push_back({Frag::Atomic, k, k->x, k->y, k->w, k->h, 0});
  };
  auto shiftNow = [&] { return open.empty() ? 0.f : open.back().shift; };
  auto ellipsize = [&](float avail) {
    ShapedRef dots = shape(bf, "…", bs.letterSpacing);
    while (!line.empty() && line.back().x + line.back().w + dots->width > avail) {
      Piece& p = line.back(); auto& it = items[p.item];
      if (it.k == InlineItem::Word && p.x + dots->width < avail) {
        sv t = textOf(it.box).substr(p.start, p.len); const Font* f = fontFor(*it.box->s); float ls = it.box->s->letterSpacing;
        size_t n = caretIndex(f, t, avail - dots->width - p.x, ls);
        while (n > 0 && (caretX(f, t, n, ls) > avail - dots->width - p.x || (t[n] & 0xC0) == 0x80)) { n--; while (n > 0 && ((unsigned char)t[n] & 0xC0) == 0x80) n--; }
        if (n > 0) { p.len = (uint32_t)n; p.s = shape(f, t.substr(0, n), ls); p.w = p.s->width; break; }
      }
      line.pop_back();
    }
    float ex = line.empty() ? 0 : line.back().x + line.back().w;
    line.push_back({UINT32_MAX, ex, dots->width, dots, 0, 0, 0});
    x = ex + dots->width;
    for (auto& sp : spans) { sp.x1 = std::min(sp.x1, x); sp.x0 = std::min(sp.x0, x); }
  };
  auto closeLine = [&](bool forced) {
    for (auto& o : open) { spans.push_back({o.box, o.x, x, o.first, false, o.shift}); }
    if (!wrapOk && bs.ellipsis && bs.ox != Overflow::Visible && x > iw + .5f) ellipsize(iw);
    if ((int)b->lines.size() + 1 == maxLines && !forced && bs.lineClamp > 0) { ellipsize(iw); clamped = true; }
    float asc = bf->ascent + (strutLH - bf->ascent - bf->descent) / 2, desc = strutLH - asc, tall = 0;
    auto fit = [&](float a, float d) { asc = std::max(asc, a); desc = std::max(desc, d); };
    for (auto& p : line) {
      if (p.item == UINT32_MAX) continue;
      auto& it = items[p.item];
      if (it.k == InlineItem::Atomic) {
        Box* k = it.box; float H = k->h + k->m[0] + k->m[2];
        switch (k->s->valign) {
          case VAlign::Top: case VAlign::Bottom: tall = std::max(tall, H); break;
          case VAlign::Middle: fit(H / 2 + bf->xHeight / 2, H / 2 - bf->xHeight / 2); break;
          default: { float bl = baseline(k, !(k->s->isFlex() || k->s->isGrid())); if (!def(bl)) bl = k->h + k->m[2]; float up = k->s->valign == VAlign::Length ? k->s->valignPx : 0; fit(bl + k->m[0] + up - p.shift, H - k->m[0] - bl - up + p.shift); }
        }
      } else { const Font* f = fontFor(*it.box->s); float lh = lineHeightOf(*it.box->s, f), a = f->ascent + (lh - f->ascent - f->descent) / 2; fit(a - p.shift, lh - a + p.shift); }
    }
    float H = std::max(asc + desc, tall);
    bool rtl = b->rtl;
    if (rtl || std::any_of(line.begin(), line.end(), [](Piece& p) { return p.s && p.s->rtl; })) {
      // Word-level bidi: reverse maximal runs that go against the base direction, then the line if RTL.
      std::vector<float> gaps; float end = 0;
      for (auto& p : line) { gaps.push_back(p.x - end); end = p.x + p.w; }
      auto isR = [&](size_t k) { return line[k].s ? line[k].s->rtl : rtl; };
      std::vector<size_t> ord(line.size()); for (size_t k = 0; k < ord.size(); k++) ord[k] = k;
      if (rtl) { std::reverse(ord.begin(), ord.end()); }
      for (size_t k = 0; k < ord.size();) { size_t j = k; while (j < ord.size() && isR(ord[j]) != rtl) j++; if (j > k) std::reverse(ord.begin() + k, ord.begin() + j); k = std::max(j, k + 1); }
      float cx = 0; for (size_t k = 0; k < ord.size(); k++) { auto& p = line[ord[k]]; float g = k ? std::max(gaps[ord[k]], rtl ? gaps[ord[k - 1]] : 0.f) : 0; p.x = cx + g; cx = p.x + p.w; }
    }
    float off = 0; TextAlign ta = bs.textAlign;
    if (ta == TextAlign::Center) off = (iw - x) / 2; else if (ta == TextAlign::Right || (ta == TextAlign::End && !rtl) || ((ta == TextAlign::Start || ta == TextAlign::Justify) && rtl)) off = iw - x;
    off = std::max(off, 0.f) + lo;
    Line L{x0 + off, y0 + y, x, H, y0 + y + asc, (uint32_t)b->frags.size(), 0};
    for (auto& sp : spans) { const Font* f = fontFor(*sp.box->s); Box* k = sp.box;
      b->frags.push_back({Frag::BoxRect, k, x0 + off + sp.x0, L.base + sp.shift - f->ascent - k->p[0] - k->b[0], sp.x1 - sp.x0, f->ascent + f->descent + k->p[0] + k->p[2] + k->b[0] + k->b[2], 0, nullptr, 0, 0, sp.first, sp.last}); }
    for (auto& p : line) {
      if (p.item == UINT32_MAX) { b->frags.push_back({Frag::Text, b, x0 + off + p.x, L.base - bf->ascent, p.w, bf->ascent + bf->descent, L.base, p.s}); continue; }
      auto& it = items[p.item];
      if (it.k == InlineItem::Atomic) {
        Box* k = it.box; float ky;
        switch (k->s->valign) {
          case VAlign::Top: ky = L.y + k->m[0]; break; case VAlign::Bottom: ky = L.y + H - k->h - k->m[2]; break;
          case VAlign::Middle: ky = L.base - bf->xHeight / 2 - (k->h + k->m[0] + k->m[2]) / 2 + k->m[0]; break;
          default: { float bl = baseline(k, !(k->s->isFlex() || k->s->isGrid())); if (!def(bl)) bl = k->h + k->m[2]; ky = L.base + p.shift - bl - (k->s->valign == VAlign::Length ? k->s->valignPx : 0); }
        }
        k->x = x0 + off + p.x + k->m[3]; k->y = ky; k->pos = b;
        b->frags.push_back({Frag::Atomic, k, k->x, k->y, k->w, k->h, 0});
      } else { const Font* f = fontFor(*it.box->s); b->frags.push_back({Frag::Text, it.box, x0 + off + p.x, L.base + p.shift - f->ascent, p.w, f->ascent + f->descent, L.base + p.shift, p.s, p.start, p.len}); }
    }
    L.to = (uint32_t)b->frags.size();
    b->lines.push_back(L);
    y += H; if (!floats.empty()) band();
    line.clear(); spans.clear(); x = 0; pendSpace = 0;
    for (auto& o : open) { o.x = 0; o.first = false; }
  };
  bool any = false;
  while (i < items.size() && !clamped) {
    auto& it = items[i];
    if (it.k == InlineItem::Break) { any = true; if (it.box->kind == Box::Text && x == 0 && line.empty()) {} closeLine(true); i++; if ((int)b->lines.size() >= maxLines) { clamped = true; } continue; }
    if (it.k == InlineItem::Space) {
      bool keep = it.box->s->white == White::Pre || it.box->s->white == White::PreWrap || it.box->s->white == White::BreakSpaces;
      if (keep) { x += it.w; any = true; } else if (!line.empty()) pendSpace = it.w;
      i++; continue;
    }
    if (it.k == InlineItem::Abs) { it.box->sParent = b; it.box->sx = x0 + x + pendSpace; it.box->sy = y0 + y; i++; continue; }
    if (it.k == InlineItem::Float) { placeFloat(it.box, x + pendSpace); i++; continue; }
    // Gather an unbreakable chunk.
    size_t j = i; float cw = 0; bool content = false;
    for (; j < items.size(); j++) {
      auto& t = items[j];
      if (t.k == InlineItem::Break || t.k == InlineItem::Space || t.k == InlineItem::Float) break;
      if (t.k == InlineItem::Abs) { if (content) continue; break; }
      if (content && (t.brk || t.k == InlineItem::Atomic) && t.k != InlineItem::Close) break;
      if (content && t.k == InlineItem::Open) { size_t q = j; while (q < items.size() && items[q].k == InlineItem::Open) q++; if (q >= items.size() || items[q].brk || items[q].k == InlineItem::Space || items[q].k == InlineItem::Atomic) break; }
      if (t.k == InlineItem::Atomic) {
        Box* k = t.box; edges(k, iw);
        if (k->kind == Box::Replaced) layoutBox(k, iw, ih);
        else {
          float w = kNaN; Style& ks = *k->s;
          if (!ks.width.numeric()) { intrinsic(k); w = clampW(k, std::min(k->maxC, std::max(k->minC, iw - k->m[1] - k->m[3])), iw); if (ks.aspect > 0 && ks.height.numeric()) w = kNaN; }
          layoutBox(k, iw, ih, w);
        }
        t.w = k->w + k->m[1] + k->m[3];
      }
      cw += t.w;
      if (t.k == InlineItem::Word || t.k == InlineItem::Atomic) content = true;
    }
    if (j == i) j = i + 1;
    if (content && wrapOk && !line.empty() && x + pendSpace + cw > iw + .01f) { closeLine(false); if (clamped) break; }
    if (content && line.empty() && !floats.empty()) while (x + cw > iw + .01f && dropBelow()) {}
    if (content && !line.empty()) x += pendSpace;
    if (content) pendSpace = 0;
    for (; i < j; i++) {
      auto& t = items[i];
      switch (t.k) {
        case InlineItem::Open: { Box* k = t.box; float sh = shiftNow(); auto va = k->s->valign; float fs = k->s->fontSize;
          if (va == VAlign::Super) sh -= fs * .33f; else if (va == VAlign::Sub) sh += fs * .2f; else if (va == VAlign::Length) sh -= k->s->valignPx; else if (va == VAlign::Middle) sh += (fontFor(*k->s)->ascent - fontFor(*k->s)->descent) / 2 - bf->xHeight / 2;
          open.push_back({k, sh, x + (line.empty() ? 0 : pendSpace) + k->m[3], true}); x += t.w; break; }
        case InlineItem::Close: { if (open.empty()) break; auto o = open.back(); open.pop_back(); x += t.w; spans.push_back({o.box, o.x, x - t.box->m[1], o.first, true, o.shift}); break; }
        case InlineItem::Abs: t.box->sParent = b; t.box->sx = x0 + x; t.box->sy = y0 + y; break;
        case InlineItem::Atomic: any = true; line.push_back({(uint32_t)i, x, t.w, nullptr, 0, 0, shiftNow()}); x += t.w; break;
        case InlineItem::Word: {
          any = true;
          bool canSplit = wrapOk && (t.box->s->breakWord || t.box->s->breakAll);
          if (!canSplit || x + t.w <= iw + .01f) { line.push_back({(uint32_t)i, x, t.w, t.s, t.start, t.len, shiftNow()}); x += t.w; break; }
          sv full = textOf(t.box); const Font* f = fontFor(*t.box->s); float ls = t.box->s->letterSpacing;
          uint32_t st = t.start, left = t.len;
          while (left && !clamped) {
            sv rest = full.substr(st, left); ShapedRef sr = shape(f, rest, ls);
            if (x + sr->width <= iw + .01f) { line.push_back({(uint32_t)i, x, sr->width, sr, st, left, shiftNow()}); x += sr->width; break; }
            size_t n = caretIndex(f, rest, std::max(0.f, iw - x), ls);
            while (n > 0 && caretX(f, rest, n, ls) > iw - x + .01f) { n--; while (n > 0 && ((unsigned char)rest[n] & 0xC0) == 0x80) n--; }
            if (n == 0) { if (!line.empty()) { closeLine(false); continue; } decodeUtf8(rest, n); }
            sr = shape(f, rest.substr(0, n), ls);
            line.push_back({(uint32_t)i, x, sr->width, sr, st, (uint32_t)n, shiftNow()}); x += sr->width;
            st += n; left -= n;
            if (left) closeLine(false);
          }
          break;
        }
        default: break;
      }
    }
  }
  if (!clamped && (!line.empty() || x > 0 || !spans.empty())) {
    bool visible = !line.empty() || std::any_of(spans.begin(), spans.end(), [](Span& s) { return s.box->edgeW() > 0; }) || (x > 0 && any);
    if (visible) closeLine(true);
    else { float keep = y; strutLH = 0; for (auto& sp : spans) b->frags.push_back({Frag::BoxRect, sp.box, x0 + sp.x0, y0 + y, sp.x1 - sp.x0, 0, 0}); y = keep; }
  }
  for (auto& f : floats) y = std::max(y, f.y1);
  return y;
}

float Layout::baseline(Box* b, bool last) {
  if (b->kind == Box::Replaced) {
    if (Element* e = b->el(); e && (e->tag == T::input || e->tag == T::select) && e->ns == NS::HTML) { const Font* f = fontFor(*b->s); float in = b->h - b->edgeH(); return b->innerY() + (in - f->ascent - f->descent) / 2 + f->ascent; }
    return kNaN;
  }
  if (last && b->s->clips() && !b->vcenter) return kNaN;
  if (!b->lines.empty()) return (last ? b->lines.back() : b->lines.front()).base;
  for (size_t i = 0; i < b->kids.size(); i++) {
    Box* k = b->kids[last && !b->s->isFlex() ? b->kids.size() - 1 - i : i];
    if (k->outOfFlow() || k->kind == Box::Text) continue;
    float r = baseline(k, last); if (def(r)) return k->y + r;
  }
  return kNaN;
}

// ---------------------------------------------------------------- intrinsic widths
void Layout::contribution(Box* b, float& mn, float& mx) {
  edges(b, 0);
  Style& s = *b->s;
  float fixed = s.width.k == Length::Fixed && s.width.pct == 0 ? s.width.px + (s.borderBox ? 0 : b->edgeW()) : kNaN;
  if (def(fixed)) mn = mx = std::max(fixed, b->edgeW());
  else { intrinsic(b); mn = b->minC; mx = b->maxC; if (s.width.usesPct() && b->kind == Box::Replaced) mn = b->edgeW(); if (s.width.k == Length::MinContent) mx = mn; }
  auto lim = [&](const Length& l) { return l.k == Length::Fixed && l.pct == 0 ? l.px + (s.borderBox ? 0 : b->edgeW()) : kNaN; };
  float a = lim(s.maxW), c = lim(s.minW);
  if (def(a)) { mn = std::min(mn, a); mx = std::min(mx, a); }
  if (def(c)) { mn = std::max(mn, c); mx = std::max(mx, c); }
  mn += b->m[1] + b->m[3]; mx += b->m[1] + b->m[3];
}
// Where a grid item asked to go, with area and line names turned into line numbers.
struct Place { int cs, ce, rs, re; };
static Place placeOf(const Style& g, const Style& k, int autoCols = 0) {
  Place p{k.gcs, k.gce, k.grs, k.gre}; if (!k.gridNames) return p;
  auto find = [&](const Str& n, bool col, bool end) {
    if (g.gridAreas) for (auto& a : g.gridAreas->list) { bool s0 = n == a.name + "-start", e0 = n == a.name + "-end"; if (n == a.name || s0 || e0) { bool e = e0 || (!s0 && end); return 1 + (col ? (e ? a.c1 : a.c0) : (e ? a.r1 : a.r0)); } }
    const GridTemplate* t = (col ? g.gridCols : g.gridRows).get(); if (!t) return 0;
    for (const Str& want : {n + (end ? "-end" : "-start"), n}) for (auto& [q, at] : t->names) if (q == want) return at + 1 + (col && t->autoRepeatAt >= 0 && at > t->autoRepeatAt ? autoCols : 0);
    return 0;
  };
  auto& n = *k.gridNames; int* v[] = {&p.cs, &p.ce, &p.rs, &p.re}; for (int i = 0; i < 4; i++) if (!n[i].empty()) *v[i] = find(n[i], i < 2, i & 1);
  return p;
}
void Layout::intrinsic(Box* b) {
  if (def(b->minC)) return;
  edges(b, 0);
  float mn = 0, mx = 0; Style& s = *b->s;
  if (b->kind == Box::Replaced) {
    float r = s.aspect > 0 ? s.aspect : b->ratio, h = s.height.k == Length::Fixed && s.height.pct == 0 ? s.height.px : kNaN;
    mn = mx = def(h) && r > 0 ? (h - (s.borderBox ? b->edgeH() : 0)) * r : b->iw;
  } else if (s.isFlex() && b->pseudo != 3) {
    float gap = s.colGap.orZero(0); int n = 0;
    for (Box* k : b->kids) {
      if (k->outOfFlow()) continue;
      float a, c; contribution(k, a, c);
      if (!s.column && k->s->basis.k == Length::Fixed && k->s->basis.pct == 0 && k->s->basis.px > 0) { float v = k->s->basis.px + k->m[1] + k->m[3]; c = k->s->grow > 0 ? std::max(v, c) : std::max(v, a); }
      if (s.column || (s.wrap)) { mn = std::max(mn, a); } else mn += a;
      if (s.column) mx = std::max(mx, c); else mx += c;
      n++;
    }
    if (!s.column && n > 1) { mx += gap * (n - 1); if (!s.wrap) mn += gap * (n - 1); }
  } else if ((s.isGrid() || s.display == Display::Table || s.display == Display::InlineTable) && b->pseudo != 3) {
    std::vector<float> a, c; size_t cols = 1; std::vector<Box*> cells;
    if (s.isGrid()) { if (s.gridCols) cols = std::max<size_t>(1, s.gridCols->tracks.size()); if (s.gridAreas) cols = std::max<size_t>(cols, s.gridAreas->cols); size_t i = 0; a.resize(cols); c.resize(cols);
      for (Box* k : b->kids) { if (k->outOfFlow()) continue; float p, q; contribution(k, p, q); Place pl = placeOf(s, *k->s); size_t col = pl.cs > 0 ? std::min<size_t>(pl.cs - 1, cols - 1) : i % cols; bool span = pl.ce != 0 && cols > 1 && (pl.ce < -1000 || pl.ce - pl.cs > 1 || pl.ce == -1); i++; if (span) continue; a[col] = std::max(a[col], p); c[col] = std::max(c[col], q); }
      if (s.gridCols) for (size_t t = 0; t < s.gridCols->tracks.size(); t++) if (s.gridCols->tracks[t].t == Track::Len && s.gridCols->tracks[t].l.pct == 0) a[t] = c[t] = s.gridCols->tracks[t].l.px;
    } else {
      std::function<void(Box*)> rows = [&](Box* p) { for (Box* k : p->kids) { if (k->s->display == Display::TableRow) { size_t i = 0; for (Box* q : k->kids) { if (q->kind == Box::Text) continue; if (a.size() <= i) a.resize(i + 1), c.resize(i + 1); float u, v; contribution(q, u, v); a[i] = std::max(a[i], u); c[i] = std::max(c[i], v); i++; } } else if (k->kind == Box::Block) rows(k); } };
      rows(b);
    }
    for (float v : a) mn += v; for (float v : c) mx += v;
    if (!a.empty()) { float g = s.colGap.orZero(0) * (a.size() - 1); mn += g; mx += g; }
  } else if (b->inlineCtx) {
    prepareItems(b);
    float line = 0, chunk = 0, sp = 0, fl = 0; bool wrapOk = s.white != White::Nowrap && s.white != White::Pre;
    for (auto& it : b->items) {
      if (it.k == InlineItem::Break) { mx = std::max(mx, line); mn = std::max(mn, chunk); line = chunk = sp = 0; continue; }
      if (it.k == InlineItem::Abs) continue;
      if (it.k == InlineItem::Float) { float a, c; contribution(it.box, a, c); mn = std::max(mn, a); fl += c; continue; }
      if (it.k == InlineItem::Space) { mn = std::max(mn, chunk); chunk = 0; if (line > 0) sp = it.w; continue; }
      float a = it.w, c = it.w;
      if (it.k == InlineItem::Atomic) contribution(it.box, a, c);
      if (it.brk) { mn = std::max(mn, chunk); chunk = 0; }
      if (it.k == InlineItem::Word && it.box->s->breakWord && it.box->s->breakAll) a = std::min(a, it.box->s->fontSize);
      line += sp + c; sp = 0; chunk += a;
    }
    mx = std::max(mx, line) + fl; mn = std::max(mn, chunk);
    if (!wrapOk) mn = mx;
    mx = std::ceil(mx * 64) / 64; mn = std::ceil(mn * 64) / 64;
  } else for (Box* k : b->kids) { if (k->outOfFlow() || k->kind == Box::Text) continue; float a, c; contribution(k, a, c); mn = std::max(mn, a); mx = std::max(mx, c); }
  b->minC = mn + b->edgeW(); b->maxC = std::max(mn, mx) + b->edgeW();
}

// ---------------------------------------------------------------- flexbox
static void distribute(Align a, float free, size_t n, bool rev, float& start, float& between) {
  start = between = 0;
  if (free < 0 && (a == Align::Between || a == Align::Around || a == Align::Evenly || a == Align::Stretch)) { if (rev) start = free; return; }
  switch (a) {
    case Align::End: start = rev ? 0 : free; break;
    case Align::Center: start = free / 2; break;
    case Align::Between: if (n > 1) between = free / (n - 1); else if (rev) start = free; break;
    case Align::Around: between = free / n; start = between / 2; break;
    case Align::Evenly: between = start = free / (n + 1); break;
    default: start = rev ? free : 0;
  }
}
float Layout::layoutFlex(Box* b, float iw, float ih) {
  Style& s = *b->s;
  bool col = s.column, rev = s.reverse != (!col && b->rtl);
  float mainSize = col ? ih : iw, crossSize = col ? iw : ih;
  float gap = (col ? s.rowGap : s.colGap).orZero(col ? (def(ih) ? ih : 0) : iw), xgap = (col ? s.colGap : s.rowGap).orZero(col ? iw : (def(ih) ? ih : 0));
  struct Item { Box* b; float base, hyp, mn, mx, size, cross, mm, mc; bool frozen; Align al; };  // mm/mc: main/cross margins
  std::vector<Item> items;
  float x0 = b->innerX(), y0 = b->innerY();
  int mS = col ? 0 : 3, mE = col ? 2 : 1, cS = col ? 3 : 0, cE = col ? 1 : 2;
  std::vector<Box*> order;
  for (Box* k : b->kids) { if (k->outOfFlow()) continue; order.push_back(k); }
  std::stable_sort(order.begin(), order.end(), [](Box* p, Box* q) { return p->s->order < q->s->order; });
  auto stretches = [&](Box* k, Align al) { return (al == Align::Stretch || al == Align::Normal) && !k->mAuto[cS] && !k->mAuto[cE] && (col ? k->s->width.isAuto() : k->s->height.isAuto() || (k->s->height.usesPct() && !def(ih))); };
  auto fitW = [&](Box* k) { if (k->kind == Box::Replaced || k->s->width.numeric()) return kNaN; intrinsic(k); return clampW(k, std::min(k->maxC, std::max(k->minC, iw - k->m[1] - k->m[3])), iw); };
  for (Box* k : order) {
    edges(k, iw);
    Style& ks = *k->s;
    Item it{k}; it.al = ks.self == Align::Auto ? s.items : ks.self; it.mm = k->m[mS] + k->m[mE]; it.mc = k->m[cS] + k->m[cE];
    float e = col ? k->edgeH() : k->edgeW(), add = ks.borderBox ? 0 : e;
    Length basis = ks.basis.isAuto() ? (col ? ks.height : ks.width) : ks.basis;
    float v = basis.numeric() ? basis.resolve(mainSize) : kNaN; if (col && ks.basisPct && !ks.basis.isAuto() && !def(mainSize)) v = kNaN;  // a percentage of an unknown height means the content height
    bool canStretchX = stretches(k, it.al) && !(s.wrap && col);
    float cw = col ? (canStretchX ? clampW(k, iw - it.mc, iw) : fitW(k)) : kNaN;
    float natural = kNaN;
    auto content = [&] {
      if (def(natural)) return natural;
      if (!col) {
        if (k->kind == Box::Replaced) { float w, h; measure(k, iw, ih, kNaN, def(crossSize) && stretches(k, it.al) && k->ratio > 0 ? crossSize - it.mc : kNaN, w, h); return natural = w; }
        if (ks.aspect > 0) { float hh = ks.height.resolve(ih); if (!def(hh) && def(ih) && stretches(k, it.al)) hh = ih - it.mc; if (def(hh)) return natural = hh * ks.aspect; }
        intrinsic(k); return natural = k->maxC;
      }
      float w, h; measure(k, iw, ih, cw, kNaN, w, h); return natural = h;
    };
    if (def(v)) it.base = std::max(v + add, e);
    else if (!col && basis.k == Length::MinContent) { intrinsic(k); it.base = k->minC; }
    else it.base = content();
    if (col && !def(v) && ks.height.numeric() && ks.basis.isAuto() && !ks.height.usesPct()) it.base = ks.height.resolve(ih) + add;
    // min/max; the automatic minimum is the content size unless the item clips
    const Length &mnL = col ? ks.minH : ks.minW, &mxL = col ? ks.maxH : ks.maxW; bool autoMin = col ? ks.minHAuto : ks.minWAuto;
    it.mx = mxL.resolve(mainSize); it.mx = def(it.mx) ? it.mx + add : INFINITY;
    if (!autoMin) { it.mn = mnL.resolve(mainSize); if (!def(it.mn)) { if (!col && mnL.k != Length::Fixed) { intrinsic(k); it.mn = mnL.k == Length::MinContent ? k->minC : k->maxC; } else it.mn = 0; } else it.mn += add; }
    else if (ks.clips()) it.mn = 0;
    else {
      float c; if (col) c = (ks.shrink == 0 && def(v)) ? 0 : def(v) && v + add == 0 && !def(mainSize) ? content() : def(mainSize) || !def(v) ? content() : it.base;
      else if (k->kind == Box::Replaced) c = ks.maxW.usesPct() || ks.width.usesPct() ? 0 : content(); else { intrinsic(k); c = k->minC; }
      float spec = (col ? ks.height : ks.width).resolve(mainSize);
      if (col && def(spec) && ks.shrink > 0 && k->kind != Box::Replaced && k->s->aspect <= 0) {  // the minimum is the content height, not the specified one
        if (!def(k->natH) || k->natW != cw) { k->autoH = true; k->laid = false; k->memoN = 0; layoutBox(k, iw, ih, cw); k->natH = k->h; k->natW = cw; k->autoH = false; k->laid = false; k->memoN = 0; }
        c = k->natH;
      }
      if (def(spec)) c = std::min(c, spec + add);
      it.mn = std::min(c, it.mx);
    }
    it.mn = std::max(it.mn, e);
    it.hyp = std::max(it.mn, std::min(it.base, it.mx));
    it.size = it.hyp; it.cross = 0; it.frozen = false;
    items.push_back(it);
  }
  // Lines
  std::vector<std::pair<size_t, size_t>> lines;
  if (!s.wrap || !def(mainSize)) lines.push_back({0, items.size()});
  else for (size_t i = 0; i < items.size();) { size_t j = i; float sum = 0; while (j < items.size()) { float add = items[j].hyp + items[j].mm + (j > i ? gap : 0); if (j > i && sum + add > mainSize + .01f) break; sum += add; j++; } lines.push_back({i, j}); i = j; }
  float container = mainSize;
  if (!def(container)) {  // indefinite column: hypothetical sum, honouring min/max-height
    float sum = 0; for (auto& it : items) sum += it.hyp + it.mm; if (items.size() > 1) sum += gap * (items.size() - 1);
    container = clampH(b, sum + b->edgeH(), kNaN) - b->edgeH();
  }
  float crossPos = 0; std::vector<float> lineCross;
  for (auto [from, to] : lines) {
    size_t n = to - from; float gaps = n > 1 ? gap * (n - 1) : 0, hyp = gaps;
    for (size_t i = from; i < to; i++) hyp += items[i].hyp + items[i].mm;
    bool growing = hyp < container;
    for (size_t i = from; i < to; i++) { auto& it = items[i]; float f = growing ? it.b->s->grow : it.b->s->shrink; it.frozen = f == 0 || (growing ? it.base > it.hyp : it.base < it.hyp); it.size = it.frozen ? it.hyp : it.base; }
    for (int guard = 0; guard < 20; guard++) {
      float used = gaps, fsum = 0, scaled = 0; bool open = false;
      for (size_t i = from; i < to; i++) { auto& it = items[i]; used += it.mm + (it.frozen ? it.size : it.base); if (!it.frozen) { open = true; fsum += growing ? it.b->s->grow : it.b->s->shrink; scaled += it.b->s->shrink * it.base; } }
      if (!open) break;
      float free = container - used; if (fsum < 1) free *= fsum;
      float viol = 0;
      std::vector<float> want(n);
      for (size_t i = from; i < to; i++) { auto& it = items[i]; if (it.frozen) continue;
        float t = growing ? it.base + (free > 0 ? free * it.b->s->grow / fsum : 0) : it.base + (free < 0 && scaled > 0 ? free * it.b->s->shrink * it.base / scaled : 0);
        want[i - from] = t; it.size = std::max(it.mn, std::min(t, it.mx)); viol += it.size - t; }
      for (size_t i = from; i < to; i++) { auto& it = items[i]; if (it.frozen) continue; float d = it.size - want[i - from]; if (std::fabs(viol) < .001f || (viol > 0 && d > 0) || (viol < 0 && d < 0)) it.frozen = true; }
      if (std::fabs(viol) < .001f) break;
    }
    // Cross sizes
    float cross = 0, maxAsc = 0, maxDesc = 0;
    for (size_t i = from; i < to; i++) {
      auto& it = items[i]; Box* k = it.b; float w, h;
      if (col) { float cw = stretches(k, it.al) && !s.wrap ? clampW(k, iw - it.mc, iw) : fitW(k); measure(k, iw, ih, cw, it.size, w, h); it.cross = w; }
      else { bool st = stretches(k, it.al) && def(crossSize) && !s.wrap; measure(k, iw, ih, it.size, st ? clampH(k, crossSize - it.mc, ih) : kNaN, w, h); it.cross = h; }
      if (!col && it.al == Align::Baseline) { layoutBox(k, iw, ih, it.size); float bl = baseline(k, false); if (!def(bl)) bl = k->h; maxAsc = std::max(maxAsc, bl + k->m[0]); maxDesc = std::max(maxDesc, it.cross + it.mc - bl - k->m[0]); }
      else cross = std::max(cross, it.cross + it.mc);
    }
    cross = std::max(cross, maxAsc + maxDesc);
    if (!s.wrap && def(crossSize)) cross = crossSize;
    else if (!s.wrap && !col) cross = clampH(b, cross + b->edgeH(), kNaN) - b->edgeH();
    lineCross.push_back(cross);
    // Main axis placement
    float used = gaps; int autos = 0;
    for (size_t i = from; i < to; i++) { used += items[i].size + items[i].mm; autos += items[i].b->mAuto[mS] + items[i].b->mAuto[mE]; }
    float free = container - used, start = 0, between = 0, am = 0;
    if (autos && free > 0) { am = free / autos; } else distribute(s.justify, free, n, false, start, between);
    float pos = start;
    for (size_t i = from; i < to; i++) {
      auto& it = items[i]; Box* k = it.b;
      pos += k->m[mS] + (k->mAuto[mS] ? am : 0);
      float mp = rev ? container - pos - it.size : pos;
      (col ? k->y : k->x) = (col ? y0 : x0) + mp;
      pos += it.size + k->m[mE] + (k->mAuto[mE] ? am : 0) + gap + between;
    }
    // Final layout and cross placement
    for (size_t i = from; i < to; i++) {
      auto& it = items[i]; Box* k = it.b; bool st = stretches(k, it.al);
      if (col) { float cw = st ? clampW(k, cross - it.mc, iw) : fitW(k); layoutBox(k, iw, ih, cw, it.size); it.cross = k->w; }
      else {
        float fh = st ? clampH(k, cross - it.mc, ih) : kNaN;
        if (st && !def(crossSize) && !k->pctH && std::fabs(fh - it.cross) < .01f) fh = kNaN;
        layoutBox(k, iw, ih, it.size, fh); it.cross = k->h;
      }
      float room = cross - it.cross - it.mc, off = 0;
      if (k->mAuto[cS] || k->mAuto[cE]) off = k->mAuto[cS] && k->mAuto[cE] ? room / 2 : k->mAuto[cS] ? room : 0;
      else if (it.al == Align::End) off = room; else if (it.al == Align::Center) off = room / 2;
      else if (it.al == Align::Baseline && !col) { float bl = baseline(k, false); if (!def(bl)) bl = k->h; off = maxAsc - bl - k->m[0]; }
      else if (col && b->rtl) off = room;
      (col ? k->x : k->y) = (col ? x0 : y0) + crossPos + k->m[cS] + off; k->pos = b;
    }
    crossPos += cross + xgap;
  }
  crossPos -= lines.empty() ? 0 : xgap;
  if (s.wrap && def(crossSize) && lines.size() > 0) {  // align-content
    float free = crossSize - crossPos, start = 0, between = 0;
    if (s.content != Align::Normal && s.content != Align::Stretch) distribute(s.content, free, lines.size(), false, start, between);
    size_t li = 0; for (auto [from, to] : lines) { for (size_t i = from; i < to; i++) (col ? items[i].b->x : items[i].b->y) += start + between * li; li++; }
  }
  for (Box* k : b->kids) if (k->outOfFlow()) {  // static position: as if the sole flex item
    k->sParent = b; k->sx = x0; k->sy = y0; float W = iw, H = def(ih) ? ih : col ? container : crossPos;
    edges(k, iw); Align mj = s.justify, al = k->s->self == Align::Auto ? s.items : k->s->self;
    auto pick = [](Align a) { return a == Align::Center || a == Align::Around || a == Align::Evenly ? 1 : a == Align::End ? 2 : 0; };
    int px = col ? pick(al) : pick(mj), py = col ? pick(mj) : pick(al);
    if (px || py) { float kw, kh; float fw = k->kind == Box::Replaced || k->s->width.numeric() ? kNaN : (intrinsic(k), clampW(k, k->maxC, iw)); measure(k, iw, ih, fw, kNaN, kw, kh); k->sx += px == 1 ? (W - kw) / 2 : px == 2 ? W - kw : 0; k->sy += py == 1 ? (H - kh) / 2 : py == 2 ? H - kh : 0; }
  }
  return col ? container : crossPos;
}

// ---------------------------------------------------------------- grid and tables
struct TrackSize { Track t; float base = 0, mn = 0, mx = 0; };
static void sizeTracks(std::vector<TrackSize>& ts, float avail, float gap, bool stretch) {
  float used = ts.size() > 1 ? gap * (ts.size() - 1) : 0, fr = 0; int autos = 0;
  for (auto& t : ts) switch (t.t.t) {
    case Track::Len: t.base = t.t.l.orZero(def(avail) ? avail : 0); if (t.t.hasMin) { t.mn = t.t.min.orZero(def(avail) ? avail : 0); t.mx = t.base = std::max(t.base, t.mn); } used += t.base; break;
    case Track::Fr: fr += t.t.fr; t.base = t.t.hasMin ? t.t.min.orZero(def(avail) ? avail : 0) : t.mn; break;
    case Track::MinC: t.base = t.mn; used += t.base; break;
    case Track::MaxC: t.base = t.mx; used += t.base; break;
    case Track::Auto: t.base = t.mx; used += t.base; autos++; break;
  }
  auto gives = [](const TrackSize& t) { return t.t.t == Track::Auto || (t.t.t == Track::Len && t.t.hasMin); };
  if (def(avail) && used > avail) {  // shrink auto and minmax(a, b) tracks towards their minimum
    float over = used - avail, room = 0; for (auto& t : ts) if (gives(t)) room += t.mx - t.mn;
    if (room > 0) for (auto& t : ts) if (gives(t)) t.base -= std::min(1.f, over / room) * (t.mx - t.mn);
  }
  if (fr > 0) {
    if (!def(avail)) { for (auto& t : ts) if (t.t.t == Track::Fr) t.base = std::max(t.base, t.mx); return; }
    float left = std::max(0.f, avail - used); std::vector<bool> fixed(ts.size());
    for (int g = 0; g < 8; g++) { bool again = false; float unit = fr > 0 ? left / std::max(fr, 1.f) : 0;
      for (size_t i = 0; i < ts.size(); i++) if (ts[i].t.t == Track::Fr && !fixed[i] && unit * ts[i].t.fr < ts[i].base) { fixed[i] = true; left -= ts[i].base; fr -= ts[i].t.fr; again = true; }
      if (!again) { for (size_t i = 0; i < ts.size(); i++) if (ts[i].t.t == Track::Fr && !fixed[i]) ts[i].base = unit * ts[i].t.fr; break; } }
  } else if (stretch && autos && def(avail) && used < avail) for (auto& t : ts) if (t.t.t == Track::Auto) t.base += (avail - used) / autos;
}
float Layout::layoutGrid(Box* b, float iw, float ih) {
  Style& s = *b->s;
  float cg = s.colGap.orZero(iw), rg = s.rowGap.orZero(def(ih) ? ih : 0), x0 = b->innerX(), y0 = b->innerY();
  std::vector<TrackSize> cols, rows;
  if (s.gridCols) {
    for (auto& t : s.gridCols->tracks) cols.push_back({t});
    if (s.gridCols->autoRepeatAt >= 0 && !s.gridCols->autoTracks.empty()) {
      float w = 0; for (auto& t : s.gridCols->autoTracks) w += (t.hasMin ? t.min.orZero(iw) : t.t == Track::Len ? t.l.orZero(iw) : 100) + cg;
      int n = std::max(1, (int)((iw + cg + .01f) / std::max(w, 1.f)));
      if (s.gridCols->autoFit) { int c = 0; for (Box* k : b->kids) c += !k->outOfFlow(); n = std::clamp(n, 1, std::max(1, c)); }
      std::vector<TrackSize> rep; for (int i = 0; i < n; i++) for (auto& t : s.gridCols->autoTracks) rep.push_back({t});
      cols.insert(cols.begin() + s.gridCols->autoRepeatAt, rep.begin(), rep.end());
    }
  }
  struct Cell { Box* b; int c, r, cs, rs; };
  int repeated = s.gridCols ? (int)cols.size() - (int)s.gridCols->tracks.size() : 0; if (s.gridAreas) while ((int)cols.size() < s.gridAreas->cols) cols.push_back({s.gridAutoCol});
  std::vector<Cell> cells; int nc = std::max<int>(1, (int)cols.size());
  auto line = [](int v, int n) { return v < 0 && v > -1000 ? n + 1 + v : v - 1; };
  int rowTracks = s.gridRows ? (int)s.gridRows->tracks.size() : 0, explicitRows = std::max(rowTracks, s.gridAreas ? s.gridAreas->rows : 0);
  std::vector<Box*> order; for (Box* k : b->kids) if (!k->outOfFlow()) order.push_back(k); else { k->sParent = b; k->sx = x0; k->sy = y0; }
  std::stable_sort(order.begin(), order.end(), [](Box* p, Box* q) { return p->s->order < q->s->order; });
  std::unordered_set<uint64_t> occ; auto key = [](int c, int r) { return (uint64_t)(uint32_t)r << 32 | (uint32_t)c; };
  auto resolve = [&](int st, int en, int n, int& at, int& span) {
    span = 1; at = -1;
    if (st > 0 || (st < 0 && st > -1000)) at = std::max(0, line(st, n));
    if (en < -1000) span = -1000 - en; else if (st < -1000) { span = -1000 - st; if (en) at = std::max(0, line(en, n) - span); } else if (en) { int e = line(en, n); if (at < 0) at = std::max(0, e - 1); else { if (e < at) std::swap(e, at); span = std::max(1, e - at); } }
  };
  for (Box* k : order) { Cell c{k}; Place pl = placeOf(s, *k->s, repeated); resolve(pl.cs, pl.ce, nc, c.c, c.cs); resolve(pl.rs, pl.re, std::max(1, explicitRows), c.r, c.rs); if (c.c >= 0) nc = std::max(nc, c.c + c.cs); c.cs = std::min(c.cs, nc); cells.push_back(c); }
  for (auto& c : cells) if (c.c >= 0 && c.r >= 0) for (int r = 0; r < c.rs; r++) for (int q = 0; q < c.cs; q++) occ.insert(key(c.c + q, c.r + r));
  int cc = 0, cr = 0, nr = std::max(explicitRows, 0);
  auto freeAt = [&](Cell& c, int x, int y) { for (int r = 0; r < c.rs; r++) for (int q = 0; q < c.cs; q++) if (occ.count(key(x + q, y + r))) return false; return true; };
  for (auto& c : cells) {
    if (c.c < 0 || c.r < 0) {
      if (c.r >= 0) { int x = 0; while (x + c.cs < nc && !freeAt(c, x, c.r)) x++; c.c = x; }
      else if (c.c >= 0) { int y = c.c < cc ? cr + 1 : cr; while (!freeAt(c, c.c, y)) y++; c.r = y; cr = y; cc = c.c; }
      else { while (true) { if (cc + c.cs > nc) { cc = 0; cr++; } if (freeAt(c, cc, cr)) break; cc++; } c.c = cc; c.r = cr; cc += c.cs; }
      for (int r = 0; r < c.rs; r++) for (int q = 0; q < c.cs; q++) occ.insert(key(c.c + q, c.r + r));
    }
    nr = std::max(nr, c.r + c.rs);
  }
  while ((int)cols.size() < nc) cols.push_back({s.gridAutoCol});
  for (int i = 0; i < nr; i++) rows.push_back({i < rowTracks ? s.gridRows->tracks[i] : s.gridAutoRow});
  for (auto& c : cells) if (c.cs == 1) { float a, m; contribution(c.b, a, m); if (c.b->s->clips()) a = std::min(a, c.b->edgeW()); cols[c.c].mn = std::max(cols[c.c].mn, a); cols[c.c].mx = std::max(cols[c.c].mx, m); }
  // An item across several columns widens the content-sized ones among them, unless a flexible column can absorb it.
  for (auto& c : cells) if (c.cs > 1) {
    float a, m, hm = 0, hx = 0; int n = 0; bool flex = false; for (int i = c.c; i < c.c + c.cs; i++) { auto& t = cols[i]; float g = i > c.c ? cg : 0; if (t.t.t == Track::Fr) flex = true; if (t.t.t == Track::Len) { float w = t.t.l.orZero(iw); hm += w + g; hx += w + g; } else { hm += t.mn + g; hx += t.mx + g; n++; } }
    if (flex || !n) continue; contribution(c.b, a, m); if (c.b->s->clips()) a = std::min(a, c.b->edgeW()); for (int i = c.c; i < c.c + c.cs; i++) if (cols[i].t.t != Track::Len) { if (a > hm) cols[i].mn += (a - hm) / n; if (m > hx) cols[i].mx += (m - hx) / n; cols[i].mx = std::max(cols[i].mx, cols[i].mn); }
  }
  sizeTracks(cols, iw, cg, s.justify == Align::Normal || s.justify == Align::Stretch);
  auto span = [](std::vector<TrackSize>& t, int at, int n, float g) { float w = 0; for (int i = at; i < at + n && i < (int)t.size(); i++) w += t[i].base + (i > at ? g : 0); return w; };
  auto widthOf = [&](Cell& c, float cw) { Box* k = c.b; edges(k, cw); Align j = k->s->justifySelf == Align::Auto ? s.justifyItems : k->s->justifySelf; if (k->s->width.numeric() || k->kind == Box::Replaced) return kNaN; if ((j == Align::Normal || j == Align::Stretch) && !k->mAuto[1] && !k->mAuto[3]) return clampW(k, cw - k->m[1] - k->m[3], cw); intrinsic(k); return clampW(k, std::min(k->maxC, std::max(k->minC, cw - k->m[1] - k->m[3])), cw); };
  std::stable_sort(cells.begin(), cells.end(), [](const Cell& p, const Cell& q) { return p.rs < q.rs; });
  for (auto& c : cells) {
    float cw = span(cols, c.c, c.cs, cg), w, h; measure(c.b, cw, kNaN, widthOf(c, cw), kNaN, w, h); h += c.b->m[0] + c.b->m[2];
    if (c.rs == 1) {  // a row can shrink below its content when the item allows it (min-height: 0, or it scrolls)
      const Style& k = *c.b->s; float mn = h; if (def(ih) && (k.height.isAuto() || k.height.usesPct()) && (!k.minHAuto || k.clips())) mn = std::min(h, (k.minHAuto ? 0 : k.minH.orZero(0)) + c.b->edgeH() + c.b->m[0] + c.b->m[2]);
      rows[c.r].mn = std::max(rows[c.r].mn, mn); rows[c.r].mx = std::max(rows[c.r].mx, h); }
    else { float have = 0; int flex = 0; for (int i = c.r; i < c.r + c.rs; i++) { have += rows[i].mx + (i > c.r ? rg : 0); flex += rows[i].t.t != Track::Len; } if (h > have && flex) for (int i = c.r; i < c.r + c.rs; i++) if (rows[i].t.t != Track::Len) { rows[i].mn += (h - have) / flex; rows[i].mx = std::max(rows[i].mx, rows[i].mn); } }
  }
  sizeTracks(rows, ih, rg, s.content == Align::Normal || s.content == Align::Stretch);
  float tw = span(cols, 0, nc, cg), th = span(rows, 0, nr, rg), sx = 0, bx = 0, sy = 0, by = 0;
  if (s.justify != Align::Normal && s.justify != Align::Stretch) distribute(s.justify, iw - tw, nc, false, sx, bx);
  if (def(ih) && s.content != Align::Normal && s.content != Align::Stretch) distribute(s.content, ih - th, nr, false, sy, by);
  for (auto& c : cells) {
    Box* k = c.b; float cw = span(cols, c.c, c.cs, cg), chh = span(rows, c.r, c.rs, rg), fw = widthOf(c, cw);
    Align al = k->s->self == Align::Auto ? s.items : k->s->self, jl = k->s->justifySelf == Align::Auto ? s.justifyItems : k->s->justifySelf;
    bool st = (al == Align::Normal || al == Align::Stretch) && k->s->height.isAuto() && !k->mAuto[0] && !k->mAuto[2] && (k->kind != Box::Replaced) && k->s->aspect == 0;
    layoutBox(k, cw, chh, fw, st ? clampH(k, chh - k->m[0] - k->m[2], chh) : kNaN);
    float rx = cw - k->w - k->m[1] - k->m[3], ry = chh - k->h - k->m[0] - k->m[2];
    float ox = k->mAuto[3] ? (k->mAuto[1] ? rx / 2 : rx) : jl == Align::Center ? rx / 2 : jl == Align::End ? rx : 0, oy = k->mAuto[0] ? (k->mAuto[2] ? ry / 2 : ry) : al == Align::Center ? ry / 2 : al == Align::End ? ry : 0;
    k->x = x0 + sx + (span(cols, 0, c.c, cg) + (c.c ? cg : 0)) + bx * c.c + k->m[3] + ox; k->y = y0 + sy + (span(rows, 0, c.r, rg) + (c.r ? rg : 0)) + by * c.r + k->m[0] + oy; k->pos = b;
  }
  return th;
}
float Layout::layoutTable(Box* b, float iw, float) {
  std::vector<Box*> rows; std::vector<Box*> groups, other;
  for (Box* k : b->kids) { if (k->outOfFlow()) { k->sParent = b; continue; } if (k->s->display == Display::TableRow) rows.push_back(k); else if (k->s->display == Display::TableRowGroup) { groups.push_back(k); for (Box* r : k->kids) if (r->s->display == Display::TableRow && !r->outOfFlow()) rows.push_back(r); } else if (k->kind != Box::Text) other.push_back(k); }
  float y = 0, x0 = b->innerX(), y0 = b->innerY();
  for (Box* k : other) { layoutBox(k, iw, kNaN); k->x = x0 + k->m[3]; k->y = y0 + y + k->m[0]; k->pos = b; y += k->h + k->m[0] + k->m[2]; }
  std::vector<TrackSize> cols;
  auto spanOf = [](Box* c) { return c->el() ? std::clamp(atoi(Str(c->el()->attrOr(T::colspan, "1")).c_str()), 1, 100) : 1; };
  for (Box* r : rows) { size_t i = 0; for (Box* c : r->kids) { if (c->kind == Box::Text || c->outOfFlow()) continue; int sp = spanOf(c); if (cols.size() < i + sp) cols.resize(i + sp); if (sp == 1) { float a, m; contribution(c, a, m); auto& t = cols[i]; t.mn = std::max(t.mn, a); t.mx = std::max(t.mx, m); if (c->s->width.usesPct()) { t.t.t = Track::Len; t.t.l = c->s->width; } } i += sp; } }
  sizeTracks(cols, iw, 0, true);
  std::unordered_map<Box*, float> groupTop;
  for (Box* r : rows) {
    float h = r->s->height.resolve(kNaN); if (!def(h)) h = 0; size_t i = 0; std::vector<std::pair<Box*, float>> cw; float x = 0;
    for (Box* c : r->kids) { if (c->kind == Box::Text || c->outOfFlow()) continue; float w = 0; for (int k = spanOf(c); k-- && i < cols.size();) w += cols[i++].base; float mw, mh; measure(c, w, kNaN, w, kNaN, mw, mh); h = std::max(h, mh); c->x = x; c->y = 0; c->pos = r; x += w; cw.push_back({c, w}); }
    for (auto& [c, w] : cw) layoutBox(c, w, h, w, h);
    r->w = x; r->h = h; r->x = 0; r->y = 0; r->laid = true;
    Box* g = r->parent;
    if (g != b) { if (!groupTop.count(g)) { groupTop[g] = y; g->x = x0; g->y = y0 + y; g->w = x; g->pos = b; g->laid = true; } r->y = y - groupTop[g]; g->h = y + h - groupTop[g]; } else { r->x = x0; r->y = y0 + y; }
    r->pos = g; y += h;
  }
  return y;
}

// ---------------------------------------------------------------- out-of-flow boxes
void Layout::layoutAbs(Box* b) {
  Style& s = *b->s; Box* cb = b->cb;
  float cw = vw, ch = vh, ox = 0, oy = 0;
  if (cb) {
    if (cb->kind == Box::Inline) {  // positioned inline: first..last fragment bounds
      Box* c = cb->parent; while (c && c->kind == Box::Inline) c = c->parent;
      Rect r; bool any = false; if (c) for (auto& f : c->frags) if (f.box == cb && f.k == Frag::BoxRect) { Rect q{f.x, f.y, f.w, f.h}; if (!any) r = q; else { float R = std::max(r.x + r.w, q.x + q.w), B = std::max(r.y + r.h, q.y + q.h); r.x = std::min(r.x, q.x); r.y = std::min(r.y, q.y); r.w = R - r.x; r.h = B - r.y; } any = true; }
      cb->x = r.x; cb->y = r.y; cb->w = r.w; cb->h = r.h; cb->pos = c;
    }
    cw = cb->w - cb->b[1] - cb->b[3]; ch = cb->h - cb->b[0] - cb->b[2]; ox = cb->b[3]; oy = cb->b[0];
  }
  edges(b, cw);
  float l = s.inset[3].resolve(cw), r = s.inset[1].resolve(cw), t = s.inset[0].resolve(ch), bt = s.inset[2].resolve(ch);
  float fw = kNaN, fh = kNaN;
  bool rep = b->kind == Box::Replaced;
  if (!rep && !s.width.numeric()) {
    if (s.width.isAuto() && def(l) && def(r)) fw = clampW(b, cw - l - r - b->m[1] - b->m[3], cw);
    else if (!(s.aspect > 0 && (s.height.numeric() || (def(t) && def(bt))))) {
      intrinsic(b);
      float avail = cw - (def(l) ? l : 0) - (def(r) ? r : 0) - b->m[1] - b->m[3];
      if (!def(l) && !def(r) && b->sParent && cb) avail = std::max(avail, 0.f);
      float w = s.width.k == Length::MaxContent ? b->maxC : s.width.k == Length::MinContent ? b->minC : std::min(b->maxC, std::max(b->minC, avail));
      fw = clampW(b, w, cw);
    }
  }
  if (!rep && s.height.isAuto() && def(t) && def(bt)) fh = clampH(b, ch - t - bt - b->m[0] - b->m[2], ch);
  layoutBox(b, cw, ch, fw, fh);
  float x, y; bool sx = false, sy = false;
  if (def(l) && def(r) && (b->mAuto[1] || b->mAuto[3])) { float room = cw - l - r - b->w; x = l + (b->mAuto[1] && b->mAuto[3] ? room / 2 : b->mAuto[3] ? room - b->m[1] : b->m[3]); }
  else if (def(l) && !(b->rtl && def(r) && s.width.numeric())) x = l + b->m[3]; else if (def(r)) x = cw - r - b->w - b->m[1]; else { sx = true; x = 0; }
  if (def(t) && def(bt) && (b->mAuto[0] || b->mAuto[2])) { float room = ch - t - bt - b->h; y = t + (b->mAuto[0] && b->mAuto[2] ? room / 2 : b->mAuto[0] ? room - b->m[2] : b->m[0]); }
  else if (def(t)) y = t + b->m[0]; else if (def(bt)) y = ch - bt - b->h - b->m[2]; else { sy = true; y = 0; }
  b->pos = cb; b->x = ox + x; b->y = oy + y;
  if ((sx || sy) && b->sParent) {  // convert the static position into cb coordinates
    float px = b->sx, py = b->sy; Box* p = b->sParent;
    for (; p && p != cb; p = p->pos) { px += p->x; py += p->y; }
    if (sx) b->x = px + b->m[3]; if (sy) b->y = py + b->m[0];
  }
}

// ---------------------------------------------------------------- driver
void Layout::clear() {
  for (auto& b : pool_) if (b.node && !b.pseudo && b.node->box == &b) b.node->box = nullptr;
  pool_.clear(); root_ = nullptr; abs_.clear(); sticky_.clear(); washes.clear(); list.box = nullptr; list.rides.clear(); owner_ = nullptr;
  for (auto l = std::move(held_); Node* n : l) n->deref();
}
void Layout::run(float W, float H) {
  clear(); vw = W; vh = H;
  Element* r = doc_->root();
  doc_->needsLayout = false;
  if (!r || !r->style || r->style->display == Display::None) { docH_ = H; docW_ = W; return; }
  build(r, nullptr);
  root_ = r->box ? r->box : nullptr;
  if (!root_) return;
  link(root_, nullptr, nullptr, root_, nullptr);
  std::erase(root_->layers, root_);
  layoutBox(root_, W, H);
  root_->x = root_->m[3]; root_->y = root_->m[0] + root_->mTopOut; root_->pos = nullptr;
  for (size_t i = 0; i < abs_.size(); i++) layoutAbs(abs_[i]);
  for (auto& b : pool_) if (b.layers.size() > 1) std::stable_sort(b.layers.begin(), b.layers.end(), [](Box* p, Box* q) { return p->s->z < q->s->z; });
  // Scrollable extents, bottom-up: each box contributes to its containing block's chain.
  docW_ = W; docH_ = H;
  for (auto& b : pool_) { b.cw = b.w - b.b[1] - b.b[3]; b.ch = b.h - b.b[0] - b.b[2]; }
  for (auto& b : pool_) {
    if (b.kind == Box::Text || (b.kind == Box::Inline && !b.pos) || (b.s->position == Position::Fixed)) continue;
    float x = b.x, y = b.y, w = b.w, h = b.h; Box* p = b.pos;
    if (&b != root_ && !p) { docW_ = std::max(docW_, x + w); docH_ = std::max(docH_, y + h); continue; }
    if (&b == root_) { docH_ = std::max(docH_, y + h + b.m[2] + b.mBotOut); if (!b.lines.empty()) {} p = nullptr; }
    for (; p; p = p->pos) {
      if (p != root_ && (p->s->clips() || p->scroller())) {  // the root's overflow belongs to the window
        p->cw = std::max(p->cw, x + w - p->b[3] + (&b != p ? 0 : 0)); p->ch = std::max(p->ch, y + h - p->b[0] + (b.pos == p && !b.outOfFlow() ? b.m[2] + p->p[2] : 0));
        break;
      }
      x += p->x; y += p->y;
      if (!p->pos) { if (p->s->position != Position::Fixed) { docW_ = std::max(docW_, x + w); docH_ = std::max(docH_, y + h); } break; }
    }
    if (b.inlineCtx) for (auto& l : b.lines) { if (b.s->clips()) { b.cw = std::max(b.cw, l.x + l.w - b.b[3]); b.ch = std::max(b.ch, l.y + l.h - b.b[0] + b.p[2]); } }
  }
  if (Element* bd = doc_->body(); bd && bd->style && (bd->style->ox == Overflow::Hidden || r->style->ox == Overflow::Hidden || r->style->ox == Overflow::Clip)) docW_ = W;
  scrollY = std::clamp(scrollY, 0.f, maxScrollY()); scrollX = std::clamp(scrollX, 0.f, std::max(0.f, docW_ - W));
  updatePositions();
}

float Layout::reach(const Style& s) {
  float g = 0; for (auto& sh : s.shadows) if (!sh.inset) g = std::max(g, sh.blur * 1.6f + std::fabs(sh.spread) + std::max(std::fabs(sh.x), std::fabs(sh.y)) + 3);
  return s.outlineS ? std::max(g, s.outlineW + std::max(0.f, s.outlineOff) + 1) : g;
}
void Layout::position(Box* b) {
  Style& s = *b->s;
  if (b->kind == Box::Text) return;
  float bx = 0, by = 0;
  if (Box* p = b->pos) {
    bx = p->ax; by = p->ay;
    if (p->scroller() && p != root_) { bx -= p->el()->scrollX; by -= p->el()->scrollY; }
  } else if (s.position != Position::Fixed) { bx = -scrollX; by = -scrollY; }
  if (b->kind == Box::Inline && !b->pos) {}
  b->ax = bx + b->x; b->ay = by + b->y; b->rides = b->pos && list.want && (b->pos->rides || (b->pos->node == list.want && !b->pos->pseudo)); b->held = 0;
  bool held = false;
  if (b->pseudo != 3) {
    if (s.position == Position::Relative) {
      float cw = b->parent ? b->parent->w - b->parent->edgeW() : vw, ch = b->parent ? b->parent->h - b->parent->edgeH() : vh;
      float l = s.inset[3].resolve(cw), r = s.inset[1].resolve(cw), t = s.inset[0].resolve(ch), bt = s.inset[2].resolve(ch);
      b->ax += def(l) ? l : def(r) ? -r : 0; b->ay += def(t) ? t : def(bt) ? -bt : 0;
    } else if (s.position == Position::Sticky) {
      Box* sc = b->pos; while (sc && !(sc->scroller() && sc != root_)) sc = sc->pos;
      Rect port = sc ? sc->padRect() : Rect{0, 0, vw, vh}; Box* c = b->pos;
      float t = s.inset[0].resolve(port.h), bt = s.inset[2].resolve(port.h);
      if (c) { float lo = c->ay + c->innerY() - ((c->scroller() && c != root_) ? c->el()->scrollY : 0), hi = ((c->scroller() && c != root_) ? c->ay - c->el()->scrollY + c->ch : c->ay + c->h - c->b[2] - c->p[2]) - b->h - b->m[2];
        if (def(t)) b->ay = std::max(b->ay, std::min(port.y + t, std::max(hi, b->ay))); if (def(bt)) b->ay = std::min(b->ay, std::max(port.y + port.h - bt - b->h, std::min(lo, b->ay)));
        held = (def(t) && b->ay == port.y + t) || (def(bt) && b->ay == port.y + port.h - bt - b->h); if (sc && sc->node == list.want && !sc->pseudo && (def(t) || def(bt))) b->held = held ? 2 : 1; held &= !sc; }
    }
    auto tr = [&](const TOp& o) { b->ax += o.x.orZero(b->w); b->ay += o.y.orZero(b->h); };
    if (s.hasTranslate) tr(s.translate);
    if (!s.transform.empty() && !s.hasScale && !s.hasRotate && std::all_of(s.transform.begin(), s.transform.end(), [](auto& o) { return o.t == TOp::Translate; })) for (auto& o : s.transform) tr(o);
  }
  Rect ink{b->ax, b->ay, b->w, b->h};
  if (float g = reach(s)) ink = {ink.x - g, ink.y - g, ink.w + 2 * g, ink.h + 2 * g};
  for (auto& f : b->frags) if (f.k != Frag::Atomic) { float g = 2 + (f.k == Frag::BoxRect ? reach(*f.box->s) : f.k == Frag::Text ? f.box->s->fontSize * .25f : 0); ink.unite({b->ax + f.x - g, b->ay + f.y - g, f.w + 2 * g, f.h + 2 * g}); }
  if (!b->text.empty() && b->s->display == Display::ListItem) ink.unite({b->ax - 40, b->ay, 40, 40});
  { Box* p = b->pos ? b->pos : b->parent; b->stuck = p && p->stuck ? p->stuck : (s.position == Position::Fixed && !b->pos) || held ? (s.z < 0 && b->ctx && b->ctx->stuck != 1 ? 2 : 1) : 0; }
  { Box* p = b->pos ? b->pos : b->parent; b->soft = p ? p->soft : 0; for (auto& f : s.filter) b->soft += f.t == FilterOp::Blur ? f.v * 3 + 2 : f.t == FilterOp::DropShadow ? f.sh.blur * 2 + std::max(std::fabs(f.sh.x), std::fabs(f.sh.y)) + 2 : 0; }
  b->ink = ink; b->inXf = false; if (Box* p = b->pos ? b->pos : b->parent; p && !(doc_->fullscreen && b->el() == doc_->fullscreen)) { float m[6]; b->inXf = p->inXf || xform(p, m); }
  b->esc = {};
  for (Box* k : b->kids) {
    if (k->kind == Box::Text) continue;
    position(k); if (!k->inXf && !k->clip && (k->vis.x + k->vis.w <= -scrollX || k->vis.y + k->vis.h <= -scrollY)) continue;  // left of or above the page, where hidden labels are kept: nobody can scroll there
    const Rect& e = k->outOfFlow() ? k->vis : k->esc;
    if (!(s.clips() && b->kind == Box::Block && b != root_) || (k->outOfFlow() && k->clip != b)) b->ink.unite(k->vis); else if (!e.empty() && !k->outOfFlow()) b->ink.unite(e);
    if (!e.empty()) { if (b->esc.empty()) b->esc = e; else b->esc.unite(e); }
  }
  Rect v = b->ink; if (!s.filter.empty()) { float g = 2; for (auto& f : s.filter) g += f.t == FilterOp::Blur ? f.v * 3 + 2 : f.t == FilterOp::DropShadow ? f.sh.blur * 2 + std::max(std::fabs(f.sh.x), std::fabs(f.sh.y)) : 0; v = {v.x - g, v.y - g, v.w + 2 * g, v.h + 2 * g}; }
  float m[6]; bool xf = xform(b, m); b->vis = xf ? map(m, v) : v; if (xf && !b->esc.empty()) b->esc = map(m, b->esc);
}
bool Layout::xform(const Box* b, float m[6]) {
  const Style& s = *b->s; if (b->pseudo == 3 || b->kind == Box::Text || b->kind == Box::Inline) return false;
  if (!s.hasScale && !s.hasRotate && std::all_of(s.transform.begin(), s.transform.end(), [](auto& o) { return o.t == TOp::Translate; })) return false;
  float ox = b->ax + s.originX.orZero(b->w), oy = b->ay + s.originY.orZero(b->h), r[6] = {1, 0, 0, 1, ox, oy};
  auto mul = [&](float a, float c, float d, float e, float f, float g) { float t[6] = {r[0] * a + r[2] * c, r[1] * a + r[3] * c, r[0] * d + r[2] * e, r[1] * d + r[3] * e, r[0] * f + r[2] * g + r[4], r[1] * f + r[3] * g + r[5]}; std::copy(t, t + 6, r); };
  auto op = [&](const TOp& o) { float q = o.a * (float)M_PI / 180; switch (o.t) {
    case TOp::Translate: mul(1, 0, 0, 1, o.x.orZero(b->w), o.y.orZero(b->h)); break; case TOp::Scale: mul(o.a, 0, 0, o.b, 0, 0); break;
    case TOp::Rotate: mul(cosf(q), sinf(q), -sinf(q), cosf(q), 0, 0); break; case TOp::Skew: mul(1, 0, tanf(q), 1, 0, 0); break; case TOp::Matrix: mul(o.m[0], o.m[1], o.m[2], o.m[3], o.m[4], o.m[5]); break; } };
  if (s.hasRotate) op({.t = TOp::Rotate, .a = s.rotate.a}); if (s.hasScale) mul(s.scale.a, 0, 0, s.scale.b, 0, 0); for (auto& o : s.transform) op(o);
  mul(1, 0, 0, 1, -ox, -oy); std::copy(r, r + 6, m); return true;
}
Rect Layout::map(const float m[6], const Rect& r) {
  float x0 = 1e9, y0 = 1e9, x1 = -1e9, y1 = -1e9;
  for (int i = 0; i < 4; i++) { float x = r.x + (i & 1 ? r.w : 0), y = r.y + (i & 2 ? r.h : 0), X = m[0] * x + m[2] * y + m[4], Y = m[1] * x + m[3] * y + m[5]; x0 = std::min(x0, X); y0 = std::min(y0, Y); x1 = std::max(x1, X); y1 = std::max(y1, Y); }
  return {x0, y0, x1 - x0, y1 - y0};
}
Rect Layout::circleClip(const Style& s, Rect r) {
  float x = s.clipArgs[1].orZero(r.w), y = s.clipArgs[2].orZero(r.h);
  float sides[] = {std::fabs(x), std::fabs(r.w - x), std::fabs(y), std::fabs(r.h - y)};
  const Length& l = s.clipArgs[0];
  float radius = l.isAuto() ? *std::min_element(sides, sides + 4) : l.k == Length::None ? *std::max_element(sides, sides + 4) : l.orZero(std::hypot(r.w, r.h) / std::sqrt(2.f));
  radius = std::max(0.f, radius);
  return {r.x + x - radius, r.y + y - radius, radius * 2, radius * 2};
}
Rect Layout::toScreen(const Box* b, Rect r, bool self) {
  float m[6]; if (self && xform(b, m)) r = map(m, r); if (!b->inXf) return r;
  for (const Box* p = b->pos ? b->pos : b->parent; p; p = p->pos ? p->pos : p->parent) { if (xform(p, m)) r = map(m, r); if (!p->inXf) break; }
  return r;
}
Rect Layout::screenInk(const Box* b) {
  Rect r = toScreen(b, b->vis.empty() ? b->rect() : b->vis);
  if (b->kind == Box::Inline || b->kind == Box::Text) {  // its pieces lie in the lines of the block around it
    const Box* c = b->parent; while (c && c->kind == Box::Inline) c = c->parent; bool any = b->kind == Box::Inline && !b->vis.empty();
    if (c) for (auto& f : c->frags) { const Box* q = f.box; while (q && q != b && q != c) q = q->parent; if (q != b || f.k == Frag::Atomic) continue; float g = 2 + (f.k == Frag::BoxRect ? reach(*f.box->s) : f.box->s->fontSize * .5f); Rect k = toScreen(c, {c->ax + f.x - g, c->ay + f.y - g, f.w + 2 * g, f.h + 2 * g}, true); if (any) r.unite(k); else r = k; any = true; }
  }
  return {r.x - b->soft, r.y - b->soft, r.w + 2 * b->soft, r.h + 2 * b->soft}; }
// Boxes keep a pointer to the style they were built with. When only colours, opacity or transforms change, layout is skipped and that pointer is moved on here.
void Layout::refreshStyles() {
  for (Box& b : pool_) {
    if (b.pseudo == 3) { b.s->inheritFrom(*b.parent->s); b.s->display = Display::Block; b.s->ellipsis = false; continue; }
    Style* n = nullptr;
    if (b.kind == Box::Text) { if (b.node) n = b.node->parentElement() ? b.node->parentElement()->style.p : nullptr; else { Box* p = b.parent; while (p && p->pseudo == 3) p = p->parent; n = p ? p->s : nullptr; } }
    else if (Element* e = b.node ? b.node->asElement() : nullptr) n = b.pseudo == 1 ? e->before.p : b.pseudo == 2 ? e->after.p : e->style.p;
    if (!n || n == b.s) continue;
    if (b.kind == Box::Block && n->display == Display::Inline) { b.hold = StyleRef(new Style(*n)); b.hold->refs = 1; b.hold->display = Display::Block; } else b.hold = StyleRef(n);
    b.s = b.hold.p;
  }
}
void Layout::updatePositions() {
  if (!root_) return;
  position(root_); atX = scrollX; atY = scrollY; sortPlanes();
}
// ---------------------------------------------------------------- the planes
// What a box itself, or its whole flow without the layers inside, puts on screen: whether that touches what stays put (`hit`), or where it is (`out`).
void Layout::inked(const Box* b, bool flow, std::vector<Rect>* out, bool& hit, const Rect* cut) {  // cut: a box around it shows only this part
  if (hit || b->kind == Box::Text) return;
  if (b->kind == Box::Inline) { Rect r = screenInk(b); if (r.empty()) return; r = {r.x - b->soft, r.y - b->soft, r.w + 2 * b->soft, r.h + 2 * b->soft}; if (out) out->push_back(r); else for (const Rect& c : cover_) hit |= c.intersects(r); return; }  // its text and edges are kept by the block around it
  float m[6]; const bool turned = b->inXf || xform(b, m); if (!out) { Rect k = toScreen(b, b->vis); k = {k.x - b->soft, k.y - b->soft, k.w + 2 * b->soft, k.h + 2 * b->soft}; if (std::none_of(cover_.begin(), cover_.end(), [&](const Rect& r) { return r.intersects(k); })) return; }
  auto add = [&](Rect r) { if (cut && !turned) r = r.inter(*cut); if (r.empty()) return; if (turned) r = toScreen(b, r, true); if (b->soft) r = {r.x - b->soft, r.y - b->soft, r.w + 2 * b->soft, r.h + 2 * b->soft}; if (out) out->push_back(r); else for (const Rect& c : cover_) if (c.intersects(r)) { hit = true; return; } };
  auto draws = [](const Box& k) { const Style& s = *k.s; return s.visible && (s.bg.a() || !s.bgLayers.empty() || !s.shadows.empty() || s.outlineS || k.edgeW() + k.edgeH() - k.p[0] - k.p[1] - k.p[2] - k.p[3] > 0); };
  const float g = reach(*b->s); if (b->kind != Box::Inline && b->pseudo != 3 && (b->kind == Box::Replaced ? b->s->visible : draws(*b))) add({b->ax - g, b->ay - g, b->w + 2 * g, b->h + 2 * g});
  if (!b->text.empty()) add({b->ax - 40, b->ay, 40, 40});
  for (auto& f : b->frags) if (f.k == Frag::Text ? f.s && f.box->s->visible : f.k == Frag::BoxRect && draws(*f.box)) { float q = f.k == Frag::Text ? 3 + f.box->s->fontSize * .5f : reach(*f.box->s); const float v = f.k == Frag::Text ? 3 : q; add({b->ax + f.x - q, b->ay + f.y - v, f.w + 2 * q, f.h + 2 * v}); }
  Rect in; const Rect* mine = cut; if (b->kind == Box::Block && b != root_ && b->pseudo != 3 && b->s->clips() && !turned) { in = cut ? cut->inter(b->padRect()) : b->padRect(); mine = &in; }
  for (const Box* k : b->kids) if (!flow || k->kind == Box::Text || k->pseudo == 3 || !(k->s->positioned() || k->s->stacking() || (!k->s->zAuto && k->flexItem))) inked(k, flow, out, hit, k->outOfFlow() && k->clip != b ? nullptr : mine);
}
void Layout::note(const Box* b, uint8_t kind) { Rect v = screenInk(b); pins[(uintptr_t)b->node + b->pseudo] = {toPlane(v, OnPage), v, toPlane(v, OnList), kind, b->plane}; }
// Can the wanted list be drawn on a plane of its own? If not, says why.
const char* Layout::fitList() {
  Element* e = list.want; Box* b = e ? e->box : nullptr; if (!b) return "none"; const Rect pad = b->padRect(), view{0, 0, vw, vh}; auto roll = [](Overflow o) { return o == Overflow::Auto || o == Overflow::Scroll; };
  if (!b->scroller() || b == root_ || !roll(b->s->oy) || b->ch <= pad.h + 1) return "nothing to scroll"; if (b->s->snapAxis) return "snaps"; if (pad.w < 60 || pad.h < 60 || pad.h > vh * 1.5f) return "size"; float m[6]; if (b->inXf || xform(b, m) || b->soft) return "turned or blurred"; if (!b->s->visible) return "hidden";
  Rect see = pad; owner_ = nullptr; std::vector<Rect> was = std::move(cover_);
  struct Back { std::vector<Rect>&a, &b; ~Back() { a = std::move(b); } } back{cover_, was};
  for (Box* c = b->clip; c && c != root_; c = c->clip) see = see.inter(c->padRect()); if (see.inter(view).empty()) return "out of view"; cover_ = {{see.x + 4, see.y + 4, see.w - 8, see.h - 8}};
  for (Box *a = b, *under = nullptr; a && a != root_; under = a, a = a->parent) {
    const Style& s = *a->s; if (a->kind != Box::Block) return "in a line of text"; if (a->pseudo != 3 && (s.opacity < 1 || !s.filter.empty() || s.masked() || s.clipShape || !s.clipPathUrl.empty())) return "in a see-through or cut group";
    if (owner_) continue; if (a->layered) owner_ = a; else if (a->parent) { Box* p = a->parent; if (p->inlineCtx) return "in a line of text"; bool past = false, hit = false; for (Box* k : p->kids) { if (past && k->kind != Box::Text && !k->layered) inked(k, true, nullptr, hit); past |= k == a; } if (hit) return "covered by what follows it"; } }
  if (!owner_) owner_ = root_;
  // Rounded corners, its own or those of a box around it, that cut into it.
  list.round = 0; list.corners = 0; for (Box* c = b; c && c != root_; c = c->clip) { float q[4]; if (!radii(*c->s, c->rect(), q, std::max(c->b[0], c->b[3]))) continue; Rect p = c->padRect(); float cut = 0; uint8_t on = 0;
    for (int i = 0; i < 4; i++) { const float R = q[i]; if (R <= 0) continue; const bool right = i == 1 || i == 2, low = i > 1; float dx = right ? p.x + p.w - see.x - see.w : see.x - p.x, dy = low ? p.y + p.h - see.y - see.h : see.y - p.y; if (dx >= R || dy >= R || hypotf(R - dx, R - dy) <= R + .3f) continue; if (cut && std::fabs(cut - R) > .1f) return "uneven corners"; cut = R; on |= 1 << i; }
    if (!on) continue; if (list.corners) return "corners within corners"; list.corners = on; list.round = cut; list.rim = p; }
  list.see = see; auto R = [&](float v) { return std::round(v * dpr) / dpr; }; list.x = e->scrollX - R(pad.x); list.y = e->scrollY - R(pad.y) - list.by; return nullptr;
}
// Walks the layers in painting order. Whatever comes after something that stays put, or after the list, and covers it, has to be drawn in front of it too.
// up: they lie in a group in front that has to be drawn in parts, because the list is in it. Says whether some lie on another plane than the page.
bool Layout::sortLayers(Box* c, bool up) {
  const Rect view{0, 0, vw, vh}; bool any = false, flow = false; Box* L = list.box;
  std::function<bool(const Box*)> holds = [&](const Box* b) { for (const Box* l : b->layers) if (l->stuck == 1 || holds(l)) return true; return false; };
  std::function<void(Box*, uint8_t)> put = [&](Box* b, uint8_t p) { b->plane = p; b->space = p == OnList ? 2 : b->stuck == 1 || (L && b->held == 2) ? 1 : 0; b->mixed = false; for (Box* l : b->layers) put(l, p); };
  std::function<bool(const Box*)> loose = [&](const Box* b) { for (const Box* l : b->layers) if (!l->rides || l->held || loose(l)) return true; return false; };
  auto has = [&](const Box* l) { if (!L || seen_) return false; for (const Box* o = owner_; o; o = o->ctx == o ? nullptr : o->ctx) if (o == l) return true; return false; };
  auto cover = [&](const Box* l) { bool no = false; std::vector<Rect> v; inked(l, false, &v, no); for (Rect r : v) { r = r.inter(view); if (r.empty()) continue; if (L && seen_) if (Rect o = r.inter(list.see); !o.empty()) over_.push_back(o); bool in = false; for (Rect& q : cover_) { Rect u = q; u.unite(r); if (u.w * u.h <= (q.w * q.h + r.w * r.h) * 1.02f) { q = u; in = true; break; } } if (!in) cover_.push_back(r); } if (cover_.size() > 48) { Rect u; for (Rect& q : cover_) u.unite(q); cover_ = {u}; } };
  auto passed = [&] { seen_ = true; list.before = list.rides.size(); cover_.push_back(list.see); any = true; };
  for (Box* l : c->layers) {
    const Style& s = *l->s; if (!flow && s.z >= 0) { flow = true; if (L && c == owner_ && !seen_) passed(); }
    const bool own = s.stacking() || (!s.zAuto && l->flexItem); float m[6];
    if (L && l->rides && l->held != 2) {
      if (!seen_ && c != L) bad_ = "a layer under it"; if (loose(l)) bad_ = "something in a layer of it stays put";
      for (const Rect& r : over_) if (std::min(r.w, r.h) > 16) bad_ = "a layer over what covers it"; if (bad_) return true; put(l, OnList); list.rides.push_back(l); any = true; continue; }
    const bool in = has(l), whole = own && (s.opacity < 1 || !s.filter.empty() || s.masked() || s.clipShape || xform(l, m));  // such a group cannot be drawn in two parts
    if (l->stuck == 1 || up || (L && l->held == 2)) {
      bool cut = false; if (l->stuck == 1) for (Box* k = l->clip; k && !cut; k = k->clip) if (k->stuck != 1 && k != root_) { Rect a = l->vis.inter(view), b = a.inter(k->padRect()); cut = !a.empty() && (b.w < a.w || b.h < a.h); }  // the edge that cuts it off moves
      put(l, L && !seen_ ? Under : Front); note(l, cut || l->stuck != 1 ? 3 : 1); if (cut || l->stuck != 1) lifts.push_back({screenInk(l), l->plane}); any = true; cover(l); if (!in) continue;
      if (own) sortLayers(l, l->stuck != 1); else if (l == owner_) passed(); if (bad_) return true; l->mixed = true; continue; }
    l->plane = OnPage; l->space = 0; l->mixed = false; if (l->stuck == 2) note(l, 2);
    bool hit = whole && holds(l); if (!hit && !cover_.empty()) inked(l, true, nullptr, hit); if (in && !hit) for (const Rect& r : cover_) hit |= r.intersects(list.see);
    if (hit && in) { put(l, Under); note(l, 3); lifts.push_back({screenInk(l), Under}); cover(l); any = true; if (own) sortLayers(l, true); else if (l == owner_) passed(); if (bad_) return true; l->mixed = true; continue; }
    if (!hit && own && sortLayers(l, false)) { any = true; hit = whole; l->mixed = true; } else if (l == owner_ && !seen_ && L) { passed(); l->mixed = true; } if (bad_) return true;
    if (hit) { any = true; put(l, L && !seen_ ? Under : Front); note(l, 3); lifts.push_back({screenInk(l), l->plane}); cover(l); }
  }
  if (!flow && L && c == owner_ && !seen_) passed();
  return any;
}
// What is not a layer lies where the box around it does.
void Layout::spread(Box* b, uint8_t plane, uint8_t space) { if (b->layered) { plane = b->plane; space = b->space; } else { b->plane = plane; b->space = space; b->mixed = false; } if (b == list.box) { plane = OnList; space = 2; } for (Box* k : b->kids) spread(k, plane, space); }
void Layout::sortPlanes() {
  if (list.want != list.on) list.by = 0; auto turn = [&] { Element* now = list.box ? list.want : nullptr; if (now != list.on) { list.on = now; list.gen++; } if (!now) list.by = 0; };
  pins.clear(); lifts.clear(); list.box = nullptr;
  if (doc_->fullscreen) { for (Box& b : pool_) b.plane = Front, b.space = 1, b.mixed = false; flat_ = false; turn(); return; }
  bool fixed = false; for (Box& b : pool_) if (b.stuck == 1) { fixed = true; break; }
  if (list.want) { bad_ = fitList(); if (!bad_) list.box = list.want->box; list.why = bad_ ? bad_ : ""; }
  for (int again = 0; again < 2; again++) {
    pins.clear(); lifts.clear(); cover_.clear(); over_.clear(); list.rides.clear(); list.before = 0; seen_ = false; bad_ = nullptr; root_->plane = root_->space = 0;
    if (!fixed && !list.box) break; sortLayers(root_, false); if (!bad_) break; list.box = nullptr; list.why = bad_; }
  turn();
  if (const bool flat = !fixed && !list.box; !flat || !flat_) { if (flat) for (Box& b : pool_) b.plane = b.space = 0, b.mixed = false; else spread(root_, OnPage, 0); flat_ = flat; }
  for (Box* b : sticky_) if ((b->stuck != 1 || b->plane == OnList) && !pins.count((uintptr_t)b->node + b->pseudo)) note(b, 0);
}

// ---------------------------------------------------------------- queries
std::vector<Rect> Layout::clientRects(Node* n) {
  std::vector<Rect> r; Box* b = n->box;
  if (!b) {
    if (Element* e = n->asElement(); e && e->style && e->style->display == Display::Contents) for (Node* c = e->first; c; c = c->next) { auto q = clientRects(c); r.insert(r.end(), q.begin(), q.end()); }
    return r;
  }
  if (b->kind == Box::Inline || b->kind == Box::Text) {
    Box* c = b->parent; while (c && c->kind == Box::Inline) c = c->parent;
    if (c) for (auto& f : c->frags) if (f.box == b && f.k != Frag::Atomic) r.push_back(toScreen(c, {c->ax + f.x, c->ay + f.y, f.w, f.h}, true));
    if (r.empty() && c) r.push_back(toScreen(c, {c->ax + c->innerX(), c->ay + c->innerY(), 0, 0}, true));
    return r;
  }
  Rect q = b->rect();
  q = toScreen(b, q, true);
  r.push_back(q);
  return r;
}
Rect Layout::boundingRect(Node* n) {
  auto v = clientRects(n); if (v.empty()) return {};
  Rect r = v[0]; for (auto& q : v) { if (q.w <= 0 && q.h <= 0) continue; float R = std::max(r.x + r.w, q.x + q.w), B = std::max(r.y + r.h, q.y + q.h); r.x = std::min(r.x, q.x); r.y = std::min(r.y, q.y); r.w = R - r.x; r.h = B - r.y; }
  return r;
}
static bool roundedContains(Box* b, Rect r, float inset, float x, float y) {
  if (!r.contains(x, y)) return false;
  float q[4]; if (!radii(*b->s, b->rect(), q, inset)) return true;
  float xs[] = {r.x + q[0], r.x + r.w - q[1], r.x + r.w - q[2], r.x + q[3]};
  float ys[] = {r.y + q[0], r.y + q[1], r.y + r.h - q[2], r.y + r.h - q[3]};
  for (int i = 0; i < 4; i++) {
    bool cornerX = i == 0 || i == 3 ? x < xs[i] : x > xs[i];
    bool cornerY = i < 2 ? y < ys[i] : y > ys[i];
    if (cornerX && cornerY) { float dx = x - xs[i], dy = y - ys[i]; if (dx * dx + dy * dy > q[i] * q[i]) return false; }
  }
  return true;
}
static bool insideClips(Box* b, Box* stop, float x, float y) {
  for (Box* c = b->clip; c; c = c->clip) {
    if (!roundedContains(c, c->padRect(), std::max(c->b[0], c->b[3]), x, y)) return false;
    if (c == stop) break;
  }
  return true;
}
bool Layout::hitBox(Box* b, float x, float y, Hit& out, bool self) {
  Style& s = *b->s;
  if (b->kind == Box::Text) return false;
  bool clipHere = s.clips() && b->kind == Box::Block && b != root_;
  if (!clipHere || roundedContains(b, b->padRect(), std::max(b->b[0], b->b[3]), x, y)) {
    for (size_t i = b->kids.size(); i-- > 0;) { Box* k = b->kids[i]; if (k->kind == Box::Text || b->inlineCtx || k->s->positioned() || (k->s->stacking() && k->pseudo != 3)) continue; if (hitBox(k, x, y, out, true)) return true; }
    for (size_t i = b->frags.size(); i-- > 0;) {
      auto& f = b->frags[i]; Rect r{b->ax + f.x, b->ay + f.y, f.w, f.h};
      if (f.k == Frag::Atomic) { if (!f.box->s->positioned() && !f.box->s->stacking() && hitBox(f.box, x, y, out, true)) return true; continue; }
      if (!r.contains(x, y) || !f.box->s->visible || !f.box->s->pointerEvents) continue;
      if (f.k == Frag::Text && f.box->node && f.box->node->isText()) { out.node = f.box->node->parent; out.text = f.box->node; out.box = b; out.offset = f.start + (uint32_t)caretIndex(fontFor(*f.box->s), textOf(f.box).substr(f.start, f.len), x - r.x, f.box->s->letterSpacing); return true; }
      if (f.k == Frag::BoxRect && f.box->node) { out.node = f.box->node; out.box = f.box; return true; }
    }
  }
  if (self && s.visible && s.pointerEvents && b->kind != Box::Inline && roundedContains(b, b->rect(), 0, x, y) && b->node) { out.node = b->node; out.box = b; return true; }
  return false;
}
bool Layout::hitCtx(Box* b, float x, float y, Hit& out) {
  if (float m[6]; b != root_ && xform(b, m)) { float d = m[0] * m[3] - m[1] * m[2]; if (std::fabs(d) < 1e-6f) return false; float u = x - m[4], v = y - m[5]; x = (m[3] * u - m[2] * v) / d; y = (m[0] * v - m[1] * u) / d; }
  if (b != root_ && b->s->clipShape) {
    const Style& s = *b->s; Rect r = b->rect();
    if (s.clipShape == 1) {
      float t = s.clipArgs[0].orZero(r.h), R = s.clipArgs[1].orZero(r.w), B = s.clipArgs[2].orZero(r.h), L = s.clipArgs[3].orZero(r.w);
      if (!Rect{r.x + L, r.y + t, std::max(0.f, r.w - L - R), std::max(0.f, r.h - t - B)}.contains(x, y)) return false;
    } else if (s.clipShape == 2) {
      Rect c = circleClip(s, r); float dx = x - (c.x + c.w / 2), dy = y - (c.y + c.h / 2);
      if (dx * dx + dy * dy > c.w * c.w / 4) return false;
    }
  }
  auto layer = [&](Box* l) { return insideClips(l, b, x, y) && ((l->s->stacking() || (!l->s->zAuto && l->flexItem)) ? hitCtx(l, x, y, out) : hitBox(l, x, y, out, true)); };
  for (size_t i = b->layers.size(); i-- > 0;) if (b->layers[i]->s->z >= 0 && layer(b->layers[i])) return true;
  if (hitBox(b, x, y, out, false)) return true;
  for (size_t i = b->layers.size(); i-- > 0;) if (b->layers[i]->s->z < 0 && layer(b->layers[i])) return true;
  return hitBox(b, x, y, out, true);
}
Layout::Hit Layout::hitTest(float x, float y) { Hit h; if (Element* f = doc_->fullscreen; f && f->box) { if (!hitCtx(f->box, x, y, h)) h.node = f; return h; } if (root_) hitCtx(root_, x, y, h); if (!h.node) h.node = doc_->body() ? doc_->body() : doc_->root(); return h; }
}  // namespace facet
