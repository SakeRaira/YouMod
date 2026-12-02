#import "Headers.h"
#import <objc/message.h>
#import <objc/runtime.h>

// Hide low-view related videos (RelatedMinViewsIndex).
//
// The related list under the player is filled by YTWatchNextResultsViewController
// from item sections whose items are Elements (ELM) renderers. Before the list
// is shown, each item's element data is read:
//  - its video thumbnail URL (i.ytimg.com/vi/<id>/…), so only single-video
//    items are judged (Shorts shelves, playlists and mixes are left alone);
//  - the channel ID (UC…) it links to;
//  - its view count, from the accessibility text ("… - 63 回視聴 - …",
//    "… - 63 views - …"). Items whose count can't be read (live now,
//    upcoming) stay.
// An item is removed when its views are under the chosen threshold, unless it
// comes from a channel this watch page is about (the channel of the playing
// video, and channels named by the page's other elements such as the owner
// row and the "From …" chip) or from a subscribed channel.
//
// Subscribed channels are learned on this device: when the Subscriptions feed
// (or the full channel list) loads, every channel ID in it is remembered. A
// channel not seen there for 180 days is forgotten.
//
// "Copy related-video decisions" puts what was read and decided for the last
// related videos on the clipboard, for troubleshooting.

static NSInteger const kYMRVThresholds[] = {0, 100, 500, 1000, 5000, 10000};
static NSString *const kYMRVSubscribedKey = @"YouModRelatedSubscribedChannels"; // UC… -> last seen (NSNumber)
static NSTimeInterval const kYMRVSubscribedTTL = 180 * 24 * 3600;
static NSUInteger const kYMRVMaxSubscribed = 8000;
static NSUInteger const kYMRVMaxLog = 60;

static const void *kYMRVInfoKey = &kYMRVInfoKey;                 // YMRVItemInfo on an element renderer
static const void *kYMRVPageChannelsKey = &kYMRVPageChannelsKey; // NSMutableSet on a watch-next controller

static NSObject *ymRVLock = nil;
static NSMutableDictionary<NSString *, NSNumber *> *ymRVSubscribed = nil; // guarded by ymRVLock
static BOOL ymRVSavePending = NO;                                          // main thread
static NSMutableArray<NSString *> *ymRVLog = nil;                          // main thread
static NSString *ymRVLastLearned = nil;                                    // main thread

static NSInteger YMRVThreshold(void) {
    NSInteger index = INTFORVAL(RelatedMinViewsIndex);
    NSInteger count = (NSInteger)(sizeof(kYMRVThresholds) / sizeof(kYMRVThresholds[0]));
    return (index > 0 && index < count) ? kYMRVThresholds[index] : 0;
}

static id YMRVObject(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    return [object respondsToSelector:selector] ? ((id (*)(id, SEL))objc_msgSend)(object, selector) : nil;
}

#pragma mark - Reading element data

@interface YMRVItemInfo : NSObject
@property (nonatomic, strong) NSSet<NSString *> *videoIDs;
@property (nonatomic, strong) NSSet<NSString *> *channelIDs;
@property (nonatomic, assign) long long views; // -1: unknown
@property (nonatomic, copy) NSString *evidence; // the text the views came from
@property (nonatomic, assign) BOOL divider;
@end

@implementation YMRVItemInfo
@end

// One video: its thumbnail, or (if the thumbnail URL isn't in the data) at
// least a view count. Shelves and playlists show several thumbnails.
static BOOL YMRVIsVideoItem(YMRVItemInfo *info) {
    return info.videoIDs.count == 1 || (info.videoIDs.count == 0 && info.views >= 0);
}

static BOOL YMRVIsIDByte(uint8_t c) {
    return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_' || c == '-';
}

