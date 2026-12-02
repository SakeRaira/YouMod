#import "Headers.h"
#import <objc/message.h>

// Switches that make YouTube lighter. Most of the heavy work is gated by
// YouTube's own server-side experiment flags, BOOL getters on YTColdConfig
// (read at launch) and YTHotConfig. Each switch pins a set of them, so it
// takes effect after a restart.

// Pins each named BOOL getter of the class to value. Names this YouTube
// version lacks, or that don't return BOOL, are skipped.
static void YMPinConfigFlags(const char *className, NSArray<NSString *> *names, BOOL value) {
    Class cls = objc_getClass(className);
    if (!cls) return;
    IMP imp = imp_implementationWithBlock(^BOOL(__unused id config) { return value; });
    for (NSString *name in names) {
        SEL sel = NSSelectorFromString(name);
        Method method = class_getInstanceMethod(cls, sel);
        const char *types = method ? method_getTypeEncoding(method) : NULL;
        if (!types || types[0] != 'B') continue;
        class_replaceMethod(cls, sel, imp, types);
    }
}

// Performance and usage measurement: scroll-tick monitors, stall detectors,
// trace spans, screen and flow logs, reliability probes. Nothing on screen.
// Watch-time and playback-auth reporting are left alone.
static void YMDisableTelemetry(void) {
    YMPinConfigFlags("YTColdConfig", @[
        @"enableMainThreadScrollTickPerformanceMonitoring",
        @"isIosScrollStrategyPerformanceMonitoringEnabled",
        @"isIoscrollStrategyPerformanceMonitoringEnabled",
        @"appPerformanceClientIosUsePrimesStallDetector",
        @"appPerformanceClientIosEnablePrimesSystemHealthCaptured",
        @"appPerformanceClientIosUseWriteStallMinidump",
        @"appPerformanceClientIosEnableEarlyStallDetection",
        @"lithiumClientEnablePrimesTraceLoggingV2",
        @"lithiumClientLogIfPrimesJankWasCaptured",
        @"enableElementsPerformanceMetric",
        @"elementsClientEnablePerformanceLoggerStartup",
        @"elementsClientIosElementsEnableRenderNextPerformanceLogger",
        @"elementsClientIosElementsBlocksShouldLogPerformanceSpans",
        @"elementsClientIosElementsQueriesBlocksShouldLogPerformanceSpans",
        @"iosPlayerClientSharedConfigIosScriptedBlocksShouldLogPerformanceSpans",
        @"datapushIosLogBlocksInitPerformanceSpans",
        @"loggingClientIosEnableScreenVisibilityLogging",
        @"loggingClientIosEnableCsiForAllBrowsePages",
        @"iosEnableFlowLogging",
        @"enableClientStreamz",
        @"loggingClientEnableIosImageLoadingLatencyLogger",
        @"loggingClientIosEnableHeartbeatReliabilityProbe",
        @"loggingClientIosEnableCrashReliabilityProbe",
        @"loggingClientIosEnableQoeStatsReliabilityProbe",
        @"loggingClientIosEnableAdsReliabilityProbe",
        @"homeClientIosEnableHomeWarmLoadLatencyLogging",
        @"iosVideoZoomEnhancedLoggingEnabled",
        @"enablePersistentEntityStoreTelemetry",
    ], NO);
    YMPinConfigFlags("YTHotConfig", @[
        @"homeClientIosLogInlinePlaybackTypeCounter",
        @"isPeriodicLoggingEnabled",
        @"iosPlayerClientSharedConfigEnableDecoderLogging",
    ], NO);
    // YouTube's own switches for running without these loggers.
    YMPinConfigFlags("YTColdConfig", @[
        @"loggingClientIosEnableCsiAblation",
        @"loggingClientIosEnableClientErrorAblation",
        @"loggingClientIosEnableFlowLoggerAblation",
    ], YES);
}

