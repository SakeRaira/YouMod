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
// compatibility options carry the message's id, and its text sits in the
// element's data, which the app itself doesn't know the shape of. So the
// element's strings are pulled out of its serialized bytes, the message
// being the one at its place in a text message's template (else picked).
//
// A live stream's messages are kept with when they were sent (it's in their
// ids), those said before the chat opened (handed over on opening) too, and
// shown when the video reaches that moment: about as they come in at the live
// edge, later when the stream was rewound or paused (going by when the frame
// on screen was sent out, against how far behind that runs at the live edge).
//
// Every comment takes the same time to cross the video, so a long one moves
// faster (as on Niconico); a lane is taken only when the comment can't catch
// up with the one ahead of it in the lane.

@interface YCHLiveChatDataSource : NSObject
- (id)delegate;
- (BOOL)chatReplayEnabled;
@end

@interface YCHLiveChatViewController : UIViewController
@end

@interface YCHLiveChatOverlayViewController : UIViewController
@end

@interface YTLiveChatViewController : UIViewController
@end

@interface YTSingleVideoController (YouModFlowingChat)
- (double)maximumSeekableMediaTime;
- (YTSingleVideoTime *)currentVideoTime;
@end

static const void *kYMFlowingChatViewKey = &kYMFlowingChatViewKey;
static const NSUInteger kYMChatMaxPending = 30;
static const NSUInteger kYMChatMaxOnScreen = 80;
static const NSUInteger kYMChatMaxLength = 60;
// A comment waiting for a free lane longer than this (in its own time) goes.
static const NSTimeInterval kYMChatMaxWait = 2.5;
// Live messages kept for going back to.
static const NSTimeInterval kYMChatKeepFor = 30 * 60;
static const NSUInteger kYMChatMaxKept = 5000;
// How late live messages come in after being sent, until it's been seen.
static const NSTimeInterval kYMChatLateGuess = 3.0;
// A live message coming in this much after its moment was shown still goes.
static const NSTimeInterval kYMChatLateGrace = 15.0;

// The watch page's player (its view gets the comments).
static __weak YTPlayerViewController *sYMChatPlayer;
// The video whose chat was last heard from (for the player button).
static NSString *sYMChatVideoID;

#pragma mark - Settings

static CGFloat YMChatSetting(NSString *key, CGFloat fallback, CGFloat min, CGFloat max) {
    float value = [[NSUserDefaults standardUserDefaults] floatForKey:key];
    if (value <= 0) return fallback;
    return MAX(min, MIN(value, max));
}

// Seconds for a comment to cross the video.
static CFTimeInterval YMChatDuration(void) {
    return YMChatSetting(FlowingChatDuration, 4, 2, 10);
}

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

#pragma mark - When a message was sent

static NSData *YMChatBase64(NSString *text) {
    if (!text.length) return nil;
    NSMutableString *standard = [[text stringByReplacingOccurrencesOfString:@"%3D" withString:@"="] mutableCopy];
    [standard replaceOccurrencesOfString:@"-" withString:@"+" options:0 range:NSMakeRange(0, standard.length)];
    [standard replaceOccurrencesOfString:@"_" withString:@"/" options:0 range:NSMakeRange(0, standard.length)];
    while (standard.length % 4) [standard appendString:@"="];
    return [[NSData alloc] initWithBase64EncodedString:standard options:0];
}

