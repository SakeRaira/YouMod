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
// A replay's chat, which YouTube starts only with its panel, is started
// without it by a data source of our own. What a replay's chat hands over as
// it starts (said before that moment in the video) doesn't flow.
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
- (instancetype)initWithParentResponder:(id)parentResponder;
- (void)loadWithModel:(id)model;
- (void)unload;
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

// A number field (a color, say): 0 if the message doesn't have it set (or
// know it, or it isn't a whole number).
static uint64_t YMChatNumberField(id message, NSString *name) {
    if (!message) return 0;
    SEL has = NSSelectorFromString([@"has" stringByAppendingString:YMChatUpperFirst(name)]);
    if ([message respondsToSelector:has] && !((BOOL (*)(id, SEL))objc_msgSend)(message, has)) return 0;
    SEL getter = NSSelectorFromString(name);
    if (![message respondsToSelector:getter]) return 0;
    const char *type = [message methodSignatureForSelector:getter].methodReturnType;
    switch (type ? type[0] : 0) {
        case 'I':
        case 'i':
            return ((uint32_t (*)(id, SEL))objc_msgSend)(message, getter);
        case 'Q':
        case 'q':
        case 'L':
        case 'l':
            return ((uint64_t (*)(id, SEL))objc_msgSend)(message, getter);
        default:
            return 0;
    }
}

#pragma mark - Pictures in the text

// Where a picture (a channel emoji, a gift) goes in a comment's text: a
// noncharacter, never in a message. The pictures' addresses go alongside, in
// the same order.
static NSString *YMChatPictureMark(void) {
    static NSString *mark;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const unichar character = 0xFDD0;
        mark = [NSString stringWithCharacters:&character length:1];
    });
    return mark;
}

static UTF32Char YMChatCodePointAt(NSString *text, NSUInteger i) {
    unichar high = [text characterAtIndex:i];
    if (CFStringIsSurrogateHighCharacter(high) && i + 1 < text.length) {
        unichar low = [text characterAtIndex:i + 1];
        if (CFStringIsSurrogateLowCharacter(low)) return CFStringGetLongCharacterForSurrogatePair(high, low);
    }
    return high;
}

// What stands in for a picture in a message's text, drawn as an empty box:
// the object replacement and replacement characters, the private use ones.
static BOOL YMChatIsStandIn(UTF32Char c) {
    return c == 0xFFFC || c == 0xFFFD || (c >= 0xE000 && c <= 0xF8FF) || c >= 0xF0000;
}

// Variation selectors and joiners, which go with what's before them.
static BOOL YMChatIsJoining(UTF32Char c) {
    return (c >= 0xFE00 && c <= 0xFE0F) || c == 0x200D;
}

static NSArray<NSValue *> *YMChatStandInRanges(NSString *text) {
    NSMutableArray<NSValue *> *ranges = [NSMutableArray array];
    for (NSUInteger i = 0; i < text.length;) {
        UTF32Char c = YMChatCodePointAt(text, i);
        NSUInteger step = c > 0xFFFF ? 2 : 1;
        if (YMChatIsStandIn(c)) [ranges addObject:[NSValue valueWithRange:NSMakeRange(i, step)]];
        i += step;
    }
    return ranges;
}

static NSString *YMChatWithoutStandIns(NSString *text) {
    NSMutableString *kept = nil;
    for (NSUInteger i = 0; i < text.length;) {
        UTF32Char c = YMChatCodePointAt(text, i);
        NSUInteger step = c > 0xFFFF ? 2 : 1;
        if (YMChatIsStandIn(c)) {
            if (!kept) kept = [[text substringToIndex:i] mutableCopy];
        } else if (kept) {
            [kept appendString:[text substringWithRange:NSMakeRange(i, step)]];
        }
        i += step;
    }
    return kept ?: text;
}

// Whether a stretch of text is stand-ins (with what goes with them) only.
static BOOL YMChatAllStandIns(NSString *text, NSRange range) {
    if (!range.length || NSMaxRange(range) > text.length) return NO;
    NSUInteger standIns = 0;
    for (NSUInteger i = range.location; i < NSMaxRange(range);) {
        UTF32Char c = YMChatCodePointAt(text, i);
        if (YMChatIsStandIn(c)) standIns++;
        else if (!YMChatIsJoining(c)) return NO;
        i += c > 0xFFFF ? 2 : 1;
    }
    return standIns > 0;
}

// Where the `characters`th character (Unicode scalar) starts, in UTF-16
// units; NSNotFound past the end.
static NSUInteger YMChatUTF16Index(NSString *text, uint64_t characters) {
    NSUInteger i = 0, length = text.length;
    for (uint64_t k = 0; k < characters; k++) {
        if (i >= length) return NSNotFound;
        i += YMChatCodePointAt(text, i) > 0xFFFF ? 2 : 1;
    }
    return i;
}

// A text with what doesn't show as itself written out as ⟨U+XXXX⟩
// (diagnostics).
static NSString *YMChatShowCodes(NSString *text) {
    NSMutableString *shown = [NSMutableString string];
    for (NSUInteger i = 0; i < text.length;) {
        UTF32Char c = YMChatCodePointAt(text, i);
        NSUInteger step = c > 0xFFFF ? 2 : 1;
        if (YMChatIsStandIn(c) || YMChatIsJoining(c) || c < 0x20 || c == 0xFDD0 || (c >= 0x200B && c <= 0x200F) || (c >= 0x2060 && c <= 0x206F)) {
            [shown appendFormat:@"⟨U+%04X⟩", (unsigned)c];
        } else {
            [shown appendString:[text substringWithRange:NSMakeRange(i, step)]];
        }
        i += step;
    }
    return shown;
}

// The size a picture's address asks for (=s48, =w480-h480), 0 if none.
static NSInteger YMChatPictureSize(NSString *url) {
    static NSRegularExpression *size;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        size = [NSRegularExpression regularExpressionWithPattern:@"=[sw](\\d+)" options:0 error:nil];
    });
    NSTextCheckingResult *match = [size firstMatchInString:url options:0 range:NSMakeRange(0, url.length)];
    return match.numberOfRanges > 1 ? [[url substringWithRange:[match rangeAtIndex:1]] integerValue] : 0;
}

// Of a picture's addresses (its sizes), the one to load: the smallest at
// least `want` pixels, else the biggest; with its scheme.
static NSString *YMChatPickPicture(NSArray<NSString *> *urls, NSInteger want) {
    NSString *best = nil;
    NSInteger bestSize = 0;
    for (NSString *url in urls) {
        if (![url isKindOfClass:NSString.class] || !([url hasPrefix:@"http"] || [url hasPrefix:@"//"])) continue;
        NSInteger size = YMChatPictureSize(url);
        BOOL better = !best || (bestSize < want ? size > bestSize : (size >= want && size < bestSize));
        if (better) {
            best = url;
            bestSize = size;
        }
    }
    if ([best hasPrefix:@"//"]) best = [@"https:" stringByAppendingString:best];
    return best;
}

// Pixels a picture is loaded at, at most (and the size its address asks for).
static const CGFloat kYMChatPicturePixels = 144.0;
static const NSInteger kYMChatPictureWant = 96;

// A channel emoji's picture (classic renderer).
static NSString *YMChatEmojiPicture(id emoji) {
    NSArray *thumbnails = YMChatField(YMChatField(emoji, @"image"), @"thumbnailsArray");
    NSMutableArray<NSString *> *urls = [NSMutableArray array];
    for (id thumbnail in [thumbnails isKindOfClass:NSArray.class] ? thumbnails : @[]) {
        NSString *url = YMChatField(thumbnail, @"url");
        if ([url isKindOfClass:NSString.class]) [urls addObject:url];
    }
    return YMChatPickPicture(urls, kYMChatPictureWant);
}

#pragma mark - Reading the text

