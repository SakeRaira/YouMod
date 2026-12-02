#import "Headers.h"
#import <objc/message.h>

// A live stream that can be rewound (DVR) opens at the live edge every time.
// This remembers where each one was being watched and, when it's opened
// again, goes back there (or asks first).
//
// A spot is kept two ways: as the stream's media time (what seekToTime:
// takes), and as the wall-clock time its frame was ingested at
// (YTSingleVideoTime.ingestionWallTime). The second says how far the stream
// has gone on since, should the media timeline not be the same from one
// viewing to the next.

static NSString *const kYMLRStoreKey = @"YouModLiveResumePositions";
// DVR windows are at most 12 hours.
static const NSTimeInterval kYMLRExpiry = 12 * 60 * 60;
// Closer than this to where playback starts: nothing to go back for.
static const CGFloat kYMLRMinBehind = 10.0;
// Both ways of placing the spot agree within this: the media time is exact.
static const CGFloat kYMLRAgreement = 600.0;
static const NSUInteger kYMLRMaxEntries = 50;

static NSMutableDictionary<NSString *, NSDictionary *> *sYMLRPositions;
static CFTimeInterval sYMLRLastWrite;
static BOOL sYMLRDirty;

static NSMutableDictionary<NSString *, NSDictionary *> *YMLRPositions(void) {
    if (sYMLRPositions) return sYMLRPositions;
    sYMLRPositions = [NSMutableDictionary dictionary];
    NSDictionary *stored = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kYMLRStoreKey];
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    [stored enumerateKeysAndObjectsUsingBlock:^(id key, id entry, __unused BOOL *stop) {
        if (![key isKindOfClass:NSString.class] || ![entry isKindOfClass:NSDictionary.class]) return;
        if (now - [entry[@"at"] doubleValue] > kYMLRExpiry) return;
        sYMLRPositions[key] = entry;
    }];
    return sYMLRPositions;
}

// Written out every few seconds at most, and when the app goes away.
static void YMLRWrite(BOOL now) {
    if (!sYMLRDirty) return;
    CFTimeInterval clock = CACurrentMediaTime();
    if (!now && clock - sYMLRLastWrite < 10) return;
    sYMLRLastWrite = clock;
    sYMLRDirty = NO;
    NSMutableDictionary *positions = YMLRPositions();
    if (positions.count > kYMLRMaxEntries) {
        NSArray *oldestFirst = [positions keysSortedByValueUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [a[@"at"] compare:b[@"at"]];
        }];
        [positions removeObjectsForKeys:[oldestFirst subarrayWithRange:NSMakeRange(0, positions.count - kYMLRMaxEntries)]];
    }
    [[NSUserDefaults standardUserDefaults] setObject:[positions copy] forKey:kYMLRStoreKey];
}

static BOOL YMLRIsEpochSeconds(double value) {
    return value > 1.0e9 && value < 1.0e10;
}

// Where to go back to, as a media time, or -1 for nowhere.
static CGFloat YMLRTarget(NSDictionary *entry, CGFloat current, double wall) {
    if (NSDate.date.timeIntervalSince1970 - [entry[@"at"] doubleValue] > kYMLRExpiry) return -1;
    CGFloat saved = [entry[@"t"] doubleValue];
    double savedWall = [entry[@"w"] doubleValue];
    BOOL savedFits = saved >= 0 && current - saved >= kYMLRMinBehind && current - saved <= kYMLRExpiry + 600;
    if (YMLRIsEpochSeconds(wall) && YMLRIsEpochSeconds(savedWall)) {
        double gone = wall - savedWall;
        // Back at about the same spot (or a different broadcast).
        if (gone < kYMLRMinBehind || gone > kYMLRExpiry + 600) return -1;
        CGFloat byWall = MAX(current - gone, 0);
        return savedFits && fabs(saved - byWall) <= kYMLRAgreement ? saved : byWall;
    }
    return savedFits ? saved : -1;
}

static NSString *YMLRFormatDuration(CGFloat seconds) {
    long total = lround(MAX(seconds, 0));
    long hours = total / 3600, minutes = (total % 3600) / 60, rest = total % 60;
    if (hours > 0) return [NSString stringWithFormat:@"%ld:%02ld:%02ld", hours, minutes, rest];
    return [NSString stringWithFormat:@"%ld:%02ld", minutes, rest];
}

static NSString *YMLRVideoID(YTPlayerViewController *player) {
    NSString *videoID = [player respondsToSelector:@selector(contentVideoID)] ? [player contentVideoID] : nil;
    return videoID.length ? videoID : [player currentVideoID];
}

