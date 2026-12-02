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
// Hot paths run for every text node, so the preference is cached here.
static BOOL ymCNEnabled = NO;

static const void *kYMCNNodeState = &kYMCNNodeState;      // NSNumber wrapping YMCNNodeState
static const void *kYMCNImageVideoID = &kYMCNImageVideoID; // NSString video ID of a thumbnail node

// ASInterfaceStateDisplay | ASInterfaceStateVisible
static unsigned char const kYMCNOnScreenStates = (1 << 2) | (1 << 3);

typedef NS_ENUM(NSInteger, YMCNNodeState) {
    YMCNNodeStateUnknown = 0,
    YMCNNodeStateByline,    // sits next to a video thumbnail
    YMCNNodeStateRetry,     // no thumbnail found on the first try
    YMCNNodeStateNotByline, // no thumbnail found on the second try either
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
        if ([entry[@"name"] isKindOfClass:[NSString class]] && [entry[@"expires"] doubleValue] > now) ymCNCache[key] = entry;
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
// nil when there's nothing to swap.
static NSAttributedString *YMCNReplacedText(NSAttributedString *text) {
    NSString *string = text.string;
    NSRange range = YMCNHandleRange(string);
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
    if (!node || !ymCNEnabled) return;
    YMCNNodeState state = YMCNGetState(node);
    if (state == YMCNNodeStateNotByline) return;

    NSAttributedString *text = node.attributedText;
    NSString *string = text.string;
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
        NSAttributedString *replaced = YMCNReplacedText(text);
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
    if (!ymCNEnabled || !YMCNStartsWithAt(text.string)) {
        %orig;
        return;
    }
    YMCNNodeState state = YMCNGetState(self);
    if (state == YMCNNodeStateByline) {
        // Known byline getting new text: swap the name in before it's drawn.
        NSAttributedString *replaced = YMCNReplacedText(text);
        if (replaced) {
            %orig(replaced);
            return;
        }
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
}

%ctor {
    ymCNLock = [NSObject new];
    ymCNCache = [NSMutableDictionary dictionary];
    ymCNRequestedVideos = [NSMutableSet set];
    ymCNWaiting = [NSMutableDictionary dictionary];
    ymCNImageWatchers = [NSMapTable weakToWeakObjectsMapTable];

    NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    config.timeoutIntervalForRequest = 15;
    config.HTTPMaximumConnectionsPerHost = 4;
    ymCNSession = [NSURLSession sessionWithConfiguration:config];

    YMCNRefreshEnabled();
    [[NSNotificationCenter defaultCenter] addObserverForName:NSUserDefaultsDidChangeNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        YMCNRefreshEnabled();
    }];
    %init;
}