// Channel IDs: "UC" + 22 ID characters, not part of a longer run.
static void YMRVCollectChannelIDs(const uint8_t *bytes, NSUInteger length, NSMutableSet<NSString *> *out) {
    if (length < 24) return;
    for (NSUInteger i = 0; i + 24 <= length; i++) {
        if (bytes[i] != 'U' || bytes[i + 1] != 'C') continue;
        if (i > 0 && YMRVIsIDByte(bytes[i - 1])) continue;
        if (i + 24 < length && YMRVIsIDByte(bytes[i + 24])) continue;
        BOOL valid = YES;
        for (NSUInteger j = i + 2; j < i + 24; j++) {
            if (!YMRVIsIDByte(bytes[j])) {
                valid = NO;
                break;
            }
        }
        if (!valid) continue;
        NSString *channelID = [[NSString alloc] initWithBytes:bytes + i length:24 encoding:NSASCIIStringEncoding];
        if (channelID) [out addObject:channelID];
        i += 23;
    }
}

static BOOL YMRVContains(const uint8_t *bytes, NSUInteger length, const char *needle) {
    NSUInteger needleLength = strlen(needle);
    if (needleLength == 0 || length < needleLength) return NO;
    for (NSUInteger i = 0; i + needleLength <= length; i++) {
        if (bytes[i] == (uint8_t)needle[0] && memcmp(bytes + i, needle, needleLength) == 0) return YES;
    }
    return NO;
}

static void YMRVCollectVideoIDs(const uint8_t *bytes, NSUInteger length, NSMutableSet<NSString *> *out) {
    static const char *prefixes[] = {"i.ytimg.com/vi/", "i.ytimg.com/vi_webp/"};
    for (int p = 0; p < 2; p++) {
        NSUInteger prefixLength = strlen(prefixes[p]);
        for (NSUInteger i = 0; i + prefixLength + 11 <= length; i++) {
            if (bytes[i] != 'i' || memcmp(bytes + i, prefixes[p], prefixLength) != 0) continue;
            const uint8_t *start = bytes + i + prefixLength;
            BOOL valid = YES;
            for (int j = 0; j < 11; j++) {
                if (!YMRVIsIDByte(start[j])) {
                    valid = NO;
                    break;
                }
            }
            if (!valid) continue;
            NSString *videoID = [[NSString alloc] initWithBytes:start length:11 encoding:NSASCIIStringEncoding];
            if (videoID) [out addObject:videoID];
        }
    }
}

static BOOL YMRVReadVarint(const uint8_t *bytes, NSUInteger length, NSUInteger *offset, uint64_t *value) {
    uint64_t result = 0;
    for (NSUInteger shift = 0; *offset < length && shift <= 63; shift += 7) {
        uint8_t byte = bytes[(*offset)++];
        result |= ((uint64_t)(byte & 0x7f)) << shift;
        if (!(byte & 0x80)) {
            *value = result;
            return YES;
        }
    }
    return NO;
}

static NSString *YMRVStringFromBytes(const uint8_t *bytes, NSUInteger length) {
    if (length == 0 || length > 1000) return nil;
    for (NSUInteger i = 0; i < length; i++) {
        uint8_t c = bytes[i];
        if (c < 0x20 && c != '\n' && c != '\t') return nil;
    }
    return [[NSString alloc] initWithBytes:bytes length:length encoding:NSUTF8StringEncoding];
}

