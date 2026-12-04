// All Codes are adapt from YTLite and uYouEnhanced + Some of my research
#import "Headers.h"
#import <os/lock.h>

// (Up here: Logos declares every hook where the first %hook is.)
@class ASWebAuthenticationSession, SFSafariViewController, WKWebView, WKNavigation;

// AccessGroupID: the app's own keychain access group, asked of the keychain.
static NSString *YMQueryAccessGroup(void) {
    NSDictionary *query = [NSDictionary dictionaryWithObjectsAndKeys:
                           (__bridge NSString *)kSecClassGenericPassword, (__bridge NSString *)kSecClass,
                           @"bundleSeedID", kSecAttrAccount,
                           @"", kSecAttrService,
                           (id)kCFBooleanTrue, kSecReturnAttributes,
                           nil];
    CFTypeRef result = NULL;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
    if (status == errSecItemNotFound) {
        status = SecItemAdd((__bridge CFDictionaryRef)query, &result);
        if (status != errSecSuccess) return nil;
    }
    NSDictionary *attributes = CFBridgingRelease(result); // (it used to be kept forever)
    return [attributes isKindOfClass:NSDictionary.class] ? attributes[(__bridge NSString *)kSecAttrAccessGroup] : nil;
}

// Every keychain read and write below asks for it, and each ask is a round
// trip to the keychain: with LightHooks it's asked until it's had, then kept.
static os_unfair_lock sYMAccessGroupLock = OS_UNFAIR_LOCK_INIT;
static NSString *sYMAccessGroup;

static NSString *accessGroupID() {
    if (!YMLightHooksAtLaunch()) return YMQueryAccessGroup();
    os_unfair_lock_lock(&sYMAccessGroupLock);
    NSString *group = sYMAccessGroup;
    os_unfair_lock_unlock(&sYMAccessGroupLock);
    if (group) return group;
    group = YMQueryAccessGroup();
    if (!group) return nil;
    os_unfair_lock_lock(&sYMAccessGroupLock);
    if (!sYMAccessGroup) sYMAccessGroup = group;
    group = sYMAccessGroup;
    os_unfair_lock_unlock(&sYMAccessGroupLock);
    return group;
}

// The main bundle's info dictionary with YouTube's identity.
static NSDictionary *YMYouTubeInfo(NSDictionary *dict) {
    NSMutableDictionary *info = [dict mutableCopy];
    if (info[@"CFBundleIdentifier"]) info[@"CFBundleIdentifier"] = YT_BUNDLE_ID;
    if (info[@"CFBundleDisplayName"]) info[@"CFBundleDisplayName"] = YT_NAME;
    if (info[@"CFBundleName"]) info[@"CFBundleName"] = YT_NAME;
    if (info[@"UIDesignRequiresCompatibility"] && IS_ENABLED(LiquidGlass)) info[@"UIDesignRequiresCompatibility"] = @NO;
    return info;
}

// It's asked for all the time: with LightHooks it's made once for the
// dictionary the bundle hands out (the same one each time), not every time.
static os_unfair_lock sYMInfoLock = OS_UNFAIR_LOCK_INIT;
static NSDictionary *sYMInfoFrom, *sYMInfo;

static NSDictionary *YMKeptYouTubeInfo(NSDictionary *dict) {
    os_unfair_lock_lock(&sYMInfoLock);
    NSDictionary *made = sYMInfoFrom == dict ? sYMInfo : nil;
    os_unfair_lock_unlock(&sYMInfoLock);
    if (made) return made;
    made = [YMYouTubeInfo(dict) copy];
    os_unfair_lock_lock(&sYMInfoLock);
    sYMInfoFrom = dict;
    sYMInfo = made;
    os_unfair_lock_unlock(&sYMInfoLock);
    return made;
}

