// All Codes are adapt from YTLite and uYouEnhanced + Some of my research
#import "Headers.h"
#import <dlfcn.h>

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

// Whether the code at `address` is the app's own (YouTube, the frameworks it
// ships with, YouMod) rather than iOS's.
static BOOL YMIsAppCode(const void *address) {
    static char *appDirectory;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // "<container>/YouTube.app/", found inside image paths whether or not
        // they start with /private.
        NSArray<NSString *> *components = NSBundle.mainBundle.bundlePath.pathComponents;
        if (components.count < 2) return;
        NSString *tail = [NSString stringWithFormat:@"/%@/%@/", components[components.count - 2], components.lastObject];
        appDirectory = strdup(tail.fileSystemRepresentation);
    });
    Dl_info info;
    if (!appDirectory || !address || !dladdr(address, &info) || !info.dli_fname) return NO;
    return strstr(info.dli_fname, appDirectory) != NULL;
}

// The app passes for YouTube (sign-in checks the bundle ID) only to its own
// code. iOS gets the real ID: the share sheet and the document picker run in
// other processes, which take touches only from the app they really belong
// to, so with the fake ID none of their buttons worked.
%hook NSBundle
+ (NSBundle *)bundleWithIdentifier:(NSString *)identifier {
    if ([identifier isEqualToString:YT_BUNDLE_ID]) return NSBundle.mainBundle;
    return %orig;
}
- (NSString *)bundleIdentifier {
    if ([self isEqual:NSBundle.mainBundle] && YMIsAppCode(__builtin_return_address(0))) return YT_BUNDLE_ID;
    return %orig;
}
- (NSDictionary *)infoDictionary {
    NSDictionary *dict = %orig;
    if (![self isEqual:NSBundle.mainBundle]) return dict;
    BOOL fromApp = YMIsAppCode(__builtin_return_address(0));
    BOOL design = dict[@"UIDesignRequiresCompatibility"] && IS_ENABLED(LiquidGlass);
    if (!fromApp && !design) return dict;
    NSMutableDictionary *info = [dict mutableCopy];
    if (fromApp) {
        if (info[@"CFBundleIdentifier"]) info[@"CFBundleIdentifier"] = YT_BUNDLE_ID;
        if (info[@"CFBundleDisplayName"]) info[@"CFBundleDisplayName"] = YT_NAME;
        if (info[@"CFBundleName"]) info[@"CFBundleName"] = YT_NAME;
    }
    if (design) info[@"UIDesignRequiresCompatibility"] = @NO;
    return info;
}
- (id)objectForInfoDictionaryKey:(NSString *)key {
    if (![self isEqual:NSBundle.mainBundle]) return %orig;
    if ([key isEqualToString:@"UIDesignRequiresCompatibility"] && IS_ENABLED(LiquidGlass)) return @NO;
    if (!YMIsAppCode(__builtin_return_address(0))) return %orig;
    if ([key isEqualToString:@"CFBundleIdentifier"]) return YT_BUNDLE_ID;
    if ([key isEqualToString:@"CFBundleDisplayName"] || [key isEqualToString:@"CFBundleName"]) return YT_NAME;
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
