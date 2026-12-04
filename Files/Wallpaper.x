#import "Headers.h"
#import <PhotosUI/PhotosUI.h>
#import <objc/message.h>
#import <os/lock.h>

// Wallpaper: a picture behind YouTube's pages.
//
// One wallpaper view sits at the very back of the app's window. YouTube's page
// backgrounds are made clear so it shows through. The surfaces that cover
// other pages (each screen in a navigation stack, full-screen modals, the
// header, the tab bar, the list under the player, the comments/description
// panels) get a plate at the bottom of their layer: a mirror of the window's
// wallpaper (Core Animation's portal layer), so they still hide what's under
// them but show the wallpaper instead of a flat color. Same approach as the
// wallpaper in the NeoFreeBird fork.
//
// Turning it on or off takes a restart (page colors are baked into views as
// they're made); a new picture or opacity applies right away.

@interface UIViewController (YouModWallpaperSettingsRefresh)
- (void)updateDisplayedItemsAnimated:(BOOL)animated;
@end

@interface YTTokensColorPalette : NSObject
- (UIColor *)baseBackground;
- (UIColor *)resolveWithDynamicColor:(id)token;
@end

@interface YTChannelListSubMenuView : UIView
@end

@interface YTChannelSubMenuView : UIView
@end

@interface YTSortFilterHeaderView : UIView
@end

@interface YTFilterChipBarView : UIView
@end

@interface YTChipCloudCell : UICollectionViewCell
@end

@interface YTSubheaderContainerView : UIView
@end

@interface YTHeaderContentComboView : UIView
@end

@interface YTMySubsFilterHeaderView : UIView
@end

@interface YTDirectionalLightMetalView : UIView // an MTKView
@end

@interface YTWatchView : UIView // the watch page under the status bar
@end

@interface _ASDisplayLayer : CALayer
@end

static const void *kYMWPPlateKey = &kYMWPPlateKey;
static const void *kYMWPSourceKey = &kYMWPSourceKey;
static const void *kYMWPPickerDelegateKey = &kYMWPPickerDelegateKey;

static BOOL sWPActive;         // decided at launch: the hooks below are installed
static UIImage *sWPImage;      // the picture (nil: none chosen yet)
static CGFloat sWPOpacity = 0.5;
static NSHashTable<UIView *> *sWPSources;
static NSHashTable<UIView *> *sWPHosts;

#pragma mark - Options and storage

BOOL YMWallpaperEnabledAtLaunch(void) {
    static BOOL enabled;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        enabled = IS_ENABLED(Wallpaper);
    });
    return enabled;
}

static NSURL *YMWPFileURL(void) {
    NSURL *support = [[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
    return [[support URLByAppendingPathComponent:@"YouMod" isDirectory:YES] URLByAppendingPathComponent:@"Wallpaper.jpg"];
}

BOOL YMWallpaperFileExists(void) {
    NSNumber *size = nil;
    return [YMWPFileURL() getResourceValue:&size forKey:NSURLFileSizeKey error:nil] && size.unsignedLongLongValue > 0;
}

static CGFloat YMWPReadOpacity(void) {
    float value = [[NSUserDefaults standardUserDefaults] floatForKey:WallpaperOpacity];
    if (value <= 0) value = 50;
    return MAX(5.0, MIN(value, 100.0)) / 100.0;
}

static UIImage *YMWPLoadImage(void) {
    NSData *data = [NSData dataWithContentsOfURL:YMWPFileURL()];
    if (!data.length) return nil;
    UIImage *image = [UIImage imageWithData:data scale:1];
    if (@available(iOS 15.0, *)) {
        UIImage *prepared = [image imageByPreparingForDisplay];
        if (prepared) image = prepared;
    }
    return image;
}

// YouTube's own page color, under the picture (and where it's see-through).
static UIColor *YMWPBaseColor(void) {
    static UIColor *color;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        color = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *traits) {
            if (traits.userInterfaceStyle == UIUserInterfaceStyleDark) {
                return IS_ENABLED(OLEDTheme) ? UIColor.blackColor : [UIColor colorWithRed:15 / 255.0 green:15 / 255.0 blue:15 / 255.0 alpha:1];
            }
            return UIColor.whiteColor;
        }];
    });
    return color;
}

static NSDictionary *YMWPNoActions(void) {
    static NSDictionary *actions;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        actions = @{
            @"bounds": NSNull.null, @"position": NSNull.null, @"frame": NSNull.null,
            @"contents": NSNull.null, @"opacity": NSNull.null, @"backgroundColor": NSNull.null,
            @"cornerRadius": NSNull.null, @"hidden": NSNull.null, @"sublayers": NSNull.null,
            @"onOrderIn": NSNull.null, @"onOrderOut": NSNull.null,
        };
    });
    return actions;
}

static BOOL YMWPIsAppWindow(UIWindow *window) {
    if (!window || window.windowLevel != UIWindowLevelNormal) return NO;
    return [NSStringFromClass(window.rootViewController.class) hasPrefix:@"YT"];
}

#pragma mark - Putting ours at the back, without a fight

// Ours are put back at the back while YouTube lays out (the wallpaper under
// the window's content, a plate under a bar's, a backdrop in a list). If
// something there keeps putting its own at the back too, each layout moves
// ours back again, which starts another layout: the first screen never
// finished laying out and the app was killed on launch (iOS 27.2). So where
// ours had to be moved back too often in a moment, it's left as it is from
// then on.
static const void *kYMWPMovesKey = &kYMWPMovesKey;
enum { kYMWPMovesAllowed = 8 };

static BOOL YMWPMayMoveBack(id holder) {
    CFTimeInterval now = CACurrentMediaTime();
    NSArray<NSNumber *> *moves = objc_getAssociatedObject(holder, kYMWPMovesKey);
    CFTimeInterval since = moves ? moves[0].doubleValue : 0;
    NSInteger count = moves ? moves[1].integerValue : 0;
    if (count < 0) return NO;
    if (now - since > 1.0) {
        since = now;
        count = 0;
    }
    if (++count > kYMWPMovesAllowed) {
        objc_setAssociatedObject(holder, kYMWPMovesKey, @[@(since), @(-1)], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (YMDiagIsArmed()) YMDiagLog(@"Wallpaper: %@ kept putting its own at the back; ours is left where it is", NSStringFromClass([holder class]));
        return NO;
    }
    objc_setAssociatedObject(holder, kYMWPMovesKey, @[@(since), @(count)], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return YES;
}

static BOOL YMWPGaveUpMoving(id holder) {
    NSArray<NSNumber *> *moves = objc_getAssociatedObject(holder, kYMWPMovesKey);
    return moves && moves[1].integerValue < 0;
}

#pragma mark - Portal

static Class YMWPPortalClass(void) {
    static Class portalClass;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class candidate = NSClassFromString(@"CAPortalLayer");
        if (candidate && [candidate isSubclassOfClass:CALayer.class] &&
            [candidate instancesRespondToSelector:NSSelectorFromString(@"setSourceLayer:")] &&
            [candidate instancesRespondToSelector:NSSelectorFromString(@"sourceLayer")] &&
            [candidate instancesRespondToSelector:NSSelectorFromString(@"setMatchesPosition:")] &&
            [candidate instancesRespondToSelector:NSSelectorFromString(@"setMatchesTransform:")]) {
            portalClass = candidate;
        }
    });
    return portalClass;
}

static CALayer *YMWPPortalSourceOf(CALayer *portal) {
    return ((id (*)(id, SEL))objc_msgSend)(portal, NSSelectorFromString(@"sourceLayer"));
}

static void YMWPSetPortalSource(CALayer *portal, CALayer *source) {
    ((void (*)(id, SEL, id))objc_msgSend)(portal, NSSelectorFromString(@"setSourceLayer:"), source);
}

#pragma mark - The wallpaper at the back of the window

@interface YMWallpaperView : UIView
@property (nonatomic, strong) UIImageView *imageView;
@end

@implementation YMWallpaperView
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.userInteractionEnabled = NO;
        self.isAccessibilityElement = NO;
        self.accessibilityElementsHidden = YES;
        self.clipsToBounds = YES;
        self.backgroundColor = YMWPBaseColor();
        _imageView = [[UIImageView alloc] initWithFrame:self.bounds];
        _imageView.contentMode = UIViewContentModeScaleAspectFill;
        _imageView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self addSubview:_imageView];
    }
    return self;
}
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event { return nil; }
@end

static void YMWPUpdateSource(YMWallpaperView *source) {
    if (source.imageView.image != sWPImage) source.imageView.image = sWPImage;
    if (fabs(source.imageView.alpha - sWPOpacity) > 0.001) source.imageView.alpha = sWPOpacity;
}

