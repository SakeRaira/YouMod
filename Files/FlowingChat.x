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
// (addChatItemAction, replayChatItemAction). The item is either the classic
// text message renderer or, now, an element (YouTube's server-built UI): its
// compatibility options carry the message's id, and its text sits somewhere
// in the element's data, which the app itself doesn't know the shape of. So
// the element's strings are pulled out of its serialized bytes and the
// message picked from them (and, with the diagnostics on, written down with
// where they sit, to pin the message's place).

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

#pragma mark - Strings in an element

static BOOL YMPBVarint(const uint8_t **p, const uint8_t *end, uint64_t *value) {
    uint64_t v = 0;
    for (int shift = 0; shift < 64 && *p < end; shift += 7) {
        uint8_t byte = *(*p)++;
        v |= (uint64_t)(byte & 0x7F) << shift;
        if (!(byte & 0x80)) {
            *value = v;
            return YES;
        }
    }
    return NO;
}

// Text: UTF-8 without control characters (a nested message nearly always has
// some, in its field tags and lengths).
static NSString *YMPBText(const uint8_t *p, size_t length) {
    if (!length) return nil;
    for (size_t i = 0; i < length; i++) {
        if (p[i] < 0x20 || p[i] == 0x7F) return nil;
    }
    return [[NSString alloc] initWithBytes:p length:length encoding:NSUTF8StringEncoding];
}

// Goes through protobuf bytes without knowing their message types, writing
// down the strings with the field numbers leading to them ("1.4.2"). With no
// list, only checks that the bytes read as a message: NO if they don't.
static BOOL YMPBWalk(const uint8_t *p, const uint8_t *end, NSString *path, NSUInteger depth, NSMutableArray<NSArray<NSString *> *> *strings) {
    if (p >= end || depth > 16) return NO;
    while (p < end) {
        uint64_t key = 0;
        if (!YMPBVarint(&p, end, &key)) return NO;
        uint64_t number = key >> 3;
        if (number == 0 || number > 536870911) return NO;
        switch (key & 7) {
            case 0: {
                uint64_t value = 0;
                if (!YMPBVarint(&p, end, &value)) return NO;
                break;
            }
            case 1:
                if (end - p < 8) return NO;
                p += 8;
                break;
            case 5:
                if (end - p < 4) return NO;
                p += 4;
                break;
            case 2: {
                uint64_t length = 0;
                if (!YMPBVarint(&p, end, &length) || length > (uint64_t)(end - p)) return NO;
                if (strings) {
                    NSString *fieldPath = path.length ? [NSString stringWithFormat:@"%@.%llu", path, number] : [NSString stringWithFormat:@"%llu", number];
                    NSString *text = YMPBText(p, (size_t)length);
                    if (text) {
                        if (strings.count < 300) [strings addObject:@[fieldPath, text]];
                    } else if (YMPBWalk(p, p + length, nil, depth + 1, nil)) {
                        YMPBWalk(p, p + length, fieldPath, depth + 1, strings);
                    }
                }
                p += length;
                break;
            }
            default:
                return NO;
        }
    }
    return YES;
}

static NSArray<NSArray<NSString *> *> *YMChatElementStrings(id element) {
    NSMutableArray<NSArray<NSString *> *> *strings = [NSMutableArray array];
    NSData *data = [element respondsToSelector:@selector(data)] ? [(GPBMessage *)element data] : nil;
    if ([data isKindOfClass:NSData.class] && data.length) {
        const uint8_t *bytes = data.bytes;
        YMPBWalk(bytes, bytes + data.length, @"", 0, strings);
    }
    return strings;
}

