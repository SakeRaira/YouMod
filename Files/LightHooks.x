#import "Headers.h"
#import <os/lock.h>

// LightHooks: lighter versions of the work YouMod does whatever its settings
// say. It's decided at launch (on unless turned off), so turning it off and
// restarting brings the old behavior back exactly. With it on:
//  - settings are read from memory instead of from NSUserDefaults on every
//    call, and read again once they change (here);
//  - the keychain access group, the main bundle's info dictionary and the app
//    group folder are worked out once, and the folder is made (Sideloading.x);
//  - the device idiom and writing direction hooks are installed only when
//    their settings are on at launch (Others.x);
//  - the Shorts filter looks at a view only when one of its settings could
//    act on it (Shorts.x).

static volatile int sYMLightState; // 0 not read yet, 1 being read, 2 off, 3 on

BOOL YMLightHooksAtLaunch(void) {
    int state = sYMLightState;
    if (state >= 2) return state == 3;
    if (state == 1) return NO; // asked again while it's being read
    sYMLightState = 1;
    id value = [[NSUserDefaults standardUserDefaults] objectForKey:LightHooks];
    BOOL on = [value respondsToSelector:@selector(boolValue)] ? [value boolValue] : YES;
    sYMLightState = on ? 3 : 2;
    return on;
}

#pragma mark - Settings from memory

static os_unfair_lock sYMSettingsLock = OS_UNFAIR_LOCK_INIT;
static NSMutableDictionary<NSString *, id> *sYMSettings; // key -> value (NSNull: not set)

static id YMCachedSetting(NSString *key) {
    os_unfair_lock_lock(&sYMSettingsLock);
    id value = sYMSettings[key];
    os_unfair_lock_unlock(&sYMSettingsLock);
    if (value) return value;
    value = [[NSUserDefaults standardUserDefaults] objectForKey:key] ?: NSNull.null;
    os_unfair_lock_lock(&sYMSettingsLock);
    if (!sYMSettings) sYMSettings = [NSMutableDictionary dictionary];
    sYMSettings[key] = value;
    os_unfair_lock_unlock(&sYMSettingsLock);
    return value;
}

// One setting read again next time, or (nil) all of them.
static void YMForgetSetting(NSString *key) {
    os_unfair_lock_lock(&sYMSettingsLock);
    if (key) [sYMSettings removeObjectForKey:key];
    else [sYMSettings removeAllObjects];
    os_unfair_lock_unlock(&sYMSettingsLock);
}

BOOL YMSettingBool(NSString *key) {
    if (!key) return NO;
    if (!YMLightHooksAtLaunch()) return [[NSUserDefaults standardUserDefaults] boolForKey:key];
    id value = YMCachedSetting(key);
    return [value respondsToSelector:@selector(boolValue)] && [value boolValue];
}

NSInteger YMSettingInteger(NSString *key) {
    if (!key) return 0;
    if (!YMLightHooksAtLaunch()) return [[NSUserDefaults standardUserDefaults] integerForKey:key];
    id value = YMCachedSetting(key);
    return [value respondsToSelector:@selector(integerValue)] ? [value integerValue] : 0;
}

// What's written is read again right after (the typed setters, setBool: and
// the like, go through setObject:forKey:). Anything else that changes the
// defaults (another process, a whole domain) is told by the notification.
%group LightHooksDefaults
%hook NSUserDefaults
- (void)setObject:(id)value forKey:(NSString *)key {
    %orig;
    if ([key isKindOfClass:NSString.class]) YMForgetSetting(key);
}
- (void)removeObjectForKey:(NSString *)key {
    %orig;
    if ([key isKindOfClass:NSString.class]) YMForgetSetting(key);
}
- (void)registerDefaults:(NSDictionary<NSString *, id> *)registrationDictionary {
    %orig;
    YMForgetSetting(nil);
}
%end
%end

%ctor {
    if (!YMLightHooksAtLaunch()) return;
    %init(LightHooksDefaults);
    [[NSNotificationCenter defaultCenter] addObserverForName:NSUserDefaultsDidChangeNotification object:nil queue:nil usingBlock:^(__unused NSNotification *note) {
        YMForgetSetting(nil);
    }];
    // Read again whatever was read before these were in place.
    YMForgetSetting(nil);
}