static YMWallpaperView *YMWPSourceFor(UIWindow *window) {
    if (!sWPActive || !YMWPIsAppWindow(window)) return nil;
    YMWallpaperView *source = objc_getAssociatedObject(window, kYMWPSourceKey);
    if (!source) {
        source = [[YMWallpaperView alloc] initWithFrame:window.bounds];
        source.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        objc_setAssociatedObject(window, kYMWPSourceKey, source, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [sWPSources addObject:source];
        YMWPUpdateSource(source);
    }
    if (source.superview != window) {
        if (YMWPMayMoveBack(window)) {
            source.frame = window.bounds;
            [window insertSubview:source atIndex:0];
        }
    } else if (window.subviews.firstObject != source && YMWPMayMoveBack(window)) {
        [window sendSubviewToBack:source];
    }
    // Left where it is, over the window's content: hidden, so the app isn't
    // covered by it.
    if (YMWPGaveUpMoving(window) && source.superview == window) {
        UIView *content = window.rootViewController.viewIfLoaded;
        while (content && content.superview != window) content = content.superview;
        NSArray<UIView *> *children = window.subviews;
        BOOL over = content && [children indexOfObjectIdenticalTo:source] > [children indexOfObjectIdenticalTo:content];
        if (source.hidden != over) source.hidden = over;
    }
    return source;
}

#pragma mark - Plates

// A plate: the theme color, the picture laid out against the window (shown
// when there's no portal, and under the portal for short bars, since a portal
// shows nothing inside snapshots), and the portal to the window's wallpaper.
@interface YMWallpaperPlateLayer : CALayer
@property (nonatomic, strong) CALayer *picture;
@property (nonatomic, strong) CALayer *portal;
@property (nonatomic, assign) BOOL bar;
@property (nonatomic, assign) BOOL snapshots; // seen in snapshots too: the picture stays under the portal
@end

@implementation YMWallpaperPlateLayer
- (instancetype)init {
    if ((self = [super init])) {
        self.name = @"YMWallpaperPlate";
        self.masksToBounds = YES;
        self.actions = YMWPNoActions();
        _picture = [CALayer layer];
        _picture.contentsGravity = kCAGravityResizeAspectFill;
        _picture.actions = YMWPNoActions();
        _picture.hidden = YES;
        [self addSublayer:_picture];
        Class portalClass = YMWPPortalClass();
        if (portalClass) {
            _portal = [[portalClass alloc] init];
            ((void (*)(id, SEL, BOOL))objc_msgSend)(_portal, NSSelectorFromString(@"setMatchesPosition:"), YES);
            ((void (*)(id, SEL, BOOL))objc_msgSend)(_portal, NSSelectorFromString(@"setMatchesTransform:"), YES);
            _portal.name = @"YMWallpaperPortal";
            _portal.actions = YMWPNoActions();
            [self addSublayer:_portal];
        }
    }
    return self;
}
@end

// Puts `host`'s plate back at the bottom and lines it up. Only touches what changed.
static void YMWPRefreshPlate(UIView *host) {
    YMWallpaperPlateLayer *plate = objc_getAssociatedObject(host, kYMWPPlateKey);
    UIWindow *window = host.window;
    if (!plate || !window) return;
    CALayer *layer = host.layer;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (layer.sublayers.firstObject != plate && YMWPMayMoveBack(host)) [layer insertSublayer:plate atIndex:0];
    CGRect bounds = layer.bounds;
    if (!CGRectEqualToRect(plate.frame, bounds)) plate.frame = bounds;
    if (plate.cornerRadius != layer.cornerRadius) plate.cornerRadius = layer.cornerRadius;
    if (plate.maskedCorners != layer.maskedCorners) plate.maskedCorners = layer.maskedCorners;
    if (@available(iOS 13.0, *)) {
        if (![plate.cornerCurve isEqualToString:layer.cornerCurve]) plate.cornerCurve = layer.cornerCurve;
    }
    CGColorRef base = [YMWPBaseColor() resolvedColorWithTraitCollection:host.traitCollection].CGColor;
    if (!plate.backgroundColor || !CGColorEqualToColor(plate.backgroundColor, base)) plate.backgroundColor = base;

    // A bar that grows to cover the page (an expanded header) loses its plate.
    BOOL hide = plate.bar && bounds.size.height > window.bounds.size.height * 0.35;
    if (plate.hidden != hide) plate.hidden = hide;

    CALayer *portal = plate.portal;
    if (portal) {
        CALayer *source = YMWPSourceFor(window).layer;
        if (source && YMWPPortalSourceOf(portal) != source) YMWPSetPortalSource(portal, source);
        if (!CGRectEqualToRect(portal.frame, plate.bounds)) portal.frame = plate.bounds;
    }

    CALayer *picture = plate.picture;
    UIImage *image = sWPImage;
    BOOL showPicture = image != nil && (!portal || plate.bar || plate.snapshots);
    if (picture.hidden == showPicture) picture.hidden = !showPicture;
    if (showPicture) {
        id contents = (__bridge id)image.CGImage;
        if (picture.contents != contents) picture.contents = contents;
        if (fabsf(picture.opacity - (float)sWPOpacity) > 0.001f) picture.opacity = (float)sWPOpacity;
        CGRect frame = [host convertRect:window.bounds fromView:window];
        frame = CGRectOffset(frame, -bounds.origin.x, -bounds.origin.y);
        if (!CGRectEqualToRect(picture.frame, frame)) picture.frame = frame;
    }
    [CATransaction commit];
}

// Gives `host` a plate (once) and keeps it in place. Lists get theirs as a
// background view instead, which stays put while they scroll.
static void YMWPInstallPlate(UIView *host, BOOL bar) {
    if (!sWPActive || !host || !YMWPIsAppWindow(host.window)) return;
    if ([host isKindOfClass:UIScrollView.class]) return;
    if (!objc_getAssociatedObject(host, kYMWPPlateKey)) {
        YMWallpaperPlateLayer *plate = [YMWallpaperPlateLayer new];
        plate.bar = bar;
        objc_setAssociatedObject(host, kYMWPPlateKey, plate, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [sWPHosts addObject:host];
    }
    YMWPRefreshPlate(host);
}

// The watch page goes into the mini player (and comes back out of it) as a
// snapshot of itself, where a portal shows nothing: its plates keep the
// picture under the portal, so the snapshot shows it instead of black.
static void YMWPShowInSnapshots(UIView *host) {
    YMWallpaperPlateLayer *plate = host ? objc_getAssociatedObject(host, kYMWPPlateKey) : nil;
    if (!plate || plate.snapshots) return;
    plate.snapshots = YES;
    YMWPRefreshPlate(host);
}

// The plates in `root` lined up with where they are now (a panel slides in
// without being laid out again): before `root` is snapshotted, only those seen
// in snapshots.
static void YMWPRefreshPlatesIn(UIView *root, BOOL onlySnapshots) {
    if (!sWPActive || !root || !YMWPIsAppWindow(root.window)) return;
    for (UIView *host in sWPHosts.allObjects) {
        YMWallpaperPlateLayer *plate = objc_getAssociatedObject(host, kYMWPPlateKey);
        if ((plate.snapshots || !onlySnapshots) && host != root && [host isDescendantOfView:root]) YMWPRefreshPlate(host);
    }
}

static void YMWPRefreshSnapshotPlatesIn(UIView *root) {
    YMWPRefreshPlatesIn(root, YES);
}

// The watch page is snapshotted where it is, then slides into the mini player
// or back out of it without being laid out again, and is shown through a live
// copy of itself where only the plates' pictures show. So for a moment after,
// the plates in it (and it) are lined up on every frame, and their pictures
// end up where the page does instead of where it was.
static NSHashTable<UIView *> *sWPFollowRoots;
static CADisplayLink *sWPFollowLink;
static CFTimeInterval sWPFollowUntil;
static CFTimeInterval const kYMWPFollowSeconds = 2.0;

static UIWindow *YMWPWindowOf(UIView *view) {
    return [view isKindOfClass:UIWindow.class] ? (UIWindow *)view : view.window;
}

@interface YMWPFollower : NSObject
@end

@implementation YMWPFollower
+ (void)step:(CADisplayLink *)link {
    for (UIView *root in sWPFollowRoots.allObjects) {
        if (!YMWPIsAppWindow(YMWPWindowOf(root))) continue;
        for (UIView *host in sWPHosts.allObjects) {
            if ([host isDescendantOfView:root]) YMWPRefreshPlate(host); // root itself included
        }
    }
    if (CACurrentMediaTime() < sWPFollowUntil) return;
    [link invalidate];
    sWPFollowLink = nil;
    [sWPFollowRoots removeAllObjects];
}
@end

static void YMWPFollowPlatesIn(UIView *root) {
    if (!sWPActive || !root || !YMWPIsAppWindow(YMWPWindowOf(root))) return;
    BOOL hasPlates = NO;
    for (UIView *host in sWPHosts.allObjects) {
        if ([host isDescendantOfView:root]) {
            hasPlates = YES;
            break;
        }
    }
    if (!hasPlates) return;
    if (!sWPFollowRoots) sWPFollowRoots = [NSHashTable weakObjectsHashTable];
    [sWPFollowRoots addObject:root];
    sWPFollowUntil = CACurrentMediaTime() + kYMWPFollowSeconds;
    if (sWPFollowLink) return;
    sWPFollowLink = [CADisplayLink displayLinkWithTarget:YMWPFollower.class selector:@selector(step:)];
    [sWPFollowLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

// The watch page under the player (title, comments, related videos) is black
// behind the list, which has its own backdrop. After growing back out of the
// mini player that backdrop may not show, so the page gets a plate of its own
// over its black (also in snapshots), and the plates in it are lined up again
// as it's laid out. It shows only while the page's black does: if YouTube
// lets what's behind the page through, so does the plate.
static void YMWPPlateWatchPage(UIView *page) {
    if (!sWPActive || !page || !YMWPIsAppWindow(page.window)) return;
    YMWPInstallPlate(page, NO);
    YMWPShowInSnapshots(page);
    YMWallpaperPlateLayer *plate = objc_getAssociatedObject(page, kYMWPPlateKey);
    CGColorRef color = page.backgroundColor.CGColor;
    float opacity = color && CGColorGetAlpha(color) >= 0.5 ? 1 : 0;
    if (plate && plate.opacity != opacity) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        plate.opacity = opacity;
        [CATransaction commit];
    }
    YMWPRefreshPlatesIn(page, NO);
}

@interface YMWallpaperBackdropView : UIView
- (instancetype)initWithFrame:(CGRect)frame bar:(BOOL)bar;
@end

@implementation YMWallpaperBackdropView
- (instancetype)initWithFrame:(CGRect)frame {
    return [self initWithFrame:frame bar:NO];
}
- (instancetype)initWithFrame:(CGRect)frame bar:(BOOL)bar {
    if ((self = [super initWithFrame:frame])) {
        self.userInteractionEnabled = NO;
        self.isAccessibilityElement = NO;
        self.accessibilityElementsHidden = YES;
        YMWallpaperPlateLayer *plate = [YMWallpaperPlateLayer new];
        plate.bar = bar;
        objc_setAssociatedObject(self, kYMWPPlateKey, plate, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [sWPHosts addObject:self];
    }
    return self;
}
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event { return nil; }
- (void)layoutSubviews { [super layoutSubviews]; YMWPRefreshPlate(self); }
- (void)didMoveToWindow { [super didMoveToWindow]; YMWPRefreshPlate(self); }
- (void)traitCollectionDidChange:(UITraitCollection *)previous { [super traitCollectionDidChange:previous]; YMWPRefreshPlate(self); }
@end

static void YMWPInstallBackdrop(UICollectionView *list) {
    if (!sWPActive || !YMWPIsAppWindow(list.window)) return;
    UIView *background = list.backgroundView;
    if ([background isKindOfClass:YMWallpaperBackdropView.class]) return;
    if (!background) {
        if (YMWPMayMoveBack(list)) list.backgroundView = [[YMWallpaperBackdropView alloc] initWithFrame:list.bounds];
        return;
    }
    YMWPInstallPlate(background, NO); // YouTube's own back: the plate goes at its bottom
}

static const void *kYMWPBackdropKey = &kYMWPBackdropKey;

// A backdrop view inside `container`, resized with it: at the back, or (with
// `front`) over the container's other children, for a container that is
// itself only backing (a navigation bar's background).
static void YMWPInstallBackdropIn(UIView *container, BOOL bar, BOOL front) {
    if (!sWPActive || !container || !YMWPIsAppWindow(container.window)) return;
    YMWallpaperBackdropView *backdrop = objc_getAssociatedObject(container, kYMWPBackdropKey);
    if (!backdrop) {
        backdrop = [[YMWallpaperBackdropView alloc] initWithFrame:container.bounds bar:bar];
        backdrop.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        objc_setAssociatedObject(container, kYMWPBackdropKey, backdrop, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (backdrop.superview != container) {
        if (YMWPMayMoveBack(container)) {
            backdrop.frame = container.bounds;
            if (front) [container addSubview:backdrop];
            else [container insertSubview:backdrop atIndex:0];
        }
    } else if (front && container.subviews.lastObject != backdrop) {
        if (YMWPMayMoveBack(container)) [container bringSubviewToFront:backdrop];
    } else if (!front && container.subviews.firstObject != backdrop) {
        if (YMWPMayMoveBack(container)) [container sendSubviewToBack:backdrop];
    }
    if (!CGRectEqualToRect(backdrop.frame, container.bounds)) backdrop.frame = container.bounds;
}

// A navigation bar (settings): the wallpaper goes over UIKit's own backing,
// which reaches up under the status bar, so the page it covers stays hidden.
static void YMWPPlateNavigationBar(UINavigationBar *bar) {
    if (!bar || bar.hidden || !YMWPIsAppWindow(bar.window)) return;
    for (UIView *sub in bar.subviews) {
        if ([NSStringFromClass(sub.class) containsString:@"BarBackground"]) {
            YMWPInstallBackdropIn(sub, YES, YES);
            return;
        }
    }
}

static UICollectionView *YMWPListOf(UIViewController *controller) {
    if ([controller respondsToSelector:@selector(collectionView)]) {
        id list = ((id (*)(id, SEL))objc_msgSend)(controller, @selector(collectionView));
        if ([list isKindOfClass:UICollectionView.class]) return list;
    }
    UIView *view = controller.viewIfLoaded;
    if ([view isKindOfClass:UICollectionView.class]) return (UICollectionView *)view;
    for (UIView *sub in view.subviews) {
        if ([sub isKindOfClass:UICollectionView.class]) return (UICollectionView *)sub;
    }
    return nil;
}

// A modal that keeps the page it was opened from on screen (sheets, menus):
// it gets no plate, so the page stays visible behind it.
static BOOL YMWPIsSeeThrough(UIViewController *presented) {
    UIModalPresentationStyle style = presented.modalPresentationStyle;
    if (style == UIModalPresentationOverFullScreen || style == UIModalPresentationOverCurrentContext) return YES;
    if (style == UIModalPresentationCustom) {
        UIPresentationController *presentation = presented.presentationController;
        return !presentation || !presentation.shouldRemovePresentersView;
    }
    return NO;
}

static void YMWPClearPageColors(UIView *root);

// A plate goes under a view's subviews but over what the view draws itself,
// so not in Elements views (or anything else with drawn contents) or lists.
static BOOL YMWPCanHostPlate(UIView *view) {
    if (!view || [view isKindOfClass:UIScrollView.class] || view.layer.contents) return NO;
    return ![NSStringFromClass(view.class) hasPrefix:@"_AS"];
}

static void YMWPConsiderController(UIViewController *controller) {
    UIView *view = controller.viewIfLoaded;
    UIWindow *window = view.window;
    if (!YMWPIsAppWindow(window)) return;
    if (controller == window.rootViewController) {
        YMWPSourceFor(window);
        return;
    }
    static Class watchNextClass, searchClass;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        watchNextClass = objc_getClass("YTWatchNextResultsViewController");
        searchClass = objc_getClass("YTSearchViewController");
    });
    if (watchNextClass && [controller isKindOfClass:watchNextClass]) {
        UICollectionView *list = YMWPListOf(controller);
        if (list) {
            YMWPInstallBackdrop(list);
            YMWPShowInSnapshots(list.backgroundView);
        }
        return;
    }
    NSString *name = NSStringFromClass(controller.class);
    if (![name hasPrefix:@"YT"] || [name containsString:@"Reel"] || [name containsString:@"Shorts"]) return;
    // A page's header (sort menus, Subscriptions chips, a channel's header and
    // tabs): the list scrolls under it, so it loses its page color and gets a
    // plate. Not headers drawn over video or a camera.
    static NSArray<NSString *> *overlayWords;
    static dispatch_once_t overlayOnce;
    dispatch_once(&overlayOnce, ^{
        overlayWords = @[@"Creation", @"Player", @"Live", @"Edit", @"Audio", @"Timeline", @"Trim", @"Details", @"Camera", @"ContentWith"];
    });
    if ([name hasSuffix:@"HeaderViewController"] && YMWPCanHostPlate(view) &&
        view.bounds.size.height <= window.bounds.size.height * 0.7) {
        BOOL overlay = NO;
        for (NSString *word in overlayWords) {
            if ([name containsString:word]) { overlay = YES; break; }
        }
        if (!overlay) {
            YMWPClearPageColors(view);
            YMWPInstallPlate(view, NO);
            return;
        }
    }
    UIViewController *parent = controller.parentViewController;
    BOOL screen = [parent isKindOfClass:UINavigationController.class];
    BOOL modal = !parent && controller.presentingViewController && !YMWPIsSeeThrough(controller);
    // Search (history and suggestions) opens over the page it came from.
    BOOL search = searchClass && [controller isKindOfClass:searchClass];
    if (!screen && !modal && !search) return;
    if ([view isKindOfClass:UICollectionView.class]) {
        YMWPInstallBackdrop((UICollectionView *)view);
    } else {
        YMWPInstallPlate(view, NO);
    }
    if (screen) {
        UINavigationController *navigation = (UINavigationController *)parent;
        if (!navigation.navigationBarHidden) YMWPPlateNavigationBar(navigation.navigationBar);
    }
}

#pragma mark - Page-colored backgrounds

static void YMWPClearColor(UIView *view) {
    UIColor *color = view.backgroundColor;
    if (color && CGColorGetAlpha(color.CGColor) > 0.01) view.backgroundColor = UIColor.clearColor;
}

// Clears `view`'s background, that of children filling it (the lists and
// containers it paints with) and of the wrappers around it that are its size
// (list cells), leaving smaller things such as chips alone.
static void YMWPClearBackground(UIView *view) {
    if (!sWPActive || !view || !YMWPIsAppWindow(view.window)) return;
    YMWPClearColor(view);
    CGSize size = view.bounds.size;
    for (UIView *sub in view.subviews) {
        CGSize subSize = sub.bounds.size;
        if (subSize.width >= size.width * 0.9 && subSize.height >= size.height * 0.9) YMWPClearColor(sub);
    }
    UIView *wrapper = view.superview;
    for (int i = 0; i < 3 && wrapper && ![wrapper isKindOfClass:UIScrollView.class]; i++, wrapper = wrapper.superview) {
        CGSize wrapperSize = wrapper.bounds.size;
        if (wrapperSize.height > size.height + 2 || wrapperSize.width > size.width + 2) break;
        YMWPClearColor(wrapper);
    }
}

// A header over a list: its page color goes and it gets a plate, so whatever
// scrolls under it (when it's pinned) stays hidden behind the wallpaper.
static void YMWPPlateHeader(UIView *view) {
    if (!sWPActive || !view || !YMWPIsAppWindow(view.window)) return;
    YMWPClearBackground(view);
    YMWPInstallPlate(view, YES);
}

// The pinned subheader (chips, sort menus): its frosted blur goes too.
static void YMWPPlateSubheader(UIView *view) {
    if (!sWPActive || !view || !YMWPIsAppWindow(view.window)) return;
    for (UIView *sub in view.subviews) {
        if ([sub isKindOfClass:UIVisualEffectView.class] && !sub.hidden) sub.hidden = YES;
    }
    YMWPPlateHeader(view);
}

static BOOL YMWPIsPageColor(CGFloat r, CGFloat g, CGFloat b);

// The page's own color, opaque: dark #0F0F0F (black with the OLED theme) or
// light white.
static BOOL YMWPIsPageBackground(UIColor *color, UITraitCollection *traits) {
    if (!color) return NO;
    UIColor *resolved = traits ? [color resolvedColorWithTraitCollection:traits] : color;
    CGFloat r = 0, g = 0, b = 0, a = 0;
    if (![resolved getRed:&r green:&g blue:&b alpha:&a] || a < 0.95) return NO;
    if (YMWPIsPageColor(r, g, b)) return YES;
    CGFloat high = MAX(r, MAX(g, b)), low = MIN(r, MIN(g, b));
    if (high - low > 0.03) return NO;
    if (low >= 0.97) return YES;
    return high <= 8 / 255.0 && IS_ENABLED(OLEDTheme);
}

static void YMWPClearPageColorsIn(UIView *view, CGFloat width, int depth) {
    if (YMWPIsPageBackground(view.backgroundColor, view.traitCollection)) view.backgroundColor = UIColor.clearColor;
    if (depth <= 0 || [view isKindOfClass:UIScrollView.class]) return;
    for (UIView *sub in view.subviews) {
        if (sub.hidden || sub.bounds.size.width < width * 0.9 || [sub isKindOfClass:YMWallpaperBackdropView.class]) continue;
        YMWPClearPageColorsIn(sub, width, depth - 1);
    }
}

// Clears the page color off `root` and the full-width views inside it, a few
// levels down: Elements headers (the Subscriptions chips, the sort menu of
// all subscriptions) paint it on a full-width view of their own.
static void YMWPClearPageColors(UIView *root) {
    if (!sWPActive || !root || !YMWPIsAppWindow(root.window)) return;
    YMWPClearPageColorsIn(root, root.bounds.size.width, 6);
}

// A page with a header over its list (Subscriptions, channels, You): the list
// scrolls under the header, so the header gets a plate and loses its page
// color, the pinned subheader too, and the frosted top bar (a blur and a
// gradient over what scrolls under) goes: the plates hide that now.
static void YMWPPlateHeaderContentCombo(UIView *combo) {
    if (!sWPActive || !YMWPIsAppWindow(combo.window)) return;
    static SEL headerSelector, subheaderSelector;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        headerSelector = NSSelectorFromString(@"headerView");
        subheaderSelector = NSSelectorFromString(@"subheaderView");
    });
    id header = [combo respondsToSelector:headerSelector] ? ((id (*)(id, SEL))objc_msgSend)(combo, headerSelector) : nil;
    if ([header isKindOfClass:UIView.class] && [(UIView *)header isDescendantOfView:combo]) {
        YMWPClearPageColors(header);
        if (YMWPCanHostPlate(header)) YMWPInstallPlate(header, NO);
    }
    id subheader = [combo respondsToSelector:subheaderSelector] ? ((id (*)(id, SEL))objc_msgSend)(combo, subheaderSelector) : nil;
    if ([subheader isKindOfClass:UIView.class] && [(UIView *)subheader isDescendantOfView:combo]) {
        YMWPClearPageColors(subheader);
        if (YMWPCanHostPlate(subheader)) YMWPPlateSubheader(subheader);
    }
    CGFloat width = combo.bounds.size.width;
    for (UIView *sub in combo.subviews) {
        if ([sub isKindOfClass:UIVisualEffectView.class] && !sub.hidden && sub.frame.origin.y <= 1 && sub.bounds.size.width >= width * 0.9) {
            sub.hidden = YES;
        }
    }
    for (CALayer *sublayer in combo.layer.sublayers) {
        if ([sublayer isKindOfClass:CAGradientLayer.class] && !sublayer.hidden) sublayer.hidden = YES;
    }
}

// The tab bar: its blur and backing colors sit over the plate.
static void YMWPClearPivotBar(UIView *bar) {
    static SEL blurSelector, contentSelector, separatorSelector;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        blurSelector = NSSelectorFromString(@"blurView");
        contentSelector = NSSelectorFromString(@"contentView");
        separatorSelector = NSSelectorFromString(@"separatorView");
    });
    id blur = [bar respondsToSelector:blurSelector] ? ((id (*)(id, SEL))objc_msgSend)(bar, blurSelector) : nil;
    id content = [bar respondsToSelector:contentSelector] ? ((id (*)(id, SEL))objc_msgSend)(bar, contentSelector) : nil;
    id separator = [bar respondsToSelector:separatorSelector] ? ((id (*)(id, SEL))objc_msgSend)(bar, separatorSelector) : nil;
    if ([blur isKindOfClass:UIView.class] && !((UIView *)blur).hidden) ((UIView *)blur).hidden = YES;
    if ([content isKindOfClass:UIView.class]) YMWPClearColor(content);
    CGFloat width = bar.bounds.size.width;
    for (UIView *sub in bar.subviews) {
        if (sub == separator) continue;
        if ([sub isKindOfClass:UIVisualEffectView.class]) {
            if (!sub.hidden) sub.hidden = YES;
        } else if (sub.bounds.size.width >= width * 0.9) {
            YMWPClearColor(sub);
        }
    }
}

