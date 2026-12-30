// Included after FTView's implementation. The page is inspected only while Held
// owns the page lock. Accessibility objects never retain DOM pointers.
#import <objc/runtime.h>

@interface FTAXElement : NSAccessibilityElement
@property (weak) FTView* view;
@property uint64_t generation;
@property uintptr_t identity;
@property uint64_t token;
@property (copy) NSString* role;
@property (copy) NSString* label;
@property NSRect localFrame;
@end

static NSString* ftAXRole(Node* n) {
  if (n->isText()) return NSAccessibilityStaticTextRole;
  Element* e = n->asElement();
  if (!e || e->ns != NS::HTML) return nil;
  sv r = e->attrOr(intern("role")), t = e->attrOr(T::type);
  if (r == "none" || r == "presentation") return nil;
  if (r == "button") return NSAccessibilityButtonRole;
  if (r == "link") return NSAccessibilityLinkRole;
  if (r == "checkbox") return NSAccessibilityCheckBoxRole;
  if (r == "radio") return NSAccessibilityRadioButtonRole;
  if (r == "textbox" || r == "searchbox") return NSAccessibilityTextFieldRole;
  if (r == "heading") {
    if (@available(macOS 26.0, *)) return NSAccessibilityHeadingRole;
    return NSAccessibilityStaticTextRole;
  }
  if (e->tag == T::a && e->hasAttr(T::href)) return NSAccessibilityLinkRole;
  if (e->tag == T::button || (e->tag == T::input && (ieq(t, "button") || ieq(t, "submit") || ieq(t, "reset") || ieq(t, "image") || ieq(t, "file")))) return NSAccessibilityButtonRole;
  if (e->tag == T::input && ieq(t, "checkbox")) return NSAccessibilityCheckBoxRole;
  if (e->tag == T::input && ieq(t, "radio")) return NSAccessibilityRadioButtonRole;
  if (e->tag == T::select) return NSAccessibilityPopUpButtonRole;
  if (e->isTextControl() || (e->attr(T::contenteditable) && (e->attrOr(T::contenteditable).empty() || ieq(e->attrOr(T::contenteditable), "true"))))
    return NSAccessibilityTextFieldRole;
  sv tag = atomStr(e->tag);
  if (tag.size() == 2 && tag[0] == 'h' && tag[1] >= '1' && tag[1] <= '6') {
    if (@available(macOS 26.0, *)) return NSAccessibilityHeadingRole;
    return NSAccessibilityStaticTextRole;
  }
  if (e->tag == T::summary) return NSAccessibilityDisclosureTriangleRole;
  if (e->tag == T::img && !e->attrOr(intern("alt")).empty()) return NSAccessibilityImageRole;
  return nil;
}

static bool ftAXHidden(Node* n) {
  for (Element* e = n->isElement() ? (Element*)n : n->parentElement(); e; e = e->parentElement()) {
    if (ieq(e->attrOr(intern("aria-hidden")), "true") || e->hasAttr(intern("inert")) ||
        (e->style && (!e->style->visible || e->style->display == Display::None))) return true;
    if (e->tag == T::input && ieq(e->attrOr(T::type), "hidden")) return true;
  }
  return false;
}

