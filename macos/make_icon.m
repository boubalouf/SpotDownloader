// make_icon.m - gives the Downtify artwork the shape of a macOS app icon.
//
//   make_icon <source.png> <out.png>
//
// Draws the square source on a 1024 canvas inside Apple's icon grid (the
// body is 824 x 824, centred, the rest is the margin for the shadow) and
// clips it to a rounded square - a superellipse, close to the continuous
// corners of the system icons. The corners are transparent, so Finder
// shows the same rounded outline as the other apps.
//
// Build: clang -O2 -fobjc-arc -framework Foundation -framework CoreGraphics
//        -framework ImageIO macos/make_icon.m -o make_icon

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <math.h>

/// A superellipse |x/a|^n + |y/b|^n = 1 in *rect*, as a closed polygon.
static CGPathRef CreateSquirclePath(CGRect rect, CGFloat n) {
    const int steps = 720;
    CGMutablePathRef path = CGPathCreateMutable();
    CGFloat cx = CGRectGetMidX(rect);
    CGFloat cy = CGRectGetMidY(rect);
    CGFloat a = CGRectGetWidth(rect) / 2.0;
    CGFloat b = CGRectGetHeight(rect) / 2.0;
    for (int i = 0; i < steps; i++) {
        CGFloat t = (CGFloat)i / (CGFloat)steps * 2.0 * M_PI;
        CGFloat c = cos(t), s = sin(t);
        CGFloat x =
            cx + (c < 0 ? -1 : 1) * a * pow(fabs(c), 2.0 / n);
        CGFloat y =
            cy + (s < 0 ? -1 : 1) * b * pow(fabs(s), 2.0 / n);
        if (i == 0) {
            CGPathMoveToPoint(path, NULL, x, y);
        } else {
            CGPathAddLineToPoint(path, NULL, x, y);
        }
    }
    CGPathCloseSubpath(path);
    return path;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc != 3) {
            fprintf(stderr, "usage: make_icon <source.png> <out.png>\n");
            return 2;
        }
        NSURL *inURL = [NSURL
            fileURLWithPath:[NSString stringWithUTF8String:argv[1]]];
        NSURL *outURL = [NSURL
            fileURLWithPath:[NSString stringWithUTF8String:argv[2]]];
        CGImageSourceRef src =
            CGImageSourceCreateWithURL((__bridge CFURLRef)inURL, NULL);
        CGImageRef art = src ? CGImageSourceCreateImageAtIndex(src, 0, NULL)
                             : NULL;
        if (src) {
            CFRelease(src);
        }
        if (!art) {
            fprintf(stderr, "make_icon: cannot read %s\n", argv[1]);
            return 1;
        }

        const size_t side = 1024;
        CGColorSpaceRef space =
            CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef ctx = CGBitmapContextCreate(
            NULL, side, side, 8, 0, space,
            kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
        CGColorSpaceRelease(space);
        if (!ctx) {
            fprintf(stderr, "make_icon: cannot create the canvas\n");
            CGImageRelease(art);
            return 1;
        }

        // Apple's macOS icon grid: 824 x 824 body, 100 px margin.
        CGRect body = CGRectMake(100, 100, 824, 824);
        CGPathRef shape = CreateSquirclePath(body, 5.0);

        // Soft shadow under the body (the margin leaves room for it).
        CGContextSaveGState(ctx);
        CGColorRef shadow = CGColorCreateGenericGray(0.0, 0.28);
        CGContextSetShadowWithColor(ctx, CGSizeMake(0, -8), 20, shadow);
        CGColorRelease(shadow);
        CGContextSetRGBFillColor(ctx, 0.0, 0.0, 0.0, 1.0);
        CGContextAddPath(ctx, shape);
        CGContextFillPath(ctx);
        CGContextRestoreGState(ctx);

        // The artwork, clipped to the rounded square.
        CGContextSaveGState(ctx);
        CGContextAddPath(ctx, shape);
        CGContextClip(ctx);
        CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
        CGContextDrawImage(ctx, body, art);
        CGContextRestoreGState(ctx);
        CGPathRelease(shape);
        CGImageRelease(art);

        CGImageRef out = CGBitmapContextCreateImage(ctx);
        CGContextRelease(ctx);
        if (!out) {
            fprintf(stderr, "make_icon: cannot render the icon\n");
            return 1;
        }
        CGImageDestinationRef dst = CGImageDestinationCreateWithURL(
            (__bridge CFURLRef)outURL, CFSTR("public.png"), 1, NULL);
        if (!dst) {
            fprintf(stderr, "make_icon: cannot write %s\n", argv[2]);
            CGImageRelease(out);
            return 1;
        }
        CGImageDestinationAddImage(dst, out, NULL);
        BOOL ok = CGImageDestinationFinalize(dst);
        CFRelease(dst);
        CGImageRelease(out);
        if (!ok) {
            fprintf(stderr, "make_icon: cannot write %s\n", argv[2]);
            return 1;
        }
        return 0;
    }
}
