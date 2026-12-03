#import "Headers.h"

// YouPiP's "Disable PiP for mini player" works by answering AVKit's question
// "can picture in picture start?" from the last player status it saw: no
// while the player is the mini player. AVKit, though, asks only when
// something it watches changes (the player's layer moving as the player
// animates, for one) and keeps the answer until then. The status that says
// the mini player was expanded can come after AVKit's last question, so
// AVKit keeps "no": the first trip to the home screen doesn't start picture
// in picture, and the second does, since coming back made AVKit ask again.
// (The other way round, the mini player could still start it.) So whenever
// the answer may have changed, AVKit is told to ask again.

static NSString *const kYMYouPiPNoMiniPlayerKey = @"NoMiniPlayerPiPKey";

@interface YTPlayerStatus : NSObject
- (int)visibility;
@end

static NSHashTable<AVPictureInPictureController *> *sYMPiPControllers;
// Whether the last player status was the mini player's (-1: none seen yet).
static int sYMLastMiniPlayer = -1;

static BOOL YMNoMiniPlayerPiP(void) {
    return [NSUserDefaults.standardUserDefaults boolForKey:kYMYouPiPNoMiniPlayerKey];
}

static void YMPiPAskAgain(NSString *why) {
    for (AVPictureInPictureController *controller in sYMPiPControllers.allObjects) {
        Ivar ivar = class_getInstanceVariable(object_getClass(controller), "_platformAdapter");
        id adapter = ivar ? object_getIvar(controller, ivar) : nil;
        if (!adapter) continue;
        BOOL before = controller.isPictureInPicturePossible;
        [adapter willChangeValueForKey:@"systemPictureInPicturePossible"];
        [adapter didChangeValueForKey:@"systemPictureInPicturePossible"];
        YMDiagLog(@"PiP possible asked again (%@): %d -> %d", why, before, controller.isPictureInPicturePossible);
    }
}

%hook AVPictureInPictureController
- (instancetype)initWithContentSource:(AVPictureInPictureControllerContentSource *)contentSource {
    self = %orig;
    if (self) [sYMPiPControllers addObject:self];
    return self;
}
- (instancetype)initWithPlayerLayer:(AVPlayerLayer *)playerLayer {
    self = %orig;
    if (self) [sYMPiPControllers addObject:self];
    return self;
}
%end

%hook YTSingleVideoController
- (void)playerStatusDidChange:(YTPlayerStatus *)status {
    %orig;
    if (!YMNoMiniPlayerPiP()) return;
    int miniPlayer = [status respondsToSelector:@selector(visibility)] && status.visibility == 1;
    if (miniPlayer == sYMLastMiniPlayer) return;
    sYMLastMiniPlayer = miniPlayer;
    YMDiagLog(@"PiP player %@ the mini player", miniPlayer ? @"became" : @"left");
    // (Once YouPiP has seen the same status, whichever of us gets it first.)
    dispatch_async(dispatch_get_main_queue(), ^{
        YMPiPAskAgain(miniPlayer ? @"mini player" : @"out of the mini player");
    });
}
%end

%ctor {
    sYMPiPControllers = [NSHashTable weakObjectsHashTable];
    %init;
    // Once more on the way out, in case anything was missed.
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:NSOperationQueue.mainQueue
        usingBlock:^(__unused NSNotification *note) {
        if (YMNoMiniPlayerPiP()) YMPiPAskAgain(@"leaving the app");
    }];
}
