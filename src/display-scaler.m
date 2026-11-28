/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this file,
 * You can obtain one at https://mozilla.org/MPL/2.0/.
 */

#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <os/lock.h>
#include <dlfcn.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef NS_ENUM(NSInteger, ScaleMode) { ScaleFit, ScaleStretch };
typedef struct {
    CGRect imageRect;
    CGRect viewport;
    BOOL active;
    CGFloat screenTop;
} MouseGeometry;

static ScaleMode mode;
static IMP originalUpdateLayer;
static IMP originalMouseLocation;
static os_unfair_lock geometryLock = OS_UNFAIR_LOCK_INIT;
static MouseGeometry currentGeometry;
static CGFloat gameWidth = 800;
static CGFloat gameHeight = 450;
static char overlayAssociation;
static NSWindow *lastTrackedWindow;
static NSRect lastTrackedWindowFrame;
static NSRect lastTrackedContentBounds;
static NSWindow *lastHierarchyWindow;
static BOOL lastHierarchyFullscreen;
static BOOL hasLoggedHierarchy;
static NSSize lastMetalViewportSize;
static NSWindow *lastSettlingWindow;
static NSRect lastSettlingFrame;
static NSRect lastSettlingContentBounds;
static BOOL lastSettlingFullscreen;
static NSUInteger stableGeometryTicks;

static void readDimension(const char *name, CGFloat *dimension)
{
    const char *value = getenv(name);
    if (!value || !*value) return;
    char *end = NULL;
    double parsed = strtod(value, &end);
    if (end && !*end && parsed > 0 && isfinite(parsed)) *dimension = parsed;
}

static void readGameDimensions(void)
{
    readDimension("MCSM_DISPLAY_WIDTH", &gameWidth);
    readDimension("MCSM_DISPLAY_HEIGHT", &gameHeight);
}

@interface ScaleOverlay : NSObject
@property (nonatomic, strong) CALayer *background;
@property (nonatomic, strong) CALayer *image;
@property (nonatomic, strong) CALayer *leftBar;
@property (nonatomic, strong) CALayer *rightBar;
@property (nonatomic, strong) CALayer *topBar;
@property (nonatomic, strong) CALayer *bottomBar;
@property (nonatomic) NSRect lastViewport;
@property (nonatomic) NSSize lastWindowSize;
@property (nonatomic) ScaleMode lastMode;
@end
@implementation ScaleOverlay
@end

static NSRect viewportForMode(NSRect window, ScaleMode selected)
{
    if (selected == ScaleStretch) return window;
    CGFloat scale = MIN(NSWidth(window) / gameWidth, NSHeight(window) / gameHeight);
    NSSize size = NSMakeSize(gameWidth * scale, gameHeight * scale);
    return NSMakeRect(NSMidX(window) - size.width / 2, NSMidY(window) - size.height / 2,
                      size.width, size.height);
}

static NSRect aspectFillSourceRect(NSRect source, NSRect destination)
{
    if (NSWidth(source) <= 0 || NSHeight(source) <= 0 ||
        NSWidth(destination) <= 0 || NSHeight(destination) <= 0) return source;
    CGFloat sourceAspect = NSWidth(source) / NSHeight(source);
    CGFloat destinationAspect = NSWidth(destination) / NSHeight(destination);
    if (sourceAspect > destinationAspect) {
        CGFloat width = NSHeight(source) * destinationAspect;
        return NSMakeRect(NSMidX(source) - width / 2, NSMinY(source), width, NSHeight(source));
    }
    CGFloat height = NSWidth(source) / destinationAspect;
    return NSMakeRect(NSMinX(source), NSMidY(source) - height / 2, NSWidth(source), height);
}

static void saveMouseGeometry(MouseGeometry geometry)
{
    os_unfair_lock_lock(&geometryLock);
    currentGeometry = geometry;
    os_unfair_lock_unlock(&geometryLock);
}

static MouseGeometry mouseGeometry(void)
{
    os_unfair_lock_lock(&geometryLock);
    MouseGeometry geometry = currentGeometry;
    os_unfair_lock_unlock(&geometryLock);
    return geometry;
}

