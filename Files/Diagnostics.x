#import "Headers.h"
#import <AVKit/AVKit.h>
#import <dlfcn.h>
#import <objc/message.h>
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

#pragma mark - Looking inside iOS's own objects

// A method without arguments that only reads: its value as text (an object
// as its class). Called only for getters named here, or BOOL ones whose name
// says it's a question ("is…", "can…"). nil when there's no such method.
static NSString *YMDiagCall(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    if (!object || ![object respondsToSelector:selector]) return nil;
    Method method = class_getInstanceMethod(object_getClass(object), selector);
    if (!method || method_getNumberOfArguments(method) != 2) return nil;
    char type[16] = {0};
    method_getReturnType(method, type, sizeof(type));
    switch (type[0]) {
        case 'B': case 'c': case 'C': return [NSString stringWithFormat:@"%d", (int)((BOOL (*)(id, SEL))objc_msgSend)(object, selector)];
        case 'i': return [NSString stringWithFormat:@"%d", ((int (*)(id, SEL))objc_msgSend)(object, selector)];
        case 'I': return [NSString stringWithFormat:@"%u", ((unsigned int (*)(id, SEL))objc_msgSend)(object, selector)];
        case 'q': case 'l': return [NSString stringWithFormat:@"%lld", ((long long (*)(id, SEL))objc_msgSend)(object, selector)];
        case 'Q': case 'L': return [NSString stringWithFormat:@"%llu", ((unsigned long long (*)(id, SEL))objc_msgSend)(object, selector)];
        case 'd': return [NSString stringWithFormat:@"%.2f", ((double (*)(id, SEL))objc_msgSend)(object, selector)];
        case 'f': return [NSString stringWithFormat:@"%.2f", ((float (*)(id, SEL))objc_msgSend)(object, selector)];
        case '@': {
            id value = ((id (*)(id, SEL))objc_msgSend)(object, selector);
            return value ? NSStringFromClass([value class]) : @"nil";
        }
    }
    return nil;
}

static BOOL YMDiagIsQuestion(NSString *name) {
    NSString *bare = [name hasPrefix:@"_"] ? [name substringFromIndex:1] : name;
    for (NSString *prefix in @[@"is", @"has", @"can", @"should", @"allows", @"requires", @"supports", @"wants", @"needs"]) {
        if (bare.length > prefix.length && [bare hasPrefix:prefix] && isupper([bare characterAtIndex:prefix.length])) return YES;
    }
    return NO;
}

// The methods of `object`'s classes (up to `stop`) whose names hold one of
// `words`, one line per class; the questions among them with their answers.
static void YMDiagMethods(id object, Class stop, NSArray<NSString *> *words, NSMutableArray<NSString *> *lines) {
    for (Class cls = object_getClass(object); cls && cls != stop && cls != NSObject.class; cls = class_getSuperclass(cls)) {
        unsigned int count = 0;
        Method *methods = class_copyMethodList(cls, &count);
        NSMutableArray<NSString *> *found = [NSMutableArray array];
        for (unsigned int i = 0; i < count; i++) {
            NSString *name = NSStringFromSelector(method_getName(methods[i]));
            NSString *lower = name.lowercaseString;
            BOOL match = NO;
            for (NSString *word in words) {
                if ([lower containsString:word]) { match = YES; break; }
            }
            if (!match) continue;
            char type[16] = {0};
            method_getReturnType(methods[i], type, sizeof(type));
            NSString *answer = (method_getNumberOfArguments(methods[i]) == 2 && (type[0] == 'B' || type[0] == 'c') && YMDiagIsQuestion(name))
                ? YMDiagCall(object, name) : nil;
            [found addObject:answer ? [NSString stringWithFormat:@"%@=%@", name, answer] : name];
        }
        free(methods);
        if (found.count) [lines addObject:[NSString stringWithFormat:@"  %@: %@", NSStringFromClass(cls), [found componentsJoinedByString:@", "]]];
    }
}