// Effects the GPU redraws while scrolling or playing.
static void YMDisableHeavyEffects(void) {
    YMPinConfigFlags("YTColdConfig", @[
        // Top bar that blurs the content scrolling under it
        @"mainAppCoreClientEnableHomeFrostedTopBar",
        @"mainAppCoreClientEnableSearchFrostedTopBar",
        @"mainAppCoreClientEnableHistoryFrostedTopBar",
        @"mainAppCoreClientEnableGlobalFrostedTopBar",
        @"mainAppCoreClientEnableSelectiveFrostedTopBar",
        @"mainAppCoreClientEnableAdaptiveFrostedTopBar",
        @"mainAppCoreClientEnableModernIaFrostedTopBar",
        @"mainAppCoreClientEnableFrostedTopBarProgressiveBlur",
        @"mainAppCoreClientEnableFrostedTopBarLinearProgressiveBlur",
        @"mainAppCoreClientEnableFrostedTopBarFeathering",
        // Frosted glass over the playing video: player buttons, miniplayer, ad buttons
        @"enableFrostedGlassForImpPlayerControls",
        @"enableFrostedGlassMiniplayerControls",
        @"enableFrostedGlassPaddleGroup",
        @"enableFrostedGlassElementNode",
        @"enableAdsSkipButtonFrostedGlass",
        @"enableMiniplayerFrostedSkipAdButton",
        // Ambient mode: blurred video frames spread behind the player and playlists
        @"enableCinematicContainer",
        @"enableCinematicContainerOnClient",
        @"enableCinematicContainerOnTablet",
        @"immersiveWatchClientGlobalConfigIosEnableAmbientBackground",
        @"mainAppCoreClientEnableClientCinematicPlaylists",
        @"mainAppCoreClientEnableClientCinematicPlaylistsPostMvp",
        @"mainAppCoreClientEnableCinematicPlaylistMatrixImage",
        @"mainAppCoreClientEnableClientCinematicTablets",
        @"iosEnableTimelyShelfAmbientMode",
        @"iosEnableFullbackgroundAmbientModeOnTablet",
        @"enableFullbackgroundAmbientModeOnTablet",
        // Glow shaders, animated loading placeholders, animated logo
        @"elementsClientIosEnableRenderNextNeonShader",
        @"mainAppCoreClientEnableGlowForTabsBrandStyle",
        @"enableGhostCardGradient",
        @"enableGhostCardGradientIos",
        @"enableGhostCardGradientCompactifyVideoMetadata",
        @"enableLottieYoodleLogo",
    ], NO);
    YMPinConfigFlags("YTColdConfig", @[
        // Same look, less work
        @"crossPlatformCoreClientGlobalConfigIosEnableNeonSkipInactiveLightLayers",
        @"elementsClientEnableFastCinematicContainerBlur",
        // No burst animation on special Shorts likes
        @"shortsConsumptionClientGlobalConfigDisableLikeAnimationOnLikeEasterEggsM2",
    ], YES);
}

// Loading videos and Shorts ahead of time.
static void YMDisablePrefetch(void) {
    YMPinConfigFlags("YTHotConfig", @[
        @"blockAllPlayerPrefetchRequests",
        @"iosPlayerClientSharedConfigDeferReelPrefetchUntilAfterPlaybackStarted",
    ], YES);
    YMPinConfigFlags("YTColdConfig", @[
        @"enableMultiVideoPrefetchForWatch",
        @"iosPlayerClientSharedConfigEnableMultiVideoPrefetchPrebuffer",
        @"sandboxClientConfigEnableIosSandboxStartupReelSequencePrefetch",
    ], NO);
}

@interface YTDirectionalLightMetalView : UIView // an MTKView
@end

// The You page's light effect, rendered with Metal. No flag gates it.
%group HeavyEffectsDirectionalLight
%hook YTDirectionalLightMetalView
- (void)didMoveToWindow {
    %orig;
    if (!self.window) return;
    self.hidden = YES;
    static SEL pausedSelector;
    if (!pausedSelector) pausedSelector = NSSelectorFromString(@"setPaused:");
    if ([self respondsToSelector:pausedSelector]) ((void (*)(id, SEL, BOOL))objc_msgSend)(self, pausedSelector, YES);
}
- (void)setHidden:(BOOL)hidden {
    %orig(YES);
}
%end
%end

%ctor {
    if (IS_ENABLED(DisableTelemetry)) YMDisableTelemetry();
    if (IS_ENABLED(DisableHeavyEffects)) {
        YMDisableHeavyEffects();
        if (objc_getClass("YTDirectionalLightMetalView")) %init(HeavyEffectsDirectionalLight);
    }
    if (IS_ENABLED(DisablePrefetch)) YMDisablePrefetch();
}