static CGPoint remap(CGPoint point, MouseGeometry geometry, BOOL quartzCoordinates)
{
    if (!geometry.active) return point;
    if (quartzCoordinates) point.y = geometry.screenTop - point.y;
    if (CGRectContainsPoint(geometry.viewport, point)) {
        CGFloat x = (point.x - CGRectGetMinX(geometry.viewport)) / CGRectGetWidth(geometry.viewport);
        CGFloat y = (point.y - CGRectGetMinY(geometry.viewport)) / CGRectGetHeight(geometry.viewport);
        point = CGPointMake(CGRectGetMinX(geometry.imageRect) + x * CGRectGetWidth(geometry.imageRect),
                            CGRectGetMinY(geometry.imageRect) + y * CGRectGetHeight(geometry.imageRect));
    }
    if (quartzCoordinates) point.y = geometry.screenTop - point.y;
    return point;
}

static BOOL cameFromWineMac(void *call)
{
    Dl_info info;
    return dladdr(call, &info) && info.dli_fname && strstr(info.dli_fname, "/winemac");
}

static CGPoint wineEventLocation(CGEventRef event)
{
    CGPoint position = CGEventGetLocation(event);
    MouseGeometry geometry = mouseGeometry();
    if (geometry.active && cameFromWineMac(__builtin_return_address(0))) {
        return remap(position, geometry, YES);
    }
    return position;
}

static NSPoint wineMouseLocation(id cls, SEL selector)
{
    NSPoint position = ((NSPoint (*)(id, SEL))originalMouseLocation)(cls, selector);
    MouseGeometry geometry = mouseGeometry();
    if (geometry.active && cameFromWineMac(__builtin_return_address(0))) {
        return NSPointFromCGPoint(remap(NSPointToCGPoint(position), geometry, NO));
    }
    return position;
}

__attribute__((used, section("__DATA,__interpose")))
static const struct {
    typeof(&CGEventGetLocation) replacement;
    typeof(&CGEventGetLocation) original;
} wineEventLocationHook = { wineEventLocation, CGEventGetLocation };

static BOOL isGameWindow(NSWindow *window)
{
    NSString *title = window.title.lowercaseString;
    NSString *contentClass = NSStringFromClass(window.contentView.class).lowercaseString;
    return [title containsString:@"minecraft"] ||
           ([title containsString:@"story"] && [title containsString:@"mode"]) ||
           [title containsString:@"gameapp"] ||
           [title containsString:@"telltale"] ||
           ([contentClass containsString:@"winecontentview"] &&
            NSWidth(window.frame) >= 640 && NSHeight(window.frame) >= 360);
}

static BOOL isFullscreenLikeWindow(NSWindow *window)
{
    if (window.styleMask & NSWindowStyleMaskFullScreen) return YES;

    NSScreen *screen = window.screen ?: NSScreen.mainScreen;
    if (!screen) return NO;

    NSRect frame = window.frame;
    NSRect screenFrame = screen.frame;
    if (NSWidth(screenFrame) <= 0 || NSHeight(screenFrame) <= 0) return NO;

    return NSWidth(frame) >= NSWidth(screenFrame) * 0.90 &&
           NSHeight(frame) >= NSHeight(screenFrame) * 0.85 &&
           fabs(NSMidX(frame) - NSMidX(screenFrame)) <= NSWidth(screenFrame) * 0.06 &&
           fabs(NSMidY(frame) - NSMidY(screenFrame)) <= NSHeight(screenFrame) * 0.08;
}

static void dumpLayerTree(CALayer *layer, NSUInteger depth)
{
    if (!layer || depth > 12) return;
    NSString *layerClass = NSStringFromClass(layer.class);
    NSString *name = layer.name ?: @"";
    CGRect frame = layer.frame;
    fprintf(stderr, "MCSM layer[%lu]: %s name=%s frame=%.0fx%.0f+%.0f+%.0f",
            (unsigned long)depth, layerClass.UTF8String, name.UTF8String,
            frame.size.width, frame.size.height, frame.origin.x, frame.origin.y);
    if ([layer isKindOfClass:CAMetalLayer.class]) {
        CAMetalLayer *metal = (CAMetalLayer *)layer;
        CGSize drawable = metal.drawableSize;
        fprintf(stderr, " drawable=%.0fx%.0f gravity=%s",
                drawable.width, drawable.height, metal.contentsGravity.UTF8String);
    }
    fputc('\n', stderr);
    for (CALayer *child in layer.sublayers) dumpLayerTree(child, depth + 1);
}

