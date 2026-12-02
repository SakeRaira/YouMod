#import "Headers.h"
#import <AVKit/AVKit.h>
#import <sys/utsname.h>

// Diagnostics for problems that only show on the device (the share sheet and
// the document picker not taking taps, picture in picture's skip buttons).
// The button in settings arms it until YouTube restarts. From then on the
// touches YouTube receives and picture-in-picture events are logged, and every
// screenshot copies a report to the clipboard: the app's windows, the sheet on
// top and what a tap on it would hit, plus both logs.

static BOOL sYMDiagArmed;
static NSMutableArray<NSString *> *sYMDiagTouches;
static NSMutableArray<NSString *> *sYMDiagEvents;
static NSMutableArray<NSString *> *sYMDiagReports;

static NSString *YMDiagClock(void) {
    static NSDateFormatter *formatter;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        formatter = [NSDateFormatter new];
        formatter.dateFormat = @"HH:mm:ss.SSS";
    });
    return [formatter stringFromDate:NSDate.date];
}

static void YMDiagAppend(NSMutableArray<NSString *> *list, NSString *line, NSUInteger limit) {
    [list addObject:[NSString stringWithFormat:@"%@ %@", YMDiagClock(), line]];
    while (list.count > limit) [list removeObjectAtIndex:0];
}

BOOL YMDiagIsArmed(void) {
    return sYMDiagArmed;
}

void YMDiagLog(NSString *format, ...) {
    if (!sYMDiagArmed || !format) return;
    va_list args;
    va_start(args, format);
    NSString *line = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    if (NSThread.isMainThread) YMDiagAppend(sYMDiagEvents, line, 150);
    else dispatch_async(dispatch_get_main_queue(), ^{ YMDiagAppend(sYMDiagEvents, line, 150); });
}

static NSString *YMDiagTime(CMTime time) {
    if (CMTIME_IS_INVALID(time)) return @"invalid";
    if (CMTIME_IS_POSITIVE_INFINITY(time)) return @"+inf";
    if (CMTIME_IS_NEGATIVE_INFINITY(time)) return @"-inf";
    if (CMTIME_IS_INDEFINITE(time)) return @"indefinite";
    return [NSString stringWithFormat:@"%.2f", CMTimeGetSeconds(time)];
}

NSString *YMDiagTimeRange(CMTimeRange range) {
    return [NSString stringWithFormat:@"[%@ +%@]", YMDiagTime(range.start), YMDiagTime(range.duration)];
}

static NSString *YMDiagRect(CGRect rect) {
    return [NSString stringWithFormat:@"%.0f,%.0f %.0fx%.0f", rect.origin.x, rect.origin.y, rect.size.width, rect.size.height];
}

// A view and a few of its ancestors: "Class < Super < Super".
static NSString *YMDiagChain(UIView *view) {
    if (!view) return @"nil";
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (UIView *current = view; current && names.count < 5; current = current.superview) {
        [names addObject:NSStringFromClass(current.class)];
    }
    return [names componentsJoinedByString:@" < "];
}

#pragma mark - Touches

static void YMDiagNoteTouches(UIEvent *event) {
    for (UITouch *touch in event.allTouches) {
        UITouchPhase phase = touch.phase;
        if (phase != UITouchPhaseBegan && phase != UITouchPhaseEnded && phase != UITouchPhaseCancelled) continue;
        UIWindow *window = touch.window;
        CGPoint point = [touch locationInView:nil];
        NSString *name = phase == UITouchPhaseBegan ? @"began" : phase == UITouchPhaseEnded ? @"ended" : @"cancelled";
        // The gestures given this touch (state: 0 possible, 3 recognized, 5 failed),
        // since one of the app's that takes it can cancel it for a sheet from iOS.
        NSMutableArray<NSString *> *gestures = [NSMutableArray array];
        for (UIGestureRecognizer *gesture in touch.gestureRecognizers) {
            if (gestures.count >= 8) break;
            [gestures addObject:[NSString stringWithFormat:@"%@(%ld)@%@", NSStringFromClass(gesture.class), (long)gesture.state,
                gesture.view ? NSStringFromClass(gesture.view.class) : @"nil"]];
        }
        YMDiagAppend(sYMDiagTouches, [NSString stringWithFormat:@"%@ at %.0f,%.0f window=%@(level %.0f) view=%@ gestures=[%@]",
            name, point.x, point.y, window ? NSStringFromClass(window.class) : @"nil", window.windowLevel, YMDiagChain(touch.view),
            [gestures componentsJoinedByString:@", "]], 40);
    }
}

%hook UIApplication
- (void)sendEvent:(UIEvent *)event {
    if (sYMDiagArmed && event.type == UIEventTypeTouches) YMDiagNoteTouches(event);
    %orig;
}
%end

#pragma mark - Picture in picture

@interface MLPIPControllerImpl : NSObject
@end