static NSString* ftAXText(sv s) {
  NSString* v = [ns(Str(s.substr(0, 2048))) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
  return v.length > 300 ? [v substringToIndex:300] : v ?: @"";
}

static void ftAXDescendantText(Node* n, Str& text) {
  if (!n || text.size() >= 2048) return;
  if (n->isText()) { text.append(sv(((CharData*)n)->data).substr(0, 2048 - text.size())); return; }
  Element* e = n->asElement();
  if (e && (ieq(e->attrOr(intern("aria-hidden")), "true") || (e->style && !e->style->visible))) return;
  if (e && e->tag == T::img) { text += " "; text += e->attrOr(intern("alt")).substr(0, 2048 - text.size()); return; }
  for (Node* c = n->first; c && text.size() < 2048; c = c->next) ftAXDescendantText(c, text);
}

static NSString* ftAXName(Node* n, NSDictionary<NSString*, NSString*>* labels) {
  if (n->isText()) return ftAXText(((CharData*)n)->data);
  Element* e = n->asElement(); if (!e) return @"";
  Str linked;
  for (sv id : splitSpace(e->attrOr(intern("aria-labelledby")))) {
    auto it = e->doc->ids.find(intern(id));
    if (it != e->doc->ids.end() && !it->second.empty()) { if (!linked.empty()) linked += " "; linked += it->second.front()->textContent(); }
  }
  if (!linked.empty()) return ftAXText(linked);
  for (Atom a : {intern("aria-label"), intern("alt")}) if (!e->attrOr(a).empty()) return ftAXText(e->attrOr(a));
  NSString* id = ftAXText(e->attrOr(intern("id")));
  if (id.length && labels[id].length) return labels[id];
  for (Element* p = e->parentElement(); p; p = p->parentElement()) if (atomStr(p->tag) == "label") return ftAXText(p->textContent());
  if (e->isTextControl() || e->tag == T::select || ieq(e->attrOr(intern("role")), "textbox"))
    return ftAXText(e->attrOr(intern("placeholder"), e->attrOr(intern("title"))));
  if (e->tag == T::input) return ftAXText(e->attrOr(T::value, e->attrOr(intern("title"))));
  // Contenteditable text is a value, and can contain private messages.
  if (e->hasAttr(T::contenteditable)) return ftAXText(e->attrOr(intern("title")));
  Str content; ftAXDescendantText(e, content); NSString* s = ftAXText(content);
  return s.length ? s : ftAXText(e->attrOr(intern("title")));
}

static facet::Rect ftAXRect(Node* n, Page* p) {
  if (!n->box || ftAXHidden(n) || !p->layout) return {};
  facet::Rect r = Layout::boundingRect(n).inter({0, 0, p->vw, p->vh});
  for (Box* b = n->box->clip; b && !r.empty(); b = b->clip)
    r = r.inter(Layout::toScreen(b, b->padRect(), true));
  return r;
}

static char ftAXCacheKey;
static NSArray* ftAXChildren(FTView* v) {
  v->axInterested = true;
  auto h = v.page; if (!h || !h->doc || !h->doc->body()) return @[];
  h->flush();
  Node* root = h->doc->body();
  NSMutableDictionary<NSString*, NSString*>* labels = [NSMutableDictionary new];
  for (Node* n = root; n; n = n->nextInTree(root)) if (Element* e = n->asElement(); e && atomStr(e->tag) == "label" && !e->attrOr(intern("for")).empty())
    labels[ftAXText(e->attrOr(intern("for")))] = ftAXText(e->textContent());
  NSDictionary* old = objc_getAssociatedObject(v, &ftAXCacheKey);
  std::unordered_map<Node*, uint64_t> visible;
  NSMutableDictionary* next = [NSMutableDictionary new]; NSMutableArray* out = [NSMutableArray new];
  for (Node* n = root; n; n = n->nextInTree(root)) {
    NSString* role = ftAXRole(n); if (!role) continue;
    facet::Rect r = ftAXRect(n, h.p); if (r.empty()) continue;
    // A control or heading supplies its own name. Avoid reading its text twice.
    bool owned = false;
    for (Element* e = n->parentElement(); e && e != root; e = e->parentElement()) {
      NSString* parentRole = ftAXRole(e);
      bool heading = atomStr(e->tag).size() == 2 && atomStr(e->tag)[0] == 'h' &&
                     atomStr(e->tag)[1] >= '1' && atomStr(e->tag)[1] <= '6';
      heading |= ieq(e->attrOr(intern("role")), "heading");
      if (heading && n->isElement()) continue;
      if (parentRole && ![parentRole isEqual:NSAccessibilityImageRole]) { owned = true; break; }
    }
    if (owned) continue;
    NSString* name = ftAXName(n, labels);
    if ([role isEqual:NSAccessibilityStaticTextRole] && !name.length) continue;
    NSString* key = [NSString stringWithFormat:@"%llu:%p", h->gen, (void*)n];
    FTAXElement* item = old[key];
    auto it = h->accessibleNodes.find(n);
    if (!item || it == h->accessibleNodes.end() || it->second != item.token ||
        ![item.role isEqual:role] || ![item.label isEqual:name]) {
      item = [FTAXElement new];
      item.token = ++h->nextAccessibleToken;
    }
    visible.emplace(n, item.token);
    item.view = v; item.generation = h->gen; item.identity = (uintptr_t)n; item.role = role; item.label = name;
    item.localFrame = NSMakeRect(r.x * v->zoom, r.y * v->zoom, r.w * v->zoom, r.h * v->zoom);
    next[key] = item; [out addObject:item];
  }
  h->accessibleNodes.swap(visible);
  objc_setAssociatedObject(v, &ftAXCacheKey, next, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  return out;
}

// A lookup under the page lock avoids a DOM walk for each VoiceOver attribute.
// Never dereference the address before checking the current document and token.
static Node* ftAXResolve(FTAXElement* item, Page* p) {
  if (!p->doc || p->gen != item.generation) return nullptr;
  p->flush();
  if (!p->doc || p->gen != item.generation) return nullptr;
  auto it = p->accessibleNodes.find(reinterpret_cast<Node*>(item.identity));
  if (it == p->accessibleNodes.end() || it->second != item.token) return nullptr;
  Node* n = it->first;
  if (![(ftAXRole(n) ?: @"") isEqual:item.role] || ftAXRect(n, p).empty()) return nullptr;
  return n;
}

static bool ftAXPressable(NSString* role) {
  return [@[NSAccessibilityButtonRole, NSAccessibilityLinkRole, NSAccessibilityCheckBoxRole,
            NSAccessibilityRadioButtonRole, NSAccessibilityPopUpButtonRole, NSAccessibilityDisclosureTriangleRole] containsObject:role];
}

@implementation FTAXElement
- (BOOL)isAccessibilityElement { return YES; }
- (id)accessibilityParent { return self.view; }
- (NSAccessibilityRole)accessibilityRole { return self.role; }
- (NSString*)accessibilityLabel { return self.label.length ? self.label : nil; }
- (NSRect)accessibilityFrame {
  FTView* v = self.view; if (!v.window) return NSZeroRect;
  auto h = v.page; if (!h) return NSZeroRect;
  Node* n = ftAXResolve(self, h.p); if (!n) return NSZeroRect;
  facet::Rect r = ftAXRect(n, h.p);
  return NSAccessibilityFrameInView(v, NSMakeRect(r.x * v->zoom, r.y * v->zoom, r.w * v->zoom, r.h * v->zoom));
}
- (BOOL)isAccessibilityEnabled {
  auto h = self.view.page; if (!h) return NO;
  Node* n = ftAXResolve(self, h.p); Element* e = n ? n->asElement() : nullptr;
  return n && (!e || (!e->isDisabled() && !ieq(e->attrOr(intern("aria-disabled")), "true")));
}
- (id)accessibilitySubrole {
  auto h = self.view.page; if (!h) return nil;
  Node* n = ftAXResolve(self, h.p); Element* e = n ? n->asElement() : nullptr;
  return e && e->tag == T::input && ieq(e->attrOr(T::type), "password") ? NSAccessibilitySecureTextFieldSubrole : nil;
}
- (id)accessibilityValue {
  auto h = self.view.page; if (!h) return nil;
  Node* n = ftAXResolve(self, h.p); if (!n) return nil;
  Element* e = n->asElement();
  if (e && e->tag == T::input && ieq(e->attrOr(T::type), "password")) return nil;
  if ([self.role isEqual:NSAccessibilityCheckBoxRole] || [self.role isEqual:NSAccessibilityRadioButtonRole])
    return @(e && (e->checked || ieq(e->attrOr(intern("aria-checked")), "true")));
  if ([self.role isEqual:NSAccessibilityTextFieldRole]) return e ? ns(e->isTextControl() ? e->value : e->textContent()) : nil;
  if ([self.role isEqual:NSAccessibilityStaticTextRole]) return self.label;
  return nil;
}
- (BOOL)isAccessibilityFocused {
  auto h = self.view.page; if (!h || !h->doc) return NO;
  Node* n = ftAXResolve(self, h.p); return n && n == h->doc->focused && self.view.window.isKeyWindow;
}
- (BOOL)accessibilityPerformPress {
  if (!ftAXPressable(self.role)) return NO;
  auto h = self.view.page; if (!h) return NO;
  Node* n = ftAXResolve(self, h.p); Element* e = n ? n->asElement() : nullptr;
  if (!e || e->isDisabled() || ieq(e->attrOr(intern("aria-disabled")), "true")) return NO;
  facet::Rect r = ftAXRect(e, h.p); h->input();
  if (e->isTextControl() || h->editableRoot(e) == e) h->setFocus(e, true, true);
  else h->click(e, r.x + r.w / 2, r.y + r.h / 2, 1);
  return YES;
}
- (void)setAccessibilityFocused:(BOOL)focused {
  if (!focused) return;
  FTView* v = self.view; if (!v.window) return;
  [v.window makeFirstResponder:v];
  auto h = self.view.page; if (!h) return;
  Node* n = ftAXResolve(self, h.p); Element* e = n ? n->asElement() : nullptr;
  if (e && e->isFocusable()) { h->input(); h->setFocus(e, true, true); }
}
- (BOOL)isAccessibilitySettable:(NSAccessibilityAttributeName)attribute {
  if (![attribute isEqual:NSAccessibilityValueAttribute] && ![attribute isEqual:NSAccessibilityFocusedAttribute]) return NO;
  auto h = self.view.page; if (!h) return NO;
  Node* n = ftAXResolve(self, h.p); Element* e = n ? n->asElement() : nullptr;
  if (!e || e->isDisabled() || e->hasAttr(T::readonly)) return NO;
  return [attribute isEqual:NSAccessibilityFocusedAttribute] ? e->isFocusable() : e->isTextControl() && !ieq(e->attrOr(T::type), "password");
}
- (void)setAccessibilityValue:(id)value {
  if (![value isKindOfClass:NSString.class]) return;
  auto h = self.view.page; if (!h) return;
  Node* n = ftAXResolve(self, h.p); Element* e = n ? n->asElement() : nullptr;
  if (!e || !e->isTextControl() || e->isDisabled() || e->hasAttr(T::readonly) || ieq(e->attrOr(T::type), "password")) return;
  h->input(); h->setFocus(e, true, true);
  if (h->doc && h->doc->focused == e) { h->selectAll(); h->insertText(str(value)); }
}
@end

@implementation FTView (Accessibility)
- (BOOL)isAccessibilityElement { return YES; }
- (NSAccessibilityRole)accessibilityRole { return NSAccessibilityGroupRole; }
- (NSString*)accessibilityLabel { return @"Web page"; }
- (NSArray*)accessibilityChildren { return ftAXChildren(self); }
- (id)accessibilityFocusedUIElement {
  ftAXChildren(self);
  auto h = self.page;
  if (h && h->doc && h->doc->focused && self.window.isKeyWindow) {
    NSString* key = [NSString stringWithFormat:@"%llu:%p", h->gen, (void*)h->doc->focused];
    FTAXElement* e = [objc_getAssociatedObject(self, &ftAXCacheKey) objectForKey:key];
    if (e) return e;
  }
  return self;
}
- (id)accessibilityHitTest:(NSPoint)point {
  NSArray* children = ftAXChildren(self);
  NSPoint local = [self convertPoint:[self.window convertPointFromScreen:point] fromView:nil];
  for (FTAXElement* e in children.reverseObjectEnumerator) if (NSPointInRect(local, e.localFrame)) return e;
  return self;
}
@end
