#import "Headers.h"

// Channel names instead of @handles under videos.
//
// YouTube is rolling out a change that prints the uploader's @handle in the
// metadata line of video lockups ("@handle • 1.2M views • 2 days ago") where
// the channel name used to be. The lockup itself only carries the handle, so
// the name comes from YouTube's oEmbed endpoint for a video in the same cell:
// its author_url holds the handle and author_name the channel name. Names are
// cached per handle on disk, so each channel is looked up once.
//
// A text node is rewritten only when all of these hold:
//  - its text starts with "@handle", followed by the end of the text or a
//    "•"/"·" separator (titles, comments and mentions don't look like that);
//  - its cell also shows a video thumbnail (i.ytimg.com/vi/<id>/…);
//  - the handle maps to a name oEmbed returned for that exact handle.
//
// Chat (live and replays) shows authors by @handle too. A chat item carries
// its author's handle and channel id (FlowingChat.x notes them as the chat
// comes in, before its rows are made), but not the name, and chatters mostly
// have no videos to ask oEmbed about: the name is read off the channel's feed
// (its title, in the first KB) or, for a channel with no feed, its mobile page
// (the download stops at the name, ~290 KB in), a few at a time, the latest
// authors first. A text node is a chat author's when it
// starts with "@handle" (then the end, a space or a separator) and the handle
// is one noted from the chat. Names go in the same cache as the feeds'.

static NSTimeInterval const kYMCNTTL = 14 * 24 * 3600;
static NSUInteger const kYMCNMaxEntries = 5000;
static NSUInteger const kYMCNSearchBudget = 400;

static NSObject *ymCNLock = nil;
// Handle (lowercased, no "@") -> @{ @"name": NSString, @"expires": NSNumber }
static NSMutableDictionary<NSString *, NSDictionary *> *ymCNCache = nil;
static BOOL ymCNCacheLoaded = NO;
static BOOL ymCNSavePending = NO;
// Video IDs looked up (or being looked up) this session.
static NSMutableSet<NSString *> *ymCNRequestedVideos = nil;
// Handle key -> text nodes showing that handle, updated once it resolves.
static NSMutableDictionary<NSString *, NSHashTable *> *ymCNWaiting = nil;
// Thumbnail image node -> byline text node waiting for that thumbnail's URL.
static NSMapTable *ymCNImageWatchers = nil;
static NSURLSession *ymCNSession = nil;
// Hot paths run for every text node, so the preferences are cached here.
static BOOL ymCNEnabled = NO;
static BOOL ymCNChatEnabled = NO;

// Chat authors: handle key -> channel id, and back.
static NSMutableDictionary<NSString *, NSString *> *ymCNChatChannels = nil;
static NSMutableDictionary<NSString *, NSString *> *ymCNChatHandles = nil;
static NSUInteger const kYMCNMaxChatAuthors = 5000;
// Channel pages: ids waiting (newest last), ids looked up (or being) this
// session, and how many are being read.
static NSMutableOrderedSet<NSString *> *ymCNPageWaiting = nil;
static NSMutableSet<NSString *> *ymCNPageRequested = nil;
static NSUInteger ymCNPagesRunning = 0;
static NSUInteger const kYMCNMaxPagesRunning = 3;
static NSUInteger const kYMCNMaxPagesWaiting = 100;
static NSUInteger const kYMCNMaxPageBytes = 1024 * 1024;
static NSUInteger const kYMCNMaxFeedBytes = 64 * 1024;
static NSURLSession *ymCNPageSession = nil;
static NSOperationQueue *ymCNPageQueue = nil;

static const void *kYMCNNodeState = &kYMCNNodeState;      // NSNumber wrapping YMCNNodeState
static const void *kYMCNImageVideoID = &kYMCNImageVideoID; // NSString video ID of a thumbnail node

// ASInterfaceStateDisplay | ASInterfaceStateVisible
static unsigned char const kYMCNOnScreenStates = (1 << 2) | (1 << 3);

typedef NS_ENUM(NSInteger, YMCNNodeState) {
    YMCNNodeStateUnknown = 0,
    YMCNNodeStateByline,    // sits next to a video thumbnail
    YMCNNodeStateRetry,     // no thumbnail found on the first try
    YMCNNodeStateNotByline, // no thumbnail found on the second try either
    YMCNNodeStateChat,      // a chat author's handle
};

static YMCNNodeState YMCNGetState(ASDisplayNode *node) {
    return [objc_getAssociatedObject(node, kYMCNNodeState) integerValue];
}