// A live stream that can be rewound, playing in the watch page itself.
static BOOL YMLRIsRewindableLive(YTPlayerViewController *player, YTSingleVideo *single) {
    if (![single respondsToSelector:@selector(isLivePlayback)] || ![single isLivePlayback]) return NO;
    YTPlayerResponse *response = [player respondsToSelector:@selector(contentPlayerResponse)] ? [player contentPlayerResponse] : [player playerResponse];
    YTIVideoDetails *details = response.playerData.videoDetails;
    // (Can't tell: try. Seeking a stream that can't be rewound does nothing.)
    if (![details respondsToSelector:@selector(isLiveDvrEnabled)]) return YES;
    return [details isLiveDvrEnabled];
}

@interface YTPlayerViewController (YouModLiveResume)
@property (nonatomic, strong) NSString *ymLiveResumePendingID;
@property (nonatomic, assign) BOOL ymLiveResumeAsking;
- (void)ymLiveResumeTick:(YTSingleVideoController *)video time:(YTSingleVideoTime *)time;
- (void)ymLiveResumeGoTo:(CGFloat)target from:(CGFloat)current videoID:(NSString *)videoID;
@end

%hook YTPlayerViewController
%property (nonatomic, strong) NSString *ymLiveResumePendingID;
%property (nonatomic, assign) BOOL ymLiveResumeAsking;

- (void)playbackController:(id)controller didActivateVideo:(id)video withPlaybackData:(id)data {
    %orig;
    if (!IS_ENABLED(LiveResume)) return;
    // Checked on the video's first time update: whether it's live is known
    // by then, and playback has started at the live edge. (An empty ID:
    // whichever plays next.)
    self.ymLiveResumePendingID = YMLRVideoID(self) ?: @"";
    self.ymLiveResumeAsking = NO;
}

- (void)singleVideo:(YTSingleVideoController *)video currentVideoTimeDidChange:(YTSingleVideoTime *)time {
    %orig;
    [self ymLiveResumeTick:video time:time];
}

// Time-change hook for YouTube versions that use the renamed selector.
- (void)potentiallyMutatedSingleVideo:(YTSingleVideoController *)video currentVideoTimeDidChange:(YTSingleVideoTime *)time {
    %orig;
    [self ymLiveResumeTick:video time:time];
}

%new
- (void)ymLiveResumeTick:(YTSingleVideoController *)video time:(YTSingleVideoTime *)time {
    if (!IS_ENABLED(LiveResume) || self.isPlayingAd || self.ymLiveResumeAsking) return;
    // Feed previews, Shorts and casting are left alone (a preview doesn't
    // use up the check: the watch page it opens into may still go back).
    if (self.isInlinePlaybackActive || ([self respondsToSelector:@selector(isMDXActive)] && [self isMDXActive])) return;
    if ([self.parentViewController isKindOfClass:%c(YTShortsPlayerViewController)]) return;
    YTSingleVideo *single = [video respondsToSelector:@selector(singleVideo)] ? video.singleVideo : nil;
    NSString *videoID = single.videoId.length ? single.videoId : YMLRVideoID(self);
    if (!videoID.length) return;
    NSString *pending = self.ymLiveResumePendingID;
    BOOL checkNow = pending && (!pending.length || [pending isEqualToString:videoID]);
    if (!YMLRIsRewindableLive(self, single)) {
        if (checkNow) self.ymLiveResumePendingID = nil;
        return;
    }
    CGFloat current = [self currentVideoMediaTime];
    // (Not placed in the stream yet.)
    if (current <= 0.5) return;
    double wall = [time respondsToSelector:@selector(ingestionWallTime)] ? time.ingestionWallTime : 0;
    if (checkNow) {
        self.ymLiveResumePendingID = nil;
        NSDictionary *entry = YMLRPositions()[videoID];
        CGFloat target = entry ? YMLRTarget(entry, current, wall) : -1;
        if (target >= 0) {
            [self ymLiveResumeGoTo:target from:current videoID:videoID];
            return;
        }
    }
    YMLRPositions()[videoID] = @{@"t": @(current), @"w": @(wall), @"at": @(NSDate.date.timeIntervalSince1970)};
    sYMLRDirty = YES;
    YMLRWrite(NO);
}