// Every UTF-8 string in a protobuf message, nested messages included. Fields
// are tried both as text and as a nested message, since the two can't be told
// apart without the schema.
static void YMRVCollectStrings(const uint8_t *bytes, NSUInteger length, NSUInteger depth, NSMutableArray<NSString *> *out, NSUInteger *budget) {
    NSUInteger offset = 0;
    while (offset < length && *budget > 0) {
        uint64_t tag = 0;
        if (!YMRVReadVarint(bytes, length, &offset, &tag)) return;
        uint64_t field = tag >> 3, wire = tag & 7;
        if (field == 0) return;
        if (wire == 0) {
            uint64_t ignored;
            if (!YMRVReadVarint(bytes, length, &offset, &ignored)) return;
        } else if (wire == 1) {
            if (length - offset < 8) return;
            offset += 8;
        } else if (wire == 5) {
            if (length - offset < 4) return;
            offset += 4;
        } else if (wire == 2) {
            uint64_t size = 0;
            if (!YMRVReadVarint(bytes, length, &offset, &size) || size > length - offset) return;
            (*budget)--;
            NSString *string = YMRVStringFromBytes(bytes + offset, (NSUInteger)size);
            if (string) [out addObject:string];
            if (depth < 12 && size >= 2) YMRVCollectStrings(bytes + offset, (NSUInteger)size, depth + 1, out, budget);
            offset += (NSUInteger)size;
        } else {
            return;
        }
    }
}

static long long YMRVNumber(NSString *digits, NSString *unit) {
    NSString *lower = unit.lowercaseString;
    double multiplier = 1;
    if ([lower isEqualToString:@"万"]) multiplier = 1e4;
    else if ([lower isEqualToString:@"億"]) multiplier = 1e8;
    else if ([lower isEqualToString:@"千"] || [lower isEqualToString:@"k"] || [lower isEqualToString:@"thousand"]) multiplier = 1e3;
    else if ([lower isEqualToString:@"m"] || [lower isEqualToString:@"million"]) multiplier = 1e6;
    else if ([lower isEqualToString:@"b"] || [lower isEqualToString:@"billion"]) multiplier = 1e9;
    NSString *clean = [digits stringByReplacingOccurrencesOfString:@"," withString:@""];
    if (multiplier == 1) {
        clean = [clean stringByReplacingOccurrencesOfString:@"." withString:@""];
        return clean.longLongValue;
    }
    return (long long)(clean.doubleValue * multiplier);
}

// The view count when the whole segment is one ("63 回視聴", "1.2万 回視聴",
// "視聴回数 63 回", "1,234 views", "1.2K views", "No views"), else -1.
static long long YMRVViewsInSegment(NSString *segment) {
    static NSArray<NSRegularExpression *> *patterns;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray<NSString *> *sources = @[
            @"^([0-9][0-9,.]*)\\s*(万|億|千)?\\s*回の?(?:視聴|再生)$",
            @"^視聴回数\\s*:?\\s*([0-9][0-9,.]*)\\s*(万|億|千)?\\s*回?$",
            @"^([0-9][0-9,.]*)\\s*(k|m|b|thousand|million|billion)?\\s*views?$",
        ];
        NSMutableArray *compiled = [NSMutableArray array];
        for (NSString *source in sources) {
            NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:source options:NSRegularExpressionCaseInsensitive error:nil];
            if (regex) [compiled addObject:regex];
        }
        patterns = compiled;
    });
    if (segment.length == 0 || segment.length > 40) return -1;
    if ([segment caseInsensitiveCompare:@"No views"] == NSOrderedSame) return 0;
    NSRange all = NSMakeRange(0, segment.length);
    for (NSRegularExpression *regex in patterns) {
        NSTextCheckingResult *match = [regex firstMatchInString:segment options:0 range:all];
        if (!match) continue;
        NSRange unitRange = [match rangeAtIndex:2];
        NSString *unit = unitRange.location == NSNotFound ? nil : [segment substringWithRange:unitRange];
        return YMRVNumber([segment substringWithRange:[match rangeAtIndex:1]], unit);
    }
    return -1;
}

static NSString *YMRVNormalized(NSString *string) {
    NSMutableString *out = [NSMutableString stringWithCapacity:string.length];
    for (NSUInteger i = 0; i < string.length; i++) {
        unichar c = [string characterAtIndex:i];
        if (c == 0x200E || c == 0x200F || (c >= 0x202A && c <= 0x202E) || (c >= 0x2066 && c <= 0x2069)) continue;
        if (c == 0x00A0 || c == 0x202F || c == 0x2009) c = ' ';
        [out appendFormat:@"%C", c];
    }
    return out;
}