// Not a message: ids, links, names of things, handles, times, colors.
static BOOL YMChatIsNotMessage(NSString *text) {
    static NSRegularExpression *time, *color;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        time = [NSRegularExpression regularExpressionWithPattern:@"^(午前|午後)?\\s*\\d{1,2}:\\d{2}(:\\d{2})?\\s*([AaPp]\\.?[Mm]\\.?)?$" options:0 error:nil];
        color = [NSRegularExpression regularExpressionWithPattern:@"^#[0-9A-Fa-f]{3,8}$" options:0 error:nil];
    });
    NSRange all = NSMakeRange(0, text.length);
    if ([time firstMatchInString:text options:0 range:all] || [color firstMatchInString:text options:0 range:all]) return YES;
    if ([text rangeOfCharacterFromSet:NSCharacterSet.whitespaceCharacterSet].location != NSNotFound) return NO;
    if ([text containsString:@"://"] || [text hasPrefix:@"eml."] || [text hasPrefix:@"id."] || [text hasPrefix:@"@"]) return YES;
    if (text.length < 16) return NO;
    BOOL letter = NO, digit = NO, mark = NO;
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar c = [text characterAtIndex:i];
        if (c > 0x7F) return NO;
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')) letter = YES;
        else if (c >= '0' && c <= '9') digit = YES;
        else if (strchr("_-=%|.:/+", (char)c)) mark = YES;
    }
    return (letter && digit) || mark;
}

// The message among an element's strings: the first left that doesn't hold
// another one (a label reading out the name and the message, say).
static NSString *YMChatElementPick(NSArray<NSArray<NSString *> *> *strings, NSSet<NSString *> *known) {
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    for (NSArray<NSString *> *entry in strings) {
        NSString *text = [entry[1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!text.length || [known containsObject:text] || [candidates containsObject:text] || YMChatIsNotMessage(text)) continue;
        [candidates addObject:text];
    }
    for (NSString *candidate in candidates) {
        BOOL holdsAnother = NO;
        for (NSString *other in candidates) {
            if (other.length < candidate.length && [candidate containsString:other]) {
                holdsAnother = YES;
                break;
            }
        }
        if (!holdsAnother) return candidate;
    }
    return nil;
}

#pragma mark - Reading the messages

// What came in, for the diagnostics.
typedef struct {
    NSUInteger actions, messages, shown, repeats, old, noText, unread;
} YMChatCounts;

// Diagnostics written since the chat last loaded.
static NSUInteger sYMChatDumps, sYMChatUnreadLogged;
static NSString *sYMChatLastText;

static NSString *YMChatOneLine(NSString *text, NSUInteger limit) {
    static NSRegularExpression *spaces;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        spaces = [NSRegularExpression regularExpressionWithPattern:@"\\s+" options:0 error:nil];
    });
    text = [spaces stringByReplacingMatchesInString:text ?: @"" options:0 range:NSMakeRange(0, text.length) withTemplate:@" "];
    return text.length > limit ? [[text substringToIndex:limit] stringByAppendingString:@"…"] : text;
}

// The add-item action of a command, an extension (field 117298952): first by
// YouTube's own lookup by field number (what reads the menu extensions in
// Player.x), then by the generated accessors.
static id YMChatAddAction(id action) {
    if ([action respondsToSelector:@selector(messageForFieldNumber:)]) {
        id add = [(GPBMessage *)action messageForFieldNumber:117298952];
        if (add && [add respondsToSelector:NSSelectorFromString(@"item")]) return add;
    }
    return YMChatExtension(action, @"YTIAddChatItemAction", @"addChatItemAction") ?: YMChatField(action, @"addChatItemAction");
}

static NSString *YMChatFirstMatch(NSString *pattern, NSString *text) {
    NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:nil];
    NSTextCheckingResult *match = [regex firstMatchInString:text options:0 range:NSMakeRange(0, text.length)];
    return match.numberOfRanges > 1 ? [text substringWithRange:[match rangeAtIndex:1]] : nil;
}