// Elements parts whose backdrop is dropped whenever YouTube draws it (see
// "Elements backdrops" below).
enum { YMWPRootNone = 0, YMWPRootHeader = 1, YMWPRootRow = 2 };
static void YMWPMarkBackdropRoot(UIView *view, NSInteger kind);
static void YMWPMarkAnchor(UIView *view, NSInteger kind);

// Elements (server-built) parts that paint the page color themselves: the
// channel bar on Subscriptions, filter chip bars, feed video cards, page
// headers (a playlist's color and blurred thumbnail). Called after the OLED
// theme's own coloring of the same views.
void YMWallpaperClearElementsView(UIView *view, NSString *identifier) {
    if (!sWPActive || !view || !identifier.length) return;
    static NSSet<NSString *> *identifiers;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        identifiers = [NSSet setWithObjects:
            @"id.subs.subscriptions_channel_bar",
            @"id.elements.components.filter_chip_bar",
            @"id.elements.components.page_header",
            @"eml.chip_bar_collection",
            @"eml.subscriptions_chip_bar",
            @"eml.cvr",
            @"eml.vwc",
            @"eml.live_chat_text_message",
            @"eml.gift_message_view_model", nil];
    });
    if (![identifiers containsObject:identifier]) return;
    if ([identifier isEqualToString:@"eml.live_chat_text_message"] || [identifier isEqualToString:@"eml.gift_message_view_model"]) {
        // A live chat line (a message, a gift sent) paints the panel's gray
        // behind itself. (Only gray goes: lines in a color of their own keep it.)
        YMWPMarkBackdropRoot(view, YMWPRootRow);
        return;
    }
    YMWPClearColor(view);
    if ([identifier isEqualToString:@"id.elements.components.page_header"]) {
        YMWPMarkAnchor(view, YMWPRootHeader);
        return;
    }
    if ([identifier isEqualToString:@"eml.vwc"]) {
        // A list row: views its size, around it (a playlist's reorderable
        // rows) and in it, paint a gray of their own.
        YMWPMarkAnchor(view, YMWPRootRow);
        return;
    }
    if ([identifier hasSuffix:@"chip_bar_collection"] || [identifier hasSuffix:@"subscriptions_chip_bar"]) {
        // The Elements view holding the chips paints the page color behind them.
        UIView *holder = view.superview;
        for (int i = 0; i < 3 && holder && ![holder isKindOfClass:UIScrollView.class]; i++, holder = holder.superview) {
            // (Not laid out yet: anything up to a chip bar's height.)
            CGFloat limit = view.bounds.size.height > 0 ? view.bounds.size.height + 2 : 120;
            if (holder.bounds.size.height > limit) break;
            if (YMWPIsPageBackground(holder.backgroundColor, holder.traitCollection)) holder.backgroundColor = UIColor.clearColor;
        }
        return;
    }
    if (![identifier isEqualToString:@"id.elements.components.filter_chip_bar"]) return;
    // A chip bar: the wallpaper goes behind it, in the (UIKit) row holding it,
    // so a list scrolling under a pinned bar stays hidden. Not inside the
    // Elements view itself: a plate there would cover what it draws.
    UIView *row = view.superview;
    YMWPClearColor(row);
    if (!row || [row isKindOfClass:UIScrollView.class] || [NSStringFromClass(row.class) hasPrefix:@"_AS"]) return;
    // (Sizes may not be laid out yet; a bar plate that grows past a third of
    // the screen hides itself anyway.)
    if (row.bounds.size.height > 120) return;
    YMWPInstallBackdropIn(row, YES, NO);
}