static void dumpViewTree(NSView *view, NSUInteger depth)
{
    if (!view || depth > 12) return;
    NSString *viewClass = NSStringFromClass(view.class);
    NSRect frame = view.frame;
    NSRect bounds = view.bounds;
    fprintf(stderr, "MCSM view[%lu]: %s frame=%.0fx%.0f+%.0f+%.0f bounds=%.0fx%.0f layer=%s\n",
            (unsigned long)depth, viewClass.UTF8String,
            NSWidth(frame), NSHeight(frame), NSMinX(frame), NSMinY(frame),
            NSWidth(bounds), NSHeight(bounds),
            view.layer ? NSStringFromClass(view.layer.class).UTF8String : "none");
    dumpLayerTree(view.layer, 0);
    for (NSView *child in view.subviews) dumpViewTree(child, depth + 1);
}

static NSView *findMetalView(NSView *view)
{
    if ([view.layer isKindOfClass:CAMetalLayer.class]) return view;
    for (NSView *child in view.subviews) {
        NSView *found = findMetalView(child);
        if (found) return found;
    }
    return nil;
}

static void fitMetalView(NSWindow *window)
{
    NSView *root = window.contentView;
    NSView *metalView = findMetalView(root);
    if (!root || !metalView || metalView == root) return;

    NSMutableArray<NSView *> *path = [NSMutableArray array];
    for (NSView *view = metalView; view && view != root; view = view.superview) {
        [path insertObject:view atIndex:0];
    }
    if (path.count == 0 || path.firstObject.superview != root) return;

    NSRect viewport = viewportForMode(root.bounds, mode);
    BOOL fullscreenLike = isFullscreenLikeWindow(window);
    NSRect presentation = viewport;
    window.backgroundColor = NSColor.blackColor;
    window.opaque = YES;
    root.wantsLayer = YES;
    root.layer.opaque = YES;
    root.layer.backgroundColor = NSColor.blackColor.CGColor;
    root.layer.masksToBounds = YES;

    for (NSView *view in path) {
        NSView *parent = view.superview;
        NSRect target = parent == root ? viewport : parent.bounds;
        view.layer.backgroundColor = NSColor.blackColor.CGColor;
        view.layer.masksToBounds = YES;
        /* In fullscreen, resizing Wine's NSViews changes the CAMetalLayer
           surface while MoltenVK still owns a full-window drawable. Keep the
           view tree and swapchain dimensions stable and scale only the final
           layer in Core Animation instead. */
        if (!fullscreenLike) {
            view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        }
        if (!fullscreenLike && !NSEqualRects(view.frame, target)) {
            NSRect oldFrame = view.frame;
            fprintf(stderr, "MCSM view correction: %s %.0fx%.0f+%.0f+%.0f -> %.0fx%.0f+%.0f+%.0f fullscreen=%d\n",
                    NSStringFromClass(view.class).UTF8String,
                    NSWidth(oldFrame), NSHeight(oldFrame), NSMinX(oldFrame), NSMinY(oldFrame),
                    NSWidth(target), NSHeight(target), NSMinX(target), NSMinY(target),
                    (window.styleMask & NSWindowStyleMaskFullScreen) != 0);
            view.frame = target;
        }
    }

    CAMetalLayer *metal = (CAMetalLayer *)metalView.layer;
    /* Let Wine/MoltenVK keep the drawable at the actual window size. In
       fullscreen, uniformly fill the 16:9 viewport and crop its excess edges;
       this avoids a second fit that would add another set of bars. */
    metal.contentsGravity = kCAGravityResize;
    CGFloat scale = fullscreenLike
        ? MAX(NSWidth(viewport) / NSWidth(root.bounds), NSHeight(viewport) / NSHeight(root.bounds))
        : 1.0;
    CGFloat scaleX = scale;
    CGFloat scaleY = scale;
    CATransform3D targetTransform = CATransform3DMakeScale(scale, scale, 1.0);
    if (!CATransform3DEqualToTransform(metal.transform, targetTransform)) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        metal.transform = targetTransform;
        [CATransaction commit];
        fprintf(stderr, "MCSM Metal fit: window %.0fx%.0f, image %.0fx%.0f, scale %.4fx%.4f\n",
                NSWidth(root.bounds), NSHeight(root.bounds),
                NSWidth(presentation), NSHeight(presentation), scaleX, scaleY);
    }

    if (!NSEqualSizes(viewport.size, lastMetalViewportSize)) {
        lastMetalViewportSize = viewport.size;
        fprintf(stderr,
                "MCSM Metal viewport: root %.0fx%.0f, viewport %.0fx%.0f at %.0f,%.0f, drawable %.0fx%.0f\n",
                NSWidth(root.bounds), NSHeight(root.bounds),
                NSWidth(viewport), NSHeight(viewport), NSMinX(viewport), NSMinY(viewport),
                metal.drawableSize.width, metal.drawableSize.height);
    }
}