// A chat message's id is base64 of a message whose first field is either
// another id (as bytes or as base64 again) or, at the bottom, the time the
// message was sent, in microseconds. 0 if it isn't that.
static uint64_t YMChatIDTimeUsec(NSString *messageID) {
    NSData *data = YMChatBase64(messageID);
    for (int level = 0; data.length && level < 4; level++) {
        const uint8_t *p = data.bytes, *end = p + data.length;
        uint64_t key = 0, value = 0;
        if (!YMPBVarint(&p, end, &key) || (key >> 3) != 1) return 0;
        if ((key & 7) == 0) {
            if (!YMPBVarint(&p, end, &value)) return 0;
            // 2017 to 2049, in microseconds.
            return value > 1500000000000000ULL && value < 2500000000000000ULL ? value : 0;
        }
        if ((key & 7) != 2 || !YMPBVarint(&p, end, &value) || value > (uint64_t)(end - p)) return 0;
        NSString *text = YMPBText(p, (size_t)value);
        data = (text ? YMChatBase64(text) : nil) ?: [NSData dataWithBytes:p length:(NSUInteger)value];
    }
    return 0;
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

// The message among an element's strings, when it isn't where a text
// message has it: the first left that doesn't hold another one (a label
// reading out the name and the message, say).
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
    NSUInteger actions, messages, shown, history, repeats, old, noText, unread;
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

// A message as shown: one line, without the stand-ins for pictures.
static NSString *YMChatClean(NSString *text) {
    if (!text.length) return nil;
    text = [text stringByReplacingOccurrencesOfString:@"￼" withString:@""];
    text = YMChatOneLine(text, NSUIntegerMax);
    text = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return text.length ? text : nil;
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

// Where things sit in an element's strings (field numbers): the template's
// name, and in a text message's template the author and the message.
static NSString *const kYMChatTemplatePath = @".172035250.1";
static NSString *const kYMChatAuthorPath = @".338620094.1.10.2.1";
static NSString *const kYMChatTextPath = @".338620094.1.10.3.1";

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
        NSString *text = YMChatClean(YMChatText(YMChatField(renderer, @"message")));
        if (text) message[@"text"] = text;
        uint64_t usec = YMChatTimestampUsec(renderer) ?: YMChatIDTimeUsec(message[@"id"]);
        if (usec) message[@"usec"] = @(usec);
        return message;
    }

    // An element: its message id in its compatibility options, its text among
    // its strings. When the element can't be reached, the whole command is
    // read instead, if it adds a chat item, the ids coming from how it reads.
    NSMutableSet<NSString *> *known = [NSMutableSet set];
    id element = YMChatField(item, @"elementRenderer");
    id strung = element;
    NSString *messageID = nil, *authorID = nil;
    if (element) {
        id options = YMChatField(element, @"compatibilityOptions");
        messageID = YMChatField(options, @"liveChatId");
        authorID = YMChatField(options, @"liveChatAuthorExternalChannelId");
    } else {
        NSString *description = [action description];
        if (![description containsString:@"AddChatItemAction"] && ![description containsString:@"addChatItemAction"]) return nil;
        strung = action;
        messageID = YMChatFirstMatch(@"live_chat_id: \"([^\"]+)\"", description);
        authorID = YMChatFirstMatch(@"live_chat_author_external_channel_id: \"([^\"]+)\"", description);
    }
    if ([messageID isKindOfClass:NSString.class] && messageID.length) {
        message[@"id"] = messageID;
        [known addObject:messageID];
        uint64_t usec = YMChatIDTimeUsec(messageID);
        if (usec) message[@"usec"] = @(usec);
    }
    if ([authorID isKindOfClass:NSString.class] && authorID.length) [known addObject:authorID];

    NSArray<NSArray<NSString *> *> *strings = YMChatElementStrings(strung);
    NSString *template = nil, *author = nil, *text = nil;
    for (NSArray<NSString *> *entry in strings) {
        NSString *path = entry[0];
        if (!template && [path hasSuffix:kYMChatTemplatePath]) template = entry[1];
        else if (!author && [path hasSuffix:kYMChatAuthorPath]) author = entry[1];
        else if (!text && [path hasSuffix:kYMChatTextPath]) text = entry[1];
    }
    BOOL textMessage = [template hasPrefix:@"live_chat_text_message"];
    if (!textMessage || !text) {
        NSString *name = [author stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (name.length) [known addObject:name];
        text = YMChatElementPick(strings, known);
    }
    text = YMChatClean(text);
    if (text) message[@"text"] = text;

    // Other kinds of items (Super Chats, memberships…), to learn their shape.
    if (YMDiagIsArmed() && !textMessage && sYMChatDumps < 3) {
        sYMChatDumps++;
        NSMutableArray<NSString *> *listed = [NSMutableArray array];
        for (NSArray<NSString *> *entry in strings) [listed addObject:[NSString stringWithFormat:@"%@=“%@”", entry[0], YMChatOneLine(entry[1], 120)]];
        YMDiagLog(@"Chat item “%@” (element %@) picked “%@” from %lu strings: %@", template ?: @"?", element ? @"read" : @"not reached",
            text ?: @"(nothing)", (unsigned long)strings.count, [listed componentsJoinedByString:@" | "]);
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

@interface YMChatComment : NSObject
@property (nonatomic, copy) NSString *text;
@property (nonatomic, strong) CALayer *layer;
@property (nonatomic, assign) CGFloat width;
@property (nonatomic, assign) CGFloat fontSize;       // drawn at
@property (nonatomic, assign) NSInteger lane;
@property (nonatomic, assign) CFTimeInterval start;   // on the view's clock
@property (nonatomic, assign) CFTimeInterval duration;
@end

@implementation YMChatComment
@end

@class YMFlowingChatView;

// The display link's target, so the link doesn't keep the view.
@interface YMChatTicker : NSObject
@property (nonatomic, weak) YMFlowingChatView *view;
@end

@interface YMFlowingChatView : UIView
@property (nonatomic, strong) NSMutableArray<YMChatComment *> *comments;
@property (nonatomic, strong) NSMutableArray<YMChatComment *> *pending;
// Live: @[text, @(when it was sent, epoch seconds)], oldest first, and up to
// when (sent) they've been shown.
@property (nonatomic, strong) NSMutableArray<NSArray *> *heard;
@property (nonatomic, assign) NSTimeInterval shownUpTo;
@property (nonatomic, assign) double liveLag;          // the least the frame on screen ran behind
@property (nonatomic, assign) double lastDelay;        // behind the live edge, last time looked
// How long after being sent the latest messages came in, and the middle one.
@property (nonatomic, strong) NSMutableArray<NSNumber *> *lateness;
@property (nonatomic, assign) double late;
// Messages had (by id): when, and in what order.
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *seenAt;
@property (nonatomic, strong) NSMutableArray<NSString *> *seenOrder;
@property (nonatomic, strong) CADisplayLink *link;
// The comments' own time: it stands still while the video is paused.
@property (nonatomic, assign) CFTimeInterval clock;
@property (nonatomic, assign) CFTimeInterval lastTick;
@property (nonatomic, assign) double lastMediaTime;
@property (nonatomic, assign) CFTimeInterval mediaMovedAt;
@property (nonatomic, assign) CGSize laidOutSize;
@property (nonatomic, copy) NSString *videoID;
- (BOOL)isNewMessage:(NSString *)messageID replay:(BOOL)replay;
- (void)addComment:(NSString *)text;
- (void)addLiveComment:(NSString *)text sentAt:(NSTimeInterval)sent history:(BOOL)history;
- (double)liveDelay;
- (NSString *)timingReport;
- (void)tick;
- (void)clear;
@end

@implementation YMChatTicker
- (void)tick:(CADisplayLink *)link {
    YMFlowingChatView *view = self.view;
    if (view) [view tick];
    else [link invalidate];
}
@end

@implementation YMFlowingChatView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.userInteractionEnabled = NO;
        self.clipsToBounds = YES;
        self.backgroundColor = UIColor.clearColor;
        self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _comments = [NSMutableArray array];
        _pending = [NSMutableArray array];
        _heard = [NSMutableArray array];
        _lateness = [NSMutableArray array];
        _late = kYMChatLateGuess;
        _seenAt = [NSMutableDictionary dictionary];
        _seenOrder = [NSMutableArray array];
        _liveLag = -1;
        _laidOutSize = frame.size;
    }
    return self;
}

- (void)dealloc {
    [_link invalidate];
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (!self.window) [self ymStopTicking];
    else [self ymStartTicking];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [self matchSize];
}

#pragma mark Sizes

- (CGFloat)commentFontSize {
    CGFloat automatic = MIN(MAX(round(self.bounds.size.height / 12.0), 14.0), 28.0);
    return round(automatic * YMChatSetting(FlowingChatSize, 100, 50, 200) / 100.0);
}

- (CGFloat)laneHeight {
    return ceil([UIFont boldSystemFontOfSize:[self commentFontSize]].lineHeight * 1.15);
}

- (NSInteger)laneCount {
    return MAX(1, (NSInteger)floor((self.bounds.size.height - 8.0) / [self laneHeight]));
}

// The comments on screen follow a new size (rotation, full screen): drawn
// again for its letter size, carrying on from where they were along the way.
- (void)matchSize {
    CGSize size = self.bounds.size;
    if (CGSizeEqualToSize(size, self.laidOutSize)) return;
    self.laidOutSize = size;
    CGFloat fontSize = [self commentFontSize];
    NSInteger lanes = [self laneCount];
    for (YMChatComment *comment in self.comments) {
        if (comment.fontSize != fontSize) [self drawComment:comment];
        if (comment.lane >= lanes) comment.lane %= lanes;
    }
    [self moveComments];
}

#pragma mark Drawing

// White letters with a dark edge drawn under them, so where the letters'
// strokes overlap the edge doesn't cross them; or, as set, with a shadow
// straight under them (no offset), spreading out around them.
- (void)drawComment:(YMChatComment *)comment {
    CGFloat fontSize = [self commentFontSize];
    UIFont *font = [UIFont boldSystemFontOfSize:fontSize];
    BOOL shadow = IS_ENABLED(FlowingChatShadow);
    CGFloat edge = MAX(2.0, round(fontSize * 0.16));
    CGFloat blur = MAX(2.0, round(fontSize * 0.2));
    NSMutableDictionary *fill = [@{NSFontAttributeName: font, NSForegroundColorAttributeName: UIColor.whiteColor} mutableCopy];
    CGSize textSize = [comment.text sizeWithAttributes:fill];
    if (shadow) {
        NSShadow *drop = [[NSShadow alloc] init];
        drop.shadowOffset = CGSizeZero;
        drop.shadowBlurRadius = blur;
        drop.shadowColor = [UIColor colorWithWhite:0 alpha:0.7];
        fill[NSShadowAttributeName] = drop;
    }
    NSDictionary *stroke = @{
        NSFontAttributeName: font,
        NSStrokeColorAttributeName: [UIColor colorWithWhite:0 alpha:0.75],
        NSStrokeWidthAttributeName: @(edge / fontSize * 100.0),
    };
    CGFloat pad = shadow ? ceil(blur * 1.5) + 1.0 : ceil(edge / 2.0) + 1.0;
    CGSize imageSize = CGSizeMake(ceil(textSize.width) + pad * 2.0, ceil(textSize.height) + pad * 2.0);
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:imageSize];
    NSString *text = comment.text;
    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGContextSetLineJoin(context.CGContext, kCGLineJoinRound);
        CGPoint origin = CGPointMake(pad, pad);
        if (!shadow) [text drawAtPoint:origin withAttributes:stroke];
        [text drawAtPoint:origin withAttributes:fill];
    }];
    if (!comment.layer) comment.layer = [CALayer layer];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    comment.layer.contents = (__bridge id)image.CGImage;
    comment.layer.contentsScale = image.scale;
    comment.layer.bounds = CGRectMake(0, 0, imageSize.width, imageSize.height);
    [CATransaction commit];
    comment.width = imageSize.width;
    comment.fontSize = fontSize;
}

