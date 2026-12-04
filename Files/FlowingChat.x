#import "Headers.h"
#import <objc/message.h>

// Flowing live chat: chat messages run across the video from right to left.
//
// YouTube's live chat data source (YCHLiveChatDataSource) hands messages to
// its view a few at a time (consumeActions:): for a live stream, spread out
// from what it fetched every few seconds (dequeueActionSlice); for a replay,
// at their time in the video (YCHLiveChatReplayHandler), so pausing and
// seeking carry over. The chat under the player and the chat overlay on the
// player each have their own data source, so messages are seen once by id.
//
// The actions are protobuf messages carrying what they do as extensions
// (addChatItemAction, replayChatItemAction); the text message's renderer sits
// in the item as a field or an extension, depending on the build, so both are
// tried.

@interface YCHLiveChatDataSource : NSObject
- (id)delegate;
- (BOOL)chatReplayEnabled;
@end

@interface YCHLiveChatViewController : UIViewController
@end

@interface YCHLiveChatOverlayViewController : UIViewController
@end

@interface YMFlowingChatView : UIView
@property (nonatomic, strong) NSMutableArray<NSNumber *> *laneFreeAt;
@property (nonatomic, strong) NSMutableArray<NSString *> *pending;
@property (nonatomic, strong) NSTimer *pendingTimer;
@property (nonatomic, assign) CGSize laidOutSize;
@property (nonatomic, copy) NSString *videoID;
- (void)addComment:(NSString *)text;
- (void)clear;
@end

static const void *kYMFlowingChatViewKey = &kYMFlowingChatViewKey;
static const NSUInteger kYMChatMaxPending = 20;
static const NSUInteger kYMChatMaxOnScreen = 60;
static const NSUInteger kYMChatMaxLength = 60;
// Seconds a comment takes to cross the width of the video (plus its own width).
static const NSTimeInterval kYMChatCrossTime = 5.0;

// The watch page's player (its view gets the comments).
static __weak YTPlayerViewController *sYMChatPlayer;
static NSMutableOrderedSet<NSString *> *sYMChatSeenIDs;

#pragma mark - Reading the actions

static NSString *YMChatUpperFirst(NSString *name) {
    return [[[name substringToIndex:1] uppercaseString] stringByAppendingString:[name substringFromIndex:1]];
}