static long long YMRVViewsInString(NSString *string) {
    NSString *text = YMRVNormalized(string);
    NSCharacterSet *digits = [NSCharacterSet decimalDigitCharacterSet];
    if ([text rangeOfCharacterFromSet:digits].location == NSNotFound && ![text.lowercaseString containsString:@"no views"]) return -1;
    NSMutableArray<NSString *> *segments = [NSMutableArray arrayWithObject:text];
    for (NSString *separator in @[@" - ", @", ", @"、", @"・", @"•", @"·", @"\n", @" | "]) {
        NSMutableArray *split = [NSMutableArray array];
        for (NSString *segment in segments) [split addObjectsFromArray:[segment componentsSeparatedByString:separator]];
        segments = split;
    }
    NSCharacterSet *space = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    for (NSString *segment in segments) {
        long long views = YMRVViewsInSegment([segment stringByTrimmingCharactersInSet:space]);
        if (views >= 0) return views;
    }
    return -1;
}

static NSData *YMRVElementData(id renderer) {
    id data = YMRVObject(renderer, @"elementData");
    if (![data isKindOfClass:[NSData class]] || [data length] == 0) data = YMRVObject(renderer, @"data");
    return [data isKindOfClass:[NSData class]] ? data : nil;
}

static YMRVItemInfo *YMRVInfoForElement(id renderer) {
    if (!renderer) return nil;
    YMRVItemInfo *info = objc_getAssociatedObject(renderer, kYMRVInfoKey);
    if (info) return info;
    info = [YMRVItemInfo new];
    info.views = -1;
    NSData *data = YMRVElementData(renderer);
    const uint8_t *bytes = data.bytes;
    NSUInteger length = MIN(data.length, (NSUInteger)262144);
    NSMutableSet *videoIDs = [NSMutableSet set], *channelIDs = [NSMutableSet set];
    if (bytes && length > 0) {
        YMRVCollectVideoIDs(bytes, length, videoIDs);
        YMRVCollectChannelIDs(bytes, length, channelIDs);
        info.divider = YMRVContains(bytes, MIN(length, (NSUInteger)4096), "cell_divider");
        if (videoIDs.count <= 1) {
            NSMutableArray<NSString *> *strings = [NSMutableArray array];
            NSUInteger budget = 600;
            YMRVCollectStrings(bytes, length, 0, strings, &budget);
            for (NSString *string in strings) {
                long long views = YMRVViewsInString(string);
                if (views < 0) continue;
                info.views = views;
                info.evidence = string;
                break;
            }
        }
    }
    info.videoIDs = videoIDs;
    info.channelIDs = channelIDs;
    objc_setAssociatedObject(renderer, kYMRVInfoKey, info, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return info;
}

#pragma mark - Subscribed channels

static void YMRVSaveSoon(void) {
    if (ymRVSavePending) return;
    ymRVSavePending = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        ymRVSavePending = NO;
        NSDictionary *copy;
        @synchronized (ymRVLock) {
            copy = [ymRVSubscribed copy];
        }
        [[NSUserDefaults standardUserDefaults] setObject:copy forKey:kYMRVSubscribedKey];
    });
}

static void YMRVLoadSubscribed(void) {
    NSDictionary *saved = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kYMRVSubscribedKey];
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    NSMutableDictionary *kept = [NSMutableDictionary dictionary];
    for (NSString *channelID in saved) {
        NSNumber *seen = saved[channelID];
        if ([channelID isKindOfClass:[NSString class]] && [seen isKindOfClass:[NSNumber class]] && now - seen.doubleValue < kYMRVSubscribedTTL) kept[channelID] = seen;
    }
    @synchronized (ymRVLock) {
        ymRVSubscribed = kept;
    }
}

