#import "Headers.h"
#import <dlfcn.h>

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
//
// So AVKit is told to work them out again, as a playback change would, and
// automatic start is armed again. What it works out takes a moment to reach
// the system, and the player only stops being the mini player once the expand
// animation is over (about a second after the tap), so this is done as the
// expand begins: YouPiP's flag is cleared then (YouPiP sets it again itself
// from the next player status), giving the system the whole animation.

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
// From the start of an expand out of the mini player until the player status
// says it's over (or it went back).
static BOOL sYMExpanding;
static NSUInteger sYMExpandCount;
// AVKit could start picture in picture once told to work things out again as
// the expand began.
static BOOL sYMPossibleAsExpandBegan;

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

// Has AVKit work out again whether picture in picture can start. rearm: also
// arms automatic start again if YouTube (or YouPiP's PiP button mode) has it
// on; it is off for a moment while that reaches the system.
static void YMPiPRefreshAVKit(AVPictureInPictureController *pip, BOOL rearm, NSString *why) {
    if (![pip isKindOfClass:AVPictureInPictureController.class] || pip.isPictureInPictureActive) return;
    NSString *before = YMDiagIsArmed() ? YMPiPState(pip) : nil;
    [pip invalidatePlaybackState];
    if (rearm && pip.canStartPictureInPictureAutomaticallyFromInline) {
        pip.canStartPictureInPictureAutomaticallyFromInline = NO;
        pip.canStartPictureInPictureAutomaticallyFromInline = YES;
    }
    if (before) YMDiagLog(@"PiP AVKit refreshed (%@%@): %@ -> %@", why, rearm ? @", rearmed" : @"", before, YMPiPState(pip));
}

// Returns whether picture in picture can start now.
static BOOL YMPiPRefreshAll(BOOL rearm, NSString *why) {
    BOOL possible = NO;
    for (YTPlayerPIPController *controller in sYMPlayerPiPControllers.allObjects) {
        AVPictureInPictureController *pip = YMPiPIvar(YMPiPIvar(controller, "_pipController"), "_pictureInPictureController");
        YMPiPRefreshAVKit(pip, rearm, why);
        if ([pip isKindOfClass:AVPictureInPictureController.class] && pip.isPictureInPicturePossible) possible = YES;
    }
    return possible;
}

// An expand that went back to the mini player: its rule again.
static void YMPiPExpandWentBack(NSString *why) {
    sYMExpanding = NO;
    if (sYMLastMiniPlayer != 1) return;
    YMSetYouPiPDisabled(YES);
    YMPiPRefreshAll(NO, why);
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
    sYMPossibleAsExpandBegan = NO;
    NSUInteger expand = ++sYMExpandCount;
    YMDiagLog(@"PiP expanding the mini player (YouPiP's flag %@)", YMYouPiPDisabledFlag() ? @"found" : @"not found");
    YMSetYouPiPDisabled(NO);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!sYMExpanding || expand != sYMExpandCount) return;
        YMSetYouPiPDisabled(NO);
        sYMPossibleAsExpandBegan = YMPiPRefreshAll(YES, @"expand began");
    });
    // The expand ends in a player status within about a second; none by now
    // means it went back.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (sYMExpanding && expand == sYMExpandCount) YMPiPExpandWentBack(@"expand didn't finish");
    });
}
- (void)willCollapseWatchFlowWithAnimationStyle:(NSInteger)style {
    %orig;
    if (sYMExpanding) YMPiPExpandWentBack(@"collapsing");
}
%end

%hook YTSingleVideoController
- (void)playerStatusDidChange:(YTPlayerStatus *)status {
    %orig;
    int miniPlayer = [status respondsToSelector:@selector(visibility)] && status.visibility == 1;
    // Another mini player status while expanding: YouPiP (whose hook may come
    // after this one) has just set its flag again.
    if (miniPlayer && sYMExpanding) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (sYMExpanding) YMSetYouPiPDisabled(NO);
        });
    }
    if (miniPlayer == sYMLastMiniPlayer) return;
    sYMLastMiniPlayer = miniPlayer;
    YMDiagLog(@"PiP player %@ the mini player", miniPlayer ? @"became" : @"left");
    BOOL armedAsExpandBegan = sYMExpanding && sYMPossibleAsExpandBegan;
    sYMExpanding = NO;
    if (miniPlayer || !YMNoMiniPlayerPiP()) return;
    // YouPiP takes the new status in this same call, so on the next turn of
    // the run loop its answer is YES. If automatic start was armed as the
    // expand began, it isn't switched off and on again now (it would be off
    // for a moment, just when the user may be leaving).
    dispatch_async(dispatch_get_main_queue(), ^{
        if (sYMLastMiniPlayer != 0) return;
        YMPiPRefreshAll(!armedAsExpandBegan, @"out of the mini player");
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
