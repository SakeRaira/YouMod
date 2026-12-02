#import "Headers.h"
#import <PhotosUI/PhotosUI.h>
#import <objc/message.h>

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
        source.frame = window.bounds;
        [window insertSubview:source atIndex:0];
    } else if (window.subviews.firstObject != source) {
        [window sendSubviewToBack:source];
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
    if (layer.sublayers.firstObject != plate) [layer insertSublayer:plate atIndex:0];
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
    BOOL showPicture = image != nil && (!portal || plate.bar);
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

@interface YMWallpaperBackdropView : UIView
@end

@implementation YMWallpaperBackdropView
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.userInteractionEnabled = NO;
        self.isAccessibilityElement = NO;
        self.accessibilityElementsHidden = YES;
        objc_setAssociatedObject(self, kYMWPPlateKey, [YMWallpaperPlateLayer new], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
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
        list.backgroundView = [[YMWallpaperBackdropView alloc] initWithFrame:list.bounds];
        return;
    }
    YMWPInstallPlate(background, NO); // YouTube's own back: the plate goes at its bottom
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

static void YMWPConsiderController(UIViewController *controller) {
    UIView *view = controller.viewIfLoaded;
    UIWindow *window = view.window;
    if (!YMWPIsAppWindow(window)) return;
    if (controller == window.rootViewController) {
        YMWPSourceFor(window);
        return;
    }
    static Class watchNextClass;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        watchNextClass = objc_getClass("YTWatchNextResultsViewController");
    });
    if (watchNextClass && [controller isKindOfClass:watchNextClass]) {
        UICollectionView *list = YMWPListOf(controller);
        if (list) YMWPInstallBackdrop(list);
        return;
    }
    NSString *name = NSStringFromClass(controller.class);
    if (![name hasPrefix:@"YT"] || [name containsString:@"Reel"] || [name containsString:@"Shorts"]) return;
    UIViewController *parent = controller.parentViewController;
    BOOL screen = [parent isKindOfClass:UINavigationController.class];
    BOOL modal = !parent && controller.presentingViewController && !YMWPIsSeeThrough(controller);
    if (!screen && !modal) return;
    if ([view isKindOfClass:UICollectionView.class]) {
        YMWPInstallBackdrop((UICollectionView *)view);
    } else {
        YMWPInstallPlate(view, NO);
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

// Elements (server-built) parts that paint the page color themselves: the
// channel bar on Subscriptions, filter chip bars, feed video cards. Called
// after the OLED theme's own coloring of the same views.
void YMWallpaperClearElementsView(UIView *view, NSString *identifier) {
    if (!sWPActive || !view || !identifier.length) return;
    static NSSet<NSString *> *identifiers;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        identifiers = [NSSet setWithObjects:
            @"id.subs.subscriptions_channel_bar",
            @"id.elements.components.filter_chip_bar",
            @"eml.chip_bar_collection",
            @"eml.cvr",
            @"eml.vwc", nil];
    });
    if (![identifiers containsObject:identifier]) return;
    YMWPClearColor(view);
    if ([identifier isEqualToString:@"id.elements.components.filter_chip_bar"]) YMWPClearColor(view.superview);
}

