// The location, link editor and in-page search share a single toolbar surface.
// Their first responders are native AppKit fields, independent of the web page.
enum class FTMode { Page, Address, Find };

static NSImage* symbol(NSString* name, NSString* label, CGFloat points = 13, NSFontWeight weight = NSFontWeightMedium) {
  NSImage* image = [NSImage imageWithSystemSymbolName:name accessibilityDescription:label];
  return [image imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPointSize:points weight:weight]];
}

static NSButton* toolButton(NSString* image, NSString* label, id target, SEL action) {
  NSButton* b = [NSButton buttonWithImage:symbol(image, label) target:target action:action];
  b.bordered = NO; b.bezelStyle = NSBezelStyleRegularSquare;
  b.imagePosition = NSImageOnly; b.contentTintColor = NSColor.labelColor;
  b.toolTip = label; b.accessibilityLabel = label;
  // One material behind the whole group. AppKit supplies hover and press feedback.
  [b setButtonType:NSButtonTypeMomentaryPushIn];
  return b;
}

@interface FTPageControl : FTGlassSurface {
 @public
  FTMode mode;
  NSButton *clearFind, *summary, *go, *close, *previous, *next, *actions, *zoomButton;
  NSProgressIndicator* spinner;
  BOOL busy, showBusy;
  int loadingSequence; CGFloat zoomLevel;
  NSTextField *address, *count;
  NSTextField* find;
  NSImageView* leading;
  NSString *site, *pageName;
}
- (instancetype)initWithController:(FTController*)owner;
- (void)showMode:(FTMode)value;
- (void)showPage:(NSString*)title host:(NSString*)host;
- (void)validateLink;
- (void)matches:(int)n position:(int)position;
- (void)updateFocus;
- (void)setLoading:(BOOL)loading;
- (void)setZoomLevel:(CGFloat)level;
@end