static BOOL geometryHasSettled(NSWindow *window)
{
    NSRect frame = window.frame;
    NSRect contentBounds = window.contentView.bounds;
    BOOL fullscreen = (window.styleMask & NSWindowStyleMaskFullScreen) != 0;
    if (window != lastSettlingWindow || !NSEqualRects(frame, lastSettlingFrame) ||
        !NSEqualRects(contentBounds, lastSettlingContentBounds) ||
        fullscreen != lastSettlingFullscreen) {
        lastSettlingWindow = window;
        lastSettlingFrame = frame;
        lastSettlingContentBounds = contentBounds;
        lastSettlingFullscreen = fullscreen;
        stableGeometryTicks = 0;
        return NO;
    }
    if (stableGeometryTicks < 3) {
        stableGeometryTicks++;
        return NO;
    }
    return YES;
}

static NSView *findFrameView(NSView *view)
{
    for (NSView *child in view.subviews) {
        NSView *found = findFrameView(child);
        if (found) return found;
        NSSize size = child.bounds.size;
        if (fabs(size.width - gameWidth) < 0.5 && fabs(size.height - gameHeight) < 0.5) return child;
    }
    return nil;
}

static NSRect screenRect(NSWindow *window, NSView *view, NSRect rect)
{
    return [window convertRectToScreen:[view convertRect:rect toView:nil]];
}

static void syncMouse(NSWindow *window, NSView *root, NSRect source, NSRect destination)
{
    if (!window.keyWindow) return;
    MouseGeometry geometry = {
        .imageRect = NSRectToCGRect(screenRect(window, root, source)),
        .viewport = NSRectToCGRect(screenRect(window, root, destination)),
        .active = NSApp.active && window.visible,
        .screenTop = NSMaxY(NSScreen.screens.firstObject.frame),
    };
    saveMouseGeometry(geometry);
}

static void setLetterboxBars(ScaleOverlay *state, NSRect bounds, NSRect presentation)
{
    NSRect frames[] = {
        NSMakeRect(NSMinX(bounds), NSMinY(bounds),
                   MAX(0, NSMinX(presentation) - NSMinX(bounds)), NSHeight(bounds)),
        NSMakeRect(NSMaxX(presentation), NSMinY(bounds),
                   MAX(0, NSMaxX(bounds) - NSMaxX(presentation)), NSHeight(bounds)),
        NSMakeRect(NSMinX(presentation), NSMinY(bounds),
                   NSWidth(presentation), MAX(0, NSMinY(presentation) - NSMinY(bounds))),
        NSMakeRect(NSMinX(presentation), NSMaxY(presentation),
                   NSWidth(presentation), MAX(0, NSMaxY(bounds) - NSMaxY(presentation))),
    };
    CALayer *bars[] = {state.leftBar, state.rightBar, state.bottomBar, state.topBar};
    for (NSUInteger i = 0; i < 4; i++) {
        bars[i].frame = NSRectToCGRect(frames[i]);
        bars[i].hidden = NSWidth(frames[i]) < 0.5 || NSHeight(frames[i]) < 0.5;
    }
}