// A plain ivar (a time, a number or a flag) as text, read by its type.
static NSString *YMDiagIvar(id object, const char *name) {
    Ivar ivar = object ? class_getInstanceVariable(object_getClass(object), name) : NULL;
    if (!ivar) return @"-";
    const char *type = ivar_getTypeEncoding(ivar) ?: "";
    const uint8_t *address = (const uint8_t *)(__bridge void *)object + ivar_getOffset(ivar);
    if (type[0] == '{' && (strstr(type, "CMTime=") || strstr(type, "=qiIq}"))) return YMDiagTime(*(const CMTime *)address);
    if (type[0] == 'd') return [NSString stringWithFormat:@"%.2f", *(const double *)address];
    if (type[0] == 'B' || type[0] == 'c') return [NSString stringWithFormat:@"%d", *(const char *)address];
    return [NSString stringWithFormat:@"(%s)", type];
}

%hook MLPIPControllerImpl
- (CMTimeRange)pictureInPictureControllerTimeRangeForPlayback:(AVPictureInPictureController *)controller {
    CMTimeRange range = %orig;
    if (!sYMDiagArmed) return range;
    // (Asked for often: every 5 seconds at most.)
    static CFTimeInterval last;
    CFTimeInterval now = CACurrentMediaTime();
    if (now - last < 5) return range;
    last = now;
    CMTimebaseRef timebase = controller.contentSource.sampleBufferDisplayLayer.controlTimebase;
    NSString *clock = timebase ? YMDiagTime(CMTimebaseGetTime(timebase)) : @"?";
    YMDiagLog(@"PiP AVKit asks range -> %@ layerTime=%@ offset=%@ linearTime=%@ paused=%@ linear=%d active=%d",
        YMDiagTimeRange(range), clock, YMDiagIvar(self, "_sampleTimeOffset"), YMDiagIvar(self, "_requiredLinearPlaybackTime"),
        YMDiagIvar(self, "_playbackPaused"), controller.requiresLinearPlayback, controller.isPictureInPictureActive);
    return range;
}
- (void)setPlaybackTimeRange:(CMTimeRange)range {
    YMDiagLog(@"PiP setPlaybackTimeRange %@", YMDiagTimeRange(range));
    %orig;
}
- (void)pictureInPictureController:(AVPictureInPictureController *)controller skipByInterval:(CMTime)interval completionHandler:(id)handler {
    YMDiagLog(@"PiP skip by %@", YMDiagTime(interval));
    %orig;
}
%end

#pragma mark - The report

static NSString *YMDiagSetting(NSString *key) {
    id value = [[NSUserDefaults standardUserDefaults] objectForKey:key];
    return value ? [value description] : @"-";
}

static void YMDiagWalk(UIView *view, NSUInteger depth, NSUInteger maxDepth, NSMutableArray<NSString *> *lines) {
    if (lines.count >= 220) return;
    NSMutableString *line = [NSMutableString stringWithString:[@"" stringByPaddingToLength:depth * 2 withString:@" " startingAtIndex:0]];
    [line appendFormat:@"%@ [%@]", NSStringFromClass(view.class), YMDiagRect([view convertRect:view.bounds toView:nil])];
    if (view.hidden) [line appendString:@" hidden"];
    if (view.alpha < 0.99) [line appendFormat:@" alpha=%.2f", view.alpha];
    if (!view.userInteractionEnabled) [line appendString:@" noTouch"];
    if (![view.layer isMemberOfClass:CALayer.class]) [line appendFormat:@" layer=%@", NSStringFromClass(view.layer.class)];
    if (view.gestureRecognizers.count) {
        NSMutableArray<NSString *> *gestures = [NSMutableArray array];
        for (UIGestureRecognizer *gesture in view.gestureRecognizers) {
            [gestures addObject:[NSString stringWithFormat:@"%@%@", NSStringFromClass(gesture.class), gesture.enabled ? @"" : @"(off)"]];
        }
        [line appendFormat:@" gestures=%@", [gestures componentsJoinedByString:@","]];
    }
    [lines addObject:line];
    if (depth >= maxDepth) {
        if (view.subviews.count) [lines addObject:[NSString stringWithFormat:@"%@  (%lu more)", [@"" stringByPaddingToLength:depth * 2 withString:@" " startingAtIndex:0], (unsigned long)view.subviews.count]];
        return;
    }
    for (UIView *sub in view.subviews) YMDiagWalk(sub, depth + 1, maxDepth, lines);
}