void YMWallpaperClearElementsController(UIViewController *controller, NSString *description) {
    if (!sWPActive || ![description containsString:@"subscriptions_channel_bar.eml"]) return;
    UIView *view = controller.viewIfLoaded;
    YMWPClearColor(view);
    YMWPClearColor(view.subviews.firstObject);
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

static BOOL YMWPIsPageFade(NSArray *colors) {
    if (!sWPActive || colors.count < 2) return NO;
    BOOL page = NO;
    for (id object in colors) {
        CGColorRef cgColor = NULL;
        if ([object isKindOfClass:UIColor.class]) cgColor = ((UIColor *)object).CGColor;
        else if (object && CFGetTypeID((__bridge CFTypeRef)object) == CGColorGetTypeID()) cgColor = (__bridge CGColorRef)object;
        if (!cgColor) return NO;
        CGFloat r = 0, g = 0, b = 0, a = 0;
        if (![[UIColor colorWithCGColor:cgColor] getRed:&r green:&g blue:&b alpha:&a]) return NO;
        if (a <= 0.02) continue;
        if (MAX(r, MAX(g, b)) > 0.4) return NO;
        if (a >= 0.95 && YMWPIsPageColor(r, g, b)) page = YES;
    }
    return page;
}

static const void *kYMWPFadeKey = &kYMWPFadeKey;

static void YMWPNoteGradientColors(id gradient, CFArrayRef colors) {
    if (!colors) return;
    BOOL fade = YMWPIsPageFade((__bridge NSArray *)colors);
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

// Headers over lists that paint the page color themselves: the channel avatar
// bar on Subscriptions, the sort menus (all subscriptions, channel tabs) and
// filter chip bars. One group each, installed only if YouTube has the class.
%group WallpaperChannelListSubMenu
%hook YTChannelListSubMenuView
- (void)layoutSubviews { %orig; YMWPClearBackground(self); }
- (void)pageStyleDidChange:(NSInteger)pageStyle { %orig; YMWPClearBackground(self); }
%end
%end

%group WallpaperChannelSubMenu
%hook YTChannelSubMenuView
- (void)layoutSubviews { %orig; YMWPClearBackground(self); }
- (void)pageStyleDidChange:(NSInteger)pageStyle { %orig; YMWPClearBackground(self); }
%end
%end

%group WallpaperSortFilterHeader
%hook YTSortFilterHeaderView
- (void)layoutSubviews { %orig; YMWPClearBackground(self); }
- (void)pageStyleDidChange:(NSInteger)pageStyle { %orig; YMWPClearBackground(self); }
%end
%end

%group WallpaperFilterChipBar
%hook YTFilterChipBarView
- (void)layoutSubviews { %orig; YMWPClearBackground(self); }
%end
%end

%group WallpaperSurfaces
%hook UIViewController
- (void)viewDidLayoutSubviews {
    %orig;
    YMWPConsiderController(self);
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

// Big opaque surfaces left in the window: what still covers the wallpaper.
static void YMWPDiagWalk(CALayer *layer, UIWindow *window, NSUInteger depth, NSMutableArray<NSString *> *lines, NSUInteger *visited) {
    if (*visited > 8000 || lines.count >= 160) return;
    (*visited)++;
    if (layer.hidden || layer.opacity < 0.01) return;
    if ([layer isKindOfClass:YMWallpaperPlateLayer.class] || [layer.delegate isKindOfClass:YMWallpaperView.class]) return;
    CGRect frame = [layer convertRect:layer.bounds toLayer:window.layer];
    CGSize size = window.bounds.size;
    BOOL big = (frame.size.width >= size.width * 0.6 && frame.size.height >= 24) || frame.size.width * frame.size.height >= size.width * size.height * 0.08;
    CGColorRef color = layer.backgroundColor;
    NSString *colorText = nil;
    if (big && color && CGColorGetAlpha(color) >= 0.5) {
        colorText = YMWPColorText(color);
    } else if (big && [layer isKindOfClass:CAGradientLayer.class] && ((CAGradientLayer *)layer).colors.count) {
        NSMutableArray *stops = [NSMutableArray array];
        for (id stop in ((CAGradientLayer *)layer).colors) [stops addObject:YMWPColorText((__bridge CGColorRef)stop)];
        colorText = [NSString stringWithFormat:@"gradient(%@)", [stops componentsJoinedByString:@" "]];
    }
    if (colorText && CGRectIntersectsRect(frame, window.bounds)) {
        id owner = layer.delegate;
        NSString *ident = [owner isKindOfClass:UIView.class] ? ((UIView *)owner).accessibilityIdentifier : nil;
        NSString *controller = [owner isKindOfClass:UIView.class] ? YMWPControllerName(owner) : @"-";
        NSString *parent = [owner isKindOfClass:UIView.class] ? NSStringFromClass(((UIView *)owner).superview.class) : nil;
        [lines addObject:[NSString stringWithFormat:@"d%lu %@ [%.0f,%.0f %.0fx%.0f] %@ vc=%@ in=%@%@%@",
            (unsigned long)depth, NSStringFromClass([(owner ?: layer) class]),
            frame.origin.x, frame.origin.y, frame.size.width, frame.size.height,
            colorText, controller, parent ?: @"-", ident.length ? @" id=" : @"", ident ?: @""]];
    }
    for (CALayer *sublayer in [layer.sublayers copy]) YMWPDiagWalk(sublayer, window, depth + 1, lines, visited);
}

void YMWallpaperCopyDiagnostics(void) {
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
    NSCountedSet *hosts = [NSCountedSet set];
    for (UIView *host in sWPHosts.allObjects) {
        if (host.window) [hosts addObject:NSStringFromClass(host.class)];
    }
    NSMutableArray *hostTexts = [NSMutableArray array];
    for (NSString *name in hosts) [hostTexts addObject:[NSString stringWithFormat:@"%@x%lu", name, (unsigned long)[hosts countForObject:name]]];
    [lines addObject:[NSString stringWithFormat:@"plates: %@", hostTexts.count ? [hostTexts componentsJoinedByString:@", "] : @"none"]];
    [lines addObject:[NSString stringWithFormat:@"page token=%d fades skipped=%lu",
        sWPBaseToken != NULL, (unsigned long)sWPFadesSkipped]];
    [lines addObject:@"opaque surfaces:"];
    NSUInteger visited = 0;
    if (window) YMWPDiagWalk(window.layer, window, 0, lines, &visited);
    [lines addObject:[NSString stringWithFormat:@"(%lu layers)", (unsigned long)visited]];
    UIPasteboard.generalPasteboard.string = [lines componentsJoinedByString:@"\n"];
    YouModShowPill(LOC(@"WALLPAPER_DIAGNOSTICS_COPIED"), YES);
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
    YMWPReloadImage();
}
