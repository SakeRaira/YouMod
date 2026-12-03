#import "Headers.h"
#import <dlfcn.h>

// Picture in picture on the first trip home after the mini player is expanded.
// YouPiP's "Disable PiP for mini player" answers AVKit's "is picture in
// picture possible" with NO while the player is the mini player. With
// YouTube's own player (a sample buffer display layer, not HLS's AVPlayer)
// AVKit's setup for starting automatically goes stale on the way out of the
// mini player: AVKit still says content, automatic start and possible, yet
// the first trip home doesn't start picture in picture; coming back to the app
// has AVKit set up again, so the second one does.
//
// Turning automatic start off and on again sets it up again (with AVKit told
// to work things out again, as a playback change would). Done only as the
// player status leaves the mini player, that is about a second after the tap;
// done only as the expand begins, what happens at its end leaves the setup
// stale again. So it is done as the expand begins, YouPiP's flag being cleared
// then (YouPiP sets it again itself from the next player status), and again
// once the player has settled: a moment after the last of the player moving,
// the expand finishing and the status leaving the mini player.

@interface YTPlayerPIPController : NSObject
@end

@interface MLPIPControllerImpl : NSObject
@end

@interface MLHAMSBDLSampleBufferRenderingView : UIView
@end

@interface YTPlayerStatus : NSObject
- (int)visibility;
@end

static NSHashTable *sYMPlayerPiPControllers; // YTPlayerPIPController
static NSHashTable<AVPictureInPictureController *> *sYMAVKitPiPControllers;
// Whether the last player status was the mini player's (-1: none seen yet).
static int sYMLastMiniPlayer = -1;
// From the start of an expand out of the mini player until the player status
// says it's over (or it went back).
static BOOL sYMExpanding;
static NSUInteger sYMExpandCount;
// Until then, the player moving or the expand finishing has AVKit set up again.
static CFTimeInterval sYMSettleUntil;
static NSUInteger sYMRearmCount;
static CFTimeInterval sYMLastRearm;

static BOOL YMNoMiniPlayerPiP(void) {
    return [NSUserDefaults.standardUserDefaults boolForKey:@"NoMiniPlayerPiPKey"];
}

// YouPiP's flag behind its answer, YES while the player is the mini player: a
// global in YouPiP's dylib. NULL if YouPiP isn't there or doesn't export it.
static BOOL *YMYouPiPDisabledFlag(void) {
    return (BOOL *)dlsym(RTLD_DEFAULT, "PiPDisabled");
}

static void YMSetYouPiPDisabled(BOOL disabled) {
    BOOL *flag = YMYouPiPDisabledFlag();
    if (flag) *flag = disabled;
}

static id YMPiPIvar(id object, const char *name) {
    Ivar ivar = object ? class_getInstanceVariable(object_getClass(object), name) : NULL;
    return ivar ? object_getIvar(object, ivar) : nil;
}

static NSString *YMPiPState(AVPictureInPictureController *pip) {
    if (!pip) return @"no AVKit controller";
    return [NSString stringWithFormat:@"content=%d auto=%d possible=%d active=%d", pip.contentSource != nil,
        pip.canStartPictureInPictureAutomaticallyFromInline, pip.isPictureInPicturePossible, pip.isPictureInPictureActive];
}

// Where YouTube's video view sits (for the diagnostics).
static NSString *YMPiPPlayerChain(void) {
    if (!YMDiagIsArmed()) return nil;
    for (YTPlayerPIPController *controller in sYMPlayerPiPControllers.allObjects) {
        UIView *view = YMPiPIvar(YMPiPIvar(controller, "_pipController"), "_HAMPlayerView");
        if (![view isKindOfClass:UIView.class]) continue;
        NSMutableArray<NSString *> *names = [NSMutableArray array];
        for (UIView *v = view.superview; v && names.count < 6; v = v.superview) [names addObject:NSStringFromClass(v.class)];
        return [NSString stringWithFormat:@"in %@%@", [names componentsJoinedByString:@" < "], view.window ? @"" : @" (no window)"];
    }
    return @"no video view";
}

// Has AVKit work out again whether picture in picture can start. rearm: also
// sets automatic start up again if YouTube (or YouPiP's PiP button mode) has
// it on.
static void YMPiPRefreshAVKit(AVPictureInPictureController *pip, BOOL rearm, NSString *why) {
    if (![pip isKindOfClass:AVPictureInPictureController.class] || pip.isPictureInPictureActive) return;
    NSString *before = YMDiagIsArmed() ? YMPiPState(pip) : nil;
    [pip invalidatePlaybackState];
    if (rearm && pip.canStartPictureInPictureAutomaticallyFromInline) {
        pip.canStartPictureInPictureAutomaticallyFromInline = NO;
        pip.canStartPictureInPictureAutomaticallyFromInline = YES;
        sYMLastRearm = CACurrentMediaTime();
    }
    if (before) YMDiagLog(@"PiP AVKit refreshed (%@%@): %@ -> %@", why, rearm ? @", rearmed" : @"", before, YMPiPState(pip));
}

static void YMPiPRefreshAll(BOOL rearm, NSString *why) {
    for (YTPlayerPIPController *controller in sYMPlayerPiPControllers.allObjects) {
        YMPiPRefreshAVKit(YMPiPIvar(YMPiPIvar(controller, "_pipController"), "_pictureInPictureController"), rearm, why);
    }
}