// The app group's folder (Documents/AppGroup): with LightHooks worked out
// once, and made, since nothing else makes it and what YouTube keeps there
// may expect it to be there, as the real one always is.
static NSURL *YMAppGroupFolder(void) {
    static NSURL *folder;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSURL *documents = [[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].lastObject;
        NSURL *made = [documents URLByAppendingPathComponent:@"AppGroup"];
        [[NSFileManager defaultManager] createDirectoryAtURL:made withIntermediateDirectories:YES attributes:nil error:nil];
        folder = made;
    });
    return folder;
}

// IAmYouTube (https://github.com/PoomSmart/IAmYouTube)
%hook YTVersionUtils
+ (NSString *)appName { return YT_NAME; }
+ (NSString *)appID { return YT_BUNDLE_ID; }
%end

%hook GCKBUtils
+ (NSString *)appIdentifier { return YT_BUNDLE_ID; }
%end

%hook GPCDeviceInfo
+ (NSString *)bundleId { return YT_BUNDLE_ID; }
%end

%hook OGLBundle
+ (NSString *)shortAppName { return YT_NAME; }
%end

%hook GVROverlayView
+ (NSString *)appName { return YT_NAME; }
%end

%hook APMAEU
+ (BOOL)isFAS { return YES; }
%end

%hook GULAppEnvironmentUtil
+ (BOOL)isFromAppStore { return YES; }
%end

%hook SSOClientLogin
+ (NSString *)defaultSourceString { return YT_BUNDLE_ID; }
%end

%hook SSOConfiguration
- (id)initWithClientID:(id)clientID supportedAccountServices:(id)supportedAccountServices {
    self = %orig;
    [self setValue:YT_NAME forKey:@"_shortAppName"];
    [self setValue:YT_BUNDLE_ID forKey:@"_applicationIdentifier"];
    return self;
}
%end

%hook YTHotConfig
- (BOOL)clientInfraClientConfigIosEnableFillingEncodedHacksInnertubeContext { return NO; }
%end

// The app passes for YouTube to everyone, iOS included: adding a Google
// account was refused while only the app's own code was told the fake ID.
// (That was tried for the share sheet's dead buttons; their cause turned out
// to be another tweak's overlay, see CoveringOverlays.x.)
%hook NSBundle
+ (NSBundle *)bundleWithIdentifier:(NSString *)identifier {
    if ([identifier isEqualToString:YT_BUNDLE_ID]) return NSBundle.mainBundle;
    return %orig;
}
- (NSString *)bundleIdentifier { return [self isEqual:NSBundle.mainBundle] ? YT_BUNDLE_ID : %orig; }
- (NSDictionary *)infoDictionary {
    NSDictionary *dict = %orig;
    if (![self isEqual:NSBundle.mainBundle]) return dict;
    return YMLightHooksAtLaunch() ? YMKeptYouTubeInfo(dict) : YMYouTubeInfo(dict);
}
- (id)objectForInfoDictionaryKey:(NSString *)key {
    if (![self isEqual:NSBundle.mainBundle]) return %orig;
    if ([key isEqualToString:@"CFBundleIdentifier"]) return YT_BUNDLE_ID;
    if ([key isEqualToString:@"CFBundleDisplayName"] || [key isEqualToString:@"CFBundleName"]) return YT_NAME;
    if ([key isEqualToString:@"UIDesignRequiresCompatibility"] && IS_ENABLED(LiquidGlass)) return @NO;
    return %orig;
}
%end

// Diagnostics for sign-in: the errors Google's sign-in code makes and the
// pages it opens (host and path only).

static BOOL YMIsSignInErrorDomain(NSString *domain) {
    for (NSString *word in @[@"SSO", @"Sso", @"Auth", @"auth", @"GTM", @"HTTPStatus", @"Gaia", @"Folsom", @"SignIn"]) {
        if ([domain rangeOfString:word].location != NSNotFound) return YES;
    }
    return NO;
}

static NSString *YMSignInPage(NSURL *url) {
    return url ? [NSString stringWithFormat:@"%@%@", url.host ?: url.scheme, url.path] : @"nil";
}