static void YMCNSetState(ASDisplayNode *node, YMCNNodeState state) {
    objc_setAssociatedObject(node, kYMCNNodeState, state == YMCNNodeStateUnknown ? nil : @(state), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

#pragma mark - Text parsing

static BOOL YMCNIsBidiMark(unichar c) {
    return c == 0x200E || c == 0x200F || (c >= 0x202A && c <= 0x202E) || (c >= 0x2066 && c <= 0x2069);
}

static BOOL YMCNIsSeparator(unichar c) {
    // • · ・ ･ and line breaks between metadata parts
    return c == 0x2022 || c == 0x00B7 || c == 0x30FB || c == 0xFF65 || c == '\n';
}

static BOOL YMCNIsHandleChar(unichar c) {
    // Handles allow letters and digits from many scripts, "_", "-", "." and "·".
    return [[NSCharacterSet alphanumericCharacterSet] characterIsMember:c] || c == '_' || c == '-' || c == '.' || c == 0x00B7;
}

static BOOL YMCNStartsWithAt(NSString *text) {
    NSUInteger length = text.length;
    for (NSUInteger i = 0; i < length; i++) {
        unichar c = [text characterAtIndex:i];
        if (YMCNIsBidiMark(c)) continue;
        return c == '@';
    }
    return NO;
}

// Range of a leading "@handle" (including the "@"), or location NSNotFound.
static NSRange YMCNHandleRange(NSString *text) {
    NSRange none = NSMakeRange(NSNotFound, 0);
    NSUInteger length = text.length;
    NSUInteger i = 0;
    while (i < length && YMCNIsBidiMark([text characterAtIndex:i])) i++;
    if (i >= length || [text characterAtIndex:i] != '@') return none;
    NSUInteger start = i++;
    while (i < length && YMCNIsHandleChar([text characterAtIndex:i])) i++;
    NSUInteger handleLength = i - start - 1;
    if (handleLength < 3 || handleLength > 30) return none;
    NSRange range = NSMakeRange(start, i - start);
    // Allow spaces, bidi marks and attachments (verified badge) before the end or a separator.
    for (; i < length; i++) {
        unichar c = [text characterAtIndex:i];
        if (YMCNIsSeparator(c)) return range;
        if (c == ' ' || c == 0x00A0 || c == 0xFFFC || YMCNIsBidiMark(c)) continue;
        return none;
    }
    return range;
}

// Range of a leading "@handle" ending the text or followed by a space, a
// separator or an attachment (a chat author's name, perhaps with the message
// after it), or location NSNotFound.
static NSRange YMCNChatHandleRange(NSString *text) {
    NSRange none = NSMakeRange(NSNotFound, 0);
    NSUInteger length = text.length;
    NSUInteger i = 0;
    while (i < length && YMCNIsBidiMark([text characterAtIndex:i])) i++;
    if (i >= length || [text characterAtIndex:i] != '@') return none;
    NSUInteger start = i++;
    while (i < length && YMCNIsHandleChar([text characterAtIndex:i])) i++;
    NSUInteger handleLength = i - start - 1;
    if (handleLength < 3 || handleLength > 30) return none;
    if (i < length) {
        unichar c = [text characterAtIndex:i];
        if (!YMCNIsSeparator(c) && ![[NSCharacterSet whitespaceAndNewlineCharacterSet] characterIsMember:c] && c != 0xFFFC && !YMCNIsBidiMark(c)) return none;
    }
    return NSMakeRange(start, i - start);
}

static NSString *YMCNKey(NSString *handle) {
    return [[handle precomposedStringWithCanonicalMapping] lowercaseString];
}

// "https://www.youtube.com/@Handle" -> "Handle"
static NSString *YMCNHandleFromChannelURL(NSString *urlString) {
    NSString *path = [NSURLComponents componentsWithString:urlString].path; // percent-decoded
    for (NSString *part in path.pathComponents) {
        if (part.length > 1 && [part hasPrefix:@"@"]) return [part substringFromIndex:1];
    }
    return nil;
}

static BOOL YMCNIsVideoID(NSString *string) {
    if (string.length != 11) return NO;
    static NSCharacterSet *invalid = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        invalid = [[NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-"] invertedSet];
    });
    return [string rangeOfCharacterFromSet:invalid].location == NSNotFound;
}

// i.ytimg.com/vi/<id>/hqdefault.jpg (also vi_webp and an_webp) -> <id>
static NSString *YMCNVideoIDFromThumbnailURL(NSURL *url) {
    if (![url.host hasSuffix:@"ytimg.com"]) return nil;
    NSArray<NSString *> *parts = url.pathComponents; // @[ @"/", @"vi", @"<id>", @"hqdefault.jpg" ]
    if (parts.count < 4) return nil;
    NSString *kind = parts[1];
    if (![kind isEqualToString:@"vi"] && ![kind isEqualToString:@"vi_webp"] && ![kind isEqualToString:@"an_webp"]) return nil;
    return YMCNIsVideoID(parts[2]) ? parts[2] : nil;
}

#pragma mark - Cache

static NSString *YMCNCachePath(void) {
    // Not NSCachesDirectory: Cache.x wipes it at launch when AutoClearCache is on.
    NSString *appSupport = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    NSString *dir = [appSupport stringByAppendingPathComponent:@"YouMod"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return [dir stringByAppendingPathComponent:@"ChannelNameCache.plist"];
}

// Caller holds ymCNLock.
static void YMCNLoadCacheIfNeeded(void) {
    if (ymCNCacheLoaded) return;
    ymCNCacheLoaded = YES;
    NSDictionary *disk = [NSDictionary dictionaryWithContentsOfFile:YMCNCachePath()];
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    for (NSString *key in disk) {
        NSDictionary *entry = disk[key];
        if (![key isKindOfClass:[NSString class]] || ![entry isKindOfClass:[NSDictionary class]]) continue;
        if (![entry[@"name"] isKindOfClass:[NSString class]] || [entry[@"expires"] doubleValue] <= now) continue;
        // Chat authors once got the name of the page all channel pages open
        // with ("YouTube"): only YouTube's own channel is called that.
        if ([entry[@"name"] isEqualToString:@"YouTube"] && ![key isEqualToString:@"youtube"]) continue;
        ymCNCache[key] = entry;
    }
}

static void YMCNScheduleSave(void) {
    @synchronized (ymCNLock) {
        if (ymCNSavePending) return;
        ymCNSavePending = YES;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSDictionary *snapshot;
        @synchronized (ymCNLock) {
            snapshot = [ymCNCache copy];
            ymCNSavePending = NO;
        }
        [snapshot writeToFile:YMCNCachePath() atomically:YES];
    });
}

static NSString *YMCNCachedName(NSString *handle) {
    NSString *key = YMCNKey(handle);
    @synchronized (ymCNLock) {
        YMCNLoadCacheIfNeeded();
        NSDictionary *entry = ymCNCache[key];
        if (!entry) return nil;
        if ([entry[@"expires"] doubleValue] <= NSDate.date.timeIntervalSince1970) {
            [ymCNCache removeObjectForKey:key];
            return nil;
        }
        return entry[@"name"];
    }
}

static void YMCNStoreName(NSString *handle, NSString *name) {
    NSString *key = YMCNKey(handle);
    @synchronized (ymCNLock) {
        YMCNLoadCacheIfNeeded();
        ymCNCache[key] = @{ @"name": name, @"expires": @(NSDate.date.timeIntervalSince1970 + kYMCNTTL) };
        if (ymCNCache.count > kYMCNMaxEntries) {
            // Drop the entries closest to expiring until 90% full.
            NSArray<NSString *> *keys = [ymCNCache keysSortedByValueUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                return [(NSNumber *)a[@"expires"] compare:(NSNumber *)b[@"expires"]];
            }];
            NSUInteger drop = ymCNCache.count - kYMCNMaxEntries * 9 / 10;
            [ymCNCache removeObjectsForKeys:[keys subarrayWithRange:NSMakeRange(0, drop)]];
        }
    }
    YMCNScheduleSave();
}

// The text with its leading "@handle" swapped for the cached channel name, or
// nil when there's nothing to swap. `chat`: the handle as a chat author's
// name may be followed by more.
static NSAttributedString *YMCNReplacedText(NSAttributedString *text, BOOL chat) {
    NSString *string = text.string;
    NSRange range = chat ? YMCNChatHandleRange(string) : YMCNHandleRange(string);
    if (range.location == NSNotFound) return nil;
    NSString *name = YMCNCachedName([string substringWithRange:NSMakeRange(range.location + 1, range.length - 1)]);
    if (name.length == 0 || [name isEqualToString:[string substringWithRange:range]]) return nil;
    NSMutableAttributedString *replaced = [text mutableCopy];
    [replaced replaceCharactersInRange:range withString:name]; // keeps the handle's attributes
    return replaced;
}

#pragma mark - Node tree

static ASDisplayNode *YMCNParent(ASDisplayNode *node) {
    ASDisplayNode *parent = [node respondsToSelector:@selector(supernode)] ? node.supernode : nil;
    return parent ?: node.yogaParent;
}

static NSArray *YMCNChildren(ASDisplayNode *node) {
    NSArray *subnodes = [node respondsToSelector:@selector(subnodes)] ? node.subnodes : nil;
    return subnodes.count > 0 ? subnodes : node.yogaChildren;
}

static void YMCNCollect(ASDisplayNode *node, NSMutableOrderedSet<NSString *> *videoIDs, NSMutableArray<ELMImageNode *> *pendingImages, NSHashTable *visited, NSUInteger *budget) {
    if (!node || *budget == 0 || [visited containsObject:node]) return;
    [visited addObject:node];
    (*budget)--;
    if ([node isKindOfClass:%c(ELMImageNode)]) {
        NSString *videoID = objc_getAssociatedObject(node, kYMCNImageVideoID);
        if (videoID) [videoIDs addObject:videoID];
        else [pendingImages addObject:(ELMImageNode *)node];
    }
    for (ASDisplayNode *child in YMCNChildren(node)) {
        if ([child isKindOfClass:%c(ASDisplayNode)]) YMCNCollect(child, videoIDs, pendingImages, visited, budget);
    }
}

// Video IDs of the thumbnails nearest to the text node, searching outward one
// ancestor at a time up to the cell. Image nodes whose URL hasn't been
// requested yet go to pendingImages.
static NSArray<NSString *> *YMCNVideoIDsNearNode(ASDisplayNode *textNode, NSMutableArray<ELMImageNode *> *pendingImages) {
    NSMutableOrderedSet<NSString *> *videoIDs = [NSMutableOrderedSet orderedSet];
    NSHashTable *visited = [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality];
    NSUInteger budget = kYMCNSearchBudget;
    ASDisplayNode *ancestor = textNode;
    for (int level = 0; level < 12 && ancestor; level++) {
        YMCNCollect(ancestor, videoIDs, pendingImages, visited, &budget);
        if (videoIDs.count > 0 || [ancestor isKindOfClass:%c(ASCellNode)]) break;
        ancestor = YMCNParent(ancestor);
    }
    return videoIDs.array;
}

#pragma mark - Lookup

static void YMCNProcessTextNode(ELMTextNode *node);

static void YMCNHandleResolved(NSString *handle) {
    NSString *key = YMCNKey(handle);
    NSArray *nodes;
    @synchronized (ymCNLock) {
        nodes = ymCNWaiting[key].allObjects;
        [ymCNWaiting removeObjectForKey:key];
    }
    if (nodes.count == 0) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        for (ELMTextNode *node in nodes) YMCNProcessTextNode(node);
    });
}

