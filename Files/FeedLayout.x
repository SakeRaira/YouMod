#import "Headers.h"
#import <objc/message.h>
#import <objc/runtime.h>

// Two feed options.
//
// Hide Home tabs (HideHomeTabs)
//   YouTube's redesigned Home shows a row of tabs above the feed (Home,
//   Subscriptions, Music, Live…). With the option on, only the Home tab is
//   kept and the tab bar is turned off, so the feed starts under the top bar.
//   Subscriptions stays reachable from the bottom tab bar.
//   Approach from ytkace's HomeTabs.mm (MIT, https://github.com/itzzace/ytkace).
//
// Hide feed video buttons (HideFeedActions)
//   Some feeds show like / comment / save buttons next to the metadata line
//   under each video, squeezing the channel name. The buttons are found by
//   the name of the icon YouTube loads for them, which doesn't depend on the
//   app language: ELMImageNode -localImageWithImage:boosted: asks
//   YTELMResourceLoaderImpl -imageWithName:… for the icon, so the name is
//   noted on the node that asked (technique from ytkace's
//   ContentVisibilityHooks.mm). Accessibility identifiers of the form
//   "…like…button" are recognised as well.
//
//   In a cell that shows a video thumbnail, each button is taken out of the
//   layout together with the enclosing nodes that hold nothing but buttons:
//   no image loaded from a URL (thumbnail, avatar), no text other than a
//   count, no ⋮ menu, and no taller than one row. The nodes left on the same
//   line may then grow into the freed space, which widens the channel name.
//   Cells that also show a dislike or remix button (the player's action bar,
//   Shorts, posts) are left alone.
//
//   "Copy feed layout" puts the node trees of the last feed videos on the
//   clipboard, for when YouTube builds the row in a way this doesn't expect.

static BOOL ymFLHideTabs = NO;
static BOOL ymFLHideActions = NO;

#pragma mark - Home tabs

static id YMFLObject(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    return [object respondsToSelector:selector] ? ((id (*)(id, SEL))objc_msgSend)(object, selector) : nil;
}

static void YMFLSetBool(id object, NSString *name, BOOL value) {
    SEL selector = NSSelectorFromString(name);
    if ([object respondsToSelector:selector]) ((void (*)(id, SEL, BOOL))objc_msgSend)(object, selector, value);
}

static NSString *YMFLTabBrowseID(id tab) {
    id endpoint = YMFLObject(YMFLObject(YMFLObject(tab, @"tabRenderer"), @"endpoint"), @"browseEndpoint");
    id browseID = YMFLObject(endpoint, @"browseId");
    return [browseID isKindOfClass:[NSString class]] ? browseID : nil;
}

// renderer: a YTISingleColumnBrowseResultsRenderer. Only Home's has a
// FEwhat_to_watch or FEsubscriptions tab; channel pages and others are left
// as they are.
static void YMFLTrimHomeTabs(id renderer) {
    if (!ymFLHideTabs || !renderer) return;
    NSMutableArray *tabs = YMFLObject(renderer, @"tabsArray");
    if (![tabs isKindOfClass:[NSMutableArray class]] || tabs.count < 2) return;
    id home = nil;
    BOOL subscriptions = NO;
    for (id tab in tabs) {
        NSString *browseID = YMFLTabBrowseID(tab);
        if (!home && [browseID isEqualToString:@"FEwhat_to_watch"]) home = tab;
        if ([browseID isEqualToString:@"FEsubscriptions"]) subscriptions = YES;
    }
    // The selected Home tab can come without an endpoint of its own.
    if (!home && subscriptions) home = tabs.firstObject;
    if (!home) return;
    [tabs setArray:@[home]];
    YMFLSetBool(renderer, @"setHideTabBar:", YES);
    YMFLSetBool(renderer, @"setDisableTabSwiping:", YES);
    YMFLSetBool(YMFLObject(home, @"tabRenderer"), @"setHasPresentationStyle:", NO);
}

