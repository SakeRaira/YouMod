// All Codes are adapt from YTLite and uYouEnhanced + Some of my research
#import "Headers.h"

// (Up here: Logos declares every hook where the first %hook is.)
@class ASWebAuthenticationSession, SFSafariViewController, WKWebView, WKNavigation;

// AccessGroupID
static NSString *accessGroupID() {
    NSDictionary *query = [NSDictionary dictionaryWithObjectsAndKeys:
                           (__bridge NSString *)kSecClassGenericPassword, (__bridge NSString *)kSecClass,
                           @"bundleSeedID", kSecAttrAccount,
                           @"", kSecAttrService,
                           (id)kCFBooleanTrue, kSecReturnAttributes,
                           nil];
    CFDictionaryRef result = nil;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, (CFTypeRef *)&result);
    if (status == errSecItemNotFound) {
        status = SecItemAdd((__bridge CFDictionaryRef)query, (CFTypeRef *)&result);
        if (status != errSecSuccess) return nil;
    }
    NSString *accessGroup = [(__bridge NSDictionary *)result objectForKey:(__bridge NSString *)kSecAttrAccessGroup];
    return accessGroup;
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
    NSMutableDictionary *info = [dict mutableCopy];
    if (info[@"CFBundleIdentifier"]) info[@"CFBundleIdentifier"] = YT_BUNDLE_ID;
    if (info[@"CFBundleDisplayName"]) info[@"CFBundleDisplayName"] = YT_NAME;
    if (info[@"CFBundleName"]) info[@"CFBundleName"] = YT_NAME;
    if (info[@"UIDesignRequiresCompatibility"] && IS_ENABLED(LiquidGlass)) info[@"UIDesignRequiresCompatibility"] = @NO;
    return info;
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
        NSArray *paths = [[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask];
        NSURL *documentsURL = [paths lastObject];
        return [documentsURL URLByAppendingPathComponent:@"AppGroup"];
    }
    return %orig;
}
%end