%new
- (void)ymLiveResumeGoTo:(CGFloat)target from:(CGFloat)current videoID:(NSString *)videoID {
    NSString *behind = YMLRFormatDuration(current - target);
    __weak YTPlayerViewController *weakSelf = self;
    if (!IS_ENABLED(LiveResumeConfirm)) {
        dispatch_async(dispatch_get_main_queue(), ^{
            YTPlayerViewController *player = weakSelf;
            if (!player || ![YMLRVideoID(player) isEqualToString:videoID]) return;
            [player seekToTime:target];
            YouModShowPill([NSString stringWithFormat:LOC(@"LIVE_RESUME_DONE"), behind], YES);
        });
        return;
    }
    // Until it's answered, the spot isn't overwritten with the live edge.
    self.ymLiveResumeAsking = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        YTAlertView *alert = [%c(YTAlertView) confirmationDialogWithAction:^{
            YTPlayerViewController *player = weakSelf;
            if (!player) return;
            player.ymLiveResumeAsking = NO;
            // (The stream went on while the dialog was up; the spot didn't move.)
            if ([YMLRVideoID(player) isEqualToString:videoID]) [player seekToTime:target];
        } actionTitle:LOC(@"LIVE_RESUME_ACTION") cancelAction:^{
            weakSelf.ymLiveResumeAsking = NO;
        } cancelTitle:LOC(@"LIVE_RESUME_STAY")];
        alert.title = LOC(@"LIVE_RESUME_PROMPT");
        alert.subtitle = [NSString stringWithFormat:LOC(@"LIVE_RESUME_PROMPT_DESC"), behind];
        alert.shouldDismissOnBackgroundTap = NO;
        [alert show];
    });
}
%end

#pragma mark - Picture in picture

// When picture in picture shows YouTube's own frames (for an AVPlayer, see
// "AVKit's own player" below), YouTube gives it a playback time range: for a video, from
// the start to its length; for a live stream, one without an end, which AVKit
// takes as live, so the skip buttons show but are greyed out. A stream that
// can be rewound gets an end instead, the live edge (kept current while
// picture in picture is up), as a video would. A skip then goes through
// YouTube's own handler, which keeps it between the oldest point that can be
// reached and the live edge.

@interface YTPlayerPIPController : NSObject
- (CMTimeRange)playbackTimeRangeForCurrentVideo;
@end

// (MLPIPControllerImpl, which hands the range to AVKit.)
@interface YMPIPRangeHolder : NSObject
- (void)setPlaybackTimeRange:(CMTimeRange)range;
@end

// Past the live edge, so being at it still counts as inside the range.
static const double kYMLRPiPEdgeMargin = 15.0;
static NSTimer *sYMLRPiPTimer;

static id YMLRIvar(id object, const char *name) {
    Ivar ivar = object ? class_getInstanceVariable(object_getClass(object), name) : NULL;
    return ivar ? object_getIvar(object, ivar) : nil;
}

@interface YTSingleVideoController (YouModLivePiP)
- (double)maximumSeekableMediaTime;
- (double)minimumSeekableMediaTime;
- (YTSingleVideoTime *)currentVideoTime;
@end

// The single video controller playing in picture in picture, when it's a live
// stream that can be rewound; otherwise nil, and why in `reason` (for the
// diagnostics).
static YTSingleVideoController *YMLRPiPRewindableLive(YTPlayerPIPController *controller, NSString **reason) {
    YTSingleVideoController *video = YMLRIvar(controller, "_singleVideo");
    NSString *why = nil;
    YTSingleVideo *single = nil;
    YTIVideoDetails *details = nil;
    if (![video respondsToSelector:@selector(videoData)] || ![video respondsToSelector:@selector(maximumSeekableMediaTime)]) {
        why = [NSString stringWithFormat:@"_singleVideo is %@", video ? NSStringFromClass(video.class) : @"nil"];
    } else if (![(single = video.videoData) respondsToSelector:@selector(isLivePlayback)] || ![single isLivePlayback]) {
        why = @"not live";
    } else if (![(details = single.playbackData.playerResponse.playerData.videoDetails) respondsToSelector:@selector(isLiveDvrEnabled)] || ![details isLiveDvrEnabled]) {
        why = @"live without DVR";
    }
    if (reason) *reason = why;
    return why ? nil : video;
}

// Has AVKit read the state of an AVPlayer in picture in picture again (see
// "AVKit's own player" below); it otherwise does only when something it
// watches changes.
static void YMLRRefreshAVKitPiP(YTPlayerPIPController *controller) {
    id pip = YMLRIvar(YMLRIvar(YMLRIvar(controller, "_pipController"), "_pictureInPictureController"), "_platformAdapter");
    SEL update = NSSelectorFromString(@"_updateProxyPlaybackState");
    if ([pip respondsToSelector:update]) ((void (*)(id, SEL))objc_msgSend)(pip, update);
}