static void updateScaledLayer(NSView *root, SEL selector)
{
    ((void (*)(id, SEL))originalUpdateLayer)(root, selector);
    NSWindow *window = root.window;
    if (window.contentView != root || !isGameWindow(window)) return;

    ScaleOverlay *state = objc_getAssociatedObject(root, &overlayAssociation);
    if (!state) {
        state = [ScaleOverlay new];
        state.background = [CALayer layer];
        state.background.zPosition = 10000;
        state.background.backgroundColor = NSColor.clearColor.CGColor;
        state.background.masksToBounds = YES;
        state.image = [CALayer layer];
        state.image.contentsGravity = kCAGravityResize;
        state.image.minificationFilter = kCAFilterLinear;
        state.image.magnificationFilter = kCAFilterLinear;
        [state.background addSublayer:state.image];
        state.leftBar = [CALayer layer];
        state.rightBar = [CALayer layer];
        state.topBar = [CALayer layer];
        state.bottomBar = [CALayer layer];
        for (CALayer *bar in @[state.leftBar, state.rightBar, state.topBar, state.bottomBar]) {
            bar.backgroundColor = NSColor.blackColor.CGColor;
            [state.background addSublayer:bar];
        }
        [root.layer addSublayer:state.background];
        objc_setAssociatedObject(root, &overlayAssociation, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    NSView *metalView = findMetalView(root);
    if (metalView) {
        /* Wine's root backing image can be white while the live Metal view is
           resized. Draw the unused margins above that backing in both modes;
           leave the Metal drawable itself alone so resizing cannot restart
           its swapchain. */
        BOOL fullscreenLike = isFullscreenLikeWindow(window);
        NSRect bounds = root.bounds;
        NSRect viewport = viewportForMode(bounds, mode);
        NSRect presentation = viewport;
        state.background.hidden = NO;
        state.image.hidden = YES;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        state.background.frame = NSRectToCGRect(bounds);
        state.background.backgroundColor = NSColor.clearColor.CGColor;
        setLetterboxBars(state, bounds, presentation);
        root.layer.opaque = YES;
        root.layer.backgroundColor = NSColor.blackColor.CGColor;
        root.layer.contents = nil;
        [CATransaction commit];
        if (window.keyWindow) {
            NSRect source = fullscreenLike && mode == ScaleFit
                ? aspectFillSourceRect(bounds, viewport) : bounds;
            syncMouse(window, root, source, presentation);
        }
        return;
    }

    id contents = root.layer.contents;
    NSView *gameFrame = findFrameView(root);
    NSRect windowRect = root.bounds;
    if (!contents || CFGetTypeID((__bridge CFTypeRef)contents) != CGImageGetTypeID() ||
        !gameFrame || NSWidth(windowRect) < gameWidth || NSHeight(windowRect) < gameHeight) {
        state.background.hidden = YES;
        if (window.keyWindow) saveMouseGeometry((MouseGeometry){0});
        return;
    }

    NSRect source = [root convertRect:gameFrame.bounds fromView:gameFrame];
    if (!NSContainsRect(NSInsetRect(windowRect, -0.5, -0.5), source)) {
        state.background.hidden = YES;
        if (window.keyWindow) saveMouseGeometry((MouseGeometry){0});
        return;
    }
    NSRect destination = viewportForMode(windowRect, mode);
    BOOL sourceFillsWindow = fabs(NSMinX(source) - NSMinX(windowRect)) < 0.5 &&
                             fabs(NSMinY(source) - NSMinY(windowRect)) < 0.5 &&
                             fabs(NSWidth(source) - NSWidth(windowRect)) < 0.5 &&
                             fabs(NSHeight(source) - NSHeight(windowRect)) < 0.5;
    BOOL destinationFillsWindow = fabs(NSMinX(destination) - NSMinX(windowRect)) < 0.5 &&
                                  fabs(NSMinY(destination) - NSMinY(windowRect)) < 0.5 &&
                                  fabs(NSWidth(destination) - NSWidth(windowRect)) < 0.5 &&
                                  fabs(NSHeight(destination) - NSHeight(windowRect)) < 0.5;
    if (sourceFillsWindow && destinationFillsWindow) {
        state.background.hidden = YES;
        if (window.keyWindow) saveMouseGeometry((MouseGeometry){0});
        BOOL changed = !NSEqualSizes(windowRect.size, state.lastWindowSize) ||
                       !NSEqualRects(destination, state.lastViewport) || state.lastMode != mode;
        if (changed) {
            fprintf(stderr, "MCSM display: native %.0fx%.0f frame; bypassing image copy\n",
                    NSWidth(source), NSHeight(source));
            state.lastWindowSize = windowRect.size;
            state.lastViewport = destination;
            state.lastMode = mode;
        }
        return;
    }

    CGImageRef frame = (__bridge CGImageRef)contents;
    const CGFloat sx = (CGFloat)CGImageGetWidth(frame) / NSWidth(windowRect);
    const CGFloat sy = (CGFloat)CGImageGetHeight(frame) / NSHeight(windowRect);
    CGRect crop = CGRectIntegral(CGRectMake((NSMinX(source) - NSMinX(windowRect)) * sx,
                                            (NSMinY(source) - NSMinY(windowRect)) * sy,
                                            NSWidth(source) * sx, NSHeight(source) * sy));
    CGImageRef image = CGImageCreateWithImageInRect(frame, crop);
    if (!image) {
        state.background.hidden = YES;
        if (window.keyWindow) saveMouseGeometry((MouseGeometry){0});
        return;
    }

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    state.background.hidden = NO;
    state.background.frame = NSRectToCGRect(windowRect);
    NSRect relative = NSOffsetRect(destination, -NSMinX(windowRect), -NSMinY(windowRect));
    state.image.frame = NSRectToCGRect(relative);
    state.image.contents = (__bridge id)image;
    [CATransaction commit];
    syncMouse(window, root, source, destination);

    BOOL changed = !NSEqualSizes(windowRect.size, state.lastWindowSize) ||
                   !NSEqualRects(destination, state.lastViewport) || state.lastMode != mode;
    if (changed) {
        fprintf(stderr, "MCSM display: %s %.0fx%.0f -> %.0fx%.0f (window %.0fx%.0f, fullscreen=%d)\n",
                mode == ScaleStretch ? "Stretch" : "Zoom to fit",
                NSWidth(source), NSHeight(source), NSWidth(destination), NSHeight(destination),
                NSWidth(windowRect), NSHeight(windowRect),
                (window.styleMask & NSWindowStyleMaskFullScreen) != 0);
        state.lastWindowSize = windowRect.size;
        state.lastViewport = destination;
        state.lastMode = mode;
    }
    CGImageRelease(image);
}

@interface ScaleMenu : NSObject
@property (nonatomic, strong) NSMenuItem *fit;
@property (nonatomic, strong) NSMenuItem *stretch;
@property (nonatomic, strong) NSMenuItem *display;
- (void)selectMode:(NSMenuItem *)sender;
- (void)sync;
@end

@implementation ScaleMenu
- (void)sync
{
    self.fit.state = mode == ScaleFit ? NSControlStateValueOn : NSControlStateValueOff;
    self.stretch.state = mode == ScaleStretch ? NSControlStateValueOn : NSControlStateValueOff;
}

- (void)selectMode:(NSMenuItem *)sender
{
    mode = sender == self.fit ? ScaleFit : ScaleStretch;
    [self sync];
    const char *setting = getenv("MCSM_DISPLAY_PREFS");
    if (setting) {
        NSString *value = mode == ScaleFit ? @"fit" : @"stretch";
        [value writeToFile:@(setting) atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    }
    for (NSWindow *window in NSApp.windows) {
        if (isGameWindow(window)) window.contentView.needsDisplay = YES;
    }
}
@end

static void refreshMenu(ScaleMenu *controller)
{
    if (!NSApp.mainMenu) return;
    if ([NSApp.mainMenu indexOfItem:controller.display] < 0) {
        [NSApp.mainMenu addItem:controller.display];
    }
}

__attribute__((constructor)) static void enableDisplayScaler(void)
{
    if (!getenv("MCSM_DISPLAY_SCALER")) return;
    readGameDimensions();
    dispatch_async(dispatch_get_main_queue(), ^{
        static ScaleMenu *controller;
        static dispatch_source_t timer;
        timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC, 30 * NSEC_PER_MSEC);
        dispatch_source_set_event_handler(timer, ^{
            Class wineView = NSClassFromString(@"WineContentView");
            if (!NSApp || !wineView) return;
            if (!controller) {
                const char *setting = getenv("MCSM_DISPLAY_PREFS");
                NSString *preference = setting
                    ? [NSString stringWithContentsOfFile:@(setting) encoding:NSUTF8StringEncoding error:NULL]
                    : nil;
                mode = [preference isEqualToString:@"stretch"] ? ScaleStretch : ScaleFit;
                Method update = class_getInstanceMethod(wineView, @selector(updateLayer));
                if (!update) return;
                originalUpdateLayer = method_setImplementation(update, (IMP)updateScaledLayer);
                Method mouse = class_getClassMethod(NSEvent.class, @selector(mouseLocation));
                originalMouseLocation = method_setImplementation(mouse, (IMP)wineMouseLocation);
                controller = [ScaleMenu new];
                controller.display = [[NSMenuItem alloc] initWithTitle:@"Display" action:NULL keyEquivalent:@""];
                NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Display"];
                NSString *ratio = @"";
                CGFloat aspect = gameWidth / gameHeight;
                if (fabs(aspect - 4.0 / 3.0) < 0.01) ratio = @" (4:3)";
                else if (fabs(aspect - 16.0 / 9.0) < 0.01) ratio = @" (16:9)";
                controller.fit = [[NSMenuItem alloc]
                    initWithTitle:[@"Zoom to Fit" stringByAppendingString:ratio]
                    action:@selector(selectMode:) keyEquivalent:@"1"];
                controller.fit.target = controller;
                controller.fit.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagShift;
                [menu addItem:controller.fit];
                controller.stretch = [[NSMenuItem alloc] initWithTitle:@"Stretch to Fill"
                    action:@selector(selectMode:) keyEquivalent:@"2"];
                controller.stretch.target = controller;
                controller.stretch.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagShift;
                [menu addItem:controller.stretch];
                controller.display.submenu = menu;
                [controller sync];
            }

            NSWindow *key = NSApp.keyWindow;
            if (!NSApp.active || !isGameWindow(key)) saveMouseGeometry((MouseGeometry){0});
            for (NSWindow *window in NSApp.windows) {
                if (!isGameWindow(window)) continue;
                refreshMenu(controller);
                if (!geometryHasSettled(window)) continue;
                fitMetalView(window);
                NSRect windowFrame = window.frame;
                NSRect contentBounds = window.contentView.bounds;
                BOOL isFullscreen = (window.styleMask & NSWindowStyleMaskFullScreen) != 0;
                if (window != lastTrackedWindow ||
                    !NSEqualRects(windowFrame, lastTrackedWindowFrame) ||
                    !NSEqualRects(contentBounds, lastTrackedContentBounds)) {
                    lastTrackedWindow = window;
                    lastTrackedWindowFrame = windowFrame;
                    lastTrackedContentBounds = contentBounds;
                    window.contentView.needsDisplay = YES;
                    fprintf(stderr,
                            "MCSM window: frame %.0fx%.0f, content %.0fx%.0f, fullscreen=%d\n",
                            NSWidth(windowFrame), NSHeight(windowFrame),
                            NSWidth(contentBounds), NSHeight(contentBounds),
                            (window.styleMask & NSWindowStyleMaskFullScreen) != 0);
                }
                if (!hasLoggedHierarchy || window != lastHierarchyWindow ||
                    isFullscreen != lastHierarchyFullscreen) {
                    lastHierarchyWindow = window;
                    lastHierarchyFullscreen = isFullscreen;
                    hasLoggedHierarchy = YES;
                    fprintf(stderr, "MCSM hierarchy: title=%s fullscreen=%d\n",
                            window.title.UTF8String, isFullscreen);
                    dumpViewTree(window.contentView, 0);
                }
            }
        });
        dispatch_resume(timer);
    });
}