#pragma mark Lanes

// Whether `comment`, starting now, stays behind `ahead` (in the same lane)
// until `ahead` is gone: `ahead` has cleared the right edge, and `comment`'s
// front hasn't reached the left edge by the time `ahead` has left it.
- (BOOL)comment:(YMChatComment *)comment canFollow:(YMChatComment *)ahead {
    CGFloat width = self.bounds.size.width;
    CFTimeInterval now = self.clock;
    double aheadSpeed = (width + ahead.width) / ahead.duration;
    double aheadTail = width - aheadSpeed * (now - ahead.start) + ahead.width;
    if (aheadTail > width - comment.fontSize) return NO;
    CFTimeInterval aheadEnd = ahead.start + ahead.duration;
    if (aheadEnd <= now) return YES;
    double speed = (width + comment.width) / comment.duration;
    return width - speed * (aheadEnd - now) >= 0;
}

- (NSInteger)laneFor:(YMChatComment *)comment {
    NSInteger lanes = [self laneCount];
    NSMutableArray *last = [NSMutableArray arrayWithCapacity:lanes];
    for (NSInteger i = 0; i < lanes; i++) [last addObject:NSNull.null];
    for (YMChatComment *each in self.comments) {
        if (each.lane < lanes) last[each.lane] = each;   // latest started last
    }
    for (NSInteger i = 0; i < lanes; i++) {
        if (last[i] == NSNull.null || [self comment:comment canFollow:last[i]]) return i;
    }
    return -1;
}