// The text of a formatted string; emoji as their characters, channel emoji
// as their pictures (marked, their addresses added to `pictures`) or, without
// `pictures` or a picture, as their shortcut.
static NSString *YMChatTextWithPictures(id formatted, NSMutableArray<NSString *> *pictures) {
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
        NSString *picture = custom && pictures ? YMChatEmojiPicture(emoji) : nil;
        if (picture) {
            [text appendString:YMChatPictureMark()];
            [pictures addObject:picture];
            continue;
        }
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

static NSString *YMChatText(id formatted) {
    return YMChatTextWithPictures(formatted, nil);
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

// The fields of one protobuf message, in order: a varint with its value, a
// length-delimited field with its bytes (fixed-size ones are passed over).
// NO if the bytes don't read as a message.
static BOOL YMPBFields(const uint8_t *p, const uint8_t *end, void (^visit)(uint64_t number, uint64_t value, const uint8_t *bytes, size_t length)) {
    while (p < end) {
        uint64_t key = 0;
        if (!YMPBVarint(&p, end, &key)) return NO;
        uint64_t number = key >> 3;
        switch (key & 7) {
            case 0: {
                uint64_t value = 0;
                if (!YMPBVarint(&p, end, &value)) return NO;
                visit(number, value, NULL, 0);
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
                visit(number, 0, p, (size_t)length);
                p += length;
                break;
            }
            default:
                return NO;
        }
    }
    return YES;
}

// The messages whose field numbers from the top end with `suffix`
// (".1.10.3"), going through the bytes as YMPBWalk does.
static void YMPBFind(const uint8_t *p, const uint8_t *end, NSString *path, NSUInteger depth, NSString *suffix, NSMutableArray<NSData *> *found) {
    if (depth > 16 || found.count >= 4) return;
    YMPBFields(p, end, ^(uint64_t number, __unused uint64_t value, const uint8_t *bytes, size_t length) {
        if (!bytes || !length || YMPBText(bytes, length) || !YMPBWalk(bytes, bytes + length, nil, depth + 1, nil)) return;
        NSString *fieldPath = [NSString stringWithFormat:@"%@.%llu", path, number];
        if ([fieldPath hasSuffix:suffix]) [found addObject:[NSData dataWithBytes:bytes length:length]];
        else YMPBFind(bytes, bytes + length, fieldPath, depth + 1, suffix, found);
    });
}

// Every number in protobuf bytes (varints and 32-bit ones), going through
// nested messages as YMPBWalk does; with a path, the field numbers leading
// to each are given too.
static void YMPBNumbers(const uint8_t *p, const uint8_t *end, NSString *path, NSUInteger depth, void (^visit)(NSString *path, uint64_t value)) {
    if (depth > 16) return;
    while (p < end) {
        uint64_t key = 0;
        if (!YMPBVarint(&p, end, &key)) return;
        uint64_t number = key >> 3;
        if (number == 0 || number > 536870911) return;
        NSString *fieldPath = path ? [NSString stringWithFormat:@"%@.%llu", path, number] : nil;
        switch (key & 7) {
            case 0: {
                uint64_t value = 0;
                if (!YMPBVarint(&p, end, &value)) return;
                visit(fieldPath, value);
                break;
            }
            case 1:
                if (end - p < 8) return;
                p += 8;
                break;
            case 5: {
                if (end - p < 4) return;
                uint32_t value = (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
                visit(fieldPath, value);
                p += 4;
                break;
            }
            case 2: {
                uint64_t length = 0;
                if (!YMPBVarint(&p, end, &length) || length > (uint64_t)(end - p)) return;
                if (length && !YMPBText(p, (size_t)length) && YMPBWalk(p, p + length, nil, depth + 1, nil)) YMPBNumbers(p, p + length, fieldPath, depth + 1, visit);
                p += length;
                break;
            }
            default:
                return;
        }
    }
}

// An element's serialized bytes.
static NSData *YMChatElementData(id element) {
    NSData *data = [element respondsToSelector:@selector(data)] ? [(GPBMessage *)element data] : nil;
    return [data isKindOfClass:NSData.class] && data.length ? data : nil;
}

static NSArray<NSArray<NSString *> *> *YMChatElementStrings(id element) {
    NSMutableArray<NSArray<NSString *> *> *strings = [NSMutableArray array];
    NSData *data = YMChatElementData(element);
    if (data) {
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

#pragma mark - Colors

// Super Chats' colors in the chat, by how much was paid, the least first:
// the message's, then its top's (0xAARRGGBB).
enum { kYMChatPaidSteps = 7 };
static const uint32_t kYMChatPaidColors[kYMChatPaidSteps][2] = {
    {0xFF1E88E5, 0xFF1565C0},   // blue
    {0xFF00E5FF, 0xFF00B8D4},   // light blue
    {0xFF1DE9B6, 0xFF00BFA5},   // green
    {0xFFFFCA28, 0xFFFFB300},   // yellow
    {0xFFF57C00, 0xFFE65100},   // orange
    {0xFFE91E63, 0xFFC2185B},   // magenta
    {0xFFE62117, 0xFFD00000},   // red
};

// A gift's: a pale purple.
static const uint32_t kYMChatGiftColor = 0xFFCDB4FF;

// Not a Super Chat, or one whose step can't be told.
static const NSInteger kYMChatNotPaid = -1;
static const NSInteger kYMChatPaidUnknown = -2;

static UIColor *YMChatColor(uint32_t argb) {
    return [UIColor colorWithRed:((argb >> 16) & 0xFF) / 255.0 green:((argb >> 8) & 0xFF) / 255.0 blue:(argb & 0xFF) / 255.0 alpha:1.0];
}

static UIColor *YMChatPaidColor(NSInteger step) {
    return step >= 0 && step < kYMChatPaidSteps ? YMChatColor(kYMChatPaidColors[step][0]) : nil;
}

// Which step's color a number is (0xAARRGGBB or 0xRRGGBBAA, maybe as a
// negative 32-bit one), or kYMChatNotPaid.
static NSInteger YMChatPaidStepOfNumber(uint64_t value) {
    if ((value >> 32) && (value >> 32) != 0xFFFFFFFF) return kYMChatNotPaid;
    uint32_t number = (uint32_t)value;
    for (NSInteger step = 0; step < kYMChatPaidSteps; step++) {
        for (int i = 0; i < 2; i++) {
            uint32_t argb = kYMChatPaidColors[step][i];
            if (number == argb || number == ((argb << 8) | 0xFF)) return step;
        }
    }
    return kYMChatNotPaid;
}

// The same for a color written out ("#1E88E5", "#FF1E88E5", "#1E88E5FF").
static NSInteger YMChatPaidStepOfHex(NSString *text) {
    if (![text hasPrefix:@"#"] || (text.length != 7 && text.length != 9)) return kYMChatNotPaid;
    unsigned long long value = 0;
    NSScanner *scanner = [NSScanner scannerWithString:[text substringFromIndex:1]];
    if (![scanner scanHexLongLong:&value] || !scanner.atEnd) return kYMChatNotPaid;
    return YMChatPaidStepOfNumber(text.length == 7 ? 0xFF000000ULL | value : value);
}

// A Super Chat's amount ("¥1,000", "$5.00", "1,000円", "5,00 €"): its step
// by that currency's steps, kYMChatPaidUnknown for a currency not known
// here, kYMChatNotPaid if it isn't an amount.
static NSInteger YMChatPaidStepOfAmount(NSString *text) {
    static NSRegularExpression *signFirst, *signAfter;
    static NSDictionary<NSString *, NSArray<NSNumber *> *> *steps;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        signFirst = [NSRegularExpression regularExpressionWithPattern:@"^([A-Z]{0,3}\\p{Sc}|[A-Z]{3})\\s?(\\d[\\d.,\\s]*)$" options:0 error:nil];
        signAfter = [NSRegularExpression regularExpressionWithPattern:@"^(\\d[\\d.,\\s]*?)\\s?(\\p{Sc}|円|[A-Z]{3})$" options:0 error:nil];
        NSArray<NSNumber *> *yen = @[@100, @200, @500, @1000, @2000, @5000, @10000];
        NSArray<NSNumber *> *dollar = @[@1, @2, @5, @10, @20, @50, @100];
        NSArray<NSNumber *> *won = @[@1000, @2000, @5000, @10000, @20000, @50000, @100000];
        steps = @{
            @"¥": yen, @"￥": yen, @"円": yen, @"JP¥": yen, @"JPY": yen,
            @"$": dollar, @"US$": dollar, @"USD": dollar, @"CA$": dollar, @"CAD": dollar, @"A$": dollar, @"AU$": dollar, @"AUD": dollar,
            @"NZ$": dollar, @"NZD": dollar, @"€": dollar, @"EUR": dollar, @"£": dollar, @"GBP": dollar,
            @"₩": won, @"KRW": won,
        };
    });
    text = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!text.length || text.length > 24) return kYMChatNotPaid;
    NSRange all = NSMakeRange(0, text.length);
    NSString *currency = nil, *number = nil;
    NSTextCheckingResult *match = [signFirst firstMatchInString:text options:0 range:all];
    if (match) {
        currency = [text substringWithRange:[match rangeAtIndex:1]];
        number = [text substringWithRange:[match rangeAtIndex:2]];
    } else if ((match = [signAfter firstMatchInString:text options:0 range:all])) {
        number = [text substringWithRange:[match rangeAtIndex:1]];
        currency = [text substringWithRange:[match rangeAtIndex:2]];
    } else {
        return kYMChatNotPaid;
    }
    NSArray<NSNumber *> *list = steps[currency];
    // A sign not known here is still money; letters not known here aren't.
    if (!list) return [currency rangeOfString:@"\\p{Sc}" options:NSRegularExpressionSearch].location != NSNotFound ? kYMChatPaidUnknown : kYMChatNotPaid;
    // Cents (".00", ",50") go; the other marks group the thousands.
    NSCharacterSet *marks = [NSCharacterSet characterSetWithCharactersInString:@".,"];
    number = [[number componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet] componentsJoinedByString:@""];
    NSRange mark = [number rangeOfCharacterFromSet:marks options:NSBackwardsSearch];
    if (mark.location != NSNotFound && number.length - mark.location - 1 <= 2) number = [number substringToIndex:mark.location];
    double amount = [[number componentsSeparatedByCharactersInSet:marks] componentsJoinedByString:@""].doubleValue;
    NSInteger step = 0;
    for (NSInteger i = 1; i < (NSInteger)list.count; i++) {
        if (amount >= list[i].doubleValue) step = i;
    }
    return step;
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
// reading out the name and the message, say). Amounts aren't it, nor labels
// starting with a name ("@name メンバー", a Super Chat's top).
static NSString *YMChatElementPick(NSArray<NSArray<NSString *> *> *strings, NSSet<NSString *> *known) {
    NSCharacterSet *spaces = NSCharacterSet.whitespaceAndNewlineCharacterSet;
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (NSString *name in known) [names addObject:name];
    for (NSArray<NSString *> *entry in strings) {
        NSString *text = [entry[1] stringByTrimmingCharactersInSet:spaces];
        if ([text hasPrefix:@"@"] && text.length > 1 && [text rangeOfCharacterFromSet:spaces].location == NSNotFound && ![names containsObject:text]) [names addObject:text];
    }
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    for (NSArray<NSString *> *entry in strings) {
        NSString *text = [entry[1] stringByTrimmingCharactersInSet:spaces];
        if (!text.length || [known containsObject:text] || [candidates containsObject:text] || YMChatIsNotMessage(text)) continue;
        if (YMChatPaidStepOfAmount(text) != kYMChatNotPaid) continue;
        BOOL labelled = NO;
        for (NSString *name in names) {
            if (name.length && text.length > name.length && [text hasPrefix:name] && [spaces characterIsMember:[text characterAtIndex:name.length]]) {
                labelled = YES;
                break;
            }
        }
        if (labelled) continue;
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
static NSUInteger sYMChatDumps, sYMChatUnreadLogged, sYMChatPictureDumps;
static NSMutableDictionary<NSString *, NSNumber *> *sYMChatDumpedKinds;
static NSString *sYMChatLastText;

// Whether to write down an item of this kind (its template): a couple of
// each kind, a dozen in all.
static BOOL YMChatMayDump(NSString *template) {
    if (sYMChatDumps >= 12) return NO;
    if (!sYMChatDumpedKinds) sYMChatDumpedKinds = [NSMutableDictionary dictionary];
    NSString *kind = template ?: @"?";
    NSUInteger had = sYMChatDumpedKinds[kind].unsignedIntegerValue;
    if (had >= 2) return NO;
    sYMChatDumpedKinds[kind] = @(had + 1);
    sYMChatDumps++;
    return YES;
}

static NSString *YMChatOneLine(NSString *text, NSUInteger limit) {
    static NSRegularExpression *spaces;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        spaces = [NSRegularExpression regularExpressionWithPattern:@"\\s+" options:0 error:nil];
    });
    text = [spaces stringByReplacingMatchesInString:text ?: @"" options:0 range:NSMakeRange(0, text.length) withTemplate:@" "];
    return text.length > limit ? [[text substringToIndex:limit] stringByAppendingString:@"…"] : text;
}

// A message as shown: one line, without the stand-ins for pictures (the
// pictures put in their places are marked otherwise).
static NSString *YMChatClean(NSString *text) {
    if (!text.length) return nil;
    text = YMChatWithoutStandIns(text);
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
// The message's attributed string (its text the content, field 1), and its
// attachment runs (pictures: where they go, and the picture), field 8.
static NSString *const kYMChatMessagePath = @".338620094.1.10.3";
static NSString *const kYMChatRunsPath = @".338620094.1.10.3.8.";
// A gift's template: what was sent ("金貨 を送信しました"), and its picture.
static NSString *const kYMChatGiftTextPath = @".413471385.1.1693.1.1";
static NSString *const kYMChatGiftPicturePath = @".413471385.1.1693.9.1.1";
// A Super Chat's template ("super_chat_item"): its amount ("¥500",
// "HK$15.00"), and its message, an attributed string as a text message's.
static NSString *const kYMChatPaidAmountPath = @".443499987.1.2.2";
static NSString *const kYMChatPaidTextPath = @".443499987.1.3.1";
static NSString *const kYMChatPaidMessagePath = @".443499987.1.3";
static NSString *const kYMChatPaidRunsPath = @".443499987.1.3.8.";

// The text of an attributed string with its pictures in their places,
// marked, their addresses added to `pictures`. A run's place is its start and
// length (fields 1 and 2), taken in UTF-16 units or else in characters, as
// long as that lands on the stand-ins in the text; else the stand-ins are
// taken in order. `report` (diagnostics) gets how it went.
static NSString *YMChatAttributedText(NSData *data, NSMutableArray<NSString *> *pictures, NSMutableString *report) {
    __block NSString *content = nil;
    NSMutableArray<NSDictionary *> *runs = [NSMutableArray array];
    const uint8_t *bytes = data.bytes;
    YMPBFields(bytes, bytes + data.length, ^(uint64_t number, __unused uint64_t value, const uint8_t *field, size_t length) {
        if (!field) return;
        if (number == 1 && !content) {
            content = [[NSString alloc] initWithBytes:field length:length encoding:NSUTF8StringEncoding];
        } else if (number == 8) {
            NSMutableDictionary<NSNumber *, NSNumber *> *numbers = [NSMutableDictionary dictionary];
            YMPBFields(field, field + length, ^(uint64_t runNumber, uint64_t runValue, const uint8_t *runField, __unused size_t runLength) {
                if (!runField) numbers[@(runNumber)] = @(runValue);
            });
            NSMutableArray<NSArray<NSString *> *> *strings = [NSMutableArray array];
            YMPBWalk(field, field + length, @"", 0, strings);
            NSMutableArray<NSString *> *urls = [NSMutableArray array];
            for (NSArray<NSString *> *entry in strings) [urls addObject:entry[1]];
            NSString *url = YMChatPickPicture(urls, kYMChatPictureWant);
            [runs addObject:@{@"start": numbers[@1] ?: @0, @"length": numbers[@2] ?: @0, @"numbers": numbers, @"url": url ?: @""}];
        }
    });
    if (!content.length) return nil;

    NSMutableArray<NSDictionary *> *drawn = [NSMutableArray array];
    for (NSDictionary *run in runs) {
        if ([run[@"url"] length]) [drawn addObject:run];
    }
    NSArray<NSValue *> *ranges = nil, *anyway = nil;
    NSString *how = nil;
    for (int characters = 0; characters < 2 && !ranges && drawn.count; characters++) {
        NSMutableArray<NSValue *> *candidate = [NSMutableArray array];
        BOOL fits = YES, onStandIns = YES;
        for (NSDictionary *run in drawn) {
            uint64_t start = [run[@"start"] unsignedLongLongValue], length = [run[@"length"] unsignedLongLongValue];
            if (start > content.length || length > content.length) {
                fits = NO;
                break;
            }
            NSUInteger from = characters ? YMChatUTF16Index(content, start) : (NSUInteger)start;
            NSUInteger to = characters ? YMChatUTF16Index(content, start + length) : (NSUInteger)(start + length);
            if (from == NSNotFound || to == NSNotFound || from > to || to > content.length) {
                fits = NO;
                break;
            }
            NSRange range = NSMakeRange(from, to - from);
            if (!YMChatAllStandIns(content, range)) onStandIns = NO;
            [candidate addObject:[NSValue valueWithRange:range]];
        }
        if (fits && onStandIns) {
            ranges = candidate;
            how = characters ? @"characters" : @"UTF-16 units";
        } else if (fits && !anyway) {
            anyway = candidate;
        }
    }
    if (!ranges && drawn.count) {
        NSArray<NSValue *> *standIns = YMChatStandInRanges(content);
        if (standIns.count == drawn.count) {
            ranges = standIns;
            how = @"stand-ins in order";
        }
    }
    if (!ranges && anyway) {
        ranges = anyway;
        how = @"UTF-16 units, not on stand-ins";
    }

    NSMutableString *text = [content mutableCopy];
    if (ranges) {
        // Along the text, none overlapping, put in from the end.
        NSMutableArray<NSNumber *> *order = [NSMutableArray array];
        for (NSUInteger i = 0; i < ranges.count; i++) [order addObject:@(i)];
        [order sortUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) {
            NSUInteger x = ranges[a.unsignedIntegerValue].rangeValue.location, y = ranges[b.unsignedIntegerValue].rangeValue.location;
            if (x != y) return x < y ? NSOrderedAscending : NSOrderedDescending;
            return [a compare:b];
        }];
        NSMutableArray<NSNumber *> *kept = [NSMutableArray array];
        NSUInteger reached = 0;
        for (NSNumber *i in order) {
            NSRange range = ranges[i.unsignedIntegerValue].rangeValue;
            if (range.location < reached) continue;
            [kept addObject:i];
            reached = NSMaxRange(range);
        }
        for (NSNumber *i in kept.reverseObjectEnumerator) [text replaceCharactersInRange:ranges[i.unsignedIntegerValue].rangeValue withString:YMChatPictureMark()];
        for (NSNumber *i in kept) [pictures addObject:drawn[i.unsignedIntegerValue][@"url"]];
    }

    if (report) {
        NSMutableArray<NSString *> *listed = [NSMutableArray array];
        for (NSDictionary *run in runs) {
            NSDictionary<NSNumber *, NSNumber *> *numbers = run[@"numbers"];
            NSMutableArray<NSString *> *fields = [NSMutableArray array];
            for (NSNumber *key in [numbers.allKeys sortedArrayUsingSelector:@selector(compare:)]) [fields addObject:[NSString stringWithFormat:@"%@:%@", key, numbers[key]]];
            [listed addObject:[NSString stringWithFormat:@"{%@} %@", [fields componentsJoinedByString:@" "], YMChatOneLine(run[@"url"], 90)]];
        }
        [report appendFormat:@"“%@” (%lu UTF-16 units) → “%@” by %@; %lu runs: %@", YMChatShowCodes(content), (unsigned long)content.length,
            YMChatShowCodes(text), how ?: @"nothing", (unsigned long)runs.count, [listed componentsJoinedByString:@" | "]];
    }
    return text;
}

// A message's text with its pictures, when it has any (or stand-ins): the
// attributed string at `messagePath`, its runs under `runsPath`.
static NSString *YMChatMessagePictures(id strung, NSArray<NSArray<NSString *> *> *strings, NSString *text, NSString *messagePath, NSString *runsPath, NSMutableArray<NSString *> *pictures) {
    BOOL hasRuns = NO;
    for (NSArray<NSString *> *entry in strings) {
        if ([entry[0] rangeOfString:runsPath].location != NSNotFound) {
            hasRuns = YES;
            break;
        }
    }
    if (!hasRuns && !YMChatStandInRanges(text).count) return text;
    NSData *data = YMChatElementData(strung);
    NSMutableArray<NSData *> *found = [NSMutableArray array];
    if (data) {
        const uint8_t *bytes = data.bytes;
        YMPBFind(bytes, bytes + data.length, @"", 0, messagePath, found);
    }
    NSMutableString *report = YMDiagIsArmed() && sYMChatPictureDumps < 5 ? [NSMutableString string] : nil;
    NSString *drawn = found.count ? YMChatAttributedText(found.firstObject, pictures, report) : nil;
    if (report) {
        sYMChatPictureDumps++;
        if (!found.count) [report appendFormat:@"no attributed string (%lu bytes); text “%@”", (unsigned long)data.length, YMChatShowCodes(text)];
        YMDiagLog(@"Chat message with pictures: %@", report);
    }
    return drawn ?: text;
}

// A gift: its picture, then what was sent ("金貨 を送信しました").
static NSString *YMChatGiftText(NSArray<NSArray<NSString *> *> *strings, NSMutableArray<NSString *> *pictures) {
    NSString *said = nil;
    NSMutableArray<NSString *> *urls = [NSMutableArray array];
    for (NSArray<NSString *> *entry in strings) {
        if (!said && [entry[0] hasSuffix:kYMChatGiftTextPath]) said = entry[1];
        else if ([entry[0] hasSuffix:kYMChatGiftPicturePath]) [urls addObject:entry[1]];
    }
    said = [said stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSString *url = YMChatPickPicture(urls, kYMChatPictureWant);
    if (!url) return said.length ? said : nil;
    [pictures addObject:url];
    return said.length ? [NSString stringWithFormat:@"%@ %@", YMChatPictureMark(), said] : YMChatPictureMark();
}

// Whether an element is a Super Chat, and its step: that of the first of
// their colors among its numbers (or written out), else its amount's;
// kYMChatPaidUnknown when it is one (by its amount or its name) whose step
// can't be told, kYMChatNotPaid when it isn't. Its amount as written, if it
// has one.
static NSInteger YMChatPaidStep(id strung, NSArray<NSArray<NSString *> *> *strings, NSString *template, NSString **amount) {
    __block NSInteger step = kYMChatNotPaid;
    NSData *data = YMChatElementData(strung);
    if (data) {
        const uint8_t *bytes = data.bytes;
        YMPBNumbers(bytes, bytes + data.length, nil, 0, ^(__unused NSString *path, uint64_t value) {
            if (step == kYMChatNotPaid) step = YMChatPaidStepOfNumber(value);
        });
    }
    NSInteger byAmount = kYMChatNotPaid;
    for (NSArray<NSString *> *entry in strings) {
        NSString *text = [entry[1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (step == kYMChatNotPaid) step = YMChatPaidStepOfHex(text);
        if (!*amount) {
            NSInteger found = YMChatPaidStepOfAmount(text);
            if (found != kYMChatNotPaid) {
                *amount = text;
                byAmount = found;
            }
        }
    }
    if (step >= 0) return step;
    if (*amount) return byAmount;
    NSString *name = template.lowercaseString;
    return [name containsString:@"paid"] || [name containsString:@"super_chat"] ? kYMChatPaidUnknown : kYMChatNotPaid;
}

// A Super Chat as it flows: its amount first ("¥500 ありがとう"), or the
// amount alone when it says nothing.
static NSString *YMChatWithAmount(NSString *amount, NSString *text) {
    amount = [amount stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!amount.length) return text;
    return text.length ? [NSString stringWithFormat:@"%@ %@", amount, text] : amount;
}

// The message in an add-item action: @{id, text, usec}, any of them possibly
// missing; nil if the action adds no message.
static NSDictionary *YMChatReadMessage(id action) {
    id add = YMChatAddAction(action);
    id item = YMChatField(add, @"item");
    NSMutableDictionary *message = [NSMutableDictionary dictionary];

    // The classic renderers: a text message, a Super Chat.
    id textRenderer = YMChatField(item, @"liveChatTextMessageRenderer")
        ?: YMChatExtension(item, @"YTILiveChatItemRendererRoot", @"liveChatTextMessageRenderer");
    id paidRenderer = textRenderer ? nil : (YMChatField(item, @"liveChatPaidMessageRenderer")
        ?: YMChatExtension(item, @"YTILiveChatPaidMessageRendererRoot", @"liveChatPaidMessageRenderer"));
    id renderer = textRenderer ?: paidRenderer;
    if (renderer) {
        NSString *messageID = YMChatField(renderer, @"id_p");
        if ([messageID isKindOfClass:NSString.class] && messageID.length) message[@"id"] = messageID;
        NSMutableArray<NSString *> *pictures = [NSMutableArray array];
        NSString *text = YMChatClean(YMChatTextWithPictures(YMChatField(renderer, @"message"), pictures));
        if (paidRenderer) {
            // In its color in the chat (else by its amount), its amount first.
            NSString *amount = YMChatClean(YMChatText(YMChatField(paidRenderer, @"purchaseAmountText")));
            NSInteger step = YMChatPaidStepOfNumber(YMChatNumberField(paidRenderer, @"bodyBackgroundColor"));
            if (step == kYMChatNotPaid) step = YMChatPaidStepOfNumber(YMChatNumberField(paidRenderer, @"headerBackgroundColor"));
            if (step == kYMChatNotPaid && amount) step = YMChatPaidStepOfAmount(amount);
            text = YMChatWithAmount(amount, text);
            UIColor *color = YMChatPaidColor(step);
            if (color) message[@"color"] = color;
        }
        if (text) {
            message[@"text"] = text;
            if (pictures.count) message[@"pictures"] = pictures;
        }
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
    NSString *template = nil, *author = nil, *text = nil, *paidAmount = nil, *paidText = nil;
    for (NSArray<NSString *> *entry in strings) {
        NSString *path = entry[0];
        if (!template && [path hasSuffix:kYMChatTemplatePath]) template = entry[1];
        else if (!author && [path hasSuffix:kYMChatAuthorPath]) author = entry[1];
        else if (!text && [path hasSuffix:kYMChatTextPath]) text = entry[1];
        else if (!paidAmount && [path hasSuffix:kYMChatPaidAmountPath]) paidAmount = entry[1];
        else if (!paidText && [path hasSuffix:kYMChatPaidTextPath]) paidText = entry[1];
    }
    BOOL textMessage = [template hasPrefix:@"live_chat_text_message"];
    BOOL gift = [template hasPrefix:@"gift_message_view_model"];
    NSString *amount = nil;
    NSInteger paid = textMessage || gift ? kYMChatNotPaid : YMChatPaidStep(strung, strings, template, &amount);
    BOOL superChat = paid != kYMChatNotPaid;
    // A Super Chat whose amount is where theirs is: its message is where
    // theirs is too, or it says nothing. Others are read as before.
    BOOL paidItem = superChat && [paidAmount stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].length;
    if (paidItem) amount = paidAmount;
    // Pictures: a gift's, and the channel emoji in a message (a Super Chat's
    // too).
    NSMutableArray<NSString *> *pictures = [NSMutableArray array];
    if (gift) text = YMChatGiftText(strings, pictures);
    else if (paidItem) text = paidText ? YMChatMessagePictures(strung, strings, paidText, kYMChatPaidMessagePath, kYMChatPaidRunsPath, pictures) : nil;
    else if ((textMessage || superChat) && text) text = YMChatMessagePictures(strung, strings, text, kYMChatMessagePath, kYMChatRunsPath, pictures);
    if (!paidItem && ((!textMessage && !gift && !superChat) || !text)) {
        NSString *name = [author stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (name.length) [known addObject:name];
        text = YMChatElementPick(strings, known);
        [pictures removeAllObjects];
    }
    // A Super Chat: its amount first, or alone when it says nothing.
    text = YMChatClean(text);
    if (superChat) text = YMChatWithAmount(YMChatClean(amount), text);
    if (text) {
        message[@"text"] = text;
        if (pictures.count) message[@"pictures"] = pictures;
    }
    UIColor *color = gift ? YMChatColor(kYMChatGiftColor) : YMChatPaidColor(paid);
    if (color) message[@"color"] = color;

    // Other kinds of items (Super Chats, memberships…), to learn their shape:
    // their strings, and the numbers that may be colors (0xFF……), with where
    // they are.
    if (YMDiagIsArmed() && !textMessage && YMChatMayDump(template)) {
        NSMutableArray<NSString *> *listed = [NSMutableArray array];
        for (NSArray<NSString *> *entry in strings) [listed addObject:[NSString stringWithFormat:@"%@=“%@”", entry[0], YMChatOneLine(entry[1], 120)]];
        NSMutableArray<NSString *> *colors = [NSMutableArray array];
        NSData *data = YMChatElementData(strung);
        if (data) {
            const uint8_t *bytes = data.bytes;
            YMPBNumbers(bytes, bytes + data.length, @"", 0, ^(NSString *path, uint64_t value) {
                uint32_t low = (uint32_t)value;
                BOOL fits = !(value >> 32) || (value >> 32) == 0xFFFFFFFF;
                if (fits && colors.count < 24 && ((low >> 24) == 0xFF || YMChatPaidStepOfNumber(value) != kYMChatNotPaid)) [colors addObject:[NSString stringWithFormat:@"%@=%08X", path, low]];
            });
        }
        YMDiagLog(@"Chat item “%@” (element %@) picked “%@” from %lu strings: %@ · Super Chat step %ld, amount “%@” · colors: %@", template ?: @"?",
            element ? @"read" : @"not reached", text ?: @"(nothing)", (unsigned long)strings.count, [listed componentsJoinedByString:@" | "],
            (long)paid, amount ?: @"-", colors.count ? [colors componentsJoinedByString:@" "] : @"-");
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

// Chat authors' handles and channel ids, noted before YouTube makes the
// chat's rows, so ChannelName.x can show their channel names there.
static void YMChatNoteAuthors(NSArray *actions, NSUInteger depth) {
    for (id action in actions) {
        id replay = YMChatExtension(action, @"YTIReplayChatItemAction", @"replayChatItemAction") ?: YMChatField(action, @"replayChatItemAction");
        NSArray *inner = YMChatField(replay, @"actionsArray");
        if ([inner isKindOfClass:NSArray.class]) {
            if (depth < 2) YMChatNoteAuthors(inner, depth + 1);
            continue;
        }
        id item = YMChatField(YMChatAddAction(action), @"item");
        id renderer = YMChatField(item, @"liveChatTextMessageRenderer")
            ?: YMChatExtension(item, @"YTILiveChatItemRendererRoot", @"liveChatTextMessageRenderer")
            ?: YMChatField(item, @"liveChatPaidMessageRenderer")
            ?: YMChatExtension(item, @"YTILiveChatPaidMessageRendererRoot", @"liveChatPaidMessageRenderer");
        if (renderer) {
            YMChannelNameNoteChatAuthor(YMChatText(YMChatField(renderer, @"authorName")), YMChatField(renderer, @"authorExternalChannelId"));
            continue;
        }
        id element = YMChatField(item, @"elementRenderer");
        NSString *channelID = YMChatField(YMChatField(element, @"compatibilityOptions"), @"liveChatAuthorExternalChannelId");
        if (![channelID isKindOfClass:NSString.class] || !channelID.length) continue;
        // Where a text message has the author, else the first string that's
        // only a handle (gifts, memberships…).
        NSArray<NSArray<NSString *> *> *strings = YMChatElementStrings(element);
        NSString *handle = nil;
        for (NSArray<NSString *> *entry in strings) {
            if ([entry[0] hasSuffix:kYMChatAuthorPath]) {
                handle = entry[1];
                break;
            }
        }
        for (NSArray<NSString *> *entry in handle ? @[] : strings) {
            NSString *text = [entry[1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if ([text hasPrefix:@"@"] && text.length > 3 && text.length <= 31 && [text rangeOfCharacterFromSet:NSCharacterSet.whitespaceCharacterSet].location == NSNotFound) {
                handle = text;
                break;
            }
        }
        if (handle) YMChannelNameNoteChatAuthor(handle, channelID);
    }
}

#pragma mark - Loading the pictures

// Posted (main thread) with a picture's address when it has come in.
static NSString *const kYMChatPictureLoaded = @"YMChatPictureLoaded";

static NSCache<NSString *, UIImage *> *YMChatPictureCache(void) {
    static NSCache *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [[NSCache alloc] init];
        cache.countLimit = 300;
    });
    return cache;
}

static UIImage *YMChatPicture(NSString *url) {
    return url.length ? [YMChatPictureCache() objectForKey:url] : nil;
}

// Being loaded, and those that couldn't be (until the chat loads again).
// Main thread only.
static NSMutableSet<NSString *> *sYMChatPicturesLoading, *sYMChatPicturesFailed;

// Decoded now, off the main thread, no bigger than it's ever drawn.
static UIImage *YMChatDecodedPicture(UIImage *image) {
    CGFloat width = image.size.width * image.scale, height = image.size.height * image.scale;
    if (width < 1 || height < 1) return nil;
    CGFloat factor = MIN(1.0, kYMChatPicturePixels / MAX(width, height));
    CGSize size = CGSizeMake(MAX(1.0, round(width * factor)), MAX(1.0, round(height * factor)));
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.scale = 1;
    format.opaque = NO;
    return [[[UIGraphicsImageRenderer alloc] initWithSize:size format:format] imageWithActions:^(__unused UIGraphicsImageRendererContext *context) {
        [image drawInRect:CGRectMake(0, 0, size.width, size.height)];
    }];
}

// Loads a picture once (the comments showing it are told when it's in).
static void YMChatLoadPicture(NSString *url) {
    if (!url.length || YMChatPicture(url)) return;
    if (!sYMChatPicturesLoading) sYMChatPicturesLoading = [NSMutableSet set];
    if (!sYMChatPicturesFailed) sYMChatPicturesFailed = [NSMutableSet set];
    if ([sYMChatPicturesLoading containsObject:url] || [sYMChatPicturesFailed containsObject:url]) return;
    NSURL *address = [NSURL URLWithString:url];
    if (!address) return;
    [sYMChatPicturesLoading addObject:url];
    [[NSURLSession.sharedSession dataTaskWithURL:address completionHandler:^(NSData *data, __unused NSURLResponse *response, NSError *error) {
        UIImage *loaded = data.length ? [UIImage imageWithData:data] : nil;
        UIImage *picture = loaded ? YMChatDecodedPicture(loaded) : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            [sYMChatPicturesLoading removeObject:url];
            if (!picture) {
                if (sYMChatPicturesFailed.count > 500) [sYMChatPicturesFailed removeAllObjects];
                [sYMChatPicturesFailed addObject:url];
                if (YMDiagIsArmed()) YMDiagLog(@"Chat picture not loaded (%@): %@", error.localizedDescription ?: @"not a picture", YMChatOneLine(url, 120));
                return;
            }
            [YMChatPictureCache() setObject:picture forKey:url];
            [NSNotificationCenter.defaultCenter postNotificationName:kYMChatPictureLoaded object:url];
        });
    }] resume];
}

#pragma mark - The view

@interface YMChatComment : NSObject
@property (nonatomic, copy) NSString *text;
@property (nonatomic, copy) NSArray<NSString *> *pictures; // in the order of their marks in the text
@property (nonatomic, strong) UIColor *color;          // the letters' (nil: white)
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
// Live: @[text, @(when it was sent, epoch seconds), pictures, color or null],
// oldest first, and up to when (sent) they've been shown.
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
- (void)addComment:(NSString *)text pictures:(NSArray<NSString *> *)pictures color:(UIColor *)color;
- (void)addLiveComment:(NSString *)text pictures:(NSArray<NSString *> *)pictures color:(UIColor *)color sentAt:(NSTimeInterval)sent history:(BOOL)history;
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
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(ymPictureLoaded:) name:kYMChatPictureLoaded object:nil];
    }
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [_link invalidate];
}

// A picture came in: the comments with it are drawn again (as wide as before,
// its place having been kept).
- (void)ymPictureLoaded:(NSNotification *)note {
    NSString *url = note.object;
    for (YMChatComment *comment in self.comments) {
        if ([comment.pictures containsObject:url]) [self drawComment:comment];
    }
    for (YMChatComment *comment in self.pending) {
        if ([comment.pictures containsObject:url]) [self drawComment:comment];
    }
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

// White letters (a gift's or a Super Chat's in its color) with a black shadow
// straight under them (no offset), at full strength, spreading out around
// them so they read on any picture. Pictures (channel emoji, gifts) go in
// squares as tall as a line, left empty until they've come in (the comment
// is drawn again then, as wide).
- (void)drawComment:(YMChatComment *)comment {
    CGFloat fontSize = [self commentFontSize];
    UIFont *font = [UIFont boldSystemFontOfSize:fontSize];
    CGFloat blur = MAX(2.0, round(fontSize * 0.2));
    NSMutableDictionary *fill = [@{NSFontAttributeName: font, NSForegroundColorAttributeName: comment.color ?: UIColor.whiteColor} mutableCopy];
    NSArray<NSString *> *parts = [comment.text componentsSeparatedByString:YMChatPictureMark()];
    NSArray<NSString *> *pictures = comment.pictures;
    for (NSString *url in pictures) YMChatLoadPicture(url);
    CGFloat side = ceil(font.lineHeight);
    CGFloat lineHeight = side, width = 0;
    NSMutableArray<NSNumber *> *widths = [NSMutableArray arrayWithCapacity:parts.count];
    for (NSUInteger i = 0; i < parts.count; i++) {
        CGSize size = parts[i].length ? [parts[i] sizeWithAttributes:fill] : CGSizeZero;
        lineHeight = MAX(lineHeight, ceil(size.height));
        [widths addObject:@(size.width)];
        width += size.width + (i + 1 < parts.count ? side : 0.0);
    }
    NSShadow *drop = [[NSShadow alloc] init];
    drop.shadowOffset = CGSizeZero;
    drop.shadowBlurRadius = blur;
    drop.shadowColor = UIColor.blackColor;
    fill[NSShadowAttributeName] = drop;
    CGFloat pad = ceil(blur * 1.5) + 1.0;
    CGSize imageSize = CGSizeMake(ceil(width) + pad * 2.0, lineHeight + pad * 2.0);
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:imageSize];
    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGFloat x = pad;
        for (NSUInteger i = 0; i < parts.count; i++) {
            if (parts[i].length) [parts[i] drawAtPoint:CGPointMake(x, pad) withAttributes:fill];
            x += widths[i].doubleValue;
            if (i + 1 >= parts.count) break;
            UIImage *picture = i < pictures.count ? YMChatPicture(pictures[i]) : nil;
            if (picture.size.width > 0 && picture.size.height > 0) {
                CGFloat factor = MIN(side / picture.size.width, side / picture.size.height);
                CGSize drawn = CGSizeMake(picture.size.width * factor, picture.size.height * factor);
                CGRect frame = CGRectMake(x + (side - drawn.width) / 2.0, pad + (lineHeight - drawn.height) / 2.0, drawn.width, drawn.height);
                CGContextSaveGState(context.CGContext);
                CGContextSetShadowWithColor(context.CGContext, CGSizeZero, blur / 2.0, [UIColor colorWithWhite:0 alpha:0.6].CGColor);
                [picture drawInRect:frame];
                CGContextRestoreGState(context.CGContext);
            }
            x += side;
        }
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

- (void)queueText:(NSString *)text pictures:(NSArray<NSString *> *)pictures color:(UIColor *)color {
    if (text.length > kYMChatMaxLength) text = [[text substringToIndex:kYMChatMaxLength] stringByAppendingString:@"…"];
    YMChatComment *comment = [[YMChatComment alloc] init];
    comment.text = text;
    comment.pictures = pictures.count ? pictures : nil;
    comment.color = color;
    comment.start = self.clock;   // when it was queued, until it starts
    [self drawComment:comment];
    [self.pending addObject:comment];
    // Too many at once (a burst after a seek, a busy chat): the oldest go.
    while (self.pending.count > kYMChatMaxPending) [self.pending removeObjectAtIndex:0];
}

- (void)addComment:(NSString *)text pictures:(NSArray<NSString *> *)pictures color:(UIColor *)color {
    [self queueText:text pictures:pictures color:color];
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
- (void)addLiveComment:(NSString *)text pictures:(NSArray<NSString *> *)pictures color:(UIColor *)color sentAt:(NSTimeInterval)sent history:(BOOL)history {
    if (!history) {
        // How late messages come in, from the recent ones (the middle one,
        // so one held up doesn't count for much).
        [self.lateness addObject:@(NSDate.date.timeIntervalSince1970 - sent)];
        while (self.lateness.count > 40) [self.lateness removeObjectAtIndex:0];
        NSArray<NSNumber *> *sorted = [self.lateness sortedArrayUsingSelector:@selector(compare:)];
        self.late = MIN(MAX(sorted[sorted.count / 2].doubleValue, 0.0), 30.0);
    }
    [self.heard insertObject:@[text, @(sent), pictures ?: @[], color ?: (id)NSNull.null] atIndex:[self heardIndexAfter:sent]];
    NSTimeInterval newest = [self.heard.lastObject[1] doubleValue];
    while (self.heard.count > kYMChatMaxKept || (self.heard.count && newest - [self.heard[0][1] doubleValue] > kYMChatKeepFor)) [self.heard removeObjectAtIndex:0];
    // Came in after its moment had been shown, with the video at that
    // moment still (as at the live edge): it goes now.
    if (!history && self.shownUpTo > 0 && sent <= self.shownUpTo && self.shownUpTo - sent < kYMChatLateGrace) [self queueText:text pictures:pictures color:color];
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
        [self queueText:entry[0] pictures:entry[2] color:entry[3] == NSNull.null ? nil : entry[3]];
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

// The player says it's paused (3 playing, 4 paused; others are loading,
// stalled or ended, told by the video's time standing still).
- (BOOL)ymPlayerPaused {
    YTPlayerViewController *player = sYMChatPlayer;
    return [player respondsToSelector:@selector(playerState)] && player.playerState == 4;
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
    // While the video stands still (paused, loading), so do the comments: at
    // once when it's paused (also when ticking starts again, going into the
    // mini player and back), else once its time stops moving (it moves in
    // steps, so only after a moment).
    YTSingleVideoController *video = sYMChatPlayer.activeVideo;
    double mediaTime = [video respondsToSelector:@selector(currentVideoTime)] ? [video currentVideoTime].time : -1;
    if (mediaTime != self.lastMediaTime) {
        // A replay sought elsewhere: what's on screen is from another moment
        // (a live stream's going back is told by showHeard).
        if (!self.heard.count && mediaTime >= 0 && self.lastMediaTime > 0 && fabs(mediaTime - self.lastMediaTime) > 2.0) [self clearScreen];
        self.lastMediaTime = mediaTime;
        self.mediaMovedAt = now;
    }
    if (![self ymPlayerPaused] && (mediaTime < 0 || now - self.mediaMovedAt < 0.75)) self.clock += step;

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

// history: what a chat hands over first, what was said before it opened (for
// a replay, before the moment in the video it opened at).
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
        // Its pictures loaded ahead, to be in by the time it goes up.
        NSArray<NSString *> *pictures = message[@"pictures"];
        if (replay) {
            // What a replay's chat hands over first (as it starts, its panel
            // being opened, say) was said before this moment in the video:
            // gone by already, flowed or not, so it doesn't go up now.
            if (history) {
                counts.history++;
                continue;
            }
            for (NSString *url in pictures) YMChatLoadPicture(url);
            [view addComment:text pictures:pictures color:message[@"color"]];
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
        for (NSString *url in pictures) YMChatLoadPicture(url);
        [view addLiveComment:text pictures:pictures color:message[@"color"] sentAt:sent history:history];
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

#pragma mark - Diagnostics: where a replay's chat starts from

// A replay's chat runs only once its panel opens: the panel hands the data
// source a chat renderer, carrying the continuation the chat loads from. To
// start it without the panel, that renderer (or what it's made from) has to
// be found before then. This walks what the watch page holds, by strong
// references only (calling nothing on what it meets but -description on a
// few protobuf messages), and logs where chat renderers sit, which messages
// mention live chat and where in them, the chat-named objects met, and their
// chat methods. It runs a while after a video starts, and as the panel opens.

static const NSUInteger kYMChatSearchMaxObjects = 5000;
static const NSUInteger kYMChatSearchMaxDepth = 7;
static const NSUInteger kYMChatSearchMaxRead = 24;
static const NSUInteger kYMChatSearchMaxNoted = 25;
// The video searched a while after it started, and the one searched as its
// chat panel opened (once each).
static NSString *sYMChatSearchedVideo;
static NSString *sYMChatSearchedOpening;

// Classes whose insides aren't searched (system, UI and library plumbing).
static BOOL YMChatSearchSkips(const char *name) {
    static const char *prefixes[] = {"UI", "CA", "NS", "CF", "AV", "OS_", "_", "MTL", "Fig", "WK", "AS", "GPB", "GTM"};
    if (!name) return YES;
    for (size_t i = 0; i < sizeof(prefixes) / sizeof(prefixes[0]); i++) {
        if (strncmp(name, prefixes[i], strlen(prefixes[i])) == 0) return YES;
    }
    return NO;
}

// Whether a class keeps the ivar at this offset (from the start of the class's
// own ivars) strongly, going by its ivar layout: bytes of words skipped (high
// nibble) then words kept (low nibble), up to a zero byte.
static BOOL YMChatLayoutKeeps(const uint8_t *layout, ptrdiff_t offset) {
    ptrdiff_t index = 0, wanted = offset / (ptrdiff_t)sizeof(void *);
    uint8_t byte;
    while ((byte = *layout++)) {
        index += byte >> 4;
        if (index > wanted) return NO;
        index += byte & 0x0F;
        if (index > wanted) return YES;
    }
    return NO;
}

// What an object keeps strongly: a collection's first items, or the object
// ivars its own (non-system) classes keep strongly.
static void YMChatSearchChildren(id object, void (^visit)(id child, NSString *step)) {
    @try {
        if ([object isKindOfClass:NSDictionary.class]) {
            NSUInteger n = 0;
            for (id key in (NSDictionary *)object) {
                if (n++ >= 40) break;
                visit(((NSDictionary *)object)[key], [NSString stringWithFormat:@"[%@]", YMChatOneLine([key description], 40)]);
            }
            return;
        }
        if ([object isKindOfClass:NSArray.class] || [object isKindOfClass:NSSet.class] || [object isKindOfClass:NSOrderedSet.class]) {
            NSUInteger n = 0;
            for (id item in object) {
                if (n >= 40) break;
                visit(item, [NSString stringWithFormat:@"[%lu]", (unsigned long)n++]);
            }
            return;
        }
    } @catch (NSException *exception) {
        return;
    }
    for (Class cls = [object class]; cls && !YMChatSearchSkips(class_getName(cls)); cls = class_getSuperclass(cls)) {
        const uint8_t *layout = class_getIvarLayout(cls);
        if (!layout) continue;
        Class superclass = class_getSuperclass(cls);
        ptrdiff_t start = superclass ? (ptrdiff_t)class_getInstanceSize(superclass) : 0;
        unsigned count = 0;
        Ivar *ivars = class_copyIvarList(cls, &count);
        // The layout counts from where the class's own ivars start (rounded
        // up to a word): a class whose first ivar isn't where expected is
        // left alone rather than risk reading a word that isn't kept.
        ptrdiff_t word = (ptrdiff_t)sizeof(void *), first = PTRDIFF_MAX;
        for (unsigned i = 0; i < count; i++) first = MIN(first, ivar_getOffset(ivars[i]));
        if (count && (first + word - 1) / word * word != start) count = 0;
        for (unsigned i = 0; i < count; i++) {
            const char *type = ivar_getTypeEncoding(ivars[i]);
            if (!type || type[0] != '@' || type[1] == '?') continue;
            ptrdiff_t offset = ivar_getOffset(ivars[i]) - start;
            if (offset < 0 || !YMChatLayoutKeeps(layout, offset)) continue;
            id child = object_getIvar(object, ivars[i]);
            const char *ivarName = ivar_getName(ivars[i]);
            if (child) visit(child, ivarName ? @(ivarName) : @"?");
        }
        free(ivars);
    }
}

// Where in a protobuf message's description a text shows up: the fields
// around it and its line, for its first few places.
static NSArray<NSString *> *YMChatSearchPlaces(NSString *text, NSString *needle, NSUInteger most) {
    NSMutableOrderedSet<NSString *> *places = [NSMutableOrderedSet orderedSet];
    NSRange next = needle.length ? [text rangeOfString:needle] : NSMakeRange(NSNotFound, 0);
    if (next.location == NSNotFound) return @[];
    NSUInteger length = text.length;
    unichar *chars = malloc(length * sizeof(unichar));
    if (!chars) return @[];
    [text getCharacters:chars range:NSMakeRange(0, length)];
    NSMutableArray<NSString *> *fields = [NSMutableArray array];
    NSUInteger lineStart = 0;
    BOOL quoted = NO;
    for (NSUInteger i = 0; i < length && next.location != NSNotFound && places.count < most; i++) {
        if (i >= next.location) {
            NSUInteger lineEnd = i;
            while (lineEnd < length && chars[lineEnd] != '\n') lineEnd++;
            NSString *line = [[NSString stringWithCharacters:chars + lineStart length:lineEnd - lineStart] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
            NSMutableArray<NSString *> *named = [NSMutableArray array];
            for (NSString *field in fields) if (field.length && ![field hasPrefix:@"<"]) [named addObject:field];
            [named addObject:YMChatOneLine(line, 90)];
            [places addObject:[named componentsJoinedByString:@" › "]];
            NSUInteger from = MAX(i, NSMaxRange(next));
            next = from < length ? [text rangeOfString:needle options:0 range:NSMakeRange(from, length - from)] : NSMakeRange(NSNotFound, 0);
        }
        unichar c = chars[i];
        if (quoted) {
            if (c == '\\') i++;
            else if (c == '"') quoted = NO;
            continue;
        }
        if (c == '"') quoted = YES;
        else if (c == '\n') lineStart = i + 1;
        else if (c == '{') {
            NSString *field = [[NSString stringWithCharacters:chars + lineStart length:i - lineStart] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
            [fields addObject:field];
        } else if (c == '}' && fields.count) [fields removeLastObject];
    }
    free(chars);
    return places.array;
}

// The start of the continuation in a chat renderer's description.
static NSString *YMChatContinuationIn(NSString *text) {
    NSRange start = text ? [text rangeOfString:@"continuation: \""] : NSMakeRange(NSNotFound, 0);
    if (start.location == NSNotFound) return nil;
    NSUInteger from = NSMaxRange(start);
    NSRange end = [text rangeOfString:@"\"" options:0 range:NSMakeRange(from, text.length - from)];
    if (end.location == NSNotFound || end.location - from < 16) return nil;
    return [text substringWithRange:NSMakeRange(from, MIN(end.location - from, (NSUInteger)48))];
}

// A class's own methods about chat or engagement panels.
static NSString *YMChatMethodsAbout(Class cls) {
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    unsigned count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    for (unsigned i = 0; i < count && names.count < 30; i++) {
        NSString *name = NSStringFromSelector(method_getName(methods[i]));
        if ([name rangeOfString:@"chat" options:NSCaseInsensitiveSearch].location != NSNotFound
            || [name rangeOfString:@"engagementPanel" options:NSCaseInsensitiveSearch].location != NSNotFound) [names addObject:name];
    }
    free(methods);
    return names.count ? [names componentsJoinedByString:@", "] : nil;
}

// A class's own methods: all, or only those making something (init…, new…,
// …With…).
static NSString *YMChatMethodNames(Class cls, BOOL onlyMaking, NSUInteger most) {
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    unsigned count = 0;
    Method *methods = cls ? class_copyMethodList(cls, &count) : NULL;
    for (unsigned i = 0; i < count && names.count < most; i++) {
        NSString *name = NSStringFromSelector(method_getName(methods[i]));
        if (onlyMaking && ![name hasPrefix:@"init"] && ![name hasPrefix:@"new"] && ![name containsString:@"With"]) continue;
        [names addObject:name];
    }
    if (methods) free(methods);
    return names.count ? [names componentsJoinedByString:@", "] : @"-";
}

// A class's own ivars, with the class of the objects ones.
static NSString *YMChatIvarNames(Class cls, NSUInteger most) {
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    unsigned count = 0;
    Ivar *ivars = cls ? class_copyIvarList(cls, &count) : NULL;
    for (unsigned i = 0; i < count && names.count < most; i++) {
        const char *name = ivar_getName(ivars[i]), *type = ivar_getTypeEncoding(ivars[i]);
        NSString *typeText = type ? @(type) : @"?";
        if ([typeText hasPrefix:@"@\""]) typeText = [typeText substringWithRange:NSMakeRange(2, (NSUInteger)MAX((NSInteger)typeText.length - 3, 0))];
        [names addObject:[NSString stringWithFormat:@"%s:%@", name ?: "?", typeText]];
    }
    if (ivars) free(ivars);
    return names.count ? [names componentsJoinedByString:@", "] : @"-";
}

// How the chat panel is made (once): what the classes that make it or start
// its chat can do, how they're made, and what they keep.
static void YMChatLogMaking(void) {
    static BOOL logged;
    if (logged) return;
    logged = YES;
    NSArray<NSString *> *whole = @[@"YTMainAppEngagementPanelContentViewControllerFactory", @"YTMainAppEngagementPanelContentViewControllerHandler",
        @"YCHLiveChatController", @"YTEngagementPanelViewControllerManager"];
    NSArray<NSString *> *making = @[@"YTLiveChatViewController", @"YCHLiveChatDataSource", @"YTEngagementPanelViewControllerImpl", @"YCHLiveChatReplayHandler"];
    for (NSString *name in [whole arrayByAddingObjectsFromArray:making]) {
        Class cls = objc_getClass(name.UTF8String);
        if (!cls) {
            YMDiagLog(@"Chat making: no %@", name);
            continue;
        }
        BOOL all = [whole containsObject:name];
        YMDiagLog(@"Chat making: %@ (from %@) %@ %@; the class can %@; keeps %@", name, NSStringFromClass(class_getSuperclass(cls)),
            all ? @"can" : @"is made with", YMChatMethodNames(cls, !all, all ? 80 : 20),
            YMChatMethodNames(object_getClass(cls), NO, 20), YMChatIvarNames(cls, 50));
    }
}

static void YMChatAddSearchStart(NSMutableArray *starts, NSMutableArray<NSString *> *names, id object, NSString *name) {
    if (!object || [starts indexOfObjectIdenticalTo:object] != NSNotFound) return;
    [starts addObject:object];
    [names addObject:[NSString stringWithFormat:@"%@(%@)", name, NSStringFromClass([object class])]];
}

// A controller, those above it, and every controller under the topmost
// watch page one above it.
static void YMChatAddSearchControllers(NSMutableArray *starts, NSMutableArray<NSString *> *names, UIViewController *from, NSString *label) {
    if (!from) return;
    YMChatAddSearchStart(starts, names, from, label);
    UIViewController *top = nil;
    NSUInteger up = 0;
    for (UIViewController *vc = from.parentViewController; vc && up < 12; vc = vc.parentViewController) {
        YMChatAddSearchStart(starts, names, vc, [NSString stringWithFormat:@"%@↑%lu", label, (unsigned long)++up]);
        if ([NSStringFromClass(vc.class) hasPrefix:@"YTWatch"]) top = vc;
    }
    if (!top) return;
    NSMutableArray<UIViewController *> *below = [top.childViewControllers mutableCopy];
    for (NSUInteger i = 0; i < below.count && i < 200 && starts.count < 90; i++) {
        UIViewController *vc = below[i];
        YMChatAddSearchStart(starts, names, vc, @"watch child");
        [below addObjectsFromArray:vc.childViewControllers];
        if (vc.presentedViewController) [below addObject:vc.presentedViewController];
    }
}

static void YMChatSearchForReplay(NSString *when, NSArray *starts, NSArray<NSString *> *startNames, id loaded) {
    Class messageClass = objc_getClass("GPBMessage");
    Class rendererClass = objc_getClass("YTILiveChatRenderer");
    Class nodeClass = objc_getClass("ASDisplayNode");
    NSString *token = YMChatContinuationIn(loaded ? [loaded description] : nil);
    NSHashTable *seen = [NSHashTable hashTableWithOptions:NSPointerFunctionsStrongMemory | NSPointerFunctionsObjectPointerPersonality];
    NSMutableArray<NSArray *> *queue = [NSMutableArray array];
    NSMutableArray<NSString *> *found = [NSMutableArray array];
    NSMutableArray<NSString *> *noted = [NSMutableArray array];
    NSMutableArray<NSString *> *read = [NSMutableArray array];
    NSMutableOrderedSet<Class> *chatClasses = [NSMutableOrderedSet orderedSet];
    NSArray<NSString *> *worthReading = @[@"Response", @"WatchNext", @"EngagementPanel", @"Conversation", @"LiveChat"];

    void (^consider)(id, NSString *, NSString *, NSUInteger) = ^(id object, NSString *parentPath, NSString *step, NSUInteger depth) {
        if (!object || [seen containsObject:object]) return;
        // Plain objects only (not proxies, classes or anything else).
        Class realClass = object_getClass(object);
        if (!realClass || class_isMetaClass(realClass)) return;
        Class root = realClass;
        while (class_getSuperclass(root)) root = class_getSuperclass(root);
        if (root != NSObject.class) return;
        [seen addObject:object];
        Class cls = [object class];
        NSString *name = NSStringFromClass(cls);
        NSString *path = parentPath ? [NSString stringWithFormat:@"%@ › %@(%@)", parentPath, step, name] : step;
        if (messageClass && [object isKindOfClass:messageClass]) {
            if (rendererClass && [object isKindOfClass:rendererClass]) {
                NSString *same = object == loaded ? @" (the one the chat loaded)"
                    : (token && [[object description] containsString:token] ? @" (same continuation as the one loaded)" : @"");
                if (found.count < kYMChatSearchMaxNoted) [found addObject:[NSString stringWithFormat:@"chat renderer%@ at %@", same, path]];
                return;
            }
            BOOL worth = NO;
            for (NSString *part in worthReading) if ([name containsString:part]) worth = YES;
            if (!worth || read.count >= kYMChatSearchMaxRead) return;
            [read addObject:name];
            NSString *text = [object description];
            NSMutableOrderedSet<NSString *> *places = [NSMutableOrderedSet orderedSet];
            [places addObjectsFromArray:YMChatSearchPlaces(text, @"live_chat", 4)];
            [places addObjectsFromArray:YMChatSearchPlaces(text, @"LiveChat", 3)];
            BOOL hasToken = token && [text containsString:token];
            if ((places.count || hasToken) && found.count < kYMChatSearchMaxNoted) {
                [found addObject:[NSString stringWithFormat:@"%@ (%lu chars%@) at %@ mentions chat at: %@", name, (unsigned long)text.length,
                    hasToken ? @", has the loaded continuation" : @"", path, places.count ? [places.array componentsJoinedByString:@" ‖ "] : @"(only the continuation)"]];
            }
            return;
        }
        BOOL collection = [object isKindOfClass:NSArray.class] || [object isKindOfClass:NSSet.class]
            || [object isKindOfClass:NSOrderedSet.class] || [object isKindOfClass:NSDictionary.class];
        if (!collection) {
            if (YMChatSearchSkips(class_getName(cls))) return;
            if ([object isKindOfClass:UIView.class] || [object isKindOfClass:CALayer.class] || (nodeClass && [object isKindOfClass:nodeClass])) return;
            if (([name containsString:@"Chat"] || [name containsString:@"EngagementPanel"]) && noted.count < kYMChatSearchMaxNoted) {
                [noted addObject:[NSString stringWithFormat:@"%@ at %@", name, path]];
                if (chatClasses.count < 12) [chatClasses addObject:cls];
            }
        }
        if (depth < kYMChatSearchMaxDepth && queue.count < kYMChatSearchMaxObjects) [queue addObject:@[object, path, @(depth)]];
    };

    for (NSUInteger i = 0; i < starts.count; i++) consider(starts[i], nil, startNames[i], 0);
    for (NSUInteger head = 0; head < queue.count; head++) {
        NSArray *entry = queue[head];
        NSString *path = entry[1];
        NSUInteger depth = [entry[2] unsignedIntegerValue];
        YMChatSearchChildren(entry[0], ^(id child, NSString *step) {
            consider(child, path, step, depth + 1);
        });
    }

    YMDiagLog(@"Replay chat search (%@): %lu objects walked from %@%@; read %@", when, (unsigned long)queue.count,
        YMChatOneLine([startNames componentsJoinedByString:@", "], 1500),
        token ? [NSString stringWithFormat:@"; loaded continuation “%@…”", token] : @"",
        read.count ? [read componentsJoinedByString:@", "] : @"no messages");
    for (NSString *line in found) YMDiagLog(@"Replay chat search found %@", line);
    if (!found.count) YMDiagLog(@"Replay chat search found no chat renderer or message mentioning live chat");
    for (NSString *line in noted) YMDiagLog(@"Replay chat search met %@", line);
    NSMutableOrderedSet<Class> *described = [NSMutableOrderedSet orderedSetWithOrderedSet:chatClasses];
    for (id start in starts) if (described.count < 24) [described addObject:[start class]];
    for (Class cls in described) {
        NSString *methods = YMChatMethodsAbout(cls);
        if (methods) YMDiagLog(@"Replay chat search: %@ can %@", NSStringFromClass(cls), methods);
    }
    YMChatLogMaking();
}

#pragma mark - A replay's chat without its panel

// A replay's chat runs only once its panel opens, though the panel starts it
// while still off screen, with the chat renderer the watch next response has
// had from the start. So while YouTube's own chat isn't running for the video,
// a chat data source of our own is started with that renderer, with the parent
// responder the player's chat controller makes its own chat with. Its messages
// come through the same place as YouTube's own (consumeActions:). It stops when
// the video changes or YouTube's own chat for the video starts.

static YCHLiveChatDataSource *sYMChatOwnSource;
static NSString *sYMChatOwnVideo;   // the video it's for
static NSString *sYMChatRealVideo;  // the video YouTube's own chat last started for
static __weak YCHLiveChatDataSource *sYMChatRealSource; // and that chat, while it's there
static const NSTimeInterval kYMChatOwnTries[] = {2, 4, 7, 11};

// An object ivar of `object` (one the search above found kept strongly).
static id YMChatIvar(id object, const char *name) {
    Ivar ivar = object ? class_getInstanceVariable([object class], name) : NULL;
    const char *type = ivar ? ivar_getTypeEncoding(ivar) : NULL;
    if (!type || type[0] != '@') return nil;
    return object_getIvar(object, ivar);
}

static NSArray *YMChatFieldList(id message, NSString *name) {
    id list = YMChatField(message, name);
    return [list isKindOfClass:NSArray.class] ? list : @[];
}

// The chat renderer in a watch next response: engagement_panels ›
// engagement_panel_section_list_renderer › content › section_list_renderer ›
// contents › item_section_renderer › contents › live_chat_renderer.
static id YMChatRendererIn(id response) {
    Class rendererClass = objc_getClass("YTILiveChatRenderer");
    if (!rendererClass) return nil;
    for (id panel in YMChatFieldList(response, @"engagementPanelsArray")) {
        id content = YMChatField(YMChatField(panel, @"engagementPanelSectionListRenderer"), @"content");
        for (id section in YMChatFieldList(YMChatField(content, @"sectionListRenderer"), @"contentsArray")) {
            for (id item in YMChatFieldList(YMChatField(section, @"itemSectionRenderer"), @"contentsArray")) {
                id renderer = YMChatField(item, @"liveChatRenderer");
                if ([renderer isKindOfClass:rendererClass]) return renderer;
            }
        }
    }
    return nil;
}

static void YMChatStopOwnSource(NSString *why) {
    if (!sYMChatOwnSource) return;
    YMDiagLog(@"Own replay chat %p stops: %@", sYMChatOwnSource, why);
    YCHLiveChatDataSource *source = sYMChatOwnSource;
    sYMChatOwnSource = nil;
    sYMChatOwnVideo = nil;
    if ([source respondsToSelector:@selector(unload)]) [source unload];
}

// Tries (a few times, as the watch next response comes in) to start the
// video's replay chat.
static void YMChatTryOwnSource(YTPlayerViewController *player, NSString *videoID, NSUInteger attempt) {
    if (!IS_ENABLED(FlowingChat) || player != sYMChatPlayer || ![player.currentVideoID isEqualToString:videoID]) return;
    if ((sYMChatRealSource && [videoID isEqualToString:sYMChatRealVideo]) || [videoID isEqualToString:sYMChatOwnVideo]) return;
    NSUInteger tries = sizeof(kYMChatOwnTries) / sizeof(kYMChatOwnTries[0]);
    id renderer = YMChatRendererIn(YMChatIvar(player, "_watchNextResponse"));
    SEL isReplay = NSSelectorFromString(@"isReplay");
    if (renderer && [renderer respondsToSelector:isReplay] && !((BOOL (*)(id, SEL))objc_msgSend)(renderer, isReplay)) {
        YMDiagLog(@"Own replay chat: video %@ has a live chat, not a replay", videoID);
        return;
    }
    if (!renderer) {
        if (attempt + 1 < tries) {
            __weak YTPlayerViewController *weakPlayer = player;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((kYMChatOwnTries[attempt + 1] - kYMChatOwnTries[attempt]) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                YMChatTryOwnSource(weakPlayer, videoID, attempt + 1);
            });
        } else {
            YMDiagLog(@"Own replay chat: no chat in video %@'s watch next response", videoID);
        }
        return;
    }
    Class sourceClass = objc_getClass("YCHLiveChatDataSource");
    id overlay = [player respondsToSelector:@selector(activeVideoPlayerOverlay)] ? [player activeVideoPlayerOverlay] : nil;
    id chatController = YMChatIvar(overlay, "_liveChatController");
    id responder = [chatController respondsToSelector:@selector(parentResponder)] ? [chatController parentResponder] : nil;
    if (!sourceClass || !responder || ![sourceClass instancesRespondToSelector:@selector(initWithParentResponder:)]) {
        YMDiagLog(@"Own replay chat: can't start for video %@ (data source %d, overlay %@, chat controller %@, responder %@)", videoID,
            sourceClass != nil, NSStringFromClass([overlay class]) ?: @"none", NSStringFromClass([chatController class]) ?: @"none",
            NSStringFromClass([responder class]) ?: @"none");
        return;
    }
    YMChatStopOwnSource(@"another video");
    YCHLiveChatDataSource *source = [[sourceClass alloc] initWithParentResponder:responder];
    if (!source) return;
    sYMChatOwnSource = source;
    sYMChatOwnVideo = videoID;
    YMDiagLog(@"Own replay chat %p starts for video %@ (try %lu) under %@", source, videoID, (unsigned long)attempt + 1, NSStringFromClass([responder class]));
    [source loadWithModel:renderer];
}

#pragma mark - Hooks

// When the data source first handed over messages since it loaded.
static const void *kYMChatFirstBatchKey = &kYMChatFirstBatchKey;

%hook YCHLiveChatDataSource
- (void)consumeActions:(NSArray *)actions {
    // Authors noted before the rows are made, so their channel names can go in.
    if (IS_ENABLED(ChatChannelNames) && [actions isKindOfClass:NSArray.class]) YMChatNoteAuthors(actions, 0);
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
        [sYMChatDumpedKinds removeAllObjects];
        sYMChatUnreadLogged = 0;
        sYMChatPictureDumps = 0;
        [sYMChatPicturesFailed removeAllObjects];
    });
    %orig;
    // YouTube's own chat started with a renderer: ours (if any) isn't needed.
    Class chatRendererClass = objc_getClass("YTILiveChatRenderer");
    BOOL own = self == sYMChatOwnSource;
    if (!own && chatRendererClass && [model isKindOfClass:chatRendererClass]) {
        YCHLiveChatDataSource *real = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            NSString *videoID = sYMChatPlayer.currentVideoID;
            if (videoID.length) {
                sYMChatRealVideo = videoID;
                sYMChatRealSource = real;
            }
            YMChatStopOwnSource(@"YouTube's own chat started");
        });
    }
    if (!YMDiagIsArmed() || own) return;
    // What the chat is started with: to start a replay's chat without its
    // panel being opened, it has to be had from somewhere else.
    YMDiagLog(@"Chat source %p loads (for %@, %@) with %@: %@", self,
        [self respondsToSelector:@selector(delegate)] ? NSStringFromClass([[self delegate] class]) : @"?",
        [self respondsToSelector:@selector(chatReplayEnabled)] ? ([self chatReplayEnabled] ? @"replay" : @"live") : @"?",
        model ? NSStringFromClass([model class]) : @"nothing", YMChatOneLine([model description], 1500));
    // Who else holds what the chat was started with (once per video).
    Class rendererClass = objc_getClass("YTILiveChatRenderer");
    if (!rendererClass || ![model isKindOfClass:rendererClass]) return;
    id source = self;
    id panel = [self respondsToSelector:@selector(delegate)] ? [self delegate] : nil;
    // Whether the chat starts before its panel is on screen.
    if ([panel isKindOfClass:UIViewController.class]) {
        UIViewController *controller = panel;
        YMDiagLog(@"Chat starts with its panel's view %@, %@, under %@ (on the main thread: %d)",
            controller.isViewLoaded ? @"loaded" : @"not loaded", controller.viewIfLoaded.window ? @"on screen" : @"off screen",
            NSStringFromClass(controller.parentViewController.class) ?: @"nothing", NSThread.isMainThread);
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        YTPlayerViewController *player = sYMChatPlayer;
        NSString *videoID = player.currentVideoID ?: @"?";
        if ([videoID isEqualToString:sYMChatSearchedOpening]) return;
        sYMChatSearchedOpening = videoID;
        NSMutableArray *starts = [NSMutableArray array];
        NSMutableArray<NSString *> *names = [NSMutableArray array];
        YMChatAddSearchControllers(starts, names, player, @"player");
        if ([panel isKindOfClass:UIViewController.class]) YMChatAddSearchControllers(starts, names, panel, @"chat panel");
        YMChatAddSearchStart(starts, names, source, @"chat source");
        YMChatSearchForReplay([NSString stringWithFormat:@"as the chat opened, video %@", videoID], starts, names, model);
    });
}
- (void)unload {
    YMDiagLog(@"Chat source %p unloads", self);
    // Only its address goes in the block, never the source itself: unload
    // also comes from the source's dealloc, and a block holding it then
    // would release it again once it's gone.
    const void *unloading = (__bridge const void *)self;
    void (^forget)(void) = ^{
        if ((__bridge const void *)sYMChatRealSource == unloading) sYMChatRealSource = nil;
    };
    if (NSThread.isMainThread) forget();
    else dispatch_async(dispatch_get_main_queue(), forget);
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
- (void)viewDidLoad {
    %orig;
    YMDiagLog(@"Chat panel's view loads (%@, under %@)", self.view.window ? @"on screen" : @"off screen",
        NSStringFromClass(self.parentViewController.class) ?: @"nothing");
}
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

// As a video starts: a replay chat of our own (for the video before) stops,
// and one for this video is tried, in case it has one. A while after, before
// its chat panel is opened (diagnostics: where a replay's chat could be
// started from; once per video).
%hook YTPlayerViewController
- (void)playbackController:(id)controller didActivateVideo:(id)video withPlaybackData:(id)data {
    %orig;
    __weak YTPlayerViewController *weakSelf = self;
    NSString *startedID = self.currentVideoID;
    dispatch_async(dispatch_get_main_queue(), ^{
        YTPlayerViewController *player = weakSelf;
        if (!player || player != sYMChatPlayer) return;
        if (sYMChatOwnVideo && ![sYMChatOwnVideo isEqualToString:startedID]) YMChatStopOwnSource(@"the video changed");
        if (!IS_ENABLED(FlowingChat) || !startedID.length) return;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kYMChatOwnTries[0] * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            YMChatTryOwnSource(weakSelf, startedID, 0);
        });
    });
    if (!YMDiagIsArmed()) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        YTPlayerViewController *player = weakSelf;
        NSString *videoID = player.currentVideoID;
        if (!player || !videoID.length || [videoID isEqualToString:sYMChatSearchedVideo]) return;
        sYMChatSearchedVideo = videoID;
        NSMutableArray *starts = [NSMutableArray array];
        NSMutableArray<NSString *> *names = [NSMutableArray array];
        YMChatAddSearchControllers(starts, names, player, @"player");
        YMChatSearchForReplay([NSString stringWithFormat:@"8s after video %@ started", videoID], starts, names, nil);
    });
}
%end

%ctor {
    %init;
    YMChatRegisterButton();
}
