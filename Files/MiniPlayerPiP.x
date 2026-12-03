#import "Headers.h"

// Picture in picture on the first trip home after the mini player is expanded.
// When the player moves (mini player <-> watch page), YouTube's rendering view
// makes a new display layer, and YouTube takes picture in picture's content
// away from AVKit (MLPIPControllerImpl deactivatePiPController sets AVKit's
// content source to nil). It gives AVKit a new one only the next time it
// decides about picture in picture (YTPlayerPIPController
// maybeTogglePictureInPicture): when playback changes state, or as the app
// resigns active. That last one comes too late, iOS has decided by then, so
// the first trip home doesn't start picture in picture; the second one does,
// the content being back by then. So YouTube is asked to decide again soon
// after the layer is recreated, as it would on its own when playback changes
// state (it still checks everything it normally does).

@interface YTPlayerPIPController : NSObject
- (void)maybeTogglePictureInPicture;
@end

@interface MLPIPControllerImpl : NSObject
- (BOOL)contentSourceNeedsRefresh;
@end

@interface YTPlayerStatus : NSObject
- (int)visibility;
@end

static NSHashTable *sYMPlayerPiPControllers; // YTPlayerPIPController
static NSHashTable<AVPictureInPictureController *> *sYMAVKitPiPControllers;
// Whether the last player status was the mini player's (-1: none seen yet).
static int sYMLastMiniPlayer = -1;

static id YMPiPIvar(id object, const char *name) {
    Ivar ivar = object ? class_getInstanceVariable(object_getClass(object), name) : NULL;
    return ivar ? object_getIvar(object, ivar) : nil;
}

static NSString *YMPiPState(AVPictureInPictureController *pip) {
    if (!pip) return @"no AVKit controller";
    return [NSString stringWithFormat:@"content=%d auto=%d possible=%d active=%d", pip.contentSource != nil,
        pip.canStartPictureInPictureAutomaticallyFromInline, pip.isPictureInPicturePossible, pip.isPictureInPictureActive];
}

// Has YouTube decide again if AVKit's content is still gone or stale.
static void YMPiPDecideAgain(MLPIPControllerImpl *impl, NSString *why) {
    AVPictureInPictureController *pip = YMPiPIvar(impl, "_pictureInPictureController");
    if (!pip || pip.isPictureInPictureActive) return;
    BOOL stale = [impl respondsToSelector:@selector(contentSourceNeedsRefresh)] && [impl contentSourceNeedsRefresh];
    if (pip.contentSource && !stale) return;
    for (YTPlayerPIPController *controller in sYMPlayerPiPControllers.allObjects) {
        if (YMPiPIvar(controller, "_pipController") != impl || ![controller respondsToSelector:@selector(maybeTogglePictureInPicture)]) continue;
        [controller maybeTogglePictureInPicture];
        YMDiagLog(@"PiP decided again (%@): %@", why, YMPiPState(pip));
    }
}

%hook YTPlayerPIPController
- (instancetype)initWithDelegate:(id)delegate {
    self = %orig;
    if (self) [sYMPlayerPiPControllers addObject:self];
    return self;
}
- (void)appWillResignActive {
    AVPictureInPictureController *pip = YMPiPIvar(YMPiPIvar(self, "_pipController"), "_pictureInPictureController");
    NSString *before = YMDiagIsArmed() ? YMPiPState(pip) : nil;
    %orig;
    if (before) YMDiagLog(@"PiP YouTube decides on leaving: %@ -> %@", before, YMPiPState(pip));
}
%end

%hook MLPIPControllerImpl
- (void)renderingViewWillRecreateDisplayLayer {
    %orig;
    YMDiagLog(@"PiP new display layer: %@", YMPiPState(YMPiPIvar(self, "_pictureInPictureController")));
    __weak MLPIPControllerImpl *weakSelf = self;
    for (NSNumber *delay in @[@0.3, @1.0]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            MLPIPControllerImpl *impl = weakSelf;
            if (impl) YMPiPDecideAgain(impl, [NSString stringWithFormat:@"%@s after the new layer", delay]);
        });
    }
}
- (void)pictureInPictureControllerWillStartPictureInPicture:(AVPictureInPictureController *)controller {
    YMDiagLog(@"PiP will start");
    %orig;
}
- (void)pictureInPictureController:(AVPictureInPictureController *)controller failedToStartPictureInPictureWithError:(NSError *)error {
    YMDiagLog(@"PiP failed to start: %@", error);
    %orig;
}
%end

%hook AVPictureInPictureController
- (instancetype)initWithContentSource:(AVPictureInPictureControllerContentSource *)contentSource {
    self = %orig;
    if (self) [sYMAVKitPiPControllers addObject:self];
    return self;
}
- (instancetype)initWithPlayerLayer:(AVPlayerLayer *)playerLayer {
    self = %orig;
    if (self) [sYMAVKitPiPControllers addObject:self];
    return self;
}
%end

// YouPiP's "Disable PiP for mini player" answers AVKit's "is picture in
// picture possible" from the player status, and AVKit keeps the answer until
// something it watches changes. If it asked while the player was still the
// mini player, the answer is wrong once it isn't, so it is told to ask again.
static void YMPiPAskAVKitAgain(AVPictureInPictureController *pip) {
    id adapter = YMPiPIvar(pip, "_platformAdapter");
    if (!adapter) return;
    [adapter willChangeValueForKey:@"systemPictureInPicturePossible"];
    [adapter didChangeValueForKey:@"systemPictureInPicturePossible"];
}

%hook YTSingleVideoController
- (void)playerStatusDidChange:(YTPlayerStatus *)status {
    %orig;
    int miniPlayer = [status respondsToSelector:@selector(visibility)] && status.visibility == 1;
    if (miniPlayer == sYMLastMiniPlayer) return;
    sYMLastMiniPlayer = miniPlayer;
    YMDiagLog(@"PiP player %@ the mini player", miniPlayer ? @"became" : @"left");
    // Once the move has settled: the content back if it is gone, and AVKit's
    // answer fresh.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        for (YTPlayerPIPController *controller in sYMPlayerPiPControllers.allObjects) {
            MLPIPControllerImpl *impl = YMPiPIvar(controller, "_pipController");
            if (![impl isKindOfClass:%c(MLPIPControllerImpl)]) continue;
            YMPiPDecideAgain(impl, miniPlayer ? @"into the mini player" : @"out of the mini player");
            AVPictureInPictureController *pip = YMPiPIvar(impl, "_pictureInPictureController");
            if ([NSUserDefaults.standardUserDefaults boolForKey:@"NoMiniPlayerPiPKey"]) YMPiPAskAVKitAgain(pip);
        }
    });
}
%end

%ctor {
    sYMPlayerPiPControllers = [NSHashTable weakObjectsHashTable];
    sYMAVKitPiPControllers = [NSHashTable weakObjectsHashTable];
    %init;
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:NSOperationQueue.mainQueue
        usingBlock:^(__unused NSNotification *note) {
        if (!YMDiagIsArmed()) return;
        for (AVPictureInPictureController *pip in sYMAVKitPiPControllers.allObjects) YMDiagLog(@"PiP leaving the app: %@", YMPiPState(pip));
    }];
}