#pragma mark Adding

- (void)queueText:(NSString *)text {
    if (text.length > kYMChatMaxLength) text = [[text substringToIndex:kYMChatMaxLength] stringByAppendingString:@"…"];
    YMChatComment *comment = [[YMChatComment alloc] init];
    comment.text = text;
    comment.start = self.clock;   // when it was queued, until it starts
    [self drawComment:comment];
    [self.pending addObject:comment];
    // Too many at once (a burst after a seek, a busy chat): the oldest go.
    while (self.pending.count > kYMChatMaxPending) [self.pending removeObjectAtIndex:0];
}

- (void)addComment:(NSString *)text {
    [self queueText:text];
    [self ymStartTicking];
}

// Whether a message is new here (this video): for a live chat, at all (the
// chat under the player and the one over it each hand over what was said
// before they opened); for a replay, lately (the two handing it over about
// together), so going back in the video shows it again.
- (BOOL)isNewMessage:(NSString *)messageID replay:(BOOL)replay {
    CFTimeInterval now = CACurrentMediaTime();
    NSNumber *seen = self.seenAt[messageID];
    if (seen && (!replay || now - seen.doubleValue < 10.0)) return NO;
    if (!seen) [self.seenOrder addObject:messageID];
    self.seenAt[messageID] = @(now);
    while (self.seenOrder.count > kYMChatMaxKept) {
        [self.seenAt removeObjectForKey:self.seenOrder[0]];
        [self.seenOrder removeObjectAtIndex:0];
    }
    return YES;
}