static NSString *YMDiagReport(void) {
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    struct utsname system;
    uname(&system);
    NSBundle *main = NSBundle.mainBundle;
    NSString *realID = (__bridge NSString *)CFBundleGetIdentifier(CFBundleGetMainBundle());
    // (Through KVC the getter is called by Foundation: what iOS is told.)
    NSString *systemID = [main valueForKey:@"bundleIdentifier"];
    id design = (__bridge id)CFBundleGetValueForInfoDictionaryKey(CFBundleGetMainBundle(), CFSTR("UIDesignRequiresCompatibility"));
    [lines addObject:[NSString stringWithFormat:@"iOS %@ %s · YouTube %@ · id real=%@ app=%@ system=%@ · designCompat(plist)=%@",
        UIDevice.currentDevice.systemVersion, system.machine, main.infoDictionary[@"CFBundleShortVersionString"],
        realID, main.bundleIdentifier, systemID, design ?: @"-"]];
    [lines addObject:[NSString stringWithFormat:@"settings: liquidGlass=%@ deviceUI=%@ oled=%@ wallpaper=%@ heavyEffects=%@ telemetry=%@ prefetch=%@",
        YMDiagSetting(LiquidGlass), YMDiagSetting(DeviceUIIndex), YMDiagSetting(OLEDTheme), YMDiagSetting(Wallpaper),
        YMDiagSetting(DisableHeavyEffects), YMDiagSetting(DisableTelemetry), YMDiagSetting(DisablePrefetch)]];

    UIViewController *top = nil;
    UIWindow *topWindow = nil;
    [lines addObject:@"windows:"];
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        [lines addObject:[NSString stringWithFormat:@" scene %@ role=%@ state=%ld", NSStringFromClass(scene.class), scene.session.role, (long)scene.activationState]];
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            UIViewController *controller = window.rootViewController;
            NSMutableArray<NSString *> *chain = [NSMutableArray array];
            while (controller) {
                [chain addObject:[NSString stringWithFormat:@"%@(style %ld)", NSStringFromClass(controller.class), (long)controller.modalPresentationStyle]];
                if (!controller.presentedViewController) break;
                controller = controller.presentedViewController;
            }
            [lines addObject:[NSString stringWithFormat:@"  %@ level=%.0f %@%@%@ alpha=%.2f [%@] %@", NSStringFromClass(window.class), window.windowLevel,
                window.hidden ? @"hidden" : @"shown", window.isKeyWindow ? @" key" : @"", window.userInteractionEnabled ? @"" : @" noTouch",
                window.alpha, YMDiagRect(window.frame), [chain componentsJoinedByString:@" > "]]];
            if (!window.hidden && controller && controller != window.rootViewController && (!topWindow || window.windowLevel >= topWindow.windowLevel)) {
                top = controller;
                topWindow = window;
            }
        }
    }

    if (top) {
        UIView *container = top.presentationController.containerView ?: top.viewIfLoaded;
        [lines addObject:[NSString stringWithFormat:@"top: %@ presentation=%@", NSStringFromClass(top.class), NSStringFromClass(top.presentationController.class)]];
        // What a tap would hit, down the middle of the sheet.
        CGRect frame = [top.viewIfLoaded convertRect:top.viewIfLoaded.bounds toView:nil];
        for (NSNumber *fraction in @[@0.15, @0.4, @0.65, @0.9]) {
            CGPoint point = CGPointMake(CGRectGetMidX(frame), CGRectGetMinY(frame) + frame.size.height * fraction.doubleValue);
            UIView *hit = [topWindow hitTest:[topWindow convertPoint:point fromWindow:nil] withEvent:nil];
            [lines addObject:[NSString stringWithFormat:@"  hit %.0f,%.0f -> %@", point.x, point.y, YMDiagChain(hit)]];
        }
        [lines addObject:@"sheet views:"];
        if (container) YMDiagWalk(container, 1, 12, lines);
    } else {
        [lines addObject:@"top: (nothing presented)"];
    }

    [lines addObject:@"touches:"];
    [lines addObjectsFromArray:sYMDiagTouches.count ? sYMDiagTouches : @[@" (none)"]];
    [lines addObject:@"events:"];
    [lines addObjectsFromArray:sYMDiagEvents.count ? sYMDiagEvents : @[@" (none)"]];
    return [lines componentsJoinedByString:@"\n"];
}

static void YMDiagCapture(void) {
    static NSUInteger captured;
    captured++;
    [sYMDiagReports addObject:[NSString stringWithFormat:@"=== #%lu ===\n%@", (unsigned long)captured, YMDiagReport()]];
    while (sYMDiagReports.count > 3) [sYMDiagReports removeObjectAtIndex:0];
    UIPasteboard.generalPasteboard.string = [sYMDiagReports componentsJoinedByString:@"\n\n"];
    YouModShowPill([NSString stringWithFormat:LOC(@"DIAGNOSTICS_COPIED"), (unsigned long)sYMDiagReports.count], YES);
}

void YMDiagnosticsArm(void) {
    if (!sYMDiagArmed) {
        sYMDiagArmed = YES;
        sYMDiagTouches = [NSMutableArray array];
        sYMDiagEvents = [NSMutableArray array];
        sYMDiagReports = [NSMutableArray array];
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationUserDidTakeScreenshotNotification object:nil queue:nil usingBlock:^(__unused NSNotification *note) {
            if (NSThread.isMainThread) YMDiagCapture();
            else dispatch_async(dispatch_get_main_queue(), ^{ YMDiagCapture(); });
        }];
    }
    YouModShowPill(LOC(@"DIAGNOSTICS_ARMED"), YES);
}