static void YMLRRefreshPiPRange(YTPlayerPIPController *controller) {
    YMLRRefreshAVKitPiP(controller);
    id pip = YMLRIvar(controller, "_pipController");
    if (![pip respondsToSelector:@selector(setPlaybackTimeRange:)]) {
        YMDiagLog(@"PiP refresh: _pipController is %@, no setPlaybackTimeRange:", pip ? NSStringFromClass([pip class]) : @"nil");
        return;
    }
    [(YMPIPRangeHolder *)pip setPlaybackTimeRange:[controller playbackTimeRangeForCurrentVideo]];
}

%hook YTPlayerPIPController
- (CMTimeRange)playbackTimeRangeForCurrentVideo {
    CMTimeRange range = %orig;
    if (!IS_ENABLED(LivePiPSkip)) return range;
    NSString *reason = nil;
    YTSingleVideoController *video = YMLRPiPRewindableLive(self, &reason);
    if (!video) {
        YMDiagLog(@"PiP range %@ kept: %@", YMDiagTimeRange(range), reason);
        return range;
    }
    double liveEdge = [video maximumSeekableMediaTime];
    if (!(liveEdge > 1)) {
        YMDiagLog(@"PiP range %@ kept: live edge %.2f", YMDiagTimeRange(range), liveEdge);
        return range;
    }
    // (Where a video's range starts too: its offset in the player's timeline.)
    CMTime start = CMTIME_IS_NUMERIC(range.start) ? range.start : kCMTimeZero;
    CMTimeRange live = CMTimeRangeMake(start, CMTimeMakeWithSeconds(liveEdge + kYMLRPiPEdgeMargin, 10000));
    if (YMDiagIsArmed()) {
        double minimum = [video respondsToSelector:@selector(minimumSeekableMediaTime)] ? [video minimumSeekableMediaTime] : -1;
        double now = [video respondsToSelector:@selector(currentVideoTime)] ? video.currentVideoTime.time : -1;
        YMDiagLog(@"PiP range %@ -> %@ (seekable %.2f-%.2f, now %.2f)", YMDiagTimeRange(range), YMDiagTimeRange(live), minimum, liveEdge, now);
    }
    return live;
}

- (void)didStartPictureInPicture {
    %orig;
    [sYMLRPiPTimer invalidate];
    sYMLRPiPTimer = nil;
    NSString *reason = nil;
    BOOL rewindable = YMLRPiPRewindableLive(self, &reason) != nil;
    YMDiagLog(@"PiP started: setting %d, rewindable %d %@, _pipController %@", IS_ENABLED(LivePiPSkip), rewindable, reason ?: @"",
        NSStringFromClass([YMLRIvar(self, "_pipController") class]));
    if (!IS_ENABLED(LivePiPSkip) || !rewindable) return;
    YMLRRefreshPiPRange(self);
    // (Again once AVKit has set itself up for the window.)
    __weak YTPlayerPIPController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        YTPlayerPIPController *controller = weakSelf;
        if (controller) YMLRRefreshAVKitPiP(controller);
    });
    // The live edge moves on.
    sYMLRPiPTimer = [NSTimer scheduledTimerWithTimeInterval:5 repeats:YES block:^(NSTimer *timer) {
        YTPlayerPIPController *controller = weakSelf;
        if (!controller) {
            [timer invalidate];
            return;
        }
        if (YMLRPiPRewindableLive(controller, NULL)) YMLRRefreshPiPRange(controller);
    }];
}

- (void)didStopPictureInPicture {
    %orig;
    [sYMLRPiPTimer invalidate];
    sYMLRPiPTimer = nil;
}
%end

#pragma mark - AVKit's own player

// For most live streams, picture in picture plays an AVPlayer rather than
// YouTube's frames, and AVKit judges the skip buttons by itself, from its
// player controller (AVPlayerController). With some streams (low-latency ones
// so far) that controller loses how far back the stream reaches: no seekable
// range and no end, so it calls the stream unseekable and greys the buttons
// out, though the player item still has its window. While the setting is on,
// a live stream with at least a minute to rewind gets the item's own window in
// place of the lost one. A stream AVKit already sees as seekable is left alone.

static const double kYMLRMinimumDVRWindow = 60.0;

@interface AVPlayerController : NSObject
- (AVPlayer *)player;
- (double)minTime;
- (double)maxTime;
- (double)contentDurationWithinEndTimes;
@end