static BOOL YMRVIsSubscribed(NSString *channelID) {
    @synchronized (ymRVLock) {
        return ymRVSubscribed[channelID] != nil;
    }
}

// The Subscriptions feed and the full channel list only hold subscribed
// channels, so every channel ID in their responses is remembered.
static void YMRVLearnFromResponse(id response) {
    if (YMRVThreshold() <= 0 || !response) return;
    NSString *context = [YMRVObject(response, @"responseContext") description];
    BOOL subscriptions = [context containsString:@"FEsubscriptions"] || [context containsString:@"FEchannels"];
    if (!subscriptions || [context containsString:@"FEwhat_to_watch"]) return;
    NSString *page = [context containsString:@"FEchannels"] ? @"FEchannels" : @"FEsubscriptions";
    NSData *data = [response respondsToSelector:@selector(data)] ? [(GPBMessage *)response data] : nil;
    if (data.length == 0) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSMutableSet<NSString *> *channelIDs = [NSMutableSet set];
        YMRVCollectChannelIDs(data.bytes, data.length, channelIDs);
        NSNumber *now = @([NSDate date].timeIntervalSince1970);
        NSUInteger total;
        @synchronized (ymRVLock) {
            for (NSString *channelID in channelIDs) {
                if (ymRVSubscribed.count >= kYMRVMaxSubscribed && !ymRVSubscribed[channelID]) break;
                ymRVSubscribed[channelID] = now;
            }
            total = ymRVSubscribed.count;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            ymRVLastLearned = [NSString stringWithFormat:@"%@ %@: %lu channel IDs (total %lu)", [NSDate date], page, (unsigned long)channelIDs.count, (unsigned long)total];
            YMRVSaveSoon();
        });
    });
}

#pragma mark - Filtering

// The playing video's channel. YouTube 21.x's player controller doesn't always
// answer -playerResponse (opening a video from the feed crashed on it), so
// every step is asked first.
static NSString *YMRVPlayerChannel(void) {
    id player = YouModCurrentPlayerViewController;
    if (!player) return nil;
    @try {
        for (NSString *name in @[@"contentPlayerResponse", @"playerResponse"]) {
            id response = YMRVObject(player, name);
            id channelID = YMRVObject(YMRVObject(YMRVObject(response, @"playerData"), @"videoDetails"), @"channelId");
            if ([channelID isKindOfClass:NSString.class] && [channelID length] > 0) return channelID;
        }
    } @catch (__unused id exception) {
    }
    return nil;
}

static id YMRVElementOfItem(id item) {
    if ([item isKindOfClass:%c(YTIElementRenderer)]) return item;
    if ([item isKindOfClass:%c(YTIItemSectionSupportedRenderers)]) {
        SEL has = NSSelectorFromString(@"hasElementRenderer");
        if ([item respondsToSelector:has] && !((BOOL (*)(id, SEL))objc_msgSend)(item, has)) return nil;
        return ((YTIItemSectionSupportedRenderers *)item).elementRenderer;
    }
    return nil;
}