// Sets AVKit up again a moment after the last of a burst of changes (the
// player moving, the expand finishing and the status changing come together).
static void YMPiPRearmSoon(NSString *why) {
    NSUInteger rearm = ++sYMRearmCount;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (rearm != sYMRearmCount) return;
        if (sYMLastMiniPlayer == 1 && !sYMExpanding) return; // back in the mini player
        if (sYMExpanding) YMSetYouPiPDisabled(NO);
        YMPiPRefreshAll(YES, why);
    });
}

static void YMPiPSettleFor(CFTimeInterval seconds) {
    sYMSettleUntil = MAX(sYMSettleUntil, CACurrentMediaTime() + seconds);
}

static void YMPiPStopSettling(void) {
    sYMSettleUntil = 0;
    sYMRearmCount++; // drops a pending one
}

// Something that can leave AVKit's setup stale, while the player settles.
static void YMPiPPlayerChanged(NSString *what) {
    if (CACurrentMediaTime() >= sYMSettleUntil) return;
    YMDiagLog(@"PiP %@: %@", what, YMPiPPlayerChain());
    YMPiPRearmSoon(what);
}

// An expand that went back to the mini player: its rule again.
static void YMPiPExpandWentBack(NSString *why) {
    sYMExpanding = NO;
    YMPiPStopSettling();
    if (sYMLastMiniPlayer != 1) return;
    YMDiagLog(@"PiP expand went back (%@)", why);
    YMSetYouPiPDisabled(YES);
    YMPiPRefreshAll(YES, why);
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

%hook YTWatchLayerViewController
// The mini player starts growing into the watch page (a tap or a swipe up).
- (void)willExpandWatchFlowWithAnimationStyle:(NSInteger)style {
    %orig;
    if (sYMLastMiniPlayer != 1 || !YMNoMiniPlayerPiP()) return;
    sYMExpanding = YES;
    NSUInteger expand = ++sYMExpandCount;
    YMPiPSettleFor(3.0);
    YMDiagLog(@"PiP expanding the mini player (YouPiP's flag %@): %@", YMYouPiPDisabledFlag() ? @"found" : @"not found", YMPiPPlayerChain());
    YMSetYouPiPDisabled(NO);
    YMPiPRearmSoon(@"expand began");
    // The expand ends in a player status within about a second; none by now
    // means it went back.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (sYMExpanding && expand == sYMExpandCount) YMPiPExpandWentBack(@"expand didn't finish");
    });
}
- (void)didExpandWatchFlowWithGestureType:(int)gestureType {
    %orig;
    YMPiPPlayerChanged(@"expand finished");
}
- (void)willCollapseWatchFlowWithAnimationStyle:(NSInteger)style {
    %orig;
    if (sYMExpanding) YMPiPExpandWentBack(@"collapsing");
    else YMPiPStopSettling();
}
%end

// The player moving between the mini player and the watch page.
%hook YTPlayerView
- (void)didMoveToSuperview {
    %orig;
    YMPiPPlayerChanged(@"player view moved");
}
- (void)didMoveToWindow {
    %orig;
    YMPiPPlayerChanged(@"player view changed window");
}
%end

%hook MLHAMSBDLSampleBufferRenderingView
- (void)didMoveToSuperview {
    %orig;
    YMPiPPlayerChanged(@"video view moved");
}
- (void)didMoveToWindow {
    %orig;
    YMPiPPlayerChanged(@"video view changed window");
}
%end

%hook YTSingleVideoController
- (void)playerStatusDidChange:(YTPlayerStatus *)status {
    %orig;
    int miniPlayer = [status respondsToSelector:@selector(visibility)] && status.visibility == 1;
    // Another mini player status while expanding: YouPiP sets its flag again,
    // in %orig or after this hook, depending on which was installed first.
    if (miniPlayer && sYMExpanding) {
        YMSetYouPiPDisabled(NO);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (sYMExpanding) YMSetYouPiPDisabled(NO);
        });
    }
    if (miniPlayer == sYMLastMiniPlayer) return;
    sYMLastMiniPlayer = miniPlayer;
    YMDiagLog(@"PiP player %@ the mini player: %@", miniPlayer ? @"became" : @"left", YMPiPPlayerChain());
    sYMExpanding = NO;
    if (miniPlayer) {
        YMPiPStopSettling();
        return;
    }
    if (!YMNoMiniPlayerPiP()) return;
    // YouPiP clears its flag in this same call; AVKit is set up again a moment
    // later, or after the player's last move if it comes after this.
    YMPiPSettleFor(1.0);
    YMPiPRearmSoon(@"out of the mini player");
}
%end

%ctor {
    sYMPlayerPiPControllers = [NSHashTable weakObjectsHashTable];
    sYMAVKitPiPControllers = [NSHashTable weakObjectsHashTable];
    %init;
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:NSOperationQueue.mainQueue
        usingBlock:^(__unused NSNotification *note) {
        if (!YMDiagIsArmed()) return;
        NSString *rearmed = sYMLastRearm ? [NSString stringWithFormat:@"rearmed %.2fs ago", CACurrentMediaTime() - sYMLastRearm] : @"never rearmed";
        for (AVPictureInPictureController *pip in sYMAVKitPiPControllers.allObjects) {
            YMDiagLog(@"PiP leaving the app: %@, %@, video %@", YMPiPState(pip), rearmed, YMPiPPlayerChain());
        }
    }];
}