void YMWallpaperClearElementsController(UIViewController *controller, NSString *description) {
    if (!sWPActive || ![description containsString:@"subscriptions_channel_bar.eml"]) return;
    UIView *view = controller.viewIfLoaded;
    YMWPClearColor(view);
    YMWPClearColor(view.subviews.firstObject);
}

#pragma mark - Feed cards

// Samples down the middle of a picture (top, center, bottom) as
// unpremultiplied RGBA, 0–1.
static BOOL YMWPSampleImage(CGImageRef image, CGInterpolationQuality quality, CGFloat samples[3][4]) {
    if (!image || !CGImageGetWidth(image) || !CGImageGetHeight(image)) return NO;
    uint8_t pixels[3 * 3 * 4] = {0};
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(pixels, 3, 3, 8, 3 * 4, space, kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(space);
    if (!context) return NO;
    CGContextSetInterpolationQuality(context, quality);
    CGContextDrawImage(context, CGRectMake(0, 0, 3, 3), image);
    CGContextRelease(context);
    for (int row = 0; row < 3; row++) {
        const uint8_t *pixel = pixels + (row * 3 + 1) * 4;
        CGFloat alpha = pixel[3] / 255.0;
        samples[row][3] = alpha;
        for (int channel = 0; channel < 3; channel++) samples[row][channel] = alpha > 0 ? MIN(1.0, pixel[channel] / 255.0 / alpha) : 0;
    }
    return YES;
}

static const void *kYMWPCardKey = &kYMWPCardKey;

static BOOL YMWPIsFullWidth(CALayer *layer) {
    CGSize size = layer.bounds.size;
    if (size.height < 30) return NO;
    CGFloat screenWidth = UIScreen.mainScreen.bounds.size.width;
    return screenWidth > 0 && size.width >= screenWidth - 2;
}

// The raised card a feed video sits on (dark): Elements draws it as a small
// picture of a rounded rectangle in a dark gray (#212121), stretched across
// the screen. Its bottom corners are round, unlike sheets rising from the
// bottom of the screen.
static BOOL YMWPIsCardPicture(CGImageRef image) {
    size_t width = CGImageGetWidth(image), height = CGImageGetHeight(image);
    if (width < 3 || height < 3 || width > 150 || height > 150) return NO;
    size_t rowBytes = width * 4;
    uint8_t *pixels = calloc(height, rowBytes);
    if (!pixels) return NO;
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(pixels, width, height, 8, rowBytes, space, kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(space);
    BOOL card = NO;
    if (context) {
        CGContextDrawImage(context, CGRectMake(0, 0, width, height), image);
        CGContextRelease(context);
        // (Rows run top down.)
        const uint8_t *center = pixels + (height / 2) * rowBytes + (width / 2) * 4;
        const uint8_t *corner = pixels + (height - 1) * rowBytes;
        uint8_t high = MAX(center[0], MAX(center[1], center[2])), low = MIN(center[0], MIN(center[1], center[2]));
        card = center[3] >= 250 && high - low <= 6 && high >= 9 && high <= 48 && corner[3] < 128;
    }
    free(pixels);
    return card;
}

// The strip at the bottom of such a card, tinted with the video's colors:
// dark, opaque and wide.
static BOOL YMWPIsCardStrip(CALayer *layer, CGImageRef image) {
    CGSize size = layer.bounds.size;
    size_t width = CGImageGetWidth(image), height = CGImageGetHeight(image);
    if (size.height <= 0 || !height || size.width / size.height < 3 || (CGFloat)width / height < 3) return NO;
    CGFloat samples[3][4];
    if (!YMWPSampleImage(image, kCGInterpolationNone, samples)) return NO;
    for (int i = 0; i < 3; i++) {
        if (samples[i][3] < 0.95 || MAX(samples[i][0], MAX(samples[i][1], samples[i][2])) > 64 / 255.0) return NO;
    }
    return YES;
}

static BOOL YMWPIsImage(id contents) {
    return contents && CFGetTypeID((__bridge CFTypeRef)contents) == CGImageGetTypeID();
}

static BOOL YMWPInCard(CALayer *layer) {
    CALayer *ancestor = layer.superlayer;
    for (int i = 0; i < 3 && ancestor; i++, ancestor = ancestor.superlayer) {
        if (objc_getAssociatedObject(ancestor, kYMWPCardKey)) return YES;
    }
    return NO;
}

// Strips shown before their card was found.
static void YMWPClearCardStrips(CALayer *layer, int depth) {
    for (CALayer *sublayer in [layer.sublayers copy]) {
        id contents = sublayer.contents;
        if (YMWPIsImage(contents) && YMWPIsFullWidth(sublayer) && YMWPIsCardStrip(sublayer, (__bridge CGImageRef)contents)) {
            sublayer.contents = nil;
        }
        if (depth > 1) YMWPClearCardStrips(sublayer, depth - 1);
    }
}

#pragma mark - Elements backdrops

// Roots are Elements parts found by their identifier: a page header, whose
// backdrop is what fills (most of) it, and a list row, whose background is
// what's its size. Layers drawn later inside them are checked as they're
// shown, so a backdrop that comes with a loaded picture goes too.
static const void *kYMWPRootKey = &kYMWPRootKey;

static NSInteger YMWPBackdropOf(CALayer *layer) {
    CALayer *root = layer;
    for (int i = 0; i < 8 && root; i++, root = root.superlayer) {
        NSNumber *kind = objc_getAssociatedObject(root, kYMWPRootKey);
        if (!kind) continue;
        CGSize size = root.bounds.size;
        if (size.width < 100 || size.height < 30) return YMWPRootNone;
        CGRect frame = root == layer ? layer.bounds : [layer convertRect:layer.bounds toLayer:root];
        if (kind.integerValue == YMWPRootHeader) {
            return frame.size.width >= size.width * 0.9 && frame.size.height >= size.height * 0.8 ? YMWPRootHeader : YMWPRootNone;
        }
        return frame.size.width >= size.width - 2 && frame.size.height >= size.height - 2 ? YMWPRootRow : YMWPRootNone;
    }
    return YMWPRootNone;
}

static BOOL YMWPIsOpaqueGray(CGColorRef color) {
    CGFloat r = 0, g = 0, b = 0, a = 0;
    if (![[UIColor colorWithCGColor:color] getRed:&r green:&g blue:&b alpha:&a] || a < 0.95) return NO;
    return MAX(r, MAX(g, b)) - MIN(r, MIN(g, b)) <= 0.03;
}

// The background color YouTube gives `layer`: none for a header's backdrop
// (a playlist's color, from its thumbnail) or a row's own gray.
static CGColorRef YMWPFilterBackground(CALayer *layer, CGColorRef color) {
    if (!sWPActive || !color || CGColorGetAlpha(color) <= 0.01 || layer.bounds.size.width < 100) return color;
    NSInteger kind = YMWPBackdropOf(layer);
    if (kind == YMWPRootHeader || (kind == YMWPRootRow && YMWPIsOpaqueGray(color))) return NULL;
    return color;
}

// What Elements is about to show in `layer`: nothing instead for a header's
// backdrop (the blurred thumbnail spread under a playlist's header and the
// shade over it: pictures of their own, with nothing inside) or a feed card's
// (so the wallpaper shows under the video's title).
static id YMWPFilterContents(CALayer *layer, id contents) {
    if (!sWPActive || !YMWPIsImage(contents) || layer.bounds.size.width < 100) return contents;
    if (!layer.sublayers.count && ![layer.delegate isKindOfClass:UIView.class] && YMWPBackdropOf(layer) == YMWPRootHeader) return nil;
    if (!YMWPIsFullWidth(layer)) return contents;
    CGImageRef image = (__bridge CGImageRef)contents;
    if (YMWPIsCardPicture(image)) {
        objc_setAssociatedObject(layer, kYMWPCardKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        YMWPClearCardStrips(layer, 3);
        return nil;
    }
    if (YMWPInCard(layer) && YMWPIsCardStrip(layer, image)) return nil;
    return contents;
}

static void YMWPDropColorIfBackdrop(CALayer *layer) {
    CGColorRef color = layer.backgroundColor;
    if (!color || YMWPFilterBackground(layer, color) == color) return;
    if ([layer.delegate isKindOfClass:UIView.class]) ((UIView *)layer.delegate).backgroundColor = UIColor.clearColor;
    else layer.backgroundColor = NULL;
}

// What's already shown inside a new root.
static void YMWPSweepBackdrop(CALayer *layer, int depth) {
    YMWPDropColorIfBackdrop(layer);
    id contents = layer.contents;
    if (contents && YMWPFilterContents(layer, contents) != contents) layer.contents = nil;
    if (depth <= 0) return;
    for (CALayer *sublayer in [layer.sublayers copy]) {
        if ([sublayer isKindOfClass:YMWallpaperPlateLayer.class] || [sublayer.delegate isKindOfClass:YMWallpaperBackdropView.class]) continue;
        YMWPSweepBackdrop(sublayer, depth - 1);
    }
}

static void YMWPMarkBackdropRoot(UIView *view, NSInteger kind) {
    if (!sWPActive || !view) return;
    objc_setAssociatedObject(view.layer, kYMWPRootKey, @(kind), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    YMWPSweepBackdrop(view.layer, kind == YMWPRootHeader ? 6 : 4);
}

// The identified view of a root (as opposed to the wrappers around it).
static const void *kYMWPAnchorKey = &kYMWPAnchorKey;

// Views around the anchor that are its size (a cell, a reorderable row, the
// node holding a header's color) belong to the root too. Needs sizes, so it's
// done again whenever the anchor is laid out. (A playlist's reorderable row
// is four deep: a dark gray over a light one, #F1F1F1, that shows once the
// dark one is gone.)
static void YMWPMarkWrappers(UIView *view, NSInteger kind) {
    CGSize size = view.bounds.size;
    if (size.width < 100) return;
    UIView *wrapper = view.superview;
    for (int i = 0; i < 6 && wrapper && ![wrapper isKindOfClass:UIScrollView.class]; i++, wrapper = wrapper.superview) {
        CGSize wrapperSize = wrapper.bounds.size;
        if (fabs(wrapperSize.width - size.width) > 2 || fabs(wrapperSize.height - size.height) > 2) break;
        YMWPMarkBackdropRoot(wrapper, kind);
    }
}

static void YMWPMarkAnchor(UIView *view, NSInteger kind) {
    if (!sWPActive || !view) return;
    objc_setAssociatedObject(view.layer, kYMWPAnchorKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    YMWPMarkBackdropRoot(view, kind);
    YMWPMarkWrappers(view, kind);
}

// A layer just laid out or put on screen. Elements gives a view its color
// when it's made, before it has a size or sits inside a root, so the check
// done then lets it through; it's made again here.
static void YMWPRecheckLayer(CALayer *layer) {
    if (!sWPActive || layer.bounds.size.width < 100) return;
    if (objc_getAssociatedObject(layer, kYMWPAnchorKey) && [layer.delegate isKindOfClass:UIView.class]) {
        YMWPMarkWrappers((UIView *)layer.delegate, [objc_getAssociatedObject(layer, kYMWPRootKey) integerValue]);
    }
    YMWPDropColorIfBackdrop(layer);
    // (A header's backdrop pictures; feed cards are checked as they're drawn.)
    if (YMWPIsImage(layer.contents) && !layer.sublayers.count && ![layer.delegate isKindOfClass:UIView.class] &&
        YMWPBackdropOf(layer) == YMWPRootHeader) {
        layer.contents = nil;
    }
}

void YMWallpaperRecheckElementsView(UIView *view) {
    if (sWPActive && view) YMWPRecheckLayer(view.layer);
}

#pragma mark - Page fades

static volatile NSUInteger sWPFadesSkipped;

// A dark gradient that ends in the dark page color (#0F0F0F), the rest clear
// or a dark tint: it paints the page's background (the tint at the top of the
// You page, fades at the edges of headers and chip bars), so it's skipped.
// Pure black and white are never taken as the page color: those are what
// gradient masks are made of.
static BOOL YMWPIsPageColor(CGFloat r, CGFloat g, CGFloat b) {
    CGFloat high = MAX(r, MAX(g, b)), low = MIN(r, MIN(g, b));
    return high - low <= 0.03 && high >= 9 / 255.0 && high <= 22 / 255.0;
}

static const char * volatile sWPGradientColorClass; // what Elements gradients hold, for diagnostics

// A gradient stop as RGBA: UIColor, CGColor, or an ARGB number (Elements).
static BOOL YMWPStopRGBA(id object, CGFloat *r, CGFloat *g, CGFloat *b, CGFloat *a) {
    if ([object isKindOfClass:NSNumber.class]) {
        uint32_t argb = [(NSNumber *)object unsignedIntValue];
        *a = (argb >> 24) / 255.0;
        *r = ((argb >> 16) & 0xFF) / 255.0;
        *g = ((argb >> 8) & 0xFF) / 255.0;
        *b = (argb & 0xFF) / 255.0;
        return YES;
    }
    CGColorRef cgColor = NULL;
    if ([object isKindOfClass:UIColor.class]) cgColor = ((UIColor *)object).CGColor;
    else if (object && CFGetTypeID((__bridge CFTypeRef)object) == CGColorGetTypeID()) cgColor = (__bridge CGColorRef)object;
    if (!cgColor) return NO;
    return [[UIColor colorWithCGColor:cgColor] getRed:r green:g blue:b alpha:a];
}

// `tints`: also a dark tinted gradient that doesn't end in the page color
// (the colored glow at the top of the You page). Shades of pure black alone
// never count: those are scrims over pictures.
static BOOL YMWPIsPageFadeColors(NSArray *colors, BOOL tints) {
    if (!sWPActive || ![colors isKindOfClass:NSArray.class] || colors.count < 2) return NO;
    BOOL page = NO, tinted = NO;
    for (id object in colors) {
        CGFloat r = 0, g = 0, b = 0, a = 0;
        if (!YMWPStopRGBA(object, &r, &g, &b, &a)) return NO;
        if (a <= 0.02) continue;
        CGFloat high = MAX(r, MAX(g, b));
        if (high > 0.4) return NO;
        if (a >= 0.95 && YMWPIsPageColor(r, g, b)) page = YES;
        if (high >= 9 / 255.0) tinted = YES;
    }
    return page || (tints && tinted);
}

static BOOL YMWPIsPageFade(NSArray *colors) {
    return YMWPIsPageFadeColors(colors, NO);
}

// A dark tinted glow that fades out to clear, such as a colored glow at the
// top of a page: it paints the page's background too. As above, shades of
// pure black alone never count.
static BOOL YMWPIsTintFade(NSArray *colors) {
    if (!sWPActive || ![colors isKindOfClass:NSArray.class] || colors.count < 2) return NO;
    BOOL tinted = NO, clear = NO;
    for (id object in colors) {
        CGFloat r = 0, g = 0, b = 0, a = 0;
        if (!YMWPStopRGBA(object, &r, &g, &b, &a)) return NO;
        if (a <= 0.02) {
            clear = YES;
            continue;
        }
        CGFloat high = MAX(r, MAX(g, b));
        if (high > 0.4) return NO;
        if (high >= 9 / 255.0) tinted = YES;
    }
    return tinted && clear;
}

static NSString *YMWPStopsText(NSArray *colors) {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (id object in colors) {
        CGFloat r = 0, g = 0, b = 0, a = 0;
        if (!YMWPStopRGBA(object, &r, &g, &b, &a)) {
            [parts addObject:@"?"];
        } else {
            [parts addObject:[NSString stringWithFormat:@"#%02X%02X%02X/%.2f", (int)lround(r * 255), (int)lround(g * 255), (int)lround(b * 255), a]];
        }
        if (parts.count >= 6) break;
    }
    return [parts componentsJoinedByString:@" "];
}

// The latest Elements gradients drawn, for diagnostics. They're drawn off the
// main thread too, hence the lock.
static NSMutableOrderedSet<NSString *> *sWPGradientLog;
static os_unfair_lock sWPGradientLogLock = OS_UNFAIR_LOCK_INIT;

static void YMWPLogGradient(id gradient, NSArray *colors, CGSize size, BOOL skipped) {
    if (!sWPActive || ![colors isKindOfClass:NSArray.class]) return;
    NSString *entry = [NSString stringWithFormat:@"%s%@ %@%@", class_getName(object_getClass(gradient)),
        size.width > 0 ? [NSString stringWithFormat:@" %.0fx%.0f", size.width, size.height] : @"",
        YMWPStopsText(colors), skipped ? @" skipped" : @""];
    os_unfair_lock_lock(&sWPGradientLogLock);
    if (!sWPGradientLog) sWPGradientLog = [NSMutableOrderedSet orderedSet];
    [sWPGradientLog removeObject:entry];
    [sWPGradientLog addObject:entry];
    while (sWPGradientLog.count > 24) [sWPGradientLog removeObjectAtIndex:0];
    os_unfair_lock_unlock(&sWPGradientLogLock);
}

// Elements' CSS gradients (newer pages): their colors are a plain property.
static BOOL YMWPIsPageFadeCSS(id gradient, CGSize size) {
    if (!sWPActive) return NO;
    NSArray *colors = ((id (*)(id, SEL))objc_msgSend)(gradient, @selector(colors));
    if (!sWPGradientColorClass && [colors isKindOfClass:NSArray.class] && colors.count) {
        sWPGradientColorClass = class_getName(object_getClass(colors.firstObject));
    }
    BOOL fade = YMWPIsPageFadeColors(colors, YES);
    YMWPLogGradient(gradient, colors, size, fade);
    if (fade) sWPFadesSkipped++;
    return fade;
}

static UIImage *YMWPClearImage(CGSize size, CGFloat scale) {
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.scale = scale > 0 ? scale : 1;
    format.opaque = NO;
    return [[[UIGraphicsImageRenderer alloc] initWithSize:size format:format] imageWithActions:^(__unused UIGraphicsImageRendererContext *context) {}];
}

static const void *kYMWPFadeKey = &kYMWPFadeKey;

static void YMWPNoteGradientColors(id gradient, CFArrayRef colors) {
    if (!colors) return;
    NSArray *stops = (__bridge NSArray *)colors;
    BOOL fade = YMWPIsPageFade(stops) || YMWPIsTintFade(stops);
    YMWPLogGradient(gradient, stops, CGSizeZero, fade);
    objc_setAssociatedObject(gradient, kYMWPFadeKey, @(fade), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// Elements gradients read their colors while drawing, so the first draw goes
// to a 1×1 scratch context to learn them; later draws are skipped if needed.
static BOOL YMWPShouldSkipGradient(id gradient, void (^probe)(CGContextRef)) {
    NSNumber *fade = objc_getAssociatedObject(gradient, kYMWPFadeKey);
    if (!fade) {
        CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
        CGContextRef scratch = CGBitmapContextCreate(NULL, 1, 1, 8, 4, space, kCGImageAlphaPremultipliedLast);
        CGColorSpaceRelease(space);
        if (scratch) {
            probe(scratch);
            CGContextRelease(scratch);
        }
        fade = objc_getAssociatedObject(gradient, kYMWPFadeKey);
        // Colors not read while drawing: leave this gradient be, probe no more.
        if (!fade) objc_setAssociatedObject(gradient, kYMWPFadeKey, @NO, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (!fade.boolValue) return NO;
    sWPFadesSkipped++;
    return YES;
}

#pragma mark - Applying changes

static void YMWPRefreshAll(void) {
    for (YMWallpaperView *source in sWPSources.allObjects) YMWPUpdateSource(source);
    for (UIView *host in sWPHosts.allObjects) YMWPRefreshPlate(host);
}

static void YMWPReloadImage(void) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        UIImage *image = YMWPLoadImage();
        dispatch_async(dispatch_get_main_queue(), ^{
            sWPImage = image;
            YMWPRefreshAll();
        });
    });
}

#pragma mark - Hooks

%group WallpaperPalette
%hook YTCommonColorPalette
- (UIColor *)baseBackground { return UIColor.clearColor; }
- (UIColor *)brandBackgroundSolid { return UIColor.clearColor; }
- (UIColor *)brandBackgroundPrimary { return UIColor.clearColor; }
- (UIColor *)generalBackgroundA { return UIColor.clearColor; }
%end

%hook YTInnerTubeCollectionViewController
- (UIColor *)backgroundColor:(NSInteger)pageStyle { return UIColor.clearColor; }
%end
%end

// The newer palette (lists, chip bars and other newer parts read it). Its
// getters resolve a design token; the page token is learned from
// baseBackground so anything resolving that token directly gets clear too.
static __thread BOOL sWPLearningBaseToken;
static void * volatile sWPBaseToken;

%group WallpaperTokens
%hook YTTokensColorPalette
- (UIColor *)baseBackground {
    sWPLearningBaseToken = YES;
    (void)%orig;
    sWPLearningBaseToken = NO;
    return UIColor.clearColor;
}
- (UIColor *)resolveWithDynamicColor:(id)token {
    if (sWPLearningBaseToken) {
        if (token && !sWPBaseToken && __sync_bool_compare_and_swap(&sWPBaseToken, NULL, (__bridge void *)token)) {
            (void)CFBridgingRetain(token); // kept for the pointer comparison below
        }
        return %orig;
    }
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        (void)[self baseBackground];
    });
    if (token && (__bridge void *)token == sWPBaseToken) return UIColor.clearColor;
    return %orig;
}
%end
%end

// Gradients that only paint the page color (see YMWPIsPageFade).
%group WallpaperFades
%hook CAGradientLayer
- (void)setColors:(NSArray *)colors {
    if (YMWPIsPageFade(colors)) {
        sWPFadesSkipped++;
        id clear = (__bridge id)UIColor.clearColor.CGColor;
        NSMutableArray *cleared = [NSMutableArray arrayWithCapacity:colors.count];
        for (NSUInteger i = 0; i < colors.count; i++) [cleared addObject:clear];
        %orig(cleared);
        return;
    }
    %orig;
}
%end
%end

%group WallpaperElementsFades
%hook ELMLinearGradient
- (CFArrayRef)colors {
    CFArrayRef colors = %orig;
    YMWPNoteGradientColors(self, colors);
    return colors;
}
- (void)drawInContext:(CGContextRef)context {
    if (YMWPShouldSkipGradient(self, ^(CGContextRef scratch) { %orig(scratch); })) return;
    %orig;
}
%end

%hook ELMRadialGradient
- (CFArrayRef)colorsWithColorSpace:(CGColorSpaceRef)space {
    CFArrayRef colors = %orig;
    YMWPNoteGradientColors(self, colors);
    return colors;
}
- (void)drawInContext:(CGContextRef)context {
    if (YMWPShouldSkipGradient(self, ^(CGContextRef scratch) { %orig(scratch); })) return;
    %orig;
}
%end
%end

%group WallpaperCSSFades
%hook ELMCSSLinearGradient
- (void)drawInContext:(CGContextRef)context rect:(CGRect)rect isRTL:(BOOL)isRTL {
    if (!YMWPIsPageFadeCSS(self, rect.size)) %orig;
}
- (UIImage *)imageWithSize:(CGSize)size cornerRadius:(CGFloat)cornerRadius maskedCorners:(NSUInteger)maskedCorners scale:(CGFloat)scale isRTL:(BOOL)isRTL {
    if (size.width >= 1 && size.height >= 1 && YMWPIsPageFadeCSS(self, size)) return YMWPClearImage(size, scale);
    return %orig;
}
%end

%hook ELMCSSRadialGradient
- (void)drawInContext:(CGContextRef)context rect:(CGRect)rect isRTL:(BOOL)isRTL {
    if (!YMWPIsPageFadeCSS(self, rect.size)) %orig;
}
- (UIImage *)imageWithSize:(CGSize)size cornerRadius:(CGFloat)cornerRadius maskedCorners:(NSUInteger)maskedCorners scale:(CGFloat)scale isRTL:(BOOL)isRTL {
    if (size.width >= 1 && size.height >= 1 && YMWPIsPageFadeCSS(self, size)) return YMWPClearImage(size, scale);
    return %orig;
}
%end
%end

// Elements pictures with a gradient drawn over (or as) them: the gradient
// is drawn after the picture, so a fade of the page color or a dark glow is
// left out.
%group WallpaperGradientImages
%hook ELMLinearGradientImageProcessor
- (void)didDrawInContext:(CGContextRef)context {
    if (sWPActive) {
        NSArray *colors = ((id (*)(id, SEL))objc_msgSend)(self, @selector(colors));
        BOOL fade = YMWPIsPageFade(colors) || YMWPIsTintFade(colors);
        YMWPLogGradient(self, colors, CGSizeMake(CGBitmapContextGetWidth(context), CGBitmapContextGetHeight(context)), fade);
        if (fade) {
            sWPFadesSkipped++;
            return;
        }
    }
    %orig;
}
%end
%end

// Headers over lists: the channel avatar bar on Subscriptions, the sort menus
// (all subscriptions, channel tabs), filter chip bars and the pinned
// subheader that holds them. Their own page color goes and they get a plate,
// so a list scrolling under a pinned one stays hidden behind the wallpaper.
// One group each, installed only if YouTube has the class.
%group WallpaperChannelListSubMenu
%hook YTChannelListSubMenuView
- (void)layoutSubviews { %orig; YMWPPlateHeader(self); }
- (void)pageStyleDidChange:(NSInteger)pageStyle { %orig; YMWPPlateHeader(self); }
%end
%end

%group WallpaperChannelSubMenu
%hook YTChannelSubMenuView
- (void)layoutSubviews { %orig; YMWPPlateHeader(self); }
- (void)pageStyleDidChange:(NSInteger)pageStyle { %orig; YMWPPlateHeader(self); }
%end
%end

%group WallpaperSortFilterHeader
%hook YTSortFilterHeaderView
- (void)layoutSubviews { %orig; YMWPPlateHeader(self); }
- (void)pageStyleDidChange:(NSInteger)pageStyle { %orig; YMWPPlateHeader(self); }
%end
%end

%group WallpaperFilterChipBar
%hook YTFilterChipBarView
- (void)layoutSubviews { %orig; YMWPPlateHeader(self); }
%end
%end

%group WallpaperChipCloud
%hook YTChipCloudCell
- (void)layoutSubviews { %orig; YMWPPlateHeader(self); }
%end
%end

%group WallpaperSubheader
%hook YTSubheaderContainerView
- (void)layoutSubviews { %orig; YMWPPlateSubheader(self); }
- (void)updateBackgroundColor { %orig; YMWPPlateSubheader(self); }
- (void)pageStyleDidChange:(NSInteger)pageStyle { %orig; YMWPPlateSubheader(self); }
%end
%end

// Elements backdrops (see YMWPFilterContents and YMWPFilterBackground):
// Elements views show what they draw and their colors through these layers.
%group WallpaperCards
%hook _ASDisplayLayer
- (void)setContents:(id)contents {
    %orig(YMWPFilterContents(self, contents));
}
- (void)setBackgroundColor:(CGColorRef)color {
    %orig(YMWPFilterBackground(self, color));
}
// (Elements lays views out after coloring them.)
- (void)setBounds:(CGRect)bounds {
    %orig;
    YMWPRecheckLayer(self);
}
%end
%hook _ASDisplayView
- (void)setBackgroundColor:(UIColor *)color {
    if (color && !YMWPFilterBackground(self.layer, color.CGColor)) color = UIColor.clearColor;
    %orig(color);
}
%end
%end

// The light shining down the You page (drawn with Metal over the page).
%group WallpaperDirectionalLight
%hook YTDirectionalLightMetalView
- (void)didMoveToWindow {
    %orig;
    if (!sWPActive || !self.window) return;
    self.hidden = YES;
    static SEL pausedSelector;
    if (!pausedSelector) pausedSelector = NSSelectorFromString(@"setPaused:");
    if ([self respondsToSelector:pausedSelector]) ((void (*)(id, SEL, BOOL))objc_msgSend)(self, pausedSelector, YES);
}
- (void)setHidden:(BOOL)hidden {
    %orig(hidden || sWPActive);
}
%end
%end

// A channel's tabs (Home, Videos, Live, Playlists…), pinned when the page scrolls.
%group WallpaperTabTitles
%hook YTTabTitlesView
- (void)layoutSubviews { %orig; YMWPPlateSubheader(self); }
- (void)updateBackgroundColor { %orig; YMWPPlateSubheader(self); }
- (void)pageStyleDidChange:(NSInteger)pageStyle { %orig; YMWPPlateSubheader(self); }
%end
%end

// The header and pinned subheader of Subscriptions, channels and You, with
// the frosted top bar over them.
%group WallpaperHeaderCombo
%hook YTHeaderContentComboView
- (void)layoutSubviews { %orig; YMWPPlateHeaderContentCombo(self); }
- (void)updateBackgroundColor { %orig; YMWPPlateHeaderContentCombo(self); }
- (void)refreshGradientFrostingBlur { %orig; YMWPPlateHeaderContentCombo(self); }
- (void)pageStyleDidChange:(NSInteger)pageStyle { %orig; YMWPPlateHeaderContentCombo(self); }
%end
%end

// Subscriptions' channel bar and the chips under it (All, Today, Videos…).
%group WallpaperMySubsFilterHeader
%hook YTMySubsFilterHeaderView
- (void)layoutSubviews {
    %orig;
    if (!sWPActive || !YMWPIsAppWindow(self.window)) return;
    YMWPClearPageColors(self);
    YMWPInstallPlate(self, NO);
}
%end
%end

%group WallpaperSurfaces
%hook UIViewController
- (void)viewDidLayoutSubviews {
    %orig;
    YMWPConsiderController(self);
}
%end

// (The watch page shrinking into the mini player and growing back out of it.)
%hook UIView
- (UIView *)snapshotViewAfterScreenUpdates:(BOOL)afterUpdates {
    YMWPRefreshSnapshotPlatesIn(self);
    YMWPFollowPlatesIn(self);
    return %orig;
}
- (UIView *)resizableSnapshotViewFromRect:(CGRect)rect afterScreenUpdates:(BOOL)afterUpdates withCapInsets:(UIEdgeInsets)capInsets {
    YMWPRefreshSnapshotPlatesIn(self);
    YMWPFollowPlatesIn(self);
    return %orig;
}
%end

// Growing back out of the mini player.
%hook YTWatchLayerViewController
- (void)didExpandWatchFlowWithGestureType:(int)gestureType {
    %orig;
    if (self.isViewLoaded) YMWPFollowPlatesIn(self.view.window);
}
%end

%hook YTPivotBarView
- (void)layoutSubviews {
    %orig;
    // The floating (Liquid Glass) bar keeps its glass.
    if (object_getClass(self) != objc_getClass("YTPivotBarView") || !YMWPIsAppWindow(self.window)) return;
    YMWPClearPivotBar(self);
    YMWPInstallPlate(self, YES);
}
- (void)styleBackgroundColors {
    %orig;
    if (object_getClass(self) == objc_getClass("YTPivotBarView") && YMWPIsAppWindow(self.window)) YMWPClearPivotBar(self);
}
%end

%hook YTHeaderView
- (void)layoutSubviews {
    %orig;
    YMWPInstallPlate(self, YES);
}
%end

%hook YTEngagementPanelView
- (void)layoutSubviews {
    %orig;
    YMWPInstallPlate(self, NO);
    YMWPShowInSnapshots(self);
}
%end

// Shorts stay on black.
%hook YTReelWatchRootView
- (void)layoutSubviews {
    %orig;
    if (![self.backgroundColor isEqual:UIColor.blackColor]) self.backgroundColor = UIColor.blackColor;
}
%end
%end

%group WallpaperWatchPage
%hook YTWatchView
- (void)layoutSubviews {
    %orig;
    YMWPPlateWatchPage(self);
}
- (void)setBackgroundColor:(UIColor *)color {
    %orig;
    YMWPPlateWatchPage(self);
}
%end
%end

#pragma mark - Picking and deleting the picture

static NSData *YMWPEncodedWallpaper(UIImage *image) {
    CGFloat pixelWidth = image.size.width * image.scale;
    CGFloat pixelHeight = image.size.height * image.scale;
    CGFloat longSide = MAX(pixelWidth, pixelHeight);
    if (longSide < 1) return nil;
    CGFloat factor = longSide > 2800 ? 2800 / longSide : 1;
    CGSize target = CGSizeMake(floor(pixelWidth * factor), floor(pixelHeight * factor));
    if (target.width < 1 || target.height < 1) return nil;
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.scale = 1;
    format.opaque = YES;
    format.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
    UIImage *rendered = [[[UIGraphicsImageRenderer alloc] initWithSize:target format:format] imageWithActions:^(UIGraphicsImageRendererContext *context) {
        [image drawInRect:CGRectMake(0, 0, target.width, target.height)];
    }];
    return UIImageJPEGRepresentation(rendered, 0.9);
}

static void YMWPFinishChange(UIViewController *presenter, NSString *message, BOOL success) {
    if ([presenter respondsToSelector:@selector(updateDisplayedItemsAnimated:)]) [presenter updateDisplayedItemsAnimated:YES];
    if (success && !sWPActive) message = LOC(@"WALLPAPER_RESTART");
    YouModShowPill(message, success);
}

@interface YMWallpaperPickerDelegate : NSObject <PHPickerViewControllerDelegate>
@property (nonatomic, weak) UIViewController *presenter;
@end

@implementation YMWallpaperPickerDelegate
- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    NSItemProvider *provider = results.firstObject.itemProvider;
    if (!provider) return;
    UIViewController *presenter = self.presenter;
    if (![provider canLoadObjectOfClass:UIImage.class]) {
        YouModShowPill(LOC(@"WALLPAPER_INVALID"), NO);
        return;
    }
    [provider loadObjectOfClass:UIImage.class completionHandler:^(id<NSItemProviderReading> object, NSError *error) {
        UIImage *image = [(id)object isKindOfClass:UIImage.class] ? (UIImage *)object : nil;
        NSData *data = image ? YMWPEncodedWallpaper(image) : nil;
        BOOL saved = NO;
        if (data) {
            NSURL *url = YMWPFileURL();
            [[NSFileManager defaultManager] createDirectoryAtURL:url.URLByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
            saved = [data writeToURL:url options:NSDataWritingAtomic error:nil];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (saved) YMWPReloadImage();
            YMWPFinishChange(presenter, LOC(saved ? @"WALLPAPER_SAVED" : @"WALLPAPER_IMPORT_FAILED"), saved);
        });
    }];
}
@end

void YMWallpaperPresentPicker(UIViewController *presenter) {
    if (!presenter || ![PHPickerViewController class]) return;
    PHPickerConfiguration *configuration = [[PHPickerConfiguration alloc] init];
    configuration.filter = [PHPickerFilter imagesFilter];
    configuration.selectionLimit = 1;
    PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:configuration];
    YMWallpaperPickerDelegate *delegate = [YMWallpaperPickerDelegate new];
    delegate.presenter = presenter;
    picker.delegate = delegate;
    objc_setAssociatedObject(picker, kYMWPPickerDelegateKey, delegate, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [presenter presentViewController:picker animated:YES completion:nil];
}

void YMWallpaperDelete(UIViewController *presenter) {
    if (!presenter || !YMWallpaperFileExists()) return;
    YTAlertView *confirm = [%c(YTAlertView) confirmationDialogWithAction:^{
        NSError *error = nil;
        [[NSFileManager defaultManager] removeItemAtURL:YMWPFileURL() error:&error];
        sWPImage = nil;
        YMWPRefreshAll();
        if ([presenter respondsToSelector:@selector(updateDisplayedItemsAnimated:)]) [presenter updateDisplayedItemsAnimated:YES];
        YouModShowPill(error ? LOC(@"WALLPAPER_DELETE_FAILED") : LOC(@"WALLPAPER_DELETED"), error == nil);
    } actionTitle:LOC(@"DELETE")];
    confirm.title = LOC(@"WALLPAPER_DELETE_CONFIRM");
    confirm.shouldDismissOnBackgroundTap = YES;
    [confirm show];
}

#pragma mark - Diagnostics

static NSString *YMWPColorText(CGColorRef color) {
    UIColor *ui = [UIColor colorWithCGColor:color];
    CGFloat r = 0, g = 0, b = 0, a = 0;
    if (![ui getRed:&r green:&g blue:&b alpha:&a]) {
        CGFloat w = 0;
        if (![ui getWhite:&w alpha:&a]) return @"?";
        r = g = b = w;
    }
    return [NSString stringWithFormat:@"#%02X%02X%02X/%.2f", (int)lround(r * 255), (int)lround(g * 255), (int)lround(b * 255), a];
}

static NSString *YMWPControllerName(UIView *view) {
    for (UIResponder *responder = view; responder; responder = responder.nextResponder) {
        if ([responder isKindOfClass:UIViewController.class]) return NSStringFromClass(responder.class);
    }
    return @"-";
}

// A layer's drawn picture, roughly: its size and samples down its middle
// (top, center, bottom), unpremultiplied.
static NSString *YMWPContentsText(id contents) {
    if (!YMWPIsImage(contents)) return @"drawn";
    CGImageRef image = (__bridge CGImageRef)contents;
    CGFloat samples[3][4];
    if (!YMWPSampleImage(image, kCGInterpolationMedium, samples)) return @"drawn";
    NSMutableArray<NSString *> *texts = [NSMutableArray arrayWithCapacity:3];
    for (int row = 0; row < 3; row++) {
        [texts addObject:[NSString stringWithFormat:@"#%02X%02X%02X/%.2f", (int)lround(samples[row][0] * 255),
            (int)lround(samples[row][1] * 255), (int)lround(samples[row][2] * 255), samples[row][3]]];
    }
    return [NSString stringWithFormat:@"drawn %zux%zu(%@)", CGImageGetWidth(image), CGImageGetHeight(image), [texts componentsJoinedByString:@" "]];
}

// Big surfaces left in the window: what still covers the wallpaper or tints
// it (opaque and see-through colors, gradients, blurs, drawn pictures, masks).
// Also collects the Elements identifiers of big views, to name what's where.
static void YMWPDiagWalk(CALayer *layer, UIWindow *window, NSUInteger depth, NSMutableArray<NSString *> *lines, NSMutableOrderedSet<NSString *> *elements, NSUInteger *visited, NSUInteger *drawn) {
    if (*visited > 8000 || lines.count >= 200) return;
    (*visited)++;
    if (layer.hidden || layer.opacity < 0.01) return;
    if ([layer isKindOfClass:YMWallpaperPlateLayer.class] || [layer.delegate isKindOfClass:YMWallpaperView.class] ||
        [layer.delegate isKindOfClass:YMWallpaperBackdropView.class]) return;
    CGRect frame = [layer convertRect:layer.bounds toLayer:window.layer];
    CGSize size = window.bounds.size;
    BOOL big = (frame.size.width >= size.width * 0.6 && frame.size.height >= 24) || frame.size.width * frame.size.height >= size.width * size.height * 0.08;
    BOOL onScreen = CGRectIntersectsRect(frame, window.bounds);
    id owner = layer.delegate;
    CGColorRef color = layer.backgroundColor;
    CGFloat alpha = color ? CGColorGetAlpha(color) : 0;
    NSString *layerClass = NSStringFromClass(layer.class);
    NSString *colorText = nil;
    if (big && alpha >= 0.5) {
        colorText = YMWPColorText(color);
    } else if (big && [layer isKindOfClass:CAGradientLayer.class] && ((CAGradientLayer *)layer).colors.count) {
        colorText = [NSString stringWithFormat:@"gradient(%@)", YMWPStopsText(((CAGradientLayer *)layer).colors)];
    } else if (big && ([layerClass containsString:@"Gradient"] || [NSStringFromClass([owner class]) containsString:@"Gradient"])) {
        colorText = @"gradient-view";
    } else if (big && [layerClass containsString:@"Backdrop"]) {
        colorText = @"blur";
    } else if (big && alpha >= 0.03) {
        colorText = [@"see-through " stringByAppendingString:YMWPColorText(color)];
    } else if (big && onScreen && layer.contents && *drawn < 40) {
        colorText = YMWPContentsText(layer.contents);
        (*drawn)++;
    }
    CALayer *mask = layer.mask;
    if (big && mask) {
        NSString *maskText = [mask isKindOfClass:CAGradientLayer.class] ?
            [NSString stringWithFormat:@"gradient(%@)", YMWPStopsText(((CAGradientLayer *)mask).colors)] : NSStringFromClass(mask.class);
        colorText = [NSString stringWithFormat:@"%@ mask=%@", colorText ?: @"masked", maskText];
    }
    if (big && onScreen && elements.count < 60 && [owner isKindOfClass:UIView.class]) {
        NSString *ident = ((UIView *)owner).accessibilityIdentifier;
        if (ident.length) {
            [elements addObject:[NSString stringWithFormat:@"d%lu %@ [%.0f,%.0f %.0fx%.0f]%@", (unsigned long)depth, ident,
                frame.origin.x, frame.origin.y, frame.size.width, frame.size.height,
                color && CGColorGetAlpha(color) > 0.01 ? [@" " stringByAppendingString:YMWPColorText(color)] : @""]];
        }
    }
    if (colorText && onScreen) {
        NSString *ident = [owner isKindOfClass:UIView.class] ? ((UIView *)owner).accessibilityIdentifier : nil;
        NSString *controller = [owner isKindOfClass:UIView.class] ? YMWPControllerName(owner) : @"-";
        NSString *parent = [owner isKindOfClass:UIView.class] ? NSStringFromClass(((UIView *)owner).superview.class) : nil;
        // Inside an Elements root (a header or list row whose backdrop is dropped).
        NSInteger root = YMWPBackdropOf(layer);
        NSString *rootText = root == YMWPRootHeader ? @" root=header" : root == YMWPRootRow ? @" root=row" : @"";
        [lines addObject:[NSString stringWithFormat:@"d%lu %@ [%.0f,%.0f %.0fx%.0f] %@ vc=%@ in=%@%@%@%@",
            (unsigned long)depth, NSStringFromClass([(owner ?: layer) class]),
            frame.origin.x, frame.origin.y, frame.size.width, frame.size.height,
            colorText, controller, parent ?: @"-", ident.length ? @" id=" : @"", ident ?: @"", rootText]];
    }
    for (CALayer *sublayer in [layer.sublayers copy]) YMWPDiagWalk(sublayer, window, depth + 1, lines, elements, visited, drawn);
}

// The screens on show: presented chain, each navigation stack's top.
static NSString *YMWPControllerChain(UIWindow *window) {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (UIViewController *controller = window.rootViewController; controller && parts.count < 8; controller = controller.presentedViewController) {
        NSMutableString *part = [NSStringFromClass(controller.class) mutableCopy];
        if (controller.presentingViewController) [part appendFormat:@"(style %ld)", (long)controller.modalPresentationStyle];
        if ([controller isKindOfClass:UINavigationController.class]) {
            UINavigationController *navigation = (UINavigationController *)controller;
            [part appendFormat:@" top=%@ bar=%@", NSStringFromClass(navigation.topViewController.class), navigation.navigationBarHidden ? @"hidden" : @"shown"];
        }
        [parts addObject:part];
    }
    return [parts componentsJoinedByString:@" > "];
}

static NSString *YMWPDiagnosticsText(void) {
    UIWindow *window = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *candidate in ((UIWindowScene *)scene).windows) {
            if (YMWPIsAppWindow(candidate)) { window = candidate; break; }
        }
        if (window) break;
    }
    if (!window) window = [YMHelpers keyWindow];
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    [lines addObject:[NSString stringWithFormat:@"active=%d portal=%d image=%@ opacity=%.0f%% window=%@ root=%@ appWindow=%d",
        sWPActive, YMWPPortalClass() != nil,
        sWPImage ? [NSString stringWithFormat:@"%.0fx%.0f", sWPImage.size.width, sWPImage.size.height] : @"none",
        sWPOpacity * 100, NSStringFromClass(window.class), NSStringFromClass(window.rootViewController.class), YMWPIsAppWindow(window)]];
    [lines addObject:[NSString stringWithFormat:@"screens: %@", YMWPControllerChain(window)]];
    NSCountedSet *hosts = [NSCountedSet set];
    for (UIView *host in sWPHosts.allObjects) {
        if (!host.window) continue;
        NSString *name = NSStringFromClass(host.class);
        // A backdrop is named after what holds it.
        if ([host isKindOfClass:YMWallpaperBackdropView.class]) name = [@"Backdrop@" stringByAppendingString:NSStringFromClass(host.superview.class)];
        [hosts addObject:name];
    }
    NSMutableArray *hostTexts = [NSMutableArray array];
    for (NSString *name in hosts) [hostTexts addObject:[NSString stringWithFormat:@"%@x%lu", name, (unsigned long)[hosts countForObject:name]]];
    [lines addObject:[NSString stringWithFormat:@"plates: %@", hostTexts.count ? [hostTexts componentsJoinedByString:@", "] : @"none"]];
    // Each plate on screen: where, what hides it, whether its portal mirrors
    // this window's wallpaper, and its picture.
    CALayer *sourceLayer = ((UIView *)objc_getAssociatedObject(window, kYMWPSourceKey)).layer;
    for (UIView *host in sWPHosts.allObjects) {
        if (host.window != window) continue;
        YMWallpaperPlateLayer *plate = objc_getAssociatedObject(host, kYMWPPlateKey);
        NSString *hiddenBy = nil;
        for (UIView *view = host; view && view != window; view = view.superview) {
            if (view.hidden || view.alpha < 0.01) { hiddenBy = NSStringFromClass(view.class); break; }
        }
        CGRect frame = [host convertRect:host.bounds toView:window];
        CALayer *portalSource = plate.portal ? YMWPPortalSourceOf(plate.portal) : nil;
        CGRect pictureFrame = [plate.picture convertRect:plate.picture.bounds toLayer:window.layer];
        [lines addObject:[NSString stringWithFormat:@"plate %@ in %@ [%.0f,%.0f %.0fx%.0f]%@ plate %@ opacity %.2f portal %@ picture %@ snapshots %d",
            NSStringFromClass(host.class), NSStringFromClass(host.superview.class),
            frame.origin.x, frame.origin.y, frame.size.width, frame.size.height,
            hiddenBy ? [NSString stringWithFormat:@" hidden by %@", hiddenBy] : @"",
            !plate ? @"missing" : plate.hidden ? @"hidden" : plate.superlayer != host.layer ? @"moved" : host.layer.sublayers.firstObject == plate ? @"at the back" : @"not at the back",
            plate.opacity,
            !plate.portal ? @"none" : portalSource == sourceLayer ? @"ok" : portalSource ? @"another wallpaper" : @"no source",
            plate.picture.hidden ? @"hidden" : [NSString stringWithFormat:@"[%.0f,%.0f %.0fx%.0f]", pictureFrame.origin.x, pictureFrame.origin.y, pictureFrame.size.width, pictureFrame.size.height],
            plate.snapshots]];
    }
    const char *gradientColorClass = sWPGradientColorClass;
    [lines addObject:[NSString stringWithFormat:@"page token=%d fades skipped=%lu css colors=%s",
        sWPBaseToken != NULL, (unsigned long)sWPFadesSkipped, gradientColorClass ?: "-"]];
    [lines addObject:@"surfaces:"];
    NSUInteger visited = 0, drawn = 0;
    NSMutableOrderedSet<NSString *> *elements = [NSMutableOrderedSet orderedSet];
    if (window) YMWPDiagWalk(window.layer, window, 0, lines, elements, &visited, &drawn);
    [lines addObject:[NSString stringWithFormat:@"(%lu layers)", (unsigned long)visited]];
    if (elements.count) {
        [lines addObject:@"elements:"];
        [lines addObjectsFromArray:elements.array];
    }
    os_unfair_lock_lock(&sWPGradientLogLock);
    NSArray<NSString *> *gradients = [sWPGradientLog.array copy];
    os_unfair_lock_unlock(&sWPGradientLogLock);
    if (gradients.count) {
        [lines addObject:@"gradients drawn (latest last):"];
        [lines addObjectsFromArray:gradients];
    }
    return [lines componentsJoinedByString:@"\n"];
}

// Diagnostics are taken by screenshot: the button in settings arms it, then
// each screenshot adds the screen it shows (the last few are kept) and copies
// them all, until YouTube restarts.
static NSMutableArray<NSString *> *sWPDiagLog;
static id sWPDiagObserver;

static void YMWPCaptureDiagnostics(void) {
    NSString *text = YMWPDiagnosticsText();
    static NSUInteger captured;
    captured++;
    [sWPDiagLog addObject:[NSString stringWithFormat:@"=== #%lu ===\n%@", (unsigned long)captured, text]];
    while (sWPDiagLog.count > 5) [sWPDiagLog removeObjectAtIndex:0];
    UIPasteboard.generalPasteboard.string = [sWPDiagLog componentsJoinedByString:@"\n\n"];
    YouModShowPill([NSString stringWithFormat:LOC(@"WALLPAPER_DIAGNOSTICS_COPIED"), (unsigned long)sWPDiagLog.count], YES);
}

void YMWallpaperCopyDiagnostics(void) {
    if (!sWPDiagObserver) {
        sWPDiagLog = [NSMutableArray array];
        // queue:nil: runs where the notification is posted (the main thread),
        // never making the poster wait for another queue.
        sWPDiagObserver = [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationUserDidTakeScreenshotNotification object:nil queue:nil usingBlock:^(__unused NSNotification *note) {
            if (NSThread.isMainThread) YMWPCaptureDiagnostics();
            else dispatch_async(dispatch_get_main_queue(), ^{ YMWPCaptureDiagnostics(); });
        }];
    }
    YouModShowPill(LOC(@"WALLPAPER_DIAGNOSTICS_ARMED"), YES);
}

// The opacity slider moved (called by the settings page, on the main thread).
// Not a defaults-change observer: one on the main queue makes every thread
// that writes a default wait for the main thread, which deadlocked launch.
void YMWallpaperOpacityChanged(void) {
    CGFloat opacity = YMWPReadOpacity();
    if (fabs(opacity - sWPOpacity) < 0.001) return;
    sWPOpacity = opacity;
    YMWPRefreshAll();
}

%ctor {
    sWPOpacity = YMWPReadOpacity();
    if (!YMWallpaperEnabledAtLaunch()) return;
    sWPActive = YES;
    sWPSources = [NSHashTable weakObjectsHashTable];
    sWPHosts = [NSHashTable weakObjectsHashTable];
    %init(WallpaperPalette);
    %init(WallpaperSurfaces);
    %init(WallpaperFades);
    Class tokens = objc_getClass("YTTokensColorPalette");
    if (class_getInstanceMethod(tokens, NSSelectorFromString(@"baseBackground")) &&class_getInstanceMethod(tokens, NSSelectorFromString(@"resolveWithDynamicColor:"))) {
        %init(WallpaperTokens);
    }
    if (objc_getClass("ELMLinearGradient") && objc_getClass("ELMRadialGradient")) %init(WallpaperElementsFades);
    if (objc_getClass("YTChannelListSubMenuView")) %init(WallpaperChannelListSubMenu);
    if (objc_getClass("YTChannelSubMenuView")) %init(WallpaperChannelSubMenu);
    if (objc_getClass("YTSortFilterHeaderView")) %init(WallpaperSortFilterHeader);
    if (objc_getClass("YTFilterChipBarView")) %init(WallpaperFilterChipBar);
    if (objc_getClass("YTChipCloudCell")) %init(WallpaperChipCloud);
    if (objc_getClass("YTSubheaderContainerView")) %init(WallpaperSubheader);
    if (objc_getClass("YTTabTitlesView")) %init(WallpaperTabTitles);
    if (objc_getClass("YTWatchView")) %init(WallpaperWatchPage);
    if (objc_getClass("YTHeaderContentComboView")) %init(WallpaperHeaderCombo);
    if (objc_getClass("YTMySubsFilterHeaderView")) %init(WallpaperMySubsFilterHeader);
    if (objc_getClass("ELMCSSLinearGradient") && objc_getClass("ELMCSSRadialGradient")) %init(WallpaperCSSFades);
    if (objc_getClass("ELMLinearGradientImageProcessor")) %init(WallpaperGradientImages);
    if (objc_getClass("_ASDisplayLayer")) %init(WallpaperCards);
    if (objc_getClass("YTDirectionalLightMetalView")) %init(WallpaperDirectionalLight);
    YMWPReloadImage();
}