// The message in an add-item action: @{id, text, usec}, any of them possibly
// missing; nil if the action adds no message.
static NSDictionary *YMChatReadMessage(id action) {
    id add = YMChatAddAction(action);
    id item = YMChatField(add, @"item");
    NSMutableDictionary *message = [NSMutableDictionary dictionary];

    // The classic renderer (text message or Super Chat).
    id renderer = YMChatField(item, @"liveChatTextMessageRenderer")
        ?: YMChatExtension(item, @"YTILiveChatItemRendererRoot", @"liveChatTextMessageRenderer")
        ?: YMChatField(item, @"liveChatPaidMessageRenderer")
        ?: YMChatExtension(item, @"YTILiveChatPaidMessageRendererRoot", @"liveChatPaidMessageRenderer");
    if (renderer) {
        NSString *messageID = YMChatField(renderer, @"id_p");
        if ([messageID isKindOfClass:NSString.class] && messageID.length) message[@"id"] = messageID;
        NSString *text = YMChatText(YMChatField(renderer, @"message"));
        if (text.length) message[@"text"] = text;
        uint64_t usec = YMChatTimestampUsec(renderer);
        if (usec) message[@"usec"] = @(usec);
        return message;
    }

    // An element: its message id in its compatibility options, its text among
    // its strings. When the element can't be reached, the whole command is
    // read instead, if it adds a chat item, the ids coming from how it reads.
    NSMutableSet<NSString *> *known = [NSMutableSet set];
    id element = YMChatField(item, @"elementRenderer");
    id strung = element;
    NSString *messageID = nil, *authorID = nil, *description = nil;
    if (element) {
        id options = YMChatField(element, @"compatibilityOptions");
        messageID = YMChatField(options, @"liveChatId");
        authorID = YMChatField(options, @"liveChatAuthorExternalChannelId");
    } else {
        description = [action description];
        if (![description containsString:@"AddChatItemAction"] && ![description containsString:@"addChatItemAction"]) return nil;
        strung = action;
        messageID = YMChatFirstMatch(@"live_chat_id: \"([^\"]+)\"", description);
        authorID = YMChatFirstMatch(@"live_chat_author_external_channel_id: \"([^\"]+)\"", description);
    }
    if ([messageID isKindOfClass:NSString.class] && messageID.length) {
        message[@"id"] = messageID;
        [known addObject:messageID];
    }
    if ([authorID isKindOfClass:NSString.class] && authorID.length) [known addObject:authorID];
    NSArray<NSArray<NSString *> *> *strings = YMChatElementStrings(strung);
    NSString *text = YMChatElementPick(strings, known);
    if (text.length) message[@"text"] = text;

    if (YMDiagIsArmed() && sYMChatDumps < 2) {
        sYMChatDumps++;
        NSMutableArray<NSString *> *listed = [NSMutableArray array];
        for (NSArray<NSString *> *entry in strings) [listed addObject:[NSString stringWithFormat:@"%@=“%@”", entry[0], YMChatOneLine(entry[1], 120)]];
        YMDiagLog(@"Chat element %lu (add %@, item %@, element %@) picked “%@” id %@ from %lu strings: %@", (unsigned long)sYMChatDumps,
            add ? NSStringFromClass([add class]) : @"-", item ? NSStringFromClass([item class]) : @"-", element ? NSStringFromClass([element class]) : @"- (read the whole command)",
            text ?: @"(nothing)", messageID ?: @"-", (unsigned long)strings.count, [listed componentsJoinedByString:@" | "]);
        YMDiagLog(@"Chat element %lu as it reads: %@", (unsigned long)sYMChatDumps, YMChatOneLine(description ?: [element description], 6000));
    }
    return message;
}