static void YMFLTrimHomeTabsInResponse(id response) {
    YMFLTrimHomeTabs(YMFLObject(YMFLObject(response, @"contents"), @"singleColumnBrowseResultsRenderer"));
}

%hook YTColdConfig
- (BOOL)mainAppCoreClientIosEnableScrollableTabsInFox { return ymFLHideTabs ? NO : %orig; }
- (BOOL)mainAppCoreClientEnableCollapsingTabsAfterDwellInFox { return ymFLHideTabs ? NO : %orig; }
- (BOOL)mainAppCoreClientIosEnableCollapsingTabsAfterDwellInFox { return ymFLHideTabs ? NO : %orig; }
%end

%hook YTTabsViewController
- (void)loadWithModel:(id)model {
    YMFLTrimHomeTabs(model);
    %orig;
}
- (void)loadWithModel:(id)model reloadContentViewControllers:(BOOL)reload {
    YMFLTrimHomeTabs(model);
    %orig;
}
- (void)updateWithModel:(id)model isDefaultModel:(BOOL)isDefault reloadContentViewControllers:(BOOL)reload {
    YMFLTrimHomeTabs(model);
    %orig;
}
%end

%hook YTBrowseViewController
- (void)loadWithResponse:(id)response {
    YMFLTrimHomeTabsInResponse(response);
    %orig;
}
- (void)loadWithInitialResponse:(id)response {
    YMFLTrimHomeTabsInResponse(response);
    %orig;
}
%end

#pragma mark - Feed buttons: state

static const void *kYMFLIconName = &kYMFLIconName;           // NSString: icon the image node shows
static const void *kYMFLNetworkImage = &kYMFLNetworkImage;   // @YES: the image node loads from a URL
static const void *kYMFLThumbnail = &kYMFLThumbnail;         // @YES: …and that URL is a video thumbnail
static const void *kYMFLScanPending = &kYMFLScanPending;     // @YES on a cell with a scan queued
static const void *kYMFLRetries = &kYMFLRetries;             // NSNumber on a cell: rescans left for unmeasured buttons
static const void *kYMFLDone = &kYMFLDone;                   // @YES on a button already dealt with
static const void *kYMFLRemoved = &kYMFLRemoved;             // @YES on a node taken out of the layout

static CGFloat const kYMFLMaxRowHeight = 52;
static NSUInteger const kYMFLCellBudget = 800;
static NSUInteger const kYMFLRowBudget = 80;

static __thread void *ymFLLoadingImageNode = NULL;
static BOOL ymFLLocalImageHooked = NO;
static BOOL ymFLResourceHooked = NO;
static BOOL ymFLResourceHDRHooked = NO;

// For "Copy feed layout"; touched on the main thread only, except the icon
// name list, which is guarded by ymFLStatsLock.
static NSPointerArray *ymFLRecentActionCells = nil;
static NSPointerArray *ymFLRecentLockupCells = nil;
static NSObject *ymFLStatsLock = nil;
static NSMutableOrderedSet<NSString *> *ymFLIconNamesSeen = nil;
static NSUInteger ymFLScans = 0;
static NSUInteger ymFLRemovals = 0;

typedef NS_ENUM(NSInteger, YMFLKind) {
    YMFLKindNone = 0,
    YMFLKindAction, // like, comment, save, share: removed
    YMFLKindKeep,   // ⋮ menu: never removed with the buttons
    YMFLKindBlock,  // dislike, remix: not a feed video's row, leave the cell alone
};