// A live message, kept in the order they were sent. history: one of those
// said before the chat was opened (handed over all at once on opening).
- (void)addLiveComment:(NSString *)text sentAt:(NSTimeInterval)sent history:(BOOL)history {
    if (!history) {
        // How late messages come in, from the recent ones (the middle one,
        // so one held up doesn't count for much).
        [self.lateness addObject:@(NSDate.date.timeIntervalSince1970 - sent)];
        while (self.lateness.count > 40) [self.lateness removeObjectAtIndex:0];
        NSArray<NSNumber *> *sorted = [self.lateness sortedArrayUsingSelector:@selector(compare:)];
        self.late = MIN(MAX(sorted[sorted.count / 2].doubleValue, 0.0), 30.0);
    }
    [self.heard insertObject:@[text, @(sent)] atIndex:[self heardIndexAfter:sent]];
    NSTimeInterval newest = [self.heard.lastObject[1] doubleValue];
    while (self.heard.count > kYMChatMaxKept || (self.heard.count && newest - [self.heard[0][1] doubleValue] > kYMChatKeepFor)) [self.heard removeObjectAtIndex:0];
    // Came in after its moment had been shown, with the video at that
    // moment still (as at the live edge): it goes now.
    if (!history && self.shownUpTo > 0 && sent <= self.shownUpTo && self.shownUpTo - sent < kYMChatLateGrace) [self queueText:text];
    [self ymStartTicking];
}

// The first live message sent after `time`.
- (NSUInteger)heardIndexAfter:(NSTimeInterval)time {
    NSUInteger low = 0, high = self.heard.count;
    while (low < high) {
        NSUInteger middle = (low + high) / 2;
        if ([self.heard[middle][1] doubleValue] <= time) low = middle + 1;
        else high = middle;
    }
    return low;
}

// How many seconds behind the live edge the video is (0 at the live edge).
// The frame on screen says when it was sent out; at the live edge it runs a
// few seconds behind anyway, the least seen being taken as that, give or
// take a few seconds (taken off evenly, so the delay never jumps).
- (double)liveDelay {
    YTSingleVideoController *video = sYMChatPlayer.activeVideo;
    if (![video respondsToSelector:@selector(currentVideoTime)]) return 0;
    YTSingleVideoTime *frame = [video currentVideoTime];
    double behind = -1, tolerance = 3.0;
    if ([frame respondsToSelector:@selector(ingestionWallTime)] && frame.ingestionWallTime > 1e9) {
        behind = NSDate.date.timeIntervalSince1970 - frame.ingestionWallTime;
    } else if ([video respondsToSelector:@selector(maximumSeekableMediaTime)]) {
        double edge = [video maximumSeekableMediaTime];
        if (edge > 1) behind = edge - frame.time;
        tolerance = 6.0;
    }
    if (behind < 0) return 0;
    if (self.liveLag < 0 || behind < self.liveLag) self.liveLag = behind;
    return MAX(0.0, behind - self.liveLag - tolerance);
}