static void YMCNFetchOEmbed(NSString *videoID) {
    // videoID is validated to [A-Za-z0-9_-]{11}, so it needs no escaping.
    NSString *urlString = [NSString stringWithFormat:@"https://www.youtube.com/oembed?format=json&url=https%%3A%%2F%%2Fwww.youtube.com%%2Fwatch%%3Fv%%3D%@", videoID];
    NSURLSessionDataTask *task = [ymCNSession dataTaskWithURL:[NSURL URLWithString:urlString] completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)response).statusCode : 0;
        if (error || status == 0 || status >= 500) {
            // Network or server trouble: allow another try later.
            @synchronized (ymCNLock) {
                [ymCNRequestedVideos removeObject:videoID];
            }
            return;
        }
        // 4xx (private, removed, not embeddable…): leave it marked as requested.
        if (status != 200 || data.length == 0) return;
        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![json isKindOfClass:[NSDictionary class]]) return;
        NSString *name = json[@"author_name"];
        NSString *authorURL = json[@"author_url"];
        if (![name isKindOfClass:[NSString class]] || ![authorURL isKindOfClass:[NSString class]] || name.length == 0) return;
        NSString *handle = YMCNHandleFromChannelURL(authorURL);
        if (handle.length == 0) return;
        YMCNStoreName(handle, name);
        YMCNHandleResolved(handle);
    }];
    [task resume];
}