static YMFLKind YMFLKindForIconName(NSString *name) {
    NSString *icon = name.lastPathComponent.lowercaseString;
    if (icon.length == 0) return YMFLKindNone;
    if ([icon containsString:@"dislike"] || [icon containsString:@"thumb_down"] || [icon containsString:@"remix"]) return YMFLKindBlock;
    if ([icon containsString:@"overflow"] || [icon containsString:@"more_vert"] || [icon containsString:@"more_horiz"]) return YMFLKindKeep;
    for (NSString *word in @[@"thumb_up", @"like", @"comment", @"bubble", @"bookmark", @"playlist_add", @"library_add", @"save", @"add_to", @"share"]) {
        if ([icon containsString:word]) return YMFLKindAction;
    }
    return YMFLKindNone;
}

static YMFLKind YMFLKindForIdentifier(NSString *identifier) {
    NSString *token = identifier.lowercaseString;
    if (token.length == 0) return YMFLKindNone;
    if ([token containsString:@"dislike"] || [token containsString:@"remix"]) return YMFLKindBlock;
    if (![token containsString:@"button"]) return YMFLKindNone;
    for (NSString *word in @[@"like", @"comment", @"add_to", @"save", @"share"]) {
        if ([token containsString:word]) return YMFLKindAction;
    }
    return YMFLKindNone;
}

static YMFLKind YMFLKindOfNode(ASDisplayNode *node) {
    NSString *icon = objc_getAssociatedObject(node, kYMFLIconName);
    YMFLKind kind = icon ? YMFLKindForIconName(icon) : YMFLKindNone;
    if (kind != YMFLKindNone) return kind;
    return YMFLKindForIdentifier(node.accessibilityIdentifier);
}

#pragma mark - Feed buttons: node tree

// Parent in the layout (yoga) tree, which is what removal edits.
static ASDisplayNode *YMFLLayoutParent(ASDisplayNode *node) {
    return node.yogaParent ?: ([node respondsToSelector:@selector(supernode)] ? node.supernode : nil);
}

static NSArray *YMFLChildren(ASDisplayNode *node) {
    NSArray *subnodes = [node respondsToSelector:@selector(subnodes)] ? node.subnodes : nil;
    return subnodes.count > 0 ? subnodes : node.yogaChildren;
}

static ASDisplayNode *YMFLCellOf(ASDisplayNode *node) {
    for (int level = 0; node && level < 60; level++) {
        if ([node isKindOfClass:%c(ASCellNode)]) return node;
        ASDisplayNode *parent = [node respondsToSelector:@selector(supernode)] ? node.supernode : nil;
        node = parent ?: node.yogaParent;
    }
    return nil;
}

static CGSize YMFLSize(ASDisplayNode *node) {
    CGSize size = node.frame.size;
    if (size.width <= 0 || size.height <= 0) size = node.calculatedSize;
    return size;
}

static NSString *YMFLText(ASDisplayNode *node) {
    if (![node respondsToSelector:@selector(attributedText)]) return nil;
    id text = ((id (*)(id, SEL))objc_msgSend)(node, @selector(attributedText));
    return [text isKindOfClass:[NSAttributedString class]] ? [(NSAttributedString *)text string] : nil;
}

// "1.2万", "345", "12K", "コメント 3": what a button shows next to its icon.
static BOOL YMFLIsCountText(NSString *text) {
    NSMutableString *trimmed = [NSMutableString string];
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar c = [text characterAtIndex:i];
        if (c == 0x200E || c == 0x200F || (c >= 0x202A && c <= 0x202E) || (c >= 0x2066 && c <= 0x2069)) continue;
        [trimmed appendFormat:@"%C", c];
    }
    NSString *string = [trimmed stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (string.length == 0) return YES;
    if (string.length > 10) return NO;
    BOOL digit = NO;
    NSCharacterSet *digits = [NSCharacterSet decimalDigitCharacterSet];
    for (NSUInteger i = 0; i < string.length; i++) {
        unichar c = [string characterAtIndex:i];
        // Metadata separators and handles belong to the byline, not a button.
        if (c == 0x2022 || c == 0x00B7 || c == 0x30FB || c == 0xFF65 || c == '@' || c == '\n') return NO;
        if ([digits characterIsMember:c]) digit = YES;
    }
    return digit;
}