// What the live timing stands at (diagnostics).
- (NSString *)timingReport {
    YTSingleVideoController *video = sYMChatPlayer.activeVideo;
    YTSingleVideoTime *frame = [video respondsToSelector:@selector(currentVideoTime)] ? [video currentVideoTime] : nil;
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    double wall = [frame respondsToSelector:@selector(ingestionWallTime)] ? frame.ingestionWallTime : 0;
    double edge = [video respondsToSelector:@selector(maximumSeekableMediaTime)] ? [video maximumSeekableMediaTime] : -1;
    NSString *frameSent = wall > 1e9 ? [NSString stringWithFormat:@"%.1fs ago", now - wall] : [NSString stringWithFormat:@"unknown (%.1f)", wall];
    double delay = [self liveDelay];
    double oldest = self.heard.count ? now - [self.heard.firstObject[1] doubleValue] : 0;
    double newest = self.heard.count ? now - [self.heard.lastObject[1] doubleValue] : 0;
    return [NSString stringWithFormat:@"frame sent %@, at %.1fs, seekable to %.1fs; least lag %.1fs → %.1fs behind live; chat comes %.1fs late; shown up to %.1fs ago; %lu kept, sent %.0fs to %.0fs ago",
        frameSent, frame ? (double)frame.time : -1.0, edge, self.liveLag, delay, self.late, self.shownUpTo > 0 ? now - self.shownUpTo : -1.0,
        (unsigned long)self.heard.count, oldest, newest];
}

// Live messages whose moment the video has reached go up: those sent as long
// before now as the video is behind the live edge, and as late as messages
// come in (with the video at the live edge, about as they come in).
- (void)showHeard {
    if (!self.heard.count) return;
    double delay = [self liveDelay];
    // How far the video moved along the stream since last time, other than
    // by playing on (a pause counts as going back).
    double back = delay - self.lastDelay, ahead = -back;
    self.lastDelay = delay;
    NSTimeInterval target = NSDate.date.timeIntervalSince1970 - delay - self.late;
    if (self.shownUpTo <= 0) {
        // Just started: the last moments.
        self.shownUpTo = target - 3.0;
    } else if (back > 5.0) {
        // Went back: what's on screen is from later.
        [self clearScreen];
        [self.pending removeAllObjects];
        if (YMDiagIsArmed()) YMDiagLog(@"Chat went back %.0fs with the video: %@", back, [self timingReport]);
        self.shownUpTo = MIN(self.shownUpTo, target);
        return;
    } else if (ahead > 5.0) {
        // Skipped ahead (back to the live edge, say): the last moments.
        if (YMDiagIsArmed()) YMDiagLog(@"Chat went ahead %.0fs with the video: %@", ahead, [self timingReport]);
        self.shownUpTo = MAX(self.shownUpTo, target - 3.0);
    }
    for (NSUInteger i = [self heardIndexAfter:self.shownUpTo]; i < self.heard.count; i++) {
        NSArray *entry = self.heard[i];
        if ([entry[1] doubleValue] > target) break;
        [self queueText:entry[0]];
    }
    self.shownUpTo = MAX(self.shownUpTo, target);
}

- (BOOL)hasHeardToShow {
    return self.heard.count && [self.heard.lastObject[1] doubleValue] > self.shownUpTo;
}

// Starts what's waiting, in order, while lanes are free.
- (void)launchPending {
    while (self.pending.count) {
        YMChatComment *comment = self.pending.firstObject;
        if (self.clock - comment.start > kYMChatMaxWait) {
            [self.pending removeObjectAtIndex:0];
            continue;
        }
        if (self.comments.count >= kYMChatMaxOnScreen) return;
        if (comment.fontSize != [self commentFontSize]) [self drawComment:comment];
        comment.duration = YMChatDuration();
        NSInteger lane = [self laneFor:comment];
        if (lane < 0) return;
        [self.pending removeObjectAtIndex:0];
        comment.lane = lane;
        comment.start = self.clock;
        [self.comments addObject:comment];
        [self.layer addSublayer:comment.layer];
    }
}

#pragma mark Moving

- (void)moveComments {
    CGFloat width = self.bounds.size.width;
    CGFloat laneHeight = [self laneHeight];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (YMChatComment *comment in [self.comments copy]) {
        double progress = (self.clock - comment.start) / comment.duration;
        if (progress >= 1.0) {
            [comment.layer removeFromSuperlayer];
            [self.comments removeObject:comment];
            continue;
        }
        CGFloat x = width - (width + comment.width) * MAX(0.0, progress);
        CGFloat y = 4.0 + comment.lane * laneHeight + laneHeight / 2.0;
        comment.layer.position = CGPointMake(x + comment.width / 2.0, y);
    }
    [CATransaction commit];
}