static void YMChatCollect(NSArray *actions, NSMutableArray<NSDictionary *> *messages, YMChatCounts *counts, NSUInteger depth) {
    for (id action in actions) {
        counts->actions++;
        // A replay's actions can come wrapped with their time in the video.
        id replay = YMChatExtension(action, @"YTIReplayChatItemAction", @"replayChatItemAction") ?: YMChatField(action, @"replayChatItemAction");
        NSArray *inner = YMChatField(replay, @"actionsArray");
        if ([inner isKindOfClass:NSArray.class] && depth < 2) {
            YMChatCollect(inner, messages, counts, depth + 1);
            continue;
        }
        NSDictionary *message = YMChatReadMessage(action);
        if (message) {
            [messages addObject:message];
            continue;
        }
        counts->unread++;
        if (YMDiagIsArmed() && sYMChatUnreadLogged < 3) {
            sYMChatUnreadLogged++;
            YMDiagLog(@"Chat action not a message (%@): %@", NSStringFromClass([action class]), YMChatOneLine([action description], 400));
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

// history: what a live chat hands over first, what was said before it opened.
static void YMChatShow(YCHLiveChatDataSource *source, NSArray *actions, BOOL history) {
    static YMChatCounts counts;
    static CFTimeInterval lastLog;
    static NSHashTable *sources;
    if (!sources) sources = [NSHashTable weakObjectsHashTable];
    [sources addObject:source];

    NSMutableArray<NSDictionary *> *messages = [NSMutableArray array];
    YMChatCollect(actions, messages, &counts, 0);
    BOOL replay = [source respondsToSelector:@selector(chatReplayEnabled)] && [source chatReplayEnabled];
    uint64_t nowUsec = (uint64_t)(NSDate.date.timeIntervalSince1970 * 1e6);
    NSString *why = nil;
    YMFlowingChatView *view = nil;
    if (IS_ENABLED(FlowingChat) && messages.count) view = YMChatViewNow(&why);

    for (NSDictionary *message in messages) {
        counts.messages++;
        NSString *messageID = message[@"id"];
        if (messageID.length) {
            if ([sYMChatSeenIDs containsObject:messageID]) {
                counts.repeats++;
                continue;
            }
            [sYMChatSeenIDs addObject:messageID];
            while (sYMChatSeenIDs.count > 500) [sYMChatSeenIDs removeObjectAtIndex:0];
        }
        // Old messages of a live chat: the first batch, or (with a time on
        // them) sent too long ago, leaving room for the time between fetches.
        uint64_t sent = [message[@"usec"] unsignedLongLongValue];
        if (!replay && (history || (sent && nowUsec > sent && nowUsec - sent > 45 * 1000000ULL))) {
            counts.old++;
            continue;
        }
        NSString *text = message[@"text"];
        if (!text.length) {
            counts.noText++;
            continue;
        }
        sYMChatLastText = text;
        if (!view) continue;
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
    YMDiagLog(@"Chat %@: %lu actions, %lu messages, %lu shown, %lu seen twice, %lu old, %lu without text, %lu other · last “%@” · sources %@ · %@",
        replay ? @"replay" : @"live", (unsigned long)counts.actions, (unsigned long)counts.messages, (unsigned long)counts.shown,
        (unsigned long)counts.repeats, (unsigned long)counts.old, (unsigned long)counts.noText, (unsigned long)counts.unread,
        YMChatOneLine(sYMChatLastText, 60), [names componentsJoinedByString:@", "],
        !IS_ENABLED(FlowingChat) ? @"switch off" : why ?: @"on the player");
    counts = (YMChatCounts){0};
    [sources removeAllObjects];
}

#pragma mark - Hooks

// When the data source first handed over messages since it loaded.
static const void *kYMChatFirstBatchKey = &kYMChatFirstBatchKey;

%hook YCHLiveChatDataSource
- (void)consumeActions:(NSArray *)actions {
    %orig;
    if (!IS_ENABLED(FlowingChat) && !YMDiagIsArmed()) return;
    if (![actions isKindOfClass:NSArray.class] || !actions.count) return;
    CFTimeInterval now = CACurrentMediaTime();
    NSNumber *first = objc_getAssociatedObject(self, kYMChatFirstBatchKey);
    if (!first) {
        first = @(now);
        objc_setAssociatedObject(self, kYMChatFirstBatchKey, first, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    BOOL history = now - first.doubleValue < 0.5;
    if (NSThread.isMainThread) YMChatShow(self, actions, history);
    else {
        NSArray *copied = [actions copy];
        dispatch_async(dispatch_get_main_queue(), ^{ YMChatShow(self, copied, history); });
    }
}
// When YouTube's chat fetching starts and stops (diagnostics).
- (void)loadWithModel:(id)model {
    objc_setAssociatedObject(self, kYMChatFirstBatchKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    dispatch_async(dispatch_get_main_queue(), ^{
        sYMChatDumps = 0;
        sYMChatUnreadLogged = 0;
    });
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