static void YMCNLookUp(NSArray<NSString *> *videoIDs) {
    NSUInteger started = 0;
    for (NSString *videoID in videoIDs) {
        if (started >= 3) break;
        BOOL isNew;
        @synchronized (ymCNLock) {
            isNew = ![ymCNRequestedVideos containsObject:videoID];
            if (isNew) [ymCNRequestedVideos addObject:videoID];
        }
        if (!isNew) continue;
        started++;
        YMCNFetchOEmbed(videoID);
    }
}

#pragma mark - Chat authors' names, off their channel pages

static BOOL YMCNIsChannelID(NSString *string) {
    if (string.length != 24 || ![string hasPrefix:@"UC"]) return NO;
    static NSCharacterSet *invalid = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        invalid = [[NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-"] invertedSet];
    });
    return [string rangeOfCharacterFromSet:invalid].location == NSNotFound;
}

// "&amp;", "&#39;", "&#x27;"… in an attribute's value.
static NSString *YMCNDecodeEntities(NSString *text) {
    if ([text rangeOfString:@"&"].location == NSNotFound) return text;
    static NSRegularExpression *entity = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        entity = [NSRegularExpression regularExpressionWithPattern:@"&(#[xX][0-9A-Fa-f]{1,6}|#[0-9]{1,7}|amp|lt|gt|quot|apos);" options:0 error:nil];
    });
    NSMutableString *decoded = [NSMutableString string];
    __block NSUInteger last = 0;
    [entity enumerateMatchesInString:text options:0 range:NSMakeRange(0, text.length) usingBlock:^(NSTextCheckingResult *match, NSMatchingFlags flags, BOOL *stop) {
        [decoded appendString:[text substringWithRange:NSMakeRange(last, match.range.location - last)]];
        NSString *body = [text substringWithRange:[match rangeAtIndex:1]];
        NSString *character = nil;
        if ([body hasPrefix:@"#"]) {
            BOOL hex = body.length > 1 && ([body characterAtIndex:1] == 'x' || [body characterAtIndex:1] == 'X');
            unsigned long long value = strtoull([body substringFromIndex:hex ? 2 : 1].UTF8String, NULL, hex ? 16 : 10);
            if (value > 0 && value <= 0x10FFFF) {
                UTF32Char scalar = (UTF32Char)value;
                character = [[NSString alloc] initWithBytes:&scalar length:sizeof(scalar) encoding:NSUTF32LittleEndianStringEncoding];
            }
        } else {
            character = @{@"amp": @"&", @"lt": @"<", @"gt": @">", @"quot": @"\"", @"apos": @"'"}[body];
        }
        [decoded appendString:character ?: [text substringWithRange:match.range]];
        last = NSMaxRange(match.range);
    }];
    [decoded appendString:[text substringFromIndex:last]];
    return decoded;
}