// The item's seekable window, for a live stream (no fixed length) that can be
// rewound for at least a minute.
static BOOL YMLRItemDVRWindow(AVPlayerController *controller, CMTimeRange *window) {
    if (!IS_ENABLED(LivePiPSkip) || ![controller respondsToSelector:@selector(player)]) return NO;
    AVPlayer *player = controller.player;
    AVPlayerItem *item = [player isKindOfClass:AVPlayer.class] ? player.currentItem : nil;
    if (!item || item.status != AVPlayerItemStatusReadyToPlay || !CMTIME_IS_INDEFINITE(item.duration)) return NO;
    CMTimeRange total = kCMTimeRangeInvalid;
    for (NSValue *value in item.seekableTimeRanges) {
        CMTimeRange range = value.CMTimeRangeValue;
        if (!CMTIMERANGE_IS_VALID(range) || CMTIMERANGE_IS_EMPTY(range)) continue;
        total = CMTIMERANGE_IS_VALID(total) ? CMTimeRangeGetUnion(total, range) : range;
    }
    if (!CMTIMERANGE_IS_VALID(total) || !(CMTimeGetSeconds(total.duration) >= kYMLRMinimumDVRWindow)) return NO;
    if (window) *window = total;
    return YES;
}

static void YMLRNoteLostWindow(NSString *what, CMTimeRange window) {
    if (!YMDiagIsArmed()) return;
    // (Asked for often: every 5 seconds at most.)
    static CFTimeInterval last;
    CFTimeInterval now = CACurrentMediaTime();
    if (now - last < 5) return;
    last = now;
    YMDiagLog(@"PiP AVKit lost the seekable window (%@): using the item's %@", what, YMDiagTimeRange(window));
}

%hook AVPlayerController
- (BOOL)canSeek {
    BOOL can = %orig;
    CMTimeRange window;
    if (can || !YMLRItemDVRWindow(self, &window)) return can;
    YMLRNoteLostWindow(@"canSeek", window);
    return YES;
}
- (BOOL)hasSeekableLiveStreamingContent {
    BOOL has = %orig;
    CMTimeRange window;
    if (has || !YMLRItemDVRWindow(self, &window)) return has;
    YMLRNoteLostWindow(@"hasSeekableLiveStreamingContent", window);
    return YES;
}
- (BOOL)canSeekToBeginning {
    return %orig || YMLRItemDVRWindow(self, NULL);
}
- (BOOL)canSeekToEnd {
    return %orig || YMLRItemDVRWindow(self, NULL);
}
- (NSArray<NSValue *> *)seekableTimeRanges {
    NSArray<NSValue *> *ranges = %orig;
    if (ranges.count || !YMLRItemDVRWindow(self, NULL)) return ranges;
    return self.player.currentItem.seekableTimeRanges;
}
%end

// (Hooked only when they return a double, as they do on iOS 27: one hooked as
// the wrong type would hand back garbage.)
%group YMLRAVKitTimes
%hook AVPlayerController
- (double)minTime {
    double time = %orig;
    CMTimeRange window;
    if (!YMLRItemDVRWindow(self, &window)) return time;
    double start = CMTimeGetSeconds(window.start), end = CMTimeGetSeconds(CMTimeRangeGetEnd(window));
    return (isfinite(time) && time >= start && time <= end) ? time : start;
}
- (double)maxTime {
    double time = %orig;
    CMTimeRange window;
    if (!YMLRItemDVRWindow(self, &window)) return time;
    double start = CMTimeGetSeconds(window.start), end = CMTimeGetSeconds(CMTimeRangeGetEnd(window));
    if (isfinite(time) && time >= start && time <= end) return time;
    YMLRNoteLostWindow(@"maxTime", window);
    return end;
}
- (double)contentDurationWithinEndTimes {
    double duration = %orig;
    if (isfinite(duration)) return duration;
    CMTimeRange window;
    return YMLRItemDVRWindow(self, &window) ? CMTimeGetSeconds(window.duration) : duration;
}
%end
%end

static BOOL YMLRReturnsDouble(Class cls, SEL selector) {
    Method method = cls ? class_getInstanceMethod(cls, selector) : NULL;
    if (!method) return NO;
    char type[8] = {0};
    method_getReturnType(method, type, sizeof(type));
    return type[0] == 'd';
}

%ctor {
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    for (NSNotificationName name in @[UIApplicationDidEnterBackgroundNotification, UIApplicationWillTerminateNotification]) {
        [center addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
            YMLRWrite(YES);
        }];
    }
    %init;
    Class playerController = objc_getClass("AVPlayerController");
    if (YMLRReturnsDouble(playerController, @selector(minTime)) && YMLRReturnsDouble(playerController, @selector(maxTime)) &&
        YMLRReturnsDouble(playerController, @selector(contentDurationWithinEndTimes))) {
        %init(YMLRAVKitTimes);
    }
}