// Object ivars and the classes in them.
static NSString *YMDiagObjectIvars(id object) {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (Class cls = object_getClass(object); cls && cls != NSObject.class; cls = class_getSuperclass(cls)) {
        unsigned int count = 0;
        Ivar *ivars = class_copyIvarList(cls, &count);
        for (unsigned int i = 0; i < count; i++) {
            const char *type = ivar_getTypeEncoding(ivars[i]);
            if (!type || type[0] != '@') continue;
            id value = object_getIvar(object, ivars[i]);
            [parts addObject:[NSString stringWithFormat:@"%s=%@", ivar_getName(ivars[i]), value ? NSStringFromClass([value class]) : @"nil"]];
        }
        free(ivars);
    }
    return [parts componentsJoinedByString:@", "];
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
        // (Which of the app's layer trees iOS found under the finger.)
        YMDiagAppend(sYMDiagTouches, [NSString stringWithFormat:@"%@ at %.0f,%.0f ctx=%@ window=%@(level %.0f ctx %@) view=%@ gestures=[%@]",
            name, point.x, point.y, YMDiagCall(touch, @"_windowServerHitTestContextId") ?: @"?",
            window ? NSStringFromClass(window.class) : @"nil", window.windowLevel, YMDiagCall(window, @"_contextId") ?: @"?",
            YMDiagChain(touch.view), [gestures componentsJoinedByString:@", "]], 40);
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
    if (type[0] == 'f') return [NSString stringWithFormat:@"%.2f", *(const float *)address];
    if (type[0] == 'B' || type[0] == 'c') return [NSString stringWithFormat:@"%d", *(const char *)address];
    if (type[0] == 'q' || type[0] == 'l') return [NSString stringWithFormat:@"%lld", *(const long long *)address];
    if (type[0] == 'Q' || type[0] == 'L') return [NSString stringWithFormat:@"%llu", *(const unsigned long long *)address];
    if (type[0] == 'i') return [NSString stringWithFormat:@"%d", *(const int *)address];
    if (type[0] == 'I') return [NSString stringWithFormat:@"%u", *(const unsigned int *)address];
    return [NSString stringWithFormat:@"(%s)", type];
}

// An object's plain ivars (times, numbers, flags) with their values.
static NSString *YMDiagPlainIvars(id object) {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (Class cls = [object class]; cls && cls != NSObject.class; cls = class_getSuperclass(cls)) {
        unsigned int count = 0;
        Ivar *ivars = class_copyIvarList(cls, &count);
        for (unsigned int i = 0; i < count; i++) {
            const char *type = ivar_getTypeEncoding(ivars[i]);
            if (type && type[0] == '@') continue;
            [parts addObject:[NSString stringWithFormat:@"%s=%@", ivar_getName(ivars[i]), YMDiagIvar(object, ivar_getName(ivars[i]))]];
        }
        free(ivars);
    }
    return [parts componentsJoinedByString:@", "];
}

static NSString *sYMDiagPiP;

static NSString *YMDiagTimeRanges(NSArray<NSValue *> *ranges) {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (NSValue *value in ranges) [parts addObject:YMDiagTimeRange(value.CMTimeRangeValue)];
    return parts.count ? [parts componentsJoinedByString:@" "] : @"none";
}

static const char *YMDiagImageOf(Class cls) {
    Dl_info info;
    return cls && dladdr((__bridge const void *)cls, &info) ? info.dli_fname : NULL;
}

// AVKit (or the picture-in-picture frameworks under it) rather than YouTube.
// (Some of AVKit's classes are made at run time, outside any image: those go
// by name. Pass the class an object claims, not object_getClass: an observed
// object's real class is a key-value observing one, made at run time and
// named NSKVONotifying_….)
static BOOL YMDiagIsSystemPiPClass(Class cls) {
    const char *image = YMDiagImageOf(cls);
    if (image && (strstr(image, "/AVKit.framework/") || strstr(image, "Pegasus") || strstr(image, "PictureInPicture"))) return YES;
    NSString *name = NSStringFromClass(cls);
    if (![name hasPrefix:@"AV"]) return NO;
    for (NSString *word in @[@"PictureInPicture", @"PlayerController", @"PlaybackState", @"PlatformAdapter"]) {
        if ([name containsString:word]) return YES;
    }
    return NO;
}