// Where `marker` first is in `data` from `from` on, or NSNotFound.
static NSUInteger YMCNFind(NSData *data, NSString *marker, NSUInteger from) {
    if (from >= data.length) return NSNotFound;
    return [data rangeOfData:[marker dataUsingEncoding:NSUTF8StringEncoding] options:0 range:NSMakeRange(from, data.length - from)].location;
}

// The text between the first `marker` (from `from` on) and the `closing`
// after it (at most 1000 bytes on), entities decoded and trimmed; nil while
// it isn't all there.
static NSString *YMCNValueAfter(NSData *data, NSString *marker, NSString *closing, NSUInteger from) {
    NSUInteger found = YMCNFind(data, marker, from);
    if (found == NSNotFound) return nil;
    NSUInteger start = found + [marker lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    NSUInteger close = YMCNFind(data, closing, start);
    if (close == NSNotFound || close - start > 1000) return nil;
    NSString *value = [[NSString alloc] initWithData:[data subdataWithRange:NSMakeRange(start, close - start)] encoding:NSUTF8StringEncoding];
    value = [YMCNDecodeEntities(value ?: @"") stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return value.length ? value : nil;
}

// The channel's name in its feed (youtube.com/feeds/videos.xml): the feed's
// own <title>, which comes before its videos'.
static NSString *YMCNNameInFeed(NSData *feed) {
    NSUInteger start = YMCNFind(feed, @"<feed", 0);
    if (start == NSNotFound) return nil;
    NSUInteger title = YMCNFind(feed, @"<title>", start);
    NSUInteger entry = YMCNFind(feed, @"<entry>", start);
    if (title == NSNotFound || (entry != NSNotFound && entry < title)) return nil;
    return YMCNValueAfter(feed, @"<title>", @"</title>", title);
}

// The channel's name in what's come of its (mobile) page so far, looking from
// `from` on. Only its og:title will do: the page opens with a first part
// that's the same for every channel (titled just "YouTube", its <head> over
// within a few KB), and the channel's own part starts some 290 KB in.
static NSString *YMCNNameInPage(NSData *page, NSUInteger from) {
    return YMCNValueAfter(page, @"<meta property=\"og:title\" content=\"", @"\"", from);
}

static void YMCNPumpPages(void);

static NSInteger YMCNStatus(NSURLSessionTask *task) {
    return [task.response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)task.response).statusCode : 0;
}

// Reads channel feeds and pages as they come in, on its own serial queue.
@interface YMCNPageReader : NSObject <NSURLSessionDataDelegate>
- (void)readChannel:(NSString *)channelID handle:(NSString *)handle;
@end

@implementation YMCNPageReader {
    NSMutableDictionary<NSNumber *, NSMutableData *> *_pages;
    NSMutableDictionary<NSNumber *, NSArray<NSString *> *> *_channels; // task -> @[channel id, handle]
    NSMutableSet<NSNumber *> *_feeds;                                  // tasks reading a feed, not a page
}

- (instancetype)init {
    if ((self = [super init])) {
        _pages = [NSMutableDictionary dictionary];
        _channels = [NSMutableDictionary dictionary];
        _feeds = [NSMutableSet set];
    }
    return self;
}

// channelID is validated to UC[A-Za-z0-9_-]{22}, so it needs no escaping.
- (void)read:(NSString *)prefix feed:(BOOL)feed channel:(NSArray<NSString *> *)channel {
    NSURLSessionDataTask *task = [ymCNPageSession dataTaskWithURL:[NSURL URLWithString:[prefix stringByAppendingString:channel[0]]]];
    NSNumber *key = @(task.taskIdentifier);
    _pages[key] = [NSMutableData data];
    _channels[key] = channel;
    if (feed) [_feeds addObject:key];
    [task resume];
}

// The channel's feed first (its name is in the first KB), then, if it has
// none (no videos), its mobile page, up to the name.
- (void)readChannel:(NSString *)channelID handle:(NSString *)handle {
    [self read:@"https://www.youtube.com/feeds/videos.xml?channel_id=" feed:YES channel:@[channelID, handle]];
}

- (void)finishTask:(NSURLSessionTask *)task name:(NSString *)name again:(BOOL)again {
    NSNumber *key = @(task.taskIdentifier);
    NSArray<NSString *> *channel = _channels[key];
    NSUInteger bytes = _pages[key].length;
    BOOL feed = [_feeds containsObject:key];
    [_pages removeObjectForKey:key];
    [_channels removeObjectForKey:key];
    [_feeds removeObject:key];
    if (!channel) return;
    // What a page that isn't the channel's own is called.
    if ([name isEqualToString:@"YouTube"] && ![YMCNKey(channel[1]) isEqualToString:@"youtube"]) name = nil;
    static NSUInteger logged = 0;
    if (logged < 16 && YMDiagIsArmed()) {
        logged++;
        YMDiagLog(@"Chat author @%@ (%@): %@ from its %@ after %lu KB (status %ld)", channel[1], channel[0],
            name ? [NSString stringWithFormat:@"“%@”", name] : @"no name", feed ? @"feed" : @"page",
            (unsigned long)(bytes / 1024), (long)YMCNStatus(task));
    }
    if (!name.length && feed) {
        // Still the same lookup: it keeps its place among those running.
        [self read:@"https://m.youtube.com/channel/" feed:NO channel:channel];
        return;
    }
    if (name.length) {
        YMCNStoreName(channel[1], name);
        YMCNHandleResolved(channel[1]);
    }
    @synchronized (ymCNLock) {
        if (!name.length && again) [ymCNPageRequested removeObject:channel[0]];
        if (ymCNPagesRunning) ymCNPagesRunning--;
    }
    YMCNPumpPages();
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveData:(NSData *)data {
    NSNumber *key = @(dataTask.taskIdentifier);
    NSMutableData *page = _pages[key];
    if (!page) return;
    NSInteger status = YMCNStatus(dataTask);
    if (status != 200) {
        [self finishTask:dataTask name:nil again:status == 0 || status >= 500];
        [dataTask cancel];
        return;
    }
    // A name (at most ~1 KB with its marker) may have begun in the last part.
    NSUInteger before = page.length;
    [page appendData:data];
    BOOL feed = [_feeds containsObject:key];
    NSString *name = feed ? YMCNNameInFeed(page) : YMCNNameInPage(page, before > 1100 ? before - 1100 : 0);
    if (name || page.length > (feed ? kYMCNMaxFeedBytes : kYMCNMaxPageBytes)) {
        [self finishTask:dataTask name:name again:NO];
        [dataTask cancel];
    }
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    NSNumber *key = @(task.taskIdentifier);
    NSMutableData *page = _pages[key];
    if (!page) return; // finished as the name came in
    NSInteger status = YMCNStatus(task);
    NSString *name = nil;
    if (!error && status == 200) name = [_feeds containsObject:key] ? YMCNNameInFeed(page) : YMCNNameInPage(page, 0);
    // Network or server trouble: another try later in the session.
    [self finishTask:task name:name again:error != nil || status == 0 || status >= 500];
}

@end

static YMCNPageReader *ymCNPageReader = nil;

// Starts reading the newest waiting pages, a few at a time.
static void YMCNPumpPages(void) {
    NSMutableArray<NSArray<NSString *> *> *starting = [NSMutableArray array];
    @synchronized (ymCNLock) {
        while (ymCNPagesRunning < kYMCNMaxPagesRunning && ymCNPageWaiting.count) {
            NSString *channelID = ymCNPageWaiting.lastObject;
            [ymCNPageWaiting removeObjectAtIndex:ymCNPageWaiting.count - 1];
            NSString *handle = ymCNChatHandles[channelID];
            if (!handle) {
                [ymCNPageRequested removeObject:channelID];
                continue;
            }
            ymCNPagesRunning++;
            [starting addObject:@[channelID, handle]];
        }
    }
    for (NSArray<NSString *> *channel in starting) {
        [ymCNPageQueue addOperationWithBlock:^{
            [ymCNPageReader readChannel:channel[0] handle:channel[1]];
        }];
    }
}

static void YMCNLookUpChannel(NSString *channelID) {
    @synchronized (ymCNLock) {
        if ([ymCNPageRequested containsObject:channelID]) return;
        [ymCNPageRequested addObject:channelID];
        [ymCNPageWaiting addObject:channelID];
        // Busy chat: the oldest waiting go (they're likely scrolled away).
        while (ymCNPageWaiting.count > kYMCNMaxPagesWaiting) {
            [ymCNPageRequested removeObject:ymCNPageWaiting.firstObject];
            [ymCNPageWaiting removeObjectAtIndex:0];
        }
    }
    YMCNPumpPages();
}

static NSString *YMCNChatChannel(NSString *handle) {
    @synchronized (ymCNLock) {
        return ymCNChatChannels[YMCNKey(handle)];
    }
}

// A chat author seen (any thread): "@handle" (or without the "@") and their
// channel id.
void YMChannelNameNoteChatAuthor(NSString *handle, NSString *channelID) {
    if (!ymCNChatEnabled || ![handle isKindOfClass:NSString.class] || !YMCNIsChannelID(channelID)) return;
    handle = [handle stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if ([handle hasPrefix:@"@"]) handle = [handle substringFromIndex:1];
    if (handle.length < 3 || handle.length > 30) return;
    NSString *key = YMCNKey(handle);
    @synchronized (ymCNLock) {
        if ([ymCNChatChannels[key] isEqualToString:channelID]) return;
        if (ymCNChatChannels.count >= kYMCNMaxChatAuthors) {
            [ymCNChatChannels removeAllObjects];
            [ymCNChatHandles removeAllObjects];
        }
        ymCNChatChannels[key] = channelID;
        ymCNChatHandles[channelID] = key;
    }
}

static void YMCNWaitForHandle(ELMTextNode *node, NSString *handle) {
    NSString *key = YMCNKey(handle);
    @synchronized (ymCNLock) {
        if (ymCNWaiting.count > 300) {
            // Forget handles whose nodes are all gone.
            for (NSString *staleKey in ymCNWaiting.allKeys) {
                if (ymCNWaiting[staleKey].allObjects.count == 0) [ymCNWaiting removeObjectForKey:staleKey];
            }
        }
        NSHashTable *nodes = ymCNWaiting[key];
        if (!nodes) {
            nodes = [NSHashTable weakObjectsHashTable];
            ymCNWaiting[key] = nodes;
        }
        [nodes addObject:node];
    }
}

#pragma mark - Applying

// Main thread. Classifies the node, then shows the cached name or starts a
// lookup that calls back here when it resolves.
static void YMCNProcessTextNode(ELMTextNode *node) {
    if (!node || !(ymCNEnabled || ymCNChatEnabled)) return;
    YMCNNodeState state = YMCNGetState(node);
    NSAttributedString *text = node.attributedText;
    NSString *string = text.string;

    // A chat author's name: its handle was noted from the chat.
    if (ymCNChatEnabled && state != YMCNNodeStateByline) {
        NSRange chatRange = YMCNChatHandleRange(string);
        NSString *handle = chatRange.location == NSNotFound ? nil : [string substringWithRange:NSMakeRange(chatRange.location + 1, chatRange.length - 1)];
        NSString *channelID = handle ? YMCNChatChannel(handle) : nil;
        if (channelID) {
            YMCNSetState(node, YMCNNodeStateChat);
            if (YMCNCachedName(handle)) {
                NSAttributedString *replaced = YMCNReplacedText(text, YES);
                if (replaced) node.attributedText = replaced;
                return;
            }
            YMCNWaitForHandle(node, handle);
            YMCNLookUpChannel(channelID);
            return;
        }
    }
    if (!ymCNEnabled || state == YMCNNodeStateNotByline || state == YMCNNodeStateChat) return;

    NSRange range = YMCNHandleRange(string);
    if (range.location == NSNotFound) return; // not a byline, or it already shows the name

    NSArray<NSString *> *videoIDs = nil;
    if (state != YMCNNodeStateByline) {
        if (!YMCNParent(node)) return; // not in a cell yet; display state brings us back
        NSMutableArray<ELMImageNode *> *pendingImages = [NSMutableArray array];
        videoIDs = YMCNVideoIDsNearNode(node, pendingImages);
        if (videoIDs.count == 0) {
            // No thumbnail URL near it yet. Try once more on the next state
            // change, and let nearby image nodes wake it if one shows up later.
            YMCNSetState(node, state == YMCNNodeStateRetry ? YMCNNodeStateNotByline : YMCNNodeStateRetry);
            @synchronized (ymCNLock) {
                for (ELMImageNode *image in pendingImages) [ymCNImageWatchers setObject:node forKey:image];
            }
            return;
        }
        YMCNSetState(node, YMCNNodeStateByline);
    }

    NSString *handle = [string substringWithRange:NSMakeRange(range.location + 1, range.length - 1)];
    if (YMCNCachedName(handle)) {
        NSAttributedString *replaced = YMCNReplacedText(text, NO);
        if (replaced) node.attributedText = replaced;
        return;
    }
    YMCNWaitForHandle(node, handle);
    YMCNLookUp(videoIDs ?: YMCNVideoIDsNearNode(node, nil));
}

static void YMCNNoteImageURL(ELMImageNode *node, NSURL *url) {
    if (!ymCNEnabled) return;
    NSString *videoID = YMCNVideoIDFromThumbnailURL(url);
    objc_setAssociatedObject(node, kYMCNImageVideoID, videoID, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (!videoID) return;
    ELMTextNode *waiting;
    @synchronized (ymCNLock) {
        waiting = [ymCNImageWatchers objectForKey:node];
        if (waiting) [ymCNImageWatchers removeObjectForKey:node];
    }
    if (waiting) {
        dispatch_async(dispatch_get_main_queue(), ^{
            // A thumbnail turned up next to it: classify it afresh.
            if (YMCNGetState(waiting) != YMCNNodeStateByline) YMCNSetState(waiting, YMCNNodeStateUnknown);
            YMCNProcessTextNode(waiting);
        });
    }
}

#pragma mark - Hooks

%hook ELMTextNode

- (void)setAttributedText:(NSAttributedString *)text {
    if (!(ymCNEnabled || ymCNChatEnabled) || !YMCNStartsWithAt(text.string)) {
        %orig;
        return;
    }
    YMCNNodeState state = YMCNGetState(self);
    if (state == YMCNNodeStateByline || state == YMCNNodeStateChat) {
        // Known byline or chat author getting new text: swap the name in
        // before it's drawn.
        NSAttributedString *replaced = YMCNReplacedText(text, state == YMCNNodeStateChat);
        if (replaced) {
            %orig(replaced);
            return;
        }
        // A chat row reused for an author not looked up yet: classify afresh.
        if (state == YMCNNodeStateChat) YMCNSetState(self, YMCNNodeStateUnknown);
    } else if (state != YMCNNodeStateUnknown) {
        // Ruled out with its old text: classify the new text afresh.
        YMCNSetState(self, YMCNNodeStateUnknown);
    }
    %orig;
    // Nodes not on screen yet are handled by didEnterDisplayState.
    if (state != YMCNNodeStateUnknown || (self.interfaceState & kYMCNOnScreenStates)) {
        __weak ELMTextNode *weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            YMCNProcessTextNode(weakSelf);
        });
    }
}

// Display state comes before the node is on screen, so a cached name is
// swapped in without the handle ever showing. Visible state is a second
// chance for nodes whose thumbnail URL arrived late.
- (void)didEnterDisplayState {
    %orig;
    YMCNProcessTextNode(self);
}

- (void)didEnterVisibleState {
    %orig;
    YMCNProcessTextNode(self);
}

%end

%hook ELMImageNode

- (id)downloadImageWithURL:(NSURL *)URL shouldRetry:(BOOL)retry callbackQueue:(id)queue downloadProgress:(id)progress completion:(id)completion {
    YMCNNoteImageURL(self, URL);
    return %orig;
}

- (void)cachedImageWithURL:(NSURL *)URL callbackQueue:(id)queue completion:(id)completion {
    YMCNNoteImageURL(self, URL);
    %orig;
}

%end

static void YMCNRefreshEnabled(void) {
    ymCNEnabled = IS_ENABLED(ShowChannelName);
    ymCNChatEnabled = IS_ENABLED(ChatChannelNames);
}

%ctor {
    ymCNLock = [NSObject new];
    ymCNCache = [NSMutableDictionary dictionary];
    ymCNRequestedVideos = [NSMutableSet set];
    ymCNWaiting = [NSMutableDictionary dictionary];
    ymCNImageWatchers = [NSMapTable weakToWeakObjectsMapTable];
    ymCNChatChannels = [NSMutableDictionary dictionary];
    ymCNChatHandles = [NSMutableDictionary dictionary];
    ymCNPageWaiting = [NSMutableOrderedSet orderedSet];
    ymCNPageRequested = [NSMutableSet set];

    NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    config.timeoutIntervalForRequest = 15;
    config.HTTPMaximumConnectionsPerHost = 4;
    ymCNSession = [NSURLSession sessionWithConfiguration:config];

    // Channel pages: read as they come in (to stop at the name), one callback
    // at a time.
    ymCNPageQueue = [NSOperationQueue new];
    ymCNPageQueue.maxConcurrentOperationCount = 1;
    ymCNPageReader = [YMCNPageReader new];
    NSURLSessionConfiguration *pageConfig = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    pageConfig.timeoutIntervalForRequest = 15;
    pageConfig.HTTPMaximumConnectionsPerHost = kYMCNMaxPagesRunning;
    ymCNPageSession = [NSURLSession sessionWithConfiguration:pageConfig delegate:ymCNPageReader delegateQueue:ymCNPageQueue];

    YMCNRefreshEnabled();
    [[NSNotificationCenter defaultCenter] addObserverForName:NSUserDefaultsDidChangeNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        YMCNRefreshEnabled();
    }];
    %init;
}
