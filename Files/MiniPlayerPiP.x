#import "Headers.h"

// Picture in picture on the first trip home after the mini player is expanded.
// YouPiP's "Disable PiP for mini player" answers AVKit's "is picture in
// picture possible" with NO while the player is the mini player. AVKit works
// out what to do from that answer when playback tells it something new, and
// keeps the result until the next time. With HLS (AVPlayer) that is all the
// time, AVKit watching the player itself. With YouTube's own player (a sample
// buffer display layer) it is only when YouTube calls invalidatePlaybackState
// (play, pause, seeks) and when the app comes back to the foreground. Tapping
// the mini player is one of those, so AVKit last worked things out while the
// answer was still NO, and the first trip home doesn't start picture in
// picture; coming back has AVKit work them out again, so the second one does.
// So once the player has left the mini player, AVKit is told to work them out
// again, as a playback change would, and automatic start is armed again.

@interface YTPlayerPIPController : NSObject
@end

@interface MLPIPControllerImpl : NSObject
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

// Has AVKit work out again whether picture in picture can start, and arms
// automatic start again if YouTube (or YouPiP's PiP button mode) has it on.
static void YMPiPRefreshAVKit(AVPictureInPictureController *pip, NSString *why) {
    if (![pip isKindOfClass:AVPictureInPictureController.class] || pip.isPictureInPictureActive) return;
    NSString *before = YMDiagIsArmed() ? YMPiPState(pip) : nil;
    [pip invalidatePlaybackState];
    if (pip.canStartPictureInPictureAutomaticallyFromInline) {
        pip.canStartPictureInPictureAutomaticallyFromInline = NO;
        pip.canStartPictureInPictureAutomaticallyFromInline = YES;
    }
    if (before) YMDiagLog(@"PiP AVKit refreshed (%@): %@ -> %@", why, before, YMPiPState(pip));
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

%hook YTSingleVideoController
- (void)playerStatusDidChange:(YTPlayerStatus *)status {
    %orig;
    int miniPlayer = [status respondsToSelector:@selector(visibility)] && status.visibility == 1;
    if (miniPlayer == sYMLastMiniPlayer) return;
    sYMLastMiniPlayer = miniPlayer;
    YMDiagLog(@"PiP player %@ the mini player", miniPlayer ? @"became" : @"left");
    if (miniPlayer || ![NSUserDefaults.standardUserDefaults boolForKey:@"NoMiniPlayerPiPKey"]) return;
    // YouPiP takes the new status in this same call (its hook may come after
    // this one), so on the next turn of the run loop its answer is YES again;
    // once more when the move has settled.
    for (NSNumber *delay in @[@0.0, @0.4]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (sYMLastMiniPlayer != 0) return;
            for (YTPlayerPIPController *controller in sYMPlayerPiPControllers.allObjects) {
                YMPiPRefreshAVKit(YMPiPIvar(YMPiPIvar(controller, "_pipController"), "_pictureInPictureController"),
                    [NSString stringWithFormat:@"%@s out of the mini player", delay]);
            }
        });
    }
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