// A protobuf field: nil if the message doesn't have it set (or know it).
static id YMChatField(id message, NSString *name) {
    if (!message) return nil;
    SEL has = NSSelectorFromString([@"has" stringByAppendingString:YMChatUpperFirst(name)]);
    if ([message respondsToSelector:has] && !((BOOL (*)(id, SEL))objc_msgSend)(message, has)) return nil;
    SEL getter = NSSelectorFromString(name);
    if (![message respondsToSelector:getter]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(message, getter);
}

// A protobuf extension, its descriptor coming from a class method.
static id YMChatExtension(id message, NSString *className, NSString *name) {
    Class cls = NSClassFromString(className);
    SEL sel = NSSelectorFromString(name);
    if (!message || !cls || ![cls respondsToSelector:sel] || ![message respondsToSelector:@selector(hasExtension:)]) return nil;
    GPBExtensionDescriptor *extension = ((id (*)(id, SEL))objc_msgSend)(cls, sel);
    if (!extension || ![(GPBMessage *)message hasExtension:extension]) return nil;
    return [(GPBMessage *)message getExtension:extension];
}

// The text of a formatted string; emoji as their characters, channel emoji
// (pictures) as their shortcut.
static NSString *YMChatText(id formatted) {
    NSArray *runs = YMChatField(formatted, @"runsArray");
    NSMutableString *text = [NSMutableString string];
    for (id run in [runs isKindOfClass:NSArray.class] ? runs : @[]) {
        NSString *part = YMChatField(run, @"text");
        if ([part isKindOfClass:NSString.class] && part.length) {
            [text appendString:part];
            continue;
        }
        id emoji = YMChatField(run, @"emoji");
        if (!emoji) continue;
        BOOL custom = [emoji respondsToSelector:@selector(isCustomEmoji)] && ((BOOL (*)(id, SEL))objc_msgSend)(emoji, @selector(isCustomEmoji));
        NSString *emojiID = YMChatField(emoji, @"emojiId");
        NSArray *shortcuts = YMChatField(emoji, @"shortcutsArray");
        if (!custom && [emojiID isKindOfClass:NSString.class] && emojiID.length) [text appendString:emojiID];
        else if ([shortcuts isKindOfClass:NSArray.class] && [shortcuts.firstObject isKindOfClass:NSString.class]) [text appendString:shortcuts.firstObject];
    }
    if (!text.length && [formatted respondsToSelector:@selector(stringWithFormattingRemoved)]) {
        NSString *plain = [formatted stringWithFormattingRemoved];
        if ([plain isKindOfClass:NSString.class]) [text appendString:plain];
    }
    return [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

static uint64_t YMChatTimestampUsec(id renderer) {
    if (![renderer respondsToSelector:@selector(timestampUsec)]) return 0;
    return ((uint64_t (*)(id, SEL))objc_msgSend)(renderer, @selector(timestampUsec));
}

// The renderer of a chat message (text or Super Chat) in an add-item action.
static id YMChatMessageRenderer(id action) {
    id add = YMChatExtension(action, @"YTIAddChatItemAction", @"addChatItemAction") ?: YMChatField(action, @"addChatItemAction");
    id item = YMChatField(add, @"item");
    if (!item) return nil;
    return YMChatField(item, @"liveChatTextMessageRenderer")
        ?: YMChatExtension(item, @"YTILiveChatItemRendererRoot", @"liveChatTextMessageRenderer")
        ?: YMChatField(item, @"liveChatPaidMessageRenderer")
        ?: YMChatExtension(item, @"YTILiveChatPaidMessageRendererRoot", @"liveChatPaidMessageRenderer");
}

// What came in, for the diagnostics.
typedef struct {
    NSUInteger actions, messages, shown, repeats, old, unread;
} YMChatCounts;

static void YMChatCollect(NSArray *actions, NSMutableArray<id> *renderers, YMChatCounts *counts, NSUInteger depth) {
    static NSUInteger unreadLogged;
    for (id action in actions) {
        counts->actions++;
        // A replay's actions come wrapped with their time in the video.
        id replay = YMChatExtension(action, @"YTIReplayChatItemAction", @"replayChatItemAction") ?: YMChatField(action, @"replayChatItemAction");
        NSArray *inner = YMChatField(replay, @"actionsArray");
        if ([inner isKindOfClass:NSArray.class] && depth < 2) {
            YMChatCollect(inner, renderers, counts, depth + 1);
            continue;
        }
        id renderer = YMChatMessageRenderer(action);
        if (renderer) {
            [renderers addObject:renderer];
            continue;
        }
        counts->unread++;
        if (YMDiagIsArmed() && unreadLogged < 3) {
            unreadLogged++;
            NSString *text = [[action description] stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
            YMDiagLog(@"Chat action not read (%@): %@", NSStringFromClass([action class]), text.length > 300 ? [text substringToIndex:300] : text);
        }
    }
}

#pragma mark - The view

@implementation YMFlowingChatView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.userInteractionEnabled = NO;
        self.clipsToBounds = YES;
        self.backgroundColor = UIColor.clearColor;
        self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _laneFreeAt = [NSMutableArray array];
        _pending = [NSMutableArray array];
        _laidOutSize = frame.size;
    }
    return self;
}

- (void)dealloc {
    [_pendingTimer invalidate];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [self matchSize];
}

// The comments on screen were placed for the old size (rotation, full screen).
- (void)matchSize {
    if (CGSizeEqualToSize(self.bounds.size, self.laidOutSize)) return;
    self.laidOutSize = self.bounds.size;
    [self clearScreen];
}

- (void)clearScreen {
    for (UIView *view in [self.subviews copy]) {
        [view.layer removeAllAnimations];
        [view removeFromSuperview];
    }
    [self.laneFreeAt removeAllObjects];
}

- (void)clear {
    [self clearScreen];
    [self.pending removeAllObjects];
    [self.pendingTimer invalidate];
    self.pendingTimer = nil;
}

- (CGFloat)fontSize {
    return MIN(MAX(round(self.bounds.size.height / 12.0), 14.0), 28.0);
}

- (void)addComment:(NSString *)text {
    [self.pending addObject:text];
    // Too many at once (a burst after a seek, a busy chat): the oldest go.
    while (self.pending.count > kYMChatMaxPending) [self.pending removeObjectAtIndex:0];
    [self launchPending];
}

- (void)launchPending {
    while (self.pending.count && [self launch:self.pending.firstObject]) [self.pending removeObjectAtIndex:0];
    if (!self.pending.count) {
        [self.pendingTimer invalidate];
        self.pendingTimer = nil;
    } else if (!self.pendingTimer) {
        __weak YMFlowingChatView *weakSelf = self;
        self.pendingTimer = [NSTimer scheduledTimerWithTimeInterval:0.15 repeats:YES block:^(NSTimer *timer) {
            YMFlowingChatView *view = weakSelf;
            if (!view) [timer invalidate];
            else [view launchPending];
        }];
    }
}

// Starts a comment in the topmost lane that's free. NO: none is, try later.
// (Every comment moves at the same speed, so one never catches up with the
// one ahead of it in its lane.)
- (BOOL)launch:(NSString *)text {
    [self matchSize];
    CGSize size = self.bounds.size;
    if (size.width < 1 || size.height < 1 || self.hidden || !self.window) return YES;
    if (self.subviews.count >= kYMChatMaxOnScreen) return NO;
    CGFloat fontSize = [self fontSize];
    UIFont *font = [UIFont boldSystemFontOfSize:fontSize];
    CGFloat lineHeight = ceil(font.lineHeight * 1.15);
    NSInteger lanes = MAX(1, (NSInteger)floor((size.height - 8.0) / lineHeight));
    while ((NSInteger)self.laneFreeAt.count < lanes) [self.laneFreeAt addObject:@0];
    CFTimeInterval now = CACurrentMediaTime();
    NSInteger lane = -1;
    for (NSInteger i = 0; i < lanes; i++) {
        if (self.laneFreeAt[i].doubleValue <= now) {
            lane = i;
            break;
        }
    }
    if (lane < 0) return NO;

    if (text.length > kYMChatMaxLength) text = [[text substringToIndex:kYMChatMaxLength] stringByAppendingString:@"…"];
    UILabel *label = [[UILabel alloc] init];
    label.attributedText = [[NSAttributedString alloc] initWithString:text attributes:@{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: UIColor.whiteColor,
        NSStrokeColorAttributeName: [UIColor colorWithWhite:0 alpha:0.8],
        NSStrokeWidthAttributeName: @(-3.0),
    }];
    [label sizeToFit];
    CGFloat width = ceil(label.bounds.size.width) + 4.0;
    CGFloat speed = size.width / kYMChatCrossTime;
    CGFloat y = 4.0 + lane * lineHeight;
    label.frame = CGRectMake(size.width, y, width, lineHeight);
    [self addSubview:label];
    // The lane is free again once this one's tail is a gap away from the edge.
    self.laneFreeAt[lane] = @(now + (width + fontSize) / speed);
    [UIView animateWithDuration:(size.width + width) / speed delay:0 options:UIViewAnimationOptionCurveLinear animations:^{
        label.frame = CGRectMake(-width, y, width, lineHeight);
    } completion:^(__unused BOOL finished) {
        [label removeFromSuperview];
    }];
    return YES;
}

@end

#pragma mark - Showing them

// The watch page player's comment view, put just under the player's controls.
// nil while there's nowhere to show them (no player, the mini player, an ad).
static YMFlowingChatView *YMChatViewNow(NSString **why) {
    YTPlayerViewController *player = sYMChatPlayer;
    YTPlayerView *playerView = player.playerView;
    if (!playerView) {
        *why = @"no watch player";
        return nil;
    }
    YMFlowingChatView *view = objc_getAssociatedObject(playerView, kYMFlowingChatViewKey);
    if (!view) {
        view = [[YMFlowingChatView alloc] initWithFrame:playerView.bounds];
        objc_setAssociatedObject(playerView, kYMFlowingChatViewKey, view, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (view.superview != playerView) {
        view.frame = playerView.bounds;
        UIView *controls = playerView.overlayView;
        if (controls.superview == playerView) [playerView insertSubview:view belowSubview:controls];
        else [playerView addSubview:view];
    }
    NSString *videoID = [player respondsToSelector:@selector(currentVideoID)] ? player.currentVideoID : nil;
    if (videoID && ![videoID isEqualToString:view.videoID]) {
        [view clear];
        view.videoID = videoID;
    }
    BOOL small = playerView.bounds.size.width < 300.0;
    BOOL ad = [player respondsToSelector:@selector(isPlayingAd)] && player.isPlayingAd;
    if (small || ad || !playerView.window) {
        if (!view.hidden) [view clear];
        view.hidden = YES;
        *why = small ? @"mini player" : ad ? @"ad" : @"player not on screen";
        return nil;
    }
    view.hidden = NO;
    return view;
}

static void YMChatShow(YCHLiveChatDataSource *source, NSArray *actions) {
    static YMChatCounts counts;
    static CFTimeInterval lastLog;
    static NSHashTable *sources;
    if (!sources) sources = [NSHashTable weakObjectsHashTable];
    [sources addObject:source];

    NSMutableArray *renderers = [NSMutableArray array];
    YMChatCollect(actions, renderers, &counts, 0);
    BOOL replay = [source respondsToSelector:@selector(chatReplayEnabled)] && [source chatReplayEnabled];
    uint64_t nowUsec = (uint64_t)(NSDate.date.timeIntervalSince1970 * 1e6);
    NSString *why = nil;
    YMFlowingChatView *view = nil;
    if (IS_ENABLED(FlowingChat) && renderers.count) view = YMChatViewNow(&why);

    for (id renderer in renderers) {
        counts.messages++;
        NSString *messageID = YMChatField(renderer, @"id_p");
        if ([messageID isKindOfClass:NSString.class] && messageID.length) {
            if ([sYMChatSeenIDs containsObject:messageID]) {
                counts.repeats++;
                continue;
            }
            [sYMChatSeenIDs addObject:messageID];
            while (sYMChatSeenIDs.count > 500) [sYMChatSeenIDs removeObjectAtIndex:0];
        }
        // A live chat starts with the last messages before it was opened (the
        // cutoff leaves room for the time between fetches).
        uint64_t sent = YMChatTimestampUsec(renderer);
        if (!replay && sent && nowUsec > sent && nowUsec - sent > 45 * 1000000ULL) {
            counts.old++;
            continue;
        }
        NSString *text = YMChatText(YMChatField(renderer, @"message"));
        if (!text.length || !view) continue;
        [view addComment:text];
        counts.shown++;
    }

    if (!YMDiagIsArmed()) return;
    CFTimeInterval now = CACurrentMediaTime();
    if (now - lastLog < 5.0) return;
    lastLog = now;
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (YCHLiveChatDataSource *each in sources.allObjects) {
        id delegate = [each respondsToSelector:@selector(delegate)] ? [each delegate] : nil;
        [names addObject:[NSString stringWithFormat:@"%p for %@", each, delegate ? NSStringFromClass([delegate class]) : @"nothing"]];
    }
    YMDiagLog(@"Chat %@: %lu actions, %lu messages, %lu shown, %lu seen twice, %lu old, %lu other · sources %@ · %@",
        replay ? @"replay" : @"live", (unsigned long)counts.actions, (unsigned long)counts.messages, (unsigned long)counts.shown,
        (unsigned long)counts.repeats, (unsigned long)counts.old, (unsigned long)counts.unread, [names componentsJoinedByString:@", "],
        !IS_ENABLED(FlowingChat) ? @"switch off" : why ?: @"on the player");
    counts = (YMChatCounts){0};
    [sources removeAllObjects];
}

#pragma mark - Hooks

%hook YCHLiveChatDataSource
- (void)consumeActions:(NSArray *)actions {
    %orig;
    if (!IS_ENABLED(FlowingChat) && !YMDiagIsArmed()) return;
    if (![actions isKindOfClass:NSArray.class] || !actions.count) return;
    if (NSThread.isMainThread) YMChatShow(self, actions);
    else {
        NSArray *copied = [actions copy];
        dispatch_async(dispatch_get_main_queue(), ^{ YMChatShow(self, copied); });
    }
}
// When YouTube's chat fetching starts and stops (diagnostics).
- (void)loadWithModel:(id)model {
    %orig;
    YMDiagLog(@"Chat source %p loads (for %@)", self, [self respondsToSelector:@selector(delegate)] ? NSStringFromClass([[self delegate] class]) : @"?");
}
- (void)unload {
    YMDiagLog(@"Chat source %p unloads", self);
    %orig;
}
%end

%hook YCHLiveChatViewController
- (void)startChat {
    %orig;
    YMDiagLog(@"Chat under the player starts");
}
- (void)clearChat {
    %orig;
    YMDiagLog(@"Chat under the player clears");
}
%end

%hook YCHLiveChatOverlayViewController
- (void)startChat {
    %orig;
    YMDiagLog(@"Chat overlay on the player starts");
}
- (void)stopChat {
    %orig;
    YMDiagLog(@"Chat overlay on the player stops");
}
%end

%hook YTWatchLayerViewController
- (void)watchController:(id)watchController didSetPlayerViewController:(YTPlayerViewController *)playerViewController {
    %orig;
    if (playerViewController) sYMChatPlayer = playerViewController;
}
%end

%ctor {
    sYMChatSeenIDs = [NSMutableOrderedSet orderedSet];
    %init;
}
