#import "Headers.h"

// Some tweaks lay a full-window view that ignores touches over the whole app
// and pin it to the front with a huge zPosition: a translucent black sheet for
// a "fake brightness", for example. The share sheet and the document picker
// are drawn by another process into a view of the app's window, and the
// system refuses to hand them a touch while any layer of the app is drawn over
// them, so a view like that leaves every button in them dead.
//
// While one of them is up, views like that are moved just below the
// presentation that holds it (the app behind stays dimmed, the sheet itself
// doesn't), and put back once it's gone. Nothing is changed while no sheet is
// up. SponsorBlock.x reports the sheets as they come and go.

static NSHashTable<UIView *> *ymSheetViews;
// Each view moved out of the way → its own zPosition, to put back.
static NSMapTable<UIView *, NSNumber *> *ymLoweredViews;
static NSTimer *ymRecheckTimer;

// The window's direct subview that holds the view.
static UIView *ymWindowChild(UIView *view) {
    UIWindow *window = view.window;
    if (!window) return nil;
    UIView *child = view;
    while (child.superview && child.superview != window) child = child.superview;
    return child.superview == window ? child : nil;
}

// Siblings: does the first draw above the second?
static BOOL ymDrawsAbove(UIView *view, UIView *other, NSArray<UIView *> *siblings) {
    CGFloat z = view.layer.zPosition, otherZ = other.layer.zPosition;
    if (z != otherZ) return z > otherZ;
    return [siblings indexOfObjectIdenticalTo:view] > [siblings indexOfObjectIdenticalTo:other];
}

static BOOL ymCoversWindow(UIView *view, UIWindow *window) {
    CGRect frame = [view convertRect:view.bounds toView:window];
    return CGRectContainsRect(CGRectInset(frame, -1, -1), window.bounds);
}

// A tweak's overlay rather than part of the app or of UIKit: it ignores
// touches, covers the whole window and draws above the sheet.
static BOOL ymIsCoveringOverlay(UIView *view, UIView *sheetContainer, UIWindow *window, NSArray<UIView *> *siblings) {
    if (view == sheetContainer || view.hidden || view.userInteractionEnabled) return NO;
    if ([NSStringFromClass(view.class) hasPrefix:@"_"]) return NO;
    return ymCoversWindow(view, window) && ymDrawsAbove(view, sheetContainer, siblings);
}

// Moves the overlays below every sheet on screen; NO when there's none.
static BOOL ymLowerOverlays(void) {
    NSMapTable<UIWindow *, UIView *> *containers = [NSMapTable strongToStrongObjectsMapTable];
    for (UIView *sheet in ymSheetViews) {
        UIWindow *window = sheet.window;
        if (!window || window.hidden) continue;
        UIView *container = ymWindowChild(sheet);
        if (!container) continue;
        UIView *current = [containers objectForKey:window];
        if (!current || ymDrawsAbove(container, current, window.subviews)) [containers setObject:container forKey:window];
    }
    for (UIWindow *window in containers) {
        UIView *container = [containers objectForKey:window];
        NSArray<UIView *> *siblings = window.subviews;
        for (UIView *view in siblings) {
            if (!ymIsCoveringOverlay(view, container, window, siblings)) continue;
            if (![ymLoweredViews objectForKey:view]) [ymLoweredViews setObject:@(view.layer.zPosition) forKey:view];
            view.layer.zPosition = container.layer.zPosition;
            [window insertSubview:view belowSubview:container];
            YMDiagLog(@"moved %@ below %@ for the sheet", NSStringFromClass(view.class), NSStringFromClass(container.class));
        }
    }
    return containers.count > 0;
}

static void ymRestoreOverlays(void) {
    for (UIView *view in ymLoweredViews.keyEnumerator.allObjects) {
        NSNumber *zPosition = [ymLoweredViews objectForKey:view];
        if (!view.superview) continue;
        view.layer.zPosition = zPosition.doubleValue;
        [view.superview bringSubviewToFront:view];
        YMDiagLog(@"put %@ back in front", NSStringFromClass(view.class));
    }
    [ymLoweredViews removeAllObjects];
}

static void ymUpdateOverlays(void) {
    if (ymLowerOverlays()) {
        // The tweak may bring its overlay back to the front while the sheet is
        // still up; this also notices a sheet that left without saying so.
        if (!ymRecheckTimer) {
            ymRecheckTimer = [NSTimer timerWithTimeInterval:1 repeats:YES block:^(__unused NSTimer *timer) {
                ymUpdateOverlays();
            }];
            [[NSRunLoop mainRunLoop] addTimer:ymRecheckTimer forMode:NSRunLoopCommonModes];
        }
        return;
    }
    [ymRecheckTimer invalidate];
    ymRecheckTimer = nil;
    if (ymLoweredViews.count) ymRestoreOverlays();
}

void YMNoteSystemSheetView(UIView *view) {
    if (!view) return;
    if (!ymSheetViews) ymSheetViews = [NSHashTable weakObjectsHashTable];
    if (!ymLoweredViews) ymLoweredViews = [NSMapTable weakToStrongObjectsMapTable];
    if (view.window) [ymSheetViews addObject:view];
    else [ymSheetViews removeObject:view];
    // Right away, so the sheet takes the first tap, and again once the
    // presentation has settled.
    ymUpdateOverlays();
    dispatch_async(dispatch_get_main_queue(), ^{
        ymUpdateOverlays();
    });
}