// Whether node's subtree holds nothing but buttons: no image loaded from a
// URL, no ⋮ menu, no dislike/remix, no text other than counts (unless
// allowLabels), and it's one row tall at most.
static BOOL YMFLHoldsOnlyButtons(ASDisplayNode *node, BOOL allowLabels) {
    CGSize size = YMFLSize(node);
    if (size.height <= 0 || size.height > kYMFLMaxRowHeight) return NO;
    NSMutableArray *queue = [NSMutableArray arrayWithObject:node];
    for (NSUInteger index = 0; index < queue.count; index++) {
        if (index >= kYMFLRowBudget) return NO;
        ASDisplayNode *current = queue[index];
        if (objc_getAssociatedObject(current, kYMFLRemoved)) continue;
        if (objc_getAssociatedObject(current, kYMFLNetworkImage)) return NO;
        YMFLKind kind = YMFLKindOfNode(current);
        if (kind == YMFLKindKeep || kind == YMFLKindBlock) return NO;
        NSString *text = YMFLText(current);
        if (text && !allowLabels && !YMFLIsCountText(text)) return NO;
        for (ASDisplayNode *child in YMFLChildren(current)) {
            if ([child isKindOfClass:%c(ASDisplayNode)]) [queue addObject:child];
        }
    }
    return YES;
}

static BOOL YMFLHoldsText(ASDisplayNode *node) {
    NSMutableArray *queue = [NSMutableArray arrayWithObject:node];
    for (NSUInteger index = 0; index < queue.count && index < kYMFLRowBudget; index++) {
        ASDisplayNode *current = queue[index];
        if (YMFLText(current).length > 0) return YES;
        for (ASDisplayNode *child in YMFLChildren(current)) {
            if ([child isKindOfClass:%c(ASDisplayNode)]) [queue addObject:child];
        }
    }
    return NO;
}

static void YMFLRemember(NSPointerArray *list, ASDisplayNode *cell) {
    [list addPointer:NULL];
    [list compact];
    for (NSUInteger i = 0; i < list.count; i++) {
        if ([list pointerAtIndex:i] == (__bridge void *)cell) {
            [list removePointerAtIndex:i];
            break;
        }
    }
    [list addPointer:(__bridge void *)cell];
    while (list.count > 3) [list removePointerAtIndex:0];
}

#pragma mark - Feed buttons: removal

typedef NS_ENUM(NSInteger, YMFLResult) {
    YMFLResultRemoved,
    YMFLResultKept,     // nothing safe to remove around it
    YMFLResultNotReady, // not laid out yet
};

