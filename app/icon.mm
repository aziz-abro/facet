// Draws the app icon: a Liquid Glass faceted gem on a refractive sapphire squircle.
#import <AppKit/AppKit.h>
#include <initializer_list>
int main(int, char** v) { @autoreleasepool {
  struct Out { int px; const char* name; };
  for (Out o : {Out{128, "128x128"}, {256, "128x128@2x"}, {512, "256x256@2x"}, {1024, "512x512@2x"}}) {
    int n = o.px;
    NSBitmapImageRep* r = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:nil pixelsWide:n pixelsHigh:n bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:r];
    CGContextRef ctx = NSGraphicsContext.currentContext.CGContext;
    CGContextScaleCTM(ctx, n / 1024.0, n / 1024.0);
    auto rgba = [](int h, CGFloat a = 1.0) {
      return [NSColor colorWithSRGBRed:(h >> 16 & 255) / 255. green:(h >> 8 & 255) / 255. blue:(h & 255) / 255. alpha:a];
    };

    NSRect sq = NSMakeRect(100, 100, 824, 824);
    NSBezierPath* bg = [NSBezierPath bezierPathWithRoundedRect:sq xRadius:192 yRadius:192];

    // Multi-stop sapphire -> cerulean -> sky-cyan gradient backdrop.
    NSGradient* bgGrad = [[NSGradient alloc] initWithColorsAndLocations:
      rgba(0x072b9c), (CGFloat)0.0,
      rgba(0x1664f6), (CGFloat)0.54,
      rgba(0x46b3ff), (CGFloat)1.0, nil];
    [bgGrad drawInBezierPath:bg angle:90];

    [NSGraphicsContext saveGraphicsState];
    [bg addClip];

    // Radial luminous backlight glow behind the gem.
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGFloat glowCols[] = {0.72, 0.90, 1.0, 0.44,  0.30, 0.68, 1.0, 0.14,  0.04, 0.20, 0.65, 0.0};
    CGFloat glowLocs[] = {0.0, 0.46, 1.0};
    CGGradientRef glow = CGGradientCreateWithColorComponents(cs, glowCols, glowLocs, 3);
    CGContextDrawRadialGradient(ctx, glow, CGPointMake(512, 610), 0, CGPointMake(512, 540), 470, kCGGradientDrawsAfterEndLocation);
    CGGradientRelease(glow);

    // Subtle upper liquid-glass sheen arc.
    NSBezierPath* sheen = [NSBezierPath new];
    [sheen moveToPoint:NSMakePoint(80, 960)];
    [sheen lineToPoint:NSMakePoint(944, 960)];
    [sheen lineToPoint:NSMakePoint(944, 620)];
    [sheen curveToPoint:NSMakePoint(80, 620) controlPoint1:NSMakePoint(690, 742) controlPoint2:NSMakePoint(334, 742)];
    [sheen closePath];
    CGFloat shCols[] = {1, 1, 1, 0.22,  1, 1, 1, 0.0};
    CGFloat shLocs[] = {0.0, 1.0};
    CGGradientRef shGrad = CGGradientCreateWithColorComponents(cs, shCols, shLocs, 2);
    CGContextSaveGState(ctx);
    [sheen addClip];
    CGContextDrawLinearGradient(ctx, shGrad, CGPointMake(512, 924), CGPointMake(512, 610), 0);
    CGContextRestoreGState(ctx);
    CGGradientRelease(shGrad);

    // Lower soft refractive bounce glow.
    CGFloat bCols[] = {0.55, 0.87, 1.0, 0.24,  0.55, 0.87, 1.0, 0.0};
    CGGradientRef bGrad = CGGradientCreateWithColorComponents(cs, bCols, shLocs, 2);
    CGContextDrawRadialGradient(ctx, bGrad, CGPointMake(512, 130), 0, CGPointMake(512, 130), 340, kCGGradientDrawsAfterEndLocation);
    CGGradientRelease(bGrad);
    [NSGraphicsContext restoreGraphicsState];

    // Inner specular glass rim stroke (top bright, bottom subtle).
    NSBezierPath* rim = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(sq, 2, 2) xRadius:190 yRadius:190];
    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, rim.CGPath);
    CGContextSetLineWidth(ctx, 4.0);
    CGContextReplacePathWithStrokedPath(ctx);
    CGContextClip(ctx);
    CGFloat rimCols[] = {1, 1, 1, 0.42,  1, 1, 1, 0.16,  1, 1, 1, 0.14};
    CGFloat rimLocs[] = {0.0, 0.45, 1.0};
    CGGradientRef rimGrad = CGGradientCreateWithColorComponents(cs, rimCols, rimLocs, 3);
    CGContextDrawLinearGradient(ctx, rimGrad, CGPointMake(512, 924), CGPointMake(512, 100), 0);
    CGGradientRelease(rimGrad);
    CGContextRestoreGState(ctx);

    // Gem outline: girdle corners a and d, crown corners b and c, tip t.
    NSPoint a{234, 598}, b{370, 756}, c{654, 756}, d{790, 598}, t{512, 254}, m{512, 756}, p{402, 598}, q{622, 598};
    NSBezierPath* gem = [NSBezierPath new];
    [gem moveToPoint:a];
    for (NSPoint k : {b, c, d, t}) [gem lineToPoint:k];
    [gem closePath];

    // Ambient drop shadow beneath the floating crystal gem.
    CGContextSaveGState(ctx);
    CGColorRef shCol = CGColorCreateSRGB(0.02, 0.08, 0.30, 0.35);
    CGContextSetShadowWithColor(ctx, CGSizeMake(0, -18), 28, shCol);
    CGColorRelease(shCol);
    [rgba(0x7cbaff, 0.90) set];
    [gem fill];
    CGContextRestoreGState(ctx);

    // Refractive crystal facet fills.
    [NSGraphicsContext saveGraphicsState];
    [gem addClip];
    auto face = [&](std::initializer_list<NSPoint> l, int h1, CGFloat a1, int h2, CGFloat a2, CGPoint g0, CGPoint g1) {
      NSBezierPath* x = [NSBezierPath new];
      bool first = true;
      for (NSPoint k : l) { first ? [x moveToPoint:k] : [x lineToPoint:k]; first = false; }
      [x closePath];
      CGContextSaveGState(ctx);
      [x addClip];
      NSColor *c1 = rgba(h1, a1), *c2 = rgba(h2, a2);
      CGFloat fc[] = {c1.redComponent, c1.greenComponent, c1.blueComponent, a1,
                      c2.redComponent, c2.greenComponent, c2.blueComponent, a2};
      CGFloat fl[] = {0.0, 1.0};
      CGGradientRef fg = CGGradientCreateWithColorComponents(cs, fc, fl, 2);
      CGContextDrawLinearGradient(ctx, fg, g0, g1, 0);
      CGGradientRelease(fg);
      CGContextRestoreGState(ctx);
      [rgba(0xffffff, 0.45) setStroke];
      x.lineWidth = 1.5;
      x.lineJoinStyle = NSLineJoinStyleRound;
      [x stroke];
    };
    face({a, b, p}, 0xdcf0ff, 0.94, 0x9ecaff, 0.88, a, b);
    face({b, m, p}, 0xf2f8ff, 0.97, 0xd4e8ff, 0.93, m, p);
    face({p, m, q}, 0xffffff, 0.99, 0xe7f3ff, 0.94, m, {512, 598});
    face({m, c, q}, 0xecf5ff, 0.96, 0xc3dfff, 0.92, m, q);
    face({c, d, q}, 0xb8d8ff, 0.92, 0x7cb4ff, 0.86, c, d);
    face({a, p, t}, 0xa7ceff, 0.90, 0x3b7df2, 0.86, a, t);
    face({p, q, t}, 0xdcedff, 0.95, 0x7cb4ff, 0.90, {512, 598}, t);
    face({q, d, t}, 0x82b6ff, 0.90, 0x1d58d8, 0.88, q, t);

    // Subtle specular glint near the top-left crown ridge.
    NSBezierPath* glint = [NSBezierPath new];
    [glint moveToPoint:NSMakePoint(378, 742)];
    [glint lineToPoint:NSMakePoint(506, 742)];
    [glint lineToPoint:NSMakePoint(416, 612)];
    [glint closePath];
    [rgba(0xffffff, 0.25) set];
    [glint fill];
    [NSGraphicsContext restoreGraphicsState];

    // Crisp outer glass ridge on the gem silhouette.
    [rgba(0xffffff, 0.62) setStroke];
    gem.lineWidth = 2.0;
    gem.lineJoinStyle = NSLineJoinStyleRound;
    [gem stroke];

    CGColorSpaceRelease(cs);
    [NSGraphicsContext.currentContext flushGraphics];
    [[r representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:[NSString stringWithFormat:@"%s/icon_%s.png", v[1], o.name] atomically:YES];
  }
} }