// What picture in picture runs on: YouTube's own frames (sample buffers, where
// YouTube tells AVKit the range) or an AVPlayer (where AVKit reads the stream
// itself), the player item, and AVKit's objects behind the controller with
// what they say about skipping and live streams.
static void YMDiagCapturePiP(id impl, AVPictureInPictureController *controller) {
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    AVPictureInPictureControllerContentSource *source = controller.contentSource;
    AVPlayerLayer *playerLayer = source.playerLayer;
    [lines addObject:[NSString stringWithFormat:@" YouTube AVPlayerView=%@ HAMPlayerView=%@ · source playerLayer=%@ sampleBuffer=%@ · linear=%d active=%d",
        YMDiagCall(impl, @"AVPlayerView") ?: @"-", YMDiagCall(impl, @"HAMPlayerView") ?: @"-",
        playerLayer ? NSStringFromClass(playerLayer.class) : @"nil", source.sampleBufferDisplayLayer ? @"yes" : @"nil",
        controller.requiresLinearPlayback, controller.isPictureInPictureActive]];
    // YouTube's controller: its plain values (times, flags, the ad badge) and
    // what it holds.
    [lines addObject:[NSString stringWithFormat:@" YouTube state { %@ } objects { %@ }", YMDiagPlainIvars(impl), YMDiagObjectIvars(impl)]];
    AVPlayer *player = playerLayer.player;
    AVPlayerItem *item = player.currentItem;
    if (item) {
        [lines addObject:[NSString stringWithFormat:@" player %@ rate=%.2f control=%ld · item status=%ld duration=%@ now=%@ seekable=%@ loaded=%@ reverse=%d fastRev=%d fastFwd=%d stepBack=%d stepFwd=%d offsetFromLive=%@ recommendedOffset=%@ keepOffset=%d",
            NSStringFromClass(player.class), player.rate, (long)player.timeControlStatus, (long)item.status, YMDiagTime(item.duration),
            YMDiagTime(item.currentTime), YMDiagTimeRanges(item.seekableTimeRanges), YMDiagTimeRanges(item.loadedTimeRanges),
            item.canPlayReverse, item.canPlayFastReverse, item.canPlayFastForward, item.canStepBackward, item.canStepForward,
            YMDiagTime(item.configuredTimeOffsetFromLive), YMDiagTime(item.recommendedTimeOffsetFromLive), item.automaticallyPreservesTimeOffsetFromLive]];
    }

    // AVKit's objects: the controller, then what it holds, two levels down,
    // with what they make of the stream's times (in seconds) where they say.
    NSArray<NSString *> *words = @[@"skip", @"live", @"seek", @"linear", @"timerange", @"playbackstate", @"contenttype", @"scrub", @"interval", @"edge", @"latency", @"dvr",
                                   @"preroll", @"badg", @"extended"];
    NSArray<NSString *> *timeGetters = @[@"minTime", @"maxTime", @"currentTime", @"currentTimeWithinEndTimes", @"contentDuration", @"contentDurationWithinEndTimes", @"timeControlStatus"];
    NSMutableArray *queue = [NSMutableArray arrayWithObject:controller];
    NSMutableArray<NSNumber *> *depths = [NSMutableArray arrayWithObject:@0];
    NSMutableSet *seen = [NSMutableSet set];
    for (NSUInteger index = 0; index < queue.count && index < 16 && lines.count < 160; index++) {
        id object = queue[index];
        NSUInteger depth = depths[index].unsignedIntegerValue;
        if ([seen containsObject:object_getClass(object)]) continue;
        [seen addObject:object_getClass(object)];
        [lines addObject:[NSString stringWithFormat:@" %@ { %@ }", NSStringFromClass([object class]), YMDiagObjectIvars(object)]];
        NSMutableArray<NSString *> *times = [NSMutableArray array];
        for (NSString *name in timeGetters) {
            NSString *value = YMDiagCall(object, name);
            if (value) [times addObject:[NSString stringWithFormat:@"%@=%@", name, value]];
        }
        if (times.count) [lines addObject:[NSString stringWithFormat:@"  times: %@", [times componentsJoinedByString:@", "]]];
        // What the system's picture-in-picture window is told: what kind of
        // content, its times, and whether it may skip.
        SEL playbackState = NSSelectorFromString(@"playbackState");
        if ([NSStringFromClass([object class]) hasPrefix:@"PG"] && [object respondsToSelector:playbackState]) {
            id state = ((id (*)(id, SEL))objc_msgSend)(object, playbackState);
            NSString *text = [[state description] stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
            if (text.length > 1500) text = [text substringToIndex:1500];
            [lines addObject:[NSString stringWithFormat:@"  playbackState %@ { %@ } { %@ } %@", state ? NSStringFromClass([state class]) : @"nil",
                YMDiagPlainIvars(state), YMDiagObjectIvars(state), text]];
        }
        YMDiagMethods(object, nil, words, lines);
        if (depth >= 2) continue;
        for (Class cls = object_getClass(object); cls && cls != NSObject.class; cls = class_getSuperclass(cls)) {
            unsigned int count = 0;
            Ivar *ivars = class_copyIvarList(cls, &count);
            for (unsigned int i = 0; i < count; i++) {
                const char *type = ivar_getTypeEncoding(ivars[i]);
                if (!type || type[0] != '@') continue;
                id value = object_getIvar(object, ivars[i]);
                if (!value || !YMDiagIsSystemPiPClass([value class]) || [queue indexOfObjectIdenticalTo:value] != NSNotFound) continue;
                [queue addObject:value];
                [depths addObject:@(depth + 1)];
            }
            free(ivars);
        }
    }

    // AVKit's picture-in-picture classes on this iOS.
    const char *image = YMDiagImageOf(AVPictureInPictureController.class);
    unsigned int count = 0;
    const char **names = image ? objc_copyClassNamesForImage(image, &count) : NULL;
    NSMutableArray<NSString *> *classes = [NSMutableArray array];
    for (unsigned int i = 0; i < count && classes.count < 80; i++) {
        NSString *name = @(names[i]);
        if ([name containsString:@"PictureInPicture"] || [name containsString:@"PlaybackState"] || [name containsString:@"PlayerController"]) [classes addObject:name];
    }
    free(names);
    [lines addObject:[NSString stringWithFormat:@" AVKit classes: %@", [classes componentsJoinedByString:@", "]]];
    sYMDiagPiP = [lines componentsJoinedByString:@"\n"];
}

%hook MLPIPControllerImpl
- (void)pictureInPictureControllerDidStartPictureInPicture:(AVPictureInPictureController *)controller {
    %orig;
    if (!sYMDiagArmed) return;
    YMDiagLog(@"PiP did start (AVKit)");
    // (Once playback has settled in the window.)
    __weak id weakSelf = self;
    __weak AVPictureInPictureController *weakController = controller;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        id impl = weakSelf;
        AVPictureInPictureController *pip = weakController;
        if (impl && pip) YMDiagCapturePiP(impl, pip);
    });
}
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
// The ad badge and the preroll (an ad before the video), during which AVKit
// takes the skip buttons away.
- (void)contentNeedsBadgingWithBadgeType:(NSInteger)type {
    YMDiagLog(@"PiP badge type %ld", (long)type);
    %orig;
}
- (void)contentNeedsBadgingWithBadgeType:(NSInteger)type requiredLinearPlaybackTime:(CMTime)time {
    YMDiagLog(@"PiP badge type %ld, linear for %@", (long)type, YMDiagTime(time));
    %orig;
}
- (id)pictureInPictureControllerPrerollAttributes:(AVPictureInPictureController *)controller {
    id attributes = %orig;
    if (!sYMDiagArmed) return attributes;
    // (Maybe asked for often: every 5 seconds at most.)
    static CFTimeInterval last;
    CFTimeInterval now = CACurrentMediaTime();
    if (now - last >= 5) {
        last = now;
        NSString *text = attributes ? [attributes description] : @"nil";
        YMDiagLog(@"PiP preroll attributes -> %@", text.length > 200 ? [text substringToIndex:200] : text);
    }
    return attributes;
}
- (void)pictureInPictureControllerSkipPreroll:(AVPictureInPictureController *)controller {
    YMDiagLog(@"PiP skip preroll");
    %orig;
}
%end