static YMFLResult YMFLRemoveButton(ASDisplayNode *button, ASDisplayNode *cell) {
    CGSize buttonSize = YMFLSize(button);
    if (buttonSize.width <= 0 || buttonSize.height <= 0) return YMFLResultNotReady;
    // A button may carry its own label ("コメント"); what encloses it may not.
    if (!YMFLHoldsOnlyButtons(button, YES)) return YMFLResultKept;

    // Climb while the parent still holds nothing but buttons; the highest
    // node reached that is a yoga child of its parent is what goes.
    ASDisplayNode *target = nil;
    ASDisplayNode *node = button;
    for (int level = 0; node && level < 12; level++) {
        ASDisplayNode *parent = YMFLLayoutParent(node);
        if (!parent) break;
        if ([parent.yogaChildren indexOfObjectIdenticalTo:node] != NSNotFound) target = node;
        if (parent == cell || [parent isKindOfClass:%c(ASCellNode)] || !YMFLHoldsOnlyButtons(parent, NO)) break;
        node = parent;
    }
    if (!target) return YMFLResultKept;

    ASDisplayNode *parent = target.yogaParent;
    if (!parent) return YMFLResultKept;
    CGRect removedFrame = target.frame;
    [parent removeYogaChild:target];
    target.hidden = YES; // its view can linger until the next layout pass
    objc_setAssociatedObject(target, kYMFLRemoved, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    ymFLRemovals++;

    // Let what shares the line with the buttons (the channel name) use the
    // space they leave.
    for (ASDisplayNode *sibling in parent.yogaChildren) {
        CGRect frame = sibling.frame;
        BOOL sameLine = CGRectGetMinY(frame) < CGRectGetMaxY(removedFrame) && CGRectGetMinY(removedFrame) < CGRectGetMaxY(frame);
        if (!sameLine || !YMFLHoldsText(sibling)) continue;
        ASLayoutElementStyleYoga *style = sibling.style;
        style.flexGrow = 1;
        style.flexShrink = 1;
    }
    [parent setNeedsLayout];
    [cell setNeedsLayout];
    return YMFLResultRemoved;
}

static void YMFLScheduleCellScan(ASDisplayNode *cell, NSTimeInterval delay);

static void YMFLScanCell(ASDisplayNode *cell) {
    if (!ymFLHideActions || !cell) return;
    ymFLScans++;
    NSMutableArray<ASDisplayNode *> *buttons = [NSMutableArray array];
    BOOL thumbnail = NO, blocked = NO, anyAction = NO;
    NSMutableArray *queue = [NSMutableArray arrayWithObject:cell];
    for (NSUInteger index = 0; index < queue.count && index < kYMFLCellBudget; index++) {
        ASDisplayNode *node = queue[index];
        if (objc_getAssociatedObject(node, kYMFLRemoved)) continue;
        if (objc_getAssociatedObject(node, kYMFLThumbnail)) thumbnail = YES;
        YMFLKind kind = YMFLKindOfNode(node);
        if (kind == YMFLKindBlock) blocked = YES;
        if (kind == YMFLKindAction) {
            anyAction = YES;
            if (!objc_getAssociatedObject(node, kYMFLDone)) [buttons addObject:node];
        }
        for (ASDisplayNode *child in YMFLChildren(node)) {
            if ([child isKindOfClass:%c(ASDisplayNode)]) [queue addObject:child];
        }
    }
    if (!thumbnail) return;
    YMFLRemember(ymFLRecentLockupCells, cell);
    if (anyAction) YMFLRemember(ymFLRecentActionCells, cell);
    if (blocked || buttons.count == 0) return;

    BOOL notReady = NO;
    for (ASDisplayNode *button in buttons) {
        if (objc_getAssociatedObject(button, kYMFLDone)) continue; // inside a row removed just now
        YMFLResult result = YMFLRemoveButton(button, cell);
        if (result == YMFLResultNotReady) {
            notReady = YES;
            continue;
        }
        objc_setAssociatedObject(button, kYMFLDone, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (result == YMFLResultRemoved) {
            // Buttons inside the removed node are gone with it.
            for (ASDisplayNode *other in buttons) {
                for (ASDisplayNode *up = other; up && up != cell; up = YMFLLayoutParent(up)) {
                    if (objc_getAssociatedObject(up, kYMFLRemoved)) {
                        objc_setAssociatedObject(other, kYMFLDone, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                        break;
                    }
                }
            }
        }
    }
    if (notReady) {
        // Not laid out yet: look again shortly, a few times at most.
        NSNumber *left = objc_getAssociatedObject(cell, kYMFLRetries);
        NSInteger retries = left ? left.integerValue : 3;
        if (retries > 0) {
            objc_setAssociatedObject(cell, kYMFLRetries, @(retries - 1), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            YMFLScheduleCellScan(cell, 0.25);
        }
    }
}

// Main thread. Coalesces the scans several nodes of one cell ask for.
static void YMFLScheduleCellScan(ASDisplayNode *cell, NSTimeInterval delay) {
    if (!cell || objc_getAssociatedObject(cell, kYMFLScanPending)) return;
    objc_setAssociatedObject(cell, kYMFLScanPending, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    __weak ASDisplayNode *weakCell = cell;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        ASDisplayNode *strongCell = weakCell;
        if (!strongCell) return;
        objc_setAssociatedObject(strongCell, kYMFLScanPending, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        YMFLScanCell(strongCell);
    });
}

static void YMFLScanAround(ASDisplayNode *node) {
    if (!ymFLHideActions || !node) return;
    YMFLScheduleCellScan(YMFLCellOf(node), 0);
}

static BOOL YMFLWorthScanning(ASDisplayNode *node) {
    if (objc_getAssociatedObject(node, kYMFLThumbnail)) return YES;
    NSString *icon = objc_getAssociatedObject(node, kYMFLIconName);
    return icon && YMFLKindForIconName(icon) == YMFLKindAction && !objc_getAssociatedObject(node, kYMFLDone);
}

#pragma mark - Feed buttons: hooks

static void YMFLTagLoadingNode(NSString *name) {
    void *pointer = ymFLLoadingImageNode;
    if (!pointer || ![name isKindOfClass:[NSString class]]) return;
    ASDisplayNode *node = (__bridge ASDisplayNode *)pointer;
    objc_setAssociatedObject(node, kYMFLIconName, name, OBJC_ASSOCIATION_COPY_NONATOMIC);
    if (!ymFLHideActions) return;
    @synchronized (ymFLStatsLock) {
        if (ymFLIconNamesSeen.count < 120) [ymFLIconNamesSeen addObject:name];
    }
    // The icon can arrive after the cell is on screen.
    if (YMFLKindForIconName(name) != YMFLKindAction) return;
    __weak ASDisplayNode *weakNode = node;
    dispatch_async(dispatch_get_main_queue(), ^{
        YMFLScanAround(weakNode);
    });
}

static void YMFLNoteImageURL(ASDisplayNode *node, NSURL *url) {
    if (!url) return;
    objc_setAssociatedObject(node, kYMFLNetworkImage, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSString *path = url.path;
    BOOL thumbnail = [url.host hasSuffix:@"ytimg.com"] && ([path hasPrefix:@"/vi/"] || [path hasPrefix:@"/vi_webp/"] || [path hasPrefix:@"/an_webp/"]);
    objc_setAssociatedObject(node, kYMFLThumbnail, thumbnail ? @YES : nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

%hook ELMImageNode

- (id)downloadImageWithURL:(NSURL *)URL shouldRetry:(BOOL)retry callbackQueue:(id)queue downloadProgress:(id)progress completion:(id)completion {
    YMFLNoteImageURL(self, URL);
    return %orig;
}

- (void)cachedImageWithURL:(NSURL *)URL callbackQueue:(id)queue completion:(id)completion {
    YMFLNoteImageURL(self, URL);
    %orig;
}

- (void)didEnterDisplayState {
    %orig;
    if (ymFLHideActions && YMFLWorthScanning(self)) YMFLScanAround(self);
}

- (void)didEnterVisibleState {
    %orig;
    if (ymFLHideActions && YMFLWorthScanning(self)) YMFLScanAround(self);
}

%end

// Installed only when the methods have the shapes below.
%group YMFLLocalImage
%hook ELMImageNode
- (id)localImageWithImage:(const void *)image boosted:(BOOL *)boosted {
    void *previous = ymFLLoadingImageNode;
    ymFLLoadingImageNode = (__bridge void *)self;
    id result = %orig;
    ymFLLoadingImageNode = previous;
    return result;
}
%end
%end

%group YMFLResourceImage
%hook YTELMResourceLoaderImpl
- (id)imageWithName:(NSString *)name color:(id)color bundleId:(id)bundleId {
    YMFLTagLoadingNode(name);
    return %orig;
}
%end
%end

%group YMFLResourceImageHDR
%hook YTELMResourceLoaderImpl
- (id)imageWithName:(NSString *)name color:(id)color bundleId:(id)bundleId hdrUIBoostRatio:(float)ratio {
    YMFLTagLoadingNode(name);
    return %orig;
}
%end
%end

#pragma mark - Copy feed layout

static void YMFLDumpNode(NSMutableString *out, ASDisplayNode *node, NSUInteger depth, NSUInteger *budget) {
    if (!node || *budget == 0) return;
    (*budget)--;
    NSMutableString *line = [NSMutableString string];
    for (NSUInteger i = 0; i < MIN(depth, (NSUInteger)30); i++) [line appendString:@"  "];
    CGSize size = YMFLSize(node);
    [line appendFormat:@"%@ %.0fx%.0f", NSStringFromClass([node class]), size.width, size.height];
    NSString *identifier = node.accessibilityIdentifier;
    if (identifier.length) [line appendFormat:@" id=%@", identifier];
    NSString *icon = objc_getAssociatedObject(node, kYMFLIconName);
    if (icon) [line appendFormat:@" icon=%@", icon];
    if (objc_getAssociatedObject(node, kYMFLThumbnail)) [line appendString:@" THUMB"];
    else if (objc_getAssociatedObject(node, kYMFLNetworkImage)) [line appendString:@" URLIMG"];
    if (objc_getAssociatedObject(node, kYMFLRemoved)) [line appendString:@" REMOVED"];
    if (node.isHidden) [line appendString:@" hidden"];
    NSString *text = YMFLText(node);
    if (text.length) {
        NSString *flat = [[text stringByReplacingOccurrencesOfString:@"\n" withString:@" / "] stringByReplacingOccurrencesOfString:@"\"" withString:@"'"];
        if (flat.length > 48) flat = [[flat substringToIndex:48] stringByAppendingString:@"…"];
        [line appendFormat:@" \"%@\"", flat];
    }
    NSArray *yoga = node.yogaChildren;
    NSArray *children = YMFLChildren(node);
    if (yoga.count != children.count) [line appendFormat:@" yoga=%lu", (unsigned long)yoga.count];
    NSString *description = [node description];
    if ([description containsString:@".eml"] || [description containsString:@"id."]) {
        NSString *flat = [description stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
        if (flat.length > 110) flat = [[flat substringToIndex:110] stringByAppendingString:@"…"];
        [line appendFormat:@" desc=%@", flat];
    }
    [out appendString:line];
    [out appendString:@"\n"];
    for (ASDisplayNode *child in children) {
        if ([child isKindOfClass:%c(ASDisplayNode)]) YMFLDumpNode(out, child, depth + 1, budget);
    }
}

static NSString *YMFLHookState(BOOL hooked, Class cls, NSString *selectorName) {
    if (hooked) return @"on";
    Method method = cls ? class_getInstanceMethod(cls, NSSelectorFromString(selectorName)) : NULL;
    const char *types = method ? method_getTypeEncoding(method) : NULL;
    return types ? [NSString stringWithFormat:@"off (%s)", types] : @"off (missing)";
}

void YMFeedLayoutCopy(void) {
    NSMutableString *out = [NSMutableString string];
    NSString *version = [NSBundle mainBundle].infoDictionary[@"CFBundleShortVersionString"];
    [out appendFormat:@"YouMod feed layout — YouTube %@\n", version ?: @"?"];
    [out appendFormat:@"hooks: localImage=%@ imageWithName=%@ imageWithNameHDR=%@\n",
        YMFLHookState(ymFLLocalImageHooked, %c(ELMImageNode), @"localImageWithImage:boosted:"),
        YMFLHookState(ymFLResourceHooked, %c(YTELMResourceLoaderImpl), @"imageWithName:color:bundleId:"),
        YMFLHookState(ymFLResourceHDRHooked, %c(YTELMResourceLoaderImpl), @"imageWithName:color:bundleId:hdrUIBoostRatio:")];
    [out appendFormat:@"scans=%lu removed=%lu\n", (unsigned long)ymFLScans, (unsigned long)ymFLRemovals];
    @synchronized (ymFLStatsLock) {
        [out appendFormat:@"icons seen: %@\n", [ymFLIconNamesSeen.array componentsJoinedByString:@", "]];
    }

    [ymFLRecentActionCells compact];
    [ymFLRecentLockupCells compact];
    NSMutableArray<ASDisplayNode *> *cells = [NSMutableArray array];
    for (NSPointerArray *list in @[ymFLRecentActionCells, ymFLRecentLockupCells]) {
        for (NSUInteger i = list.count; i > 0 && cells.count < 3; i--) {
            ASDisplayNode *cell = (__bridge ASDisplayNode *)[list pointerAtIndex:i - 1];
            if (cell && [cells indexOfObjectIdenticalTo:cell] == NSNotFound) [cells addObject:cell];
        }
    }
    if (cells.count == 0) {
        YouModShowPill(LOC(@"FEED_LAYOUT_EMPTY"), NO);
        return;
    }
    for (ASDisplayNode *cell in cells) {
        NSString *controller = @"?";
        if ([cell respondsToSelector:@selector(closestViewController)]) {
            UIViewController *vc = [cell closestViewController];
            if (vc) controller = NSStringFromClass([vc class]);
        }
        [out appendFormat:@"\n== cell in %@\n", controller];
        NSUInteger budget = 250;
        YMFLDumpNode(out, cell, 0, &budget);
        if (budget == 0) [out appendString:@"(cut)\n"];
    }
    UIPasteboard.generalPasteboard.string = out;
    YouModShowPill(LOC(@"FEED_LAYOUT_COPIED"), YES);
}

#pragma mark - Setup

static void YMFLRefreshEnabled(void) {
    ymFLHideTabs = IS_ENABLED(HideHomeTabs);
    ymFLHideActions = IS_ENABLED(HideFeedActions);
}

static BOOL YMFLHasArgumentType(Method method, unsigned int index, const char *type) {
    if (!method) return NO;
    char *actual = method_copyArgumentType(method, index);
    BOOL same = actual && strcmp(actual, type) == 0;
    free(actual);
    return same;
}

%ctor {
    ymFLStatsLock = [NSObject new];
    ymFLIconNamesSeen = [NSMutableOrderedSet orderedSet];
    ymFLRecentActionCells = [NSPointerArray weakObjectsPointerArray];
    ymFLRecentLockupCells = [NSPointerArray weakObjectsPointerArray];
    YMFLRefreshEnabled();
    [[NSNotificationCenter defaultCenter] addObserverForName:NSUserDefaultsDidChangeNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        YMFLRefreshEnabled();
    }];
    %init;

    // Icon names: only hook the shapes this was written for.
    Method localImage = class_getInstanceMethod(%c(ELMImageNode), NSSelectorFromString(@"localImageWithImage:boosted:"));
    const char *localTypes = localImage ? method_getTypeEncoding(localImage) : NULL;
    if (localTypes && strcmp(localTypes, "@32@0:8r^v16^B24") == 0) {
        %init(YMFLLocalImage);
        ymFLLocalImageHooked = YES;
        Class loader = %c(YTELMResourceLoaderImpl);
        Method plain = loader ? class_getInstanceMethod(loader, NSSelectorFromString(@"imageWithName:color:bundleId:")) : NULL;
        if (plain && method_getNumberOfArguments(plain) == 5) {
            %init(YMFLResourceImage);
            ymFLResourceHooked = YES;
        }
        Method hdr = loader ? class_getInstanceMethod(loader, NSSelectorFromString(@"imageWithName:color:bundleId:hdrUIBoostRatio:")) : NULL;
        if (hdr && method_getNumberOfArguments(hdr) == 6 && YMFLHasArgumentType(hdr, 5, "f")) {
            %init(YMFLResourceImageHDR);
            ymFLResourceHDRHooked = YES;
        }
    }
}