@implementation FTPageControl
// Back in a toolbar, which posts no window update by itself: an edit that is floating over the page can come home.
- (void)viewDidMoveToWindow {
  [super viewDidMoveToWindow]; if (!self.window) return; id c = self.window.delegate;
  if ([c respondsToSelector:@selector(windowDidUpdate:)]) dispatch_async(dispatch_get_main_queue(), ^{ [c windowDidUpdate:[NSNotification notificationWithName:NSWindowDidUpdateNotification object:nil]]; });
}
- (instancetype)initWithController:(FTController*)owner {
  if ((self = [super initWithFrame:NSMakeRect(0, 0, 410, 34) radius:17 interactive:NO clear:NO])) {
    self.accessibilityLabel = @"Page controls";
    summary = [NSButton buttonWithTitle:@"Facet" target:owner action:@selector(openLocation:)];
    summary.bordered = NO;
    actions = toolButton(@"text.page", @"Page Menu", owner, @selector(pageActions:));
    if (!actions.image) actions.image = symbol(@"ellipsis.circle", @"Page Menu");
    zoomButton = [NSButton buttonWithTitle:@"" target:owner action:@selector(zoomReset:)];
    zoomButton.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightMedium];
    zoomButton.bordered = NO; zoomButton.toolTip = @"Actual Size (⌘0)";
    zoomLevel = 1;
    spinner = [[NSProgressIndicator alloc] initWithFrame:NSZeroRect];
    spinner.controlSize = NSControlSizeSmall; spinner.style = NSProgressIndicatorStyleSpinning;
    spinner.indeterminate = YES; spinner.displayedWhenStopped = NO;
    spinner.accessibilityLabel = @"Loading page";
    summary.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
    summary.lineBreakMode = NSLineBreakByTruncatingTail;
    summary.contentTintColor = NSColor.secondaryLabelColor;
    summary.accessibilityHelp = @"Open a Facebook or Messenger link with Command-L.";
    leading = [[NSImageView alloc] initWithFrame:NSZeroRect];
    address = [[NSTextField alloc] initWithFrame:NSZeroRect];
    address.placeholderString = @"Facebook or Messenger link";
    address.accessibilityLabel = @"Facebook or Messenger link";
    address.toolTip = @"Enter a Facebook link, a Messenger link or a path such as /reel/123";
    address.cell.scrollable = YES;
    // Using a single-line AppKit editor lets the match controls share the
    // glass and avoids drawing a second search field bezel inside it.
    find = [[NSTextField alloc] initWithFrame:NSZeroRect];
    find.placeholderString = @"Find on Page";
    find.accessibilityLabel = @"Find on Page";
    find.accessibilitySubrole = NSAccessibilitySearchFieldSubrole;
    find.cell.scrollable = YES;
    clearFind = toolButton(@"xmark.circle.fill", @"Clear Search", owner, @selector(clearFind:));
    clearFind.contentTintColor = NSColor.secondaryLabelColor;
    for (NSTextField* f in @[address, find]) {
      f.bordered = NO; f.bezeled = NO; f.drawsBackground = NO;
      f.focusRingType = NSFocusRingTypeNone;
      f.font = [NSFont systemFontOfSize:13]; f.textColor = NSColor.labelColor;
      f.usesSingleLineMode = YES; f.delegate = owner;
      f.automaticTextCompletionEnabled = NO;
    }
    count = [NSTextField labelWithString:@""];
    count.alignment = NSTextAlignmentRight;
    count.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightMedium];
    count.textColor = NSColor.secondaryLabelColor;
    previous = toolButton(@"chevron.up", @"Previous Match", owner, @selector(findPrevious:));
    next = toolButton(@"chevron.down", @"Next Match", owner, @selector(findNext:));
    go = toolButton(@"arrow.right.circle.fill", @"Open Link", owner, @selector(submitLocation:));
    go.image = symbol(@"arrow.right.circle.fill", @"Open Link", 18);
    go.contentTintColor = NSColor.controlAccentColor;
    close = toolButton(@"xmark", @"Close", owner, @selector(closeControl:));
    previous.toolTip = @"Previous Match (⇧⌘G)"; next.toolTip = @"Next Match (⌘G)";
    close.toolTip = @"Close (Esc)";
    for (NSView* v in @[summary, spinner, actions, zoomButton, leading, address, go, find, clearFind, count, previous, next, close]) [self.body addSubview:v];
    [NSLayoutConstraint activateConstraints:@[
      [self.widthAnchor constraintGreaterThanOrEqualToConstant:224],
      [self.widthAnchor constraintLessThanOrEqualToConstant:510],
      [self.heightAnchor constraintEqualToConstant:34]
    ]];
    [self setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    [self showMode:FTMode::Page]; [self matches:0 position:0];
  }
  return self;
}
- (NSSize)intrinsicContentSize { return NSMakeSize(410, 34); }
- (void)layout {
  [super layout];
  CGFloat w = self.bounds.size.width, h = self.bounds.size.height;
  if (w < 1) return;
  CGFloat pad = zoomLevel == 1 ? 36 : 54;
  summary.frame = NSMakeRect(pad, 0, w - pad * 2, h);
  actions.frame = NSMakeRect(6, (h - 28)/2, 28, 28);
  zoomButton.frame = NSMakeRect(w - 54, (h - 28)/2, 48, 28);
  spinner.frame = NSMakeRect(12, (h - 16)/2, 16, 16);
  leading.frame = NSMakeRect(11, (h - 16)/2, 16, 16);
  address.frame = NSMakeRect(33, (h - 19)/2, std::max(20., w - 106), 19);
  CGFloat end = w - 6;
  close.frame = NSMakeRect(end - 28, (h - 28)/2, 28, 28);
  go.frame = next.frame = NSMakeRect(end - 56, (h - 28)/2, 28, 28);
  previous.frame = NSMakeRect(end - 84, (h - 28)/2, 28, 28);
  CGFloat available = std::clamp(w - 181., 0., 90.);
  CGFloat cw = count.stringValue.length ? std::min(std::ceil(count.intrinsicContentSize.width) + 2, available) : 0;
  count.frame = NSMakeRect(end - 87 - cw, (h - 16)/2, cw, 16);
  CGFloat start = w < 275 ? 12 : 32;
  leading.hidden = mode == FTMode::Page || (mode == FTMode::Find && start == 12);
  CGFloat room = w - start - 97 - cw;
  clearFind.hidden = mode != FTMode::Find || !find.stringValue.length || room < 75;
  clearFind.frame = NSMakeRect(start + room - 22, (h - 24)/2, 24, 24);
  find.frame = NSMakeRect(start, (h - 19)/2, std::max(42., room - (clearFind.hidden ? 0 : 22)), 19);
  [self updateSummary];
}
- (void)updateSummary {
  NSString* host = site.length ? site : @"Facet";
  NSFont* font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
  NSMutableAttributedString* title = [[NSMutableAttributedString alloc] initWithString:host attributes:@{NSFontAttributeName:font, NSForegroundColorAttributeName:NSColor.labelColor}];
  // Always give the origin priority over a title supplied by the page.
  if (pageName.length && summary.bounds.size.width - title.size.width > 103) {
    NSString* detail = [@"  ·  " stringByAppendingString:pageName];
    [title appendAttributedString:[[NSAttributedString alloc] initWithString:detail attributes:@{NSFontAttributeName:[NSFont systemFontOfSize:13], NSForegroundColorAttributeName:NSColor.secondaryLabelColor}]];
  }
  if (![summary.attributedTitle isEqualToAttributedString:title]) summary.attributedTitle = title;
}
- (void)showPage:(NSString*)title host:(NSString*)host {
  site = [host hasPrefix:@"www."] ? [host substringFromIndex:4] : host;
  pageName = [title isEqual:@"Facet"] || [title isEqual:@"Facebook"] || [title isEqual:@"Messenger"] ? @"" : title;
  summary.toolTip = [NSString stringWithFormat:@"%@%@Open Facebook Link… (⌘L)", host ?: @"", host.length ? @"\n" : @""];
  summary.accessibilityLabel = [NSString stringWithFormat:@"Page address, %@", site.length ? site : @"Facet"];
  [self updateSummary];
}
- (void)setZoomLevel:(CGFloat)level {
  zoomLevel = level;
  zoomButton.title = [NSString stringWithFormat:@"%.0f%%", level * 100];
  zoomButton.accessibilityLabel = [NSString stringWithFormat:@"Zoom %@, restore actual size", zoomButton.title];
  zoomButton.hidden = mode != FTMode::Page || level == 1;
  self.needsLayout = YES;
}
- (void)refreshBusy {
  BOOL animate = mode == FTMode::Page && showBusy && !reducedMotion();
  // The transparent button remains above the spinner so the menu never goes away.
  actions.hidden = mode != FTMode::Page;
  if (animate) [spinner startAnimation:nil]; else [spinner stopAnimation:nil];
  if (mode == FTMode::Page) {
    actions.image = animate ? nil : (symbol(showBusy ? @"hourglass" : @"text.page", @"Page Menu") ?: symbol(@"ellipsis.circle", @"Page Menu"));
    actions.toolTip = showBusy ? @"Loading page — Page Menu" : @"Page Menu";
  }
}
- (void)setLoading:(BOOL)loading {
  if (busy == loading) return;
  busy = loading;
  int ticket = ++loadingSequence;
  if (!loading) { showBusy = NO; [self refreshBusy]; return; }
  // Don't flash a spinner for a cached page, or guess a completion percentage.
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 220 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
    if (ticket == self->loadingSequence && self->busy) { self->showBusy = YES; [self refreshBusy]; }
  });
}
- (void)showMode:(FTMode)value {
  if (value != mode && self.window && !reducedMotion() && value != FTMode::Address && mode != FTMode::Address) {
    CATransition* fade = [CATransition animation];
    fade.type = kCATransitionFade; fade.duration = .12;
    fade.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
    [self.body.layer addAnimation:fade forKey:@"mode"];
  } else [self.body.layer removeAnimationForKey:@"mode"];
  mode = value;
  [self refreshBusy];
  zoomButton.hidden = mode != FTMode::Page || zoomLevel == 1;
  summary.hidden = mode != FTMode::Page;
  address.hidden = leading.hidden = go.hidden = mode != FTMode::Address;
  find.hidden = count.hidden = previous.hidden = next.hidden = mode != FTMode::Find;
  if (mode == FTMode::Find) {
    leading.image = symbol(@"magnifyingglass", nil);
    leading.contentTintColor = NSColor.secondaryLabelColor;
    leading.toolTip = nil;
  }
  close.hidden = mode == FTMode::Page;
  [self updateFocus];
  self.needsLayout = YES;
}
- (void)updateFocus {
  BOOL focused = mode != FTMode::Page && (address.currentEditor || find.currentEditor);
  [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    self.body.layer.borderColor = (focused ? NSColor.controlAccentColor : NSColor.secondaryLabelColor).CGColor;
    self.body.layer.borderWidth = focused ? 2 : increasedContrast() ? 1 : 0;
    [CATransaction commit];
  }];
}
- (void)viewDidChangeEffectiveAppearance {
  [super viewDidChangeEffectiveAppearance];
  [self updateFocus];
}
- (void)displayOptions:(NSNotification*)n {
  [super displayOptions:n];
  if (reducedMotion()) [self.body.layer removeAnimationForKey:@"mode"];
  [self refreshBusy]; [self updateFocus];
}
- (void)validateLink {
  BOOL valid = facebookLink(address.stringValue) != nil;
  BOOL invalid = !valid && address.stringValue.length;
  go.enabled = valid;
  leading.image = symbol(invalid ? @"exclamationmark.circle" : @"link", invalid ? @"Unsupported link" : nil);
  leading.contentTintColor = invalid ? NSColor.systemOrangeColor : NSColor.secondaryLabelColor;
  leading.toolTip = invalid ? @"Use an HTTPS Facebook or Messenger link, or a path beginning with /" : nil;
  address.accessibilityHelp = leading.toolTip ?: address.toolTip;
}
- (void)matches:(int)n position:(int)position {
  previous.enabled = next.enabled = n > 1;
  count.stringValue = !find.stringValue.length ? @"" : n ? [NSString stringWithFormat:@"%d of %d", position + 1, n] : @"Not found";
  find.accessibilityHelp = count.stringValue;
  self.needsLayout = YES;
}
@end