- (void)tick {
    CFTimeInterval now = CACurrentMediaTime();
    CFTimeInterval step = self.lastTick > 0 ? MIN(now - self.lastTick, 0.1) : 0;
    self.lastTick = now;
    if (!self.window || self.hidden) {
        [self ymStopTicking];
        return;
    }
    [self matchSize];
    // While the video stands still (paused, loading), so do the comments.
    YTSingleVideoController *video = sYMChatPlayer.activeVideo;
    double mediaTime = [video respondsToSelector:@selector(currentVideoTime)] ? [video currentVideoTime].time : -1;
    if (mediaTime != self.lastMediaTime) {
        // A replay sought elsewhere: what's on screen is from another moment
        // (a live stream's going back is told by showHeard).
        if (!self.heard.count && mediaTime >= 0 && self.lastMediaTime > 0 && fabs(mediaTime - self.lastMediaTime) > 2.0) [self clearScreen];
        self.lastMediaTime = mediaTime;
        self.mediaMovedAt = now;
    }
    if (mediaTime < 0 || now - self.mediaMovedAt < 0.75) self.clock += step;

    self.alpha = YMChatSetting(FlowingChatOpacity, 100, 10, 100) / 100.0;
    [self showHeard];
    [self launchPending];
    [self moveComments];
    if (!self.comments.count && !self.pending.count && ![self hasHeardToShow]) [self ymStopTicking];
}