// Calls block with each mutable item array inside sections (item sections,
// their wrappers and mutation operations).
static void YMRVForEachItemArray(id object, NSUInteger depth, void (^block)(NSMutableArray *items)) {
    if (!object || depth > 5) return;
    if ([object isKindOfClass:[NSArray class]]) {
        for (id child in [(NSArray *)object copy]) YMRVForEachItemArray(child, depth + 1, block);
    } else if ([object isKindOfClass:%c(YTIItemSectionRenderer)] || [object isKindOfClass:%c(YTIInsertItemSectionContentOperation)]) {
        NSMutableArray *items = YMRVObject(object, @"contentsArray");
        if ([items isKindOfClass:[NSMutableArray class]] && items.count > 0) block(items);
    } else if ([object isKindOfClass:%c(YTISectionListSupportedRenderers)]) {
        SEL has = NSSelectorFromString(@"hasItemSectionRenderer");
        if ([object respondsToSelector:has] && ((BOOL (*)(id, SEL))objc_msgSend)(object, has)) {
            YMRVForEachItemArray(((YTISectionListSupportedRenderers *)object).itemSectionRenderer, depth + 1, block);
        }
    } else if ([object isKindOfClass:%c(YTISectionListMutationOperations)]) {
        YMRVForEachItemArray(((YTISectionListMutationOperations *)object).operationsArray, depth + 1, block);
    } else if ([object isKindOfClass:%c(YTISectionListMutationOperation)]) {
        SEL has = NSSelectorFromString(@"hasInsertItemSectionContent");
        if ([object respondsToSelector:has] && ((BOOL (*)(id, SEL))objc_msgSend)(object, has)) {
            YMRVForEachItemArray(((YTISectionListMutationOperation *)object).insertItemSectionContent, depth + 1, block);
        }
    }
}

static void YMRVLogLine(NSString *line) {
    [ymRVLog addObject:line];
    if (ymRVLog.count > kYMRVMaxLog) [ymRVLog removeObjectsInRange:NSMakeRange(0, ymRVLog.count - kYMRVMaxLog)];
}

static NSString *YMRVShort(NSString *text) {
    NSString *flat = [[text stringByReplacingOccurrencesOfString:@"\n" withString:@" / "] stringByReplacingOccurrencesOfString:@"\"" withString:@"'"];
    return flat.length > 90 ? [[flat substringToIndex:90] stringByAppendingString:@"…"] : flat;
}

