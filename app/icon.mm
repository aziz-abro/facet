// Draws the app icon: a faceted gem. Only the sizes macOS cannot make from another one are written.
#import <AppKit/AppKit.h>
#include <initializer_list>
int main(int, char** v) { @autoreleasepool {
  struct Out { int px; const char* name; };
  for (Out o : {Out{128, "128x128"}, {256, "128x128@2x"}, {512, "256x256@2x"}}) {
    int n = o.px; NSBitmapImageRep* r = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:nil pixelsWide:n pixelsHigh:n bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:r]; CGContextScaleCTM(NSGraphicsContext.currentContext.CGContext, n / 1024.0, n / 1024.0);
    auto rgb = [](int h) { return [NSColor colorWithSRGBRed:(h >> 16) / 255. green:(h >> 8 & 255) / 255. blue:(h & 255) / 255. alpha:1]; };
    NSBezierPath* bg = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(100, 100, 824, 824) xRadius:186 yRadius:186];
    [[[NSGradient alloc] initWithStartingColor:rgb(0x0a3fc4) endingColor:rgb(0x2f8bff)] drawInBezierPath:bg angle:90];
    // Outline: girdle corners a and d, crown corners b and c, tip t. The crown meets the girdle at p and q.
    NSPoint a{236, 600}, b{372, 752}, c{652, 752}, d{788, 600}, t{512, 262}, m{512, 752}, p{404, 600}, q{620, 600};
    NSBezierPath* gem = [NSBezierPath new]; [gem moveToPoint:a]; for (NSPoint k : {b, c, d, t}) [gem lineToPoint:k]; [gem closePath];
    [NSGraphicsContext saveGraphicsState]; [gem addClip];
    auto face = [&](std::initializer_list<NSPoint> l, int h) { NSBezierPath* x = [NSBezierPath new]; bool first = true; for (NSPoint k : l) { first ? [x moveToPoint:k] : [x lineToPoint:k]; first = false; } [x closePath]; [rgb(h) set]; [x fill]; x.lineWidth = 2; x.lineJoinStyle = NSLineJoinStyleRound; [x stroke]; };
    face({a, b, p}, 0xc4dcff); face({b, m, p}, 0xe9f2ff); face({p, m, q}, 0xffffff); face({m, c, q}, 0xdbe9ff); face({c, d, q}, 0xa5c8ff);
    face({a, p, t}, 0x9cc3ff); face({p, q, t}, 0xd3e4ff); face({q, d, t}, 0x74a9fb);
    [NSGraphicsContext restoreGraphicsState]; [NSGraphicsContext.currentContext flushGraphics];
    [[r representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:[NSString stringWithFormat:@"%s/icon_%s.png", v[1], o.name] atomically:YES];
  }
} }