%hook NSError
- (instancetype)initWithDomain:(NSErrorDomain)domain code:(NSInteger)code userInfo:(NSDictionary<NSErrorUserInfoKey, id> *)userInfo {
    self = %orig;
    if (YMDiagIsArmed() && [domain isKindOfClass:NSString.class] && YMIsSignInErrorDomain(domain)) {
        NSString *info = userInfo.count ? userInfo.description : @"";
        if (info.length > 400) info = [info substringToIndex:400];
        YMDiagLog(@"sign-in error %@ %ld %@", domain, (long)code, [info stringByReplacingOccurrencesOfString:@"\n" withString:@" "]);
    }
    return self;
}
%end

%hook ASWebAuthenticationSession
- (instancetype)initWithURL:(NSURL *)URL callbackURLScheme:(NSString *)callbackURLScheme completionHandler:(id)completionHandler {
    YMDiagLog(@"sign-in web session %@ callback=%@", YMSignInPage(URL), callbackURLScheme);
    return %orig;
}
%end

%hook SFSafariViewController
- (instancetype)initWithURL:(NSURL *)URL configuration:(id)configuration {
    YMDiagLog(@"sign-in Safari view %@", YMSignInPage(URL));
    return %orig;
}
%end

%hook WKWebView
- (WKNavigation *)loadRequest:(NSURLRequest *)request {
    NSString *host = request.URL.host;
    if ([host hasSuffix:@"google.com"] || [host hasSuffix:@"youtube.com"]) YMDiagLog(@"web view loads %@", YMSignInPage(request.URL));
    return %orig;
}
%end

// AccessGroupID
%hook SSOKeychainHelper
+ (id)accessGroup { return accessGroupID(); }
+ (id)sharedAccessGroup { return accessGroupID(); }
%end

%hook SSOFolsomKeychainUtils
- (id)sharedAccessGroup { return accessGroupID(); }
%end

%hook GULKeychainStorage
- (void)getObjectForKey:(id)key objectClass:(Class)objectClass accessGroup:(id)accessGroup completionHandler:(id)handler { %orig(key, objectClass, accessGroupID(), handler); }
- (void)setObject:(id)object forKey:(id)key accessGroup:(id)accessGroup completionHandler:(id)handler { %orig(object, key, accessGroupID(), handler); }
- (void)removeObjectForKey:(id)key accessGroup:(id)accessGroup completionHandler:(id)handler { %orig(key, accessGroupID(), handler); }
- (void)getObjectFromKeychainForKey:(id)key objectClass:(Class)objectClass accessGroup:(id)accessGroup completionHandler:(id)handler { %orig(key, objectClass, accessGroupID(), handler); }
- (id)keychainQueryWithKey:(id)key accessGroup:(id)accessGroup { return %orig(key, accessGroupID()); }
%end

%hook GNPEncryptionConfiguration
- (id)initWithKeychainAccessGroup:(id)arg { return %orig(accessGroupID()); }
- (id)keychainAccessGroup { return accessGroupID(); }
%end

%hook FIRInstallationsStore
- (id)initWithSecureStorage:(id)arg1 accessGroup:(id)arg2 { return %orig(arg1, accessGroupID()); }
- (id)accessGroup { return accessGroupID(); }
%end

%hook CHMConfiguration
- (void)setKeychainAccessGroup:(id)arg { %orig(accessGroupID()); }
- (id)keychainAccessGroup { return accessGroupID(); }
%end

// Fixes crash/data saving
%hook NSFileManager
- (NSURL *)containerURLForSecurityApplicationGroupIdentifier:(NSString *)groupIdentifier {
    if (groupIdentifier != nil) {
        if (YMLightHooksAtLaunch()) return YMAppGroupFolder();
        NSArray *paths = [[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask];
        NSURL *documentsURL = [paths lastObject];
        return [documentsURL URLByAppendingPathComponent:@"AppGroup"];
    }
    return %orig;
}
%end