static void YMRVFilter(id controller, id sections) {
    NSInteger threshold = YMRVThreshold();
    if (threshold <= 0 || !sections) return;

    // Channels this page is about: those named by elements that aren't video
    // items (owner row, "From …" chip…), plus the playing video's.
    NSMutableSet<NSString *> *pageChannels = objc_getAssociatedObject(controller, kYMRVPageChannelsKey);
    if (!pageChannels) {
        pageChannels = [NSMutableSet set];
        objc_setAssociatedObject(controller, kYMRVPageChannelsKey, pageChannels, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    __block NSUInteger itemCount = 0, videoCount = 0, hiddenCount = 0;
    YMRVForEachItemArray(sections, 0, ^(NSMutableArray *items) {
        for (id item in items) {
            YMRVItemInfo *info = YMRVInfoForElement(YMRVElementOfItem(item));
            itemCount++;
            if (info && !YMRVIsVideoItem(info) && info.videoIDs.count == 0) [pageChannels unionSet:info.channelIDs];
        }
    });
    NSString *playerChannel = YMRVPlayerChannel();

    YMRVForEachItemArray(sections, 0, ^(NSMutableArray *items) {
        NSMutableIndexSet *remove = [NSMutableIndexSet indexSet];
        for (NSUInteger index = 0; index < items.count; index++) {
            YMRVItemInfo *info = YMRVInfoForElement(YMRVElementOfItem(items[index]));
            if (!info || !YMRVIsVideoItem(info)) continue;
            videoCount++;
            NSString *videoID = info.videoIDs.anyObject ?: @"?";
            NSString *reason = nil;
            BOOL hide = NO;
            if (info.views < 0) reason = @"keep: no view count";
            else if (info.views >= threshold) reason = @"keep: enough views";
            else {
                BOOL ownPage = [info.channelIDs intersectsSet:pageChannels] || (playerChannel && [info.channelIDs containsObject:playerChannel]);
                BOOL subscribed = NO;
                for (NSString *channelID in info.channelIDs) {
                    if (YMRVIsSubscribed(channelID)) {
                        subscribed = YES;
                        break;
                    }
                }
                if (info.channelIDs.count == 0) reason = @"keep: no channel";
                else if (ownPage) reason = @"keep: this page's channel";
                else if (subscribed) reason = @"keep: subscribed";
                else {
                    hide = YES;
                    reason = @"HIDE";
                }
            }
            YMRVLogLine([NSString stringWithFormat:@"%@ views=%lld video=%@ ch=%@ \"%@\"", reason, info.views, videoID,
                [info.channelIDs.allObjects componentsJoinedByString:@","], YMRVShort(info.evidence ?: @"")]);
            if (!hide) continue;
            hiddenCount++;
            [remove addIndex:index];
            if (index > 0) {
                YMRVItemInfo *previous = YMRVInfoForElement(YMRVElementOfItem(items[index - 1]));
                if (previous.divider) [remove addIndex:index - 1];
            }
        }
        if (remove.count > 0) [items removeObjectsAtIndexes:remove];
    });
    if (itemCount > 0) {
        YMRVLogLine([NSString stringWithFormat:@"-- pass: items=%lu videos=%lu hidden=%lu pageChannels=%@", (unsigned long)itemCount,
            (unsigned long)videoCount, (unsigned long)hiddenCount, [pageChannels.allObjects componentsJoinedByString:@","]]);
    }
}

static BOOL YMRVShouldFilter(id controller) {
    return YMRVThreshold() > 0 && [controller isKindOfClass:%c(YTWatchNextResultsViewController)];
}

static id YMRVSectionRenderersOf(id controller) {
    @try {
        return [controller valueForKey:@"_sectionRenderers"];
    } @catch (NSException *exception) {
        return nil;
    }
}

%hook YTInnerTubeCollectionViewController

- (void)loadWithModel:(id)model {
    if (YMRVShouldFilter(self)) {
        // A new response: forget the previous video's channels.
        objc_setAssociatedObject(self, kYMRVPageChannelsKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        YMRVFilter(self, YMRVObject(model, @"contentsArray"));
    }
    %orig;
}

- (void)displaySectionsWithReloadingSectionControllerByRenderer:(id)renderer {
    if (YMRVShouldFilter(self)) YMRVFilter(self, YMRVSectionRenderersOf(self));
    %orig;
}

- (void)addSectionsFromArray:(NSArray *)array {
    if (YMRVShouldFilter(self)) YMRVFilter(self, array);
    %orig;
}

%end

%hook YTBrowseViewController
- (void)loadWithResponse:(id)response {
    YMRVLearnFromResponse(response);
    %orig;
}
- (void)loadWithInitialResponse:(id)response {
    YMRVLearnFromResponse(response);
    %orig;
}
%end

#pragma mark - Copy decisions

void YMRelatedFilterCopyLog(void) {
    if (ymRVLog.count == 0) {
        YouModShowPill(LOC(@"RELATED_FILTER_LOG_EMPTY"), NO);
        return;
    }
    NSUInteger subscribed;
    @synchronized (ymRVLock) {
        subscribed = ymRVSubscribed.count;
    }
    NSMutableString *out = [NSMutableString string];
    NSString *version = [NSBundle mainBundle].infoDictionary[@"CFBundleShortVersionString"];
    [out appendFormat:@"YouMod related filter — YouTube %@\n", version ?: @"?"];
    [out appendFormat:@"threshold=%ld subscribed channels known=%lu\n", (long)YMRVThreshold(), (unsigned long)subscribed];
    [out appendFormat:@"last learned: %@\n", ymRVLastLearned ?: @"never"];
    [out appendFormat:@"player channel: %@\n\n", YMRVPlayerChannel() ?: @"?"];
    for (NSString *line in ymRVLog) {
        [out appendString:line];
        [out appendString:@"\n"];
    }
    UIPasteboard.generalPasteboard.string = out;
    YouModShowPill(LOC(@"RELATED_FILTER_LOG_COPIED"), YES);
}

%ctor {
    ymRVLock = [NSObject new];
    ymRVLog = [NSMutableArray array];
    YMRVLoadSubscribed();
    %init;
}