#pragma mark - The report

static NSString *YMDiagSetting(NSString *key) {
    id value = [[NSUserDefaults standardUserDefaults] objectForKey:key];
    return value ? [value description] : @"-";
}

// The views that host another process's content, by class (the first of each).
static NSMutableDictionary<NSString *, UIView *> *sYMDiagHostViews;

static void YMDiagWalk(UIView *view, NSUInteger depth, NSUInteger maxDepth, NSMutableArray<NSString *> *lines) {
    if (lines.count >= 400) return;
    NSString *name = NSStringFromClass(view.class);
    for (NSString *word in @[@"SceneHosting", @"TouchPassthrough", @"LayerHost", @"ScenePresentation", @"RemoteView", @"Popover"]) {
        if ([name containsString:word] && !sYMDiagHostViews[name]) sYMDiagHostViews[name] = view;
    }
    NSMutableString *line = [NSMutableString stringWithString:[@"" stringByPaddingToLength:depth * 2 withString:@" " startingAtIndex:0]];
    [line appendFormat:@"%@ [%@]", name, YMDiagRect([view convertRect:view.bounds toView:nil])];
    if (view.hidden) [line appendString:@" hidden"];
    if (view.alpha < 0.99) [line appendFormat:@" alpha=%.2f", view.alpha];
    if (!view.userInteractionEnabled) [line appendString:@" noTouch"];
    if (![view.layer isMemberOfClass:CALayer.class]) [line appendFormat:@" layer=%@", NSStringFromClass(view.layer.class)];
    // (For the render server: whether touches may land on the layer, and
    // which process's layer tree a host layer shows.)
    if ([YMDiagCall(view.layer, @"allowsHitTesting") isEqualToString:@"0"]) [line appendString:@" layerNoHit"];
    NSString *context = YMDiagCall(view.layer, @"contextId");
    if (context) [line appendFormat:@" ctx=%@", context];
    if (!CGAffineTransformIsIdentity(view.transform)) [line appendFormat:@" transform=%@", NSStringFromCGAffineTransform(view.transform)];
    // Layers of its own beside its subviews' (in order, back to front).
    NSMutableArray<NSString *> *extra = [NSMutableArray array];
    NSUInteger position = 0;
    for (CALayer *sublayer in view.layer.sublayers) {
        if (![sublayer.delegate isKindOfClass:UIView.class]) {
            NSString *context = YMDiagCall(sublayer, @"contextId");
            [extra addObject:[NSString stringWithFormat:@"%lu:%@%@%@%@", (unsigned long)position, NSStringFromClass(sublayer.class),
                sublayer.name ? [NSString stringWithFormat:@"'%@'", sublayer.name] : @"", sublayer.hidden ? @"(hidden)" : @"",
                context ? [NSString stringWithFormat:@"(ctx %@)", context] : @""]];
        }
        position++;
    }
    if (extra.count) [line appendFormat:@" layers=[%@]", [extra componentsJoinedByString:@", "]];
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

// A layer and what matters to the window server: whether touches may land on
// it, the security checks over hosted content, and what changes how it's drawn.
static NSString *YMDiagLayerFacts(CALayer *layer) {
    NSMutableString *text = [NSMutableString stringWithString:NSStringFromClass(layer.class)];
    id delegate = layer.delegate;
    if ([delegate isKindOfClass:UIView.class]) [text appendFormat:@"(%@)", NSStringFromClass([delegate class])];
    if (layer.name) [text appendFormat:@"'%@'", layer.name];
    [text appendFormat:@" [%@]", YMDiagRect(layer.frame)];
    if (layer.hidden) [text appendString:@" hidden"];
    if (layer.opacity < 0.999) [text appendFormat:@" opacity=%.2f", layer.opacity];
    if (layer.zPosition != 0) [text appendFormat:@" z=%.0f", layer.zPosition];
    if (layer.mask) [text appendFormat:@" mask=%@", NSStringFromClass(layer.mask.class)];
    if (layer.filters.count) [text appendFormat:@" filters=%lu", (unsigned long)layer.filters.count];
    if (layer.backgroundFilters.count) [text appendFormat:@" backgroundFilters=%lu", (unsigned long)layer.backgroundFilters.count];
    if (layer.compositingFilter) [text appendFormat:@" compositing=%@", layer.compositingFilter];
    if (layer.shouldRasterize) [text appendString:@" rasterized"];
    if (!CATransform3DIsIdentity(layer.transform)) [text appendString:@" transformed"];
    if (!CATransform3DIsIdentity(layer.sublayerTransform)) [text appendString:@" sublayerTransformed"];
    for (NSString *name in @[@"allowsHitTesting", @"hitTestsAsOpaque", @"inheritsSecurity", @"stopsSecureSuperlayersValidation",
                             @"stopsHitTestTransformAccumulation", @"disableUpdateMask", @"contextId"]) {
        NSString *value = YMDiagCall(layer, name);
        // (Left out at their usual values.)
        if (!value || ([name isEqualToString:@"allowsHitTesting"] && [value isEqualToString:@"1"]) ||
            (![name isEqualToString:@"allowsHitTesting"] && [value isEqualToString:@"0"])) continue;
        [text appendFormat:@" %@=%@", name, value];
    }
    return text;
}

// From `start` up to the top of its layer tree: each layer, and the layers
// drawn over it at its level (later siblings that overlap it). Anything of the
// app's over a sheet from another process takes the sheet's touches.
static void YMDiagLayerChain(CALayer *start, NSMutableArray<NSString *> *lines) {
    for (CALayer *layer = start; layer && lines.count < 500; layer = layer.superlayer) {
        NSMutableString *line = [NSMutableString stringWithFormat:@"  %@", YMDiagLayerFacts(layer)];
        CALayer *parent = layer.superlayer;
        NSArray<CALayer *> *siblings = parent.sublayers;
        NSUInteger index = [siblings indexOfObjectIdenticalTo:layer];
        if (index != NSNotFound) {
            NSMutableArray<NSString *> *above = [NSMutableArray array];
            for (NSUInteger i = index + 1; i < siblings.count && above.count < 8; i++) {
                CALayer *sibling = siblings[i];
                if (sibling.hidden || !CGRectIntersectsRect(sibling.frame, layer.frame)) continue;
                [above addObject:YMDiagLayerFacts(sibling)];
            }
            if (above.count) [line appendFormat:@"\n    OVER IT: %@", [above componentsJoinedByString:@" | "]];
        }
        [lines addObject:line];
    }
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
    // The other tweaks built into the app.
    [lines addObject:[NSString stringWithFormat:@"tweaks: YouPiP=%@ legacyPiP=%@ noMiniPlayerPiP=%@ · YTweaks virtualBezel=%@ fakeBrightness=%@/%@ nightSchedule=%@ · VolumeBoostYT=%@",
        YMDiagSetting(@"YouPiPEnabled"), YMDiagSetting(@"LegacyPiP"), YMDiagSetting(@"NoMiniPlayerPiPKey"), YMDiagSetting(@"virtualBezel_enabled"), YMDiagSetting(@"fakeBrightness"),
        YMDiagSetting(@"fakeBrightness_percent"), YMDiagSetting(@"fakeBrightness_schedule_enabled"), YMDiagSetting(@"VolumeBoostYTEnabled")]];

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
            [lines addObject:[NSString stringWithFormat:@"  %@ level=%.0f ctx=%@ %@%@%@ alpha=%.2f [%@] %@", NSStringFromClass(window.class), window.windowLevel,
                YMDiagCall(window, @"_contextId") ?: @"?", window.hidden ? @"hidden" : @"shown", window.isKeyWindow ? @" key" : @"",
                window.userInteractionEnabled ? @"" : @" noTouch", window.alpha, YMDiagRect(window.frame), [chain componentsJoinedByString:@" > "]]];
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
        sYMDiagHostViews = [NSMutableDictionary dictionary];
        if (container) YMDiagWalk(container, 1, 18, lines);
        // From the layer that shows the other process up: where a tap in the
        // middle of the sheet stops.
        UIView *host = nil;
        for (NSString *name in sYMDiagHostViews) {
            if ([name containsString:@"LayerHost"] && ![name containsString:@"Container"]) host = sYMDiagHostViews[name];
        }
        if (host) {
            CGPoint point = CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame));
            [lines addObject:[NSString stringWithFormat:@"from the layer host up, at %.0f,%.0f:", point.x, point.y]];
            for (UIView *view = host; view && view != container.superview; view = view.superview) {
                CGPoint local = [view convertPoint:point fromView:nil];
                UIView *hit = [view hitTest:local withEvent:nil];
                [lines addObject:[NSString stringWithFormat:@"  %@ inside=%d hit=%@", NSStringFromClass(view.class),
                    [view pointInside:local withEvent:nil], hit ? NSStringFromClass(hit.class) : @"nil"]];
            }
        }
        [lines addObject:@"host classes:"];
        for (NSString *name in sYMDiagHostViews) {
            YMDiagMethods(sYMDiagHostViews[name], UIView.class, @[@"hit", @"touch", @"passthrough", @"interact", @"secur", @"occlu", @"event"], lines);
        }
        if (host) {
            [lines addObject:@"layers from the host up:"];
            YMDiagLayerChain(host.layer, lines);
        }
    } else {
        [lines addObject:@"top: (nothing presented)"];
    }

    // The app's other windows on screen, which sit over the main one.
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.hidden || window == topWindow || window.windowLevel <= topWindow.windowLevel) continue;
            NSMutableArray<NSString *> *flags = [NSMutableArray array];
            for (NSString *name in @[@"_ignoresHitTest", @"_usesWindowServerHitTesting", @"_isSecure", @"_isHostedInAnotherProcess"]) {
                NSString *value = YMDiagCall(window, name);
                if (value) [flags addObject:[NSString stringWithFormat:@"%@=%@", name, value]];
            }
            [lines addObject:[NSString stringWithFormat:@"over it, %@ (level %.0f) %@:", NSStringFromClass(window.class), window.windowLevel,
                [flags componentsJoinedByString:@" "]]];
            YMDiagWalk(window, 1, 4, lines);
        }
    }

    [lines addObject:@"touches:"];
    [lines addObjectsFromArray:sYMDiagTouches.count ? sYMDiagTouches : @[@" (none)"]];
    [lines addObject:@"events:"];
    [lines addObjectsFromArray:sYMDiagEvents.count ? sYMDiagEvents : @[@" (none)"]];
    if (sYMDiagPiP) {
        [lines addObject:@"pip:"];
        [lines addObject:sYMDiagPiP];
    }
    return [lines componentsJoinedByString:@"\n"];
}

static void YMDiagCapture(void) {
    // (iOS 27 tells the app about one screenshot twice.)
    static CFTimeInterval last;
    CFTimeInterval now = CACurrentMediaTime();
    if (last && now - last < 1.5) return;
    last = now;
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