- (void)ymStartTicking {
    if (self.link || !self.window || self.hidden) return;
    if (!self.comments.count && !self.pending.count && ![self hasHeardToShow]) return;
    YMChatTicker *ticker = [[YMChatTicker alloc] init];
    ticker.view = self;
    self.link = [CADisplayLink displayLinkWithTarget:ticker selector:@selector(tick:)];
    self.link.preferredFramesPerSecond = 60;
    self.lastTick = 0;
    self.mediaMovedAt = CACurrentMediaTime();
    [self.link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

- (void)ymStopTicking {
    [self.link invalidate];
    self.link = nil;
}

#pragma mark Clearing

- (void)clearScreen {
    for (YMChatComment *comment in self.comments) [comment.layer removeFromSuperlayer];
    [self.comments removeAllObjects];
}

- (void)clear {
    [self clearScreen];
    [self.pending removeAllObjects];
    [self.heard removeAllObjects];
    [self.lateness removeAllObjects];
    self.late = kYMChatLateGuess;
    [self.seenAt removeAllObjects];
    [self.seenOrder removeAllObjects];
    self.shownUpTo = 0;
    self.lastDelay = 0;
    self.liveLag = -1;
    [self ymStopTicking];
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
        // Off screen for a moment (going full screen and back) keeps them.
        if (!view.hidden && (small || ad)) [view clear];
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
    NSString *playing = sYMChatPlayer.currentVideoID;
    if (playing.length) sYMChatVideoID = playing;

    NSMutableArray<NSDictionary *> *messages = [NSMutableArray array];
    YMChatCollect(actions, messages, &counts, 0);
    BOOL replay = [source respondsToSelector:@selector(chatReplayEnabled)] && [source chatReplayEnabled];
    NSTimeInterval came = NSDate.date.timeIntervalSince1970;
    double historyFrom = 0, historyTo = 0;
    NSUInteger historyKept = 0;
    NSString *why = nil;
    YMFlowingChatView *view = nil;
    if (!IS_ENABLED(FlowingChat)) why = @"switch off";
    else if (IS_ENABLED(FlowingChatHidden)) why = @"hidden with the button";
    else if (messages.count) view = YMChatViewNow(&why);

    for (NSDictionary *message in messages) {
        counts.messages++;
        NSString *text = message[@"text"];
        if (!text.length) {
            counts.noText++;
            continue;
        }
        sYMChatLastText = text;
        if (!view) continue;
        // Had already (from the other chat, or before): only counted as had
        // once it's been taken in, so it's taken when there's a view for it.
        NSString *messageID = message[@"id"];
        if (messageID.length && ![view isNewMessage:messageID replay:replay]) {
            counts.repeats++;
            continue;
        }
        if (replay) {
            [view addComment:text];
            counts.shown++;
            continue;
        }
        // A live message goes by when it was sent: one said before the chat
        // opened without that can't be placed.
        uint64_t usec = [message[@"usec"] unsignedLongLongValue];
        if (history && !usec) {
            counts.old++;
            continue;
        }
        NSTimeInterval sent = usec ? usec / 1e6 : came - view.late;
        [view addLiveComment:text sentAt:sent history:history];
        if (!history) {
            counts.shown++;
            continue;
        }
        counts.history++;
        historyKept++;
        historyFrom = historyFrom ? MIN(historyFrom, sent) : sent;
        historyTo = MAX(historyTo, sent);
    }
    if (historyKept && YMDiagIsArmed()) {
        YMDiagLog(@"Chat said before opening: %lu kept, sent %.0fs to %.0fs ago · %@", (unsigned long)historyKept,
            came - historyFrom, came - historyTo, [view timingReport]);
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
    NSString *timing = @"";
    if (view && !replay) timing = [@" · " stringByAppendingString:[view timingReport]];
    YMDiagLog(@"Chat %@: %lu actions, %lu messages, %lu new, %lu from before, %lu seen twice, %lu old without a time, %lu without text, %lu other · last “%@” · sources %@ · %@%@",
        replay ? @"replay" : @"live", (unsigned long)counts.actions, (unsigned long)counts.messages, (unsigned long)counts.shown, (unsigned long)counts.history,
        (unsigned long)counts.repeats, (unsigned long)counts.old, (unsigned long)counts.noText, (unsigned long)counts.unread,
        YMChatOneLine(sYMChatLastText, 60), [names componentsJoinedByString:@", "], why ?: @"on the player", timing);
    counts = (YMChatCounts){0};
    [sources removeAllObjects];
}

#pragma mark - The player button

static NSString *YMChatButtonSymbol(void) {
    return IS_ENABLED(FlowingChatHidden) ? @"text.bubble" : @"text.bubble.fill";
}

static void YMChatRegisterButton(void) {
    YMOverlayButtonSpec *spec = [[YMOverlayButtonSpec alloc] init];
    spec.identifier = @"flowingchat.toggle";
    spec.symbolName = YMChatButtonSymbol();
    spec.settingsSymbolName = @"text.bubble";
    spec.displayName = LOC(@"FLOWING_CHAT_BUTTON");
    spec.sortOrder = 150;
    // On videos whose chat is coming in.
    spec.isVisible = ^BOOL(YTPlayerViewController *player) {
        if (!IS_ENABLED(FlowingChat) || !YMIsOverlayButtonEnabled(@"flowingchat.toggle")) return NO;
        NSString *videoID = player.currentVideoID;
        return videoID.length && [videoID isEqualToString:sYMChatVideoID];
    };
    __weak YMOverlayButtonSpec *weakSpec = spec;
    spec.onTap = ^(YTPlayerViewController *player, YTQTMButton *button) {
        BOOL hidden = !IS_ENABLED(FlowingChatHidden);
        [[NSUserDefaults standardUserDefaults] setBool:hidden forKey:FlowingChatHidden];
        weakSpec.symbolName = YMChatButtonSymbol();
        [YMOverlayHelpers setOverlayButtonIcon:button symbolName:YMChatButtonSymbol()];
        YMFlowingChatView *view = objc_getAssociatedObject(player.playerView, kYMFlowingChatViewKey);
        if (hidden) [view clear];
        YouModShowPill(LOC(hidden ? @"FLOWING_CHAT_OFF" : @"FLOWING_CHAT_ON"), YES);
    };
    YMRegisterOverlayButton(spec);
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
    if (!YMDiagIsArmed()) return;
    // What the chat is started with: to start a replay's chat without its
    // panel being opened, it has to be had from somewhere else.
    YMDiagLog(@"Chat source %p loads (for %@, %@) with %@: %@", self,
        [self respondsToSelector:@selector(delegate)] ? NSStringFromClass([[self delegate] class]) : @"?",
        [self respondsToSelector:@selector(chatReplayEnabled)] ? ([self chatReplayEnabled] ? @"replay" : @"live") : @"?",
        model ? NSStringFromClass([model class]) : @"nothing", YMChatOneLine([model description], 1500));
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

// The chat panel (diagnostics: whether a replay's chat starts only with it).
%hook YTLiveChatViewController
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    YMDiagLog(@"Chat panel shows");
}
- (void)viewDidDisappear:(BOOL)animated {
    %orig;
    YMDiagLog(@"Chat panel hides");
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
    %init;
    YMChatRegisterButton();
}
