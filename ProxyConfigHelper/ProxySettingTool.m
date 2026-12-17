//
//  ProxySettingTool.m
//  com.west2online.ClashX.ProxyConfigHelper
//
//  Created by yichengchen on 2019/8/17.
//  Copyright © 2019 west2online. All rights reserved.
//

#import "ProxySettingTool.h"
#import <SystemConfiguration/SystemConfiguration.h>
#import <AppKit/AppKit.h>

@interface ProxySettingTool()
@property (nonatomic, assign) AuthorizationRef authRef;

@end

@implementation ProxySettingTool

- (instancetype)init {
    if (self = [super init]) {
        [self localAuth];
    }
    return self;
}

// MARK: - Public

- (BOOL)enableProxyWithport:(int)port socksPort:(int)socksPort
                     pacUrl:(NSString *)pacUrl
            filterInterface:(BOOL)filterInterface
                 ignoreList:(NSArray<NSString *>*)ignoreList {

    return [self applySCNetworkSettingWithRef:^BOOL(SCPreferencesRef ref) {
        __block BOOL staged = YES;
        __block BOOL hasService = NO;
        [ProxySettingTool getDiviceListWithPrefRef:ref filterInterface:filterInterface devices:^(NSString *key, NSDictionary *dict) {
            hasService = YES;
            staged = [self enableProxySettings:ref interface:key port:port socksPort:socksPort ignoreList:ignoreList pac:pacUrl] && staged;
        }];
        return staged && hasService;
    }];
}

- (BOOL)disableProxyWithfilterInterface:(BOOL)filterInterface {
    return [self applySCNetworkSettingWithRef:^BOOL(SCPreferencesRef ref) {
        __block BOOL staged = YES;
        __block BOOL hasService = NO;
        [ProxySettingTool getDiviceListWithPrefRef:ref filterInterface:filterInterface devices:^(NSString *key, NSDictionary *dict) {
            hasService = YES;
            staged = [self disableProxySetting:ref interface:key] && staged;
        }];
        return staged && hasService;
    }];
}

- (BOOL)restoreProxySetting:(NSDictionary *)savedInfo
                currentPort:(int)port
           currentSocksPort:(int)socksPort
            filterInterface:(BOOL)filterInterface{
    return [self applySCNetworkSettingWithRef:^BOOL(SCPreferencesRef ref) {
        __block BOOL staged = YES;
        __block BOOL hasService = NO;
        [ProxySettingTool getDiviceListWithPrefRef:ref filterInterface:filterInterface devices:^(NSString *key, NSDictionary *dict) {
            hasService = YES;
            NSDictionary *proxySetting = savedInfo[key];
            if (![proxySetting isKindOfClass:[NSDictionary class]]) {
                proxySetting = nil;
            }
            
            if (!proxySetting) {
                staged = [self disableProxySetting:ref interface:key] && staged;
                return;
            }
            
            // A saved profile can legitimately enable only one proxy protocol.
            // Discard it only if it is this same ClashX configuration.
            BOOL shouldIgnoreAndReset = [self proxySetting:proxySetting hasClashProxyPorts:port socksPort:socksPort];

            if (shouldIgnoreAndReset) {
                staged = [self disableProxySetting:ref interface:key] && staged;
                return;
            }
            
            staged = [self setProxyConfig:ref interface:key proxySetting:proxySetting] && staged;
            
        }];
        return staged && hasService;
    }];
}

- (BOOL)restoreOwnedProxyOnExit:(NSDictionary *)savedInfo
                          port:(int)port
                     socksPort:(int)socksPort
               filterInterface:(BOOL)filterInterface
                    ignoreList:(NSArray<NSString *> *)ignoreList {
    if (port <= 0 && socksPort <= 0) { return NO; }

    NSDictionary *expected = [self getProxySetting:YES port:port socksPort:socksPort pac:nil ignoreList:ignoreList];
    SCPreferencesRef ref = SCPreferencesCreateWithAuthorization(nil, CFSTR("com.metacubex.ClashX.ProxyConfigHelper.config"), nil, self.authRef);
    if (!ref) { return NO; }

    // Check ownership and stage changes under the same preferences lock.
    // If the settings cannot be locked, leave the other app's proxy alone.
    if (!SCPreferencesLock(ref, false)) {
        CFRelease(ref);
        return NO;
    }

    SCPreferencesSynchronize(ref);
    __block BOOL changed = NO;
    __block BOOL staged = YES;
    [ProxySettingTool getDiviceListWithPrefRef:ref filterInterface:filterInterface devices:^(NSString *key, NSDictionary *dict) {
        NSDictionary *current = dict[(__bridge NSString *)kSCEntNetProxies];
        if (![expected isEqual:current]) { return; }

        NSDictionary *saved = savedInfo[key];
        if ([saved isKindOfClass:[NSDictionary class]] &&
            ![self proxySetting:saved hasClashProxyPorts:port socksPort:socksPort]) {
            staged = [self setProxyConfig:ref interface:key proxySetting:saved] && staged;
        } else {
            staged = [self disableProxySetting:ref interface:key] && staged;
        }
        changed = YES;
    }];

    BOOL succeeded = !changed || (staged && SCPreferencesCommitChanges(ref) && SCPreferencesApplyChanges(ref));
    SCPreferencesUnlock(ref);
    CFRelease(ref);
    return succeeded;
}

+ (NSMutableDictionary<NSString *,NSDictionary *> *)currentProxySettings {
    __block NSMutableDictionary<NSString *,NSDictionary *> *info = [NSMutableDictionary dictionary];
    SCPreferencesRef ref = SCPreferencesCreate(nil, CFSTR("ClashX"), nil);
    [ProxySettingTool getDiviceListWithPrefRef:ref filterInterface:YES devices:^(NSString *key, NSDictionary *dev) {
        NSDictionary *proxySettings = dev[(__bridge NSString *)kSCEntNetProxies];
        info[key] = [proxySettings copy];
    }];
    CFRelease(ref);
    
    return info;
}

// MARK: - Private

- (void)dealloc {
    [self freeAuth];
}


- (BOOL)proxySetting:(NSDictionary *)settings matchesPort:(int)port
           enableKey:(CFStringRef)enableKey hostKey:(CFStringRef)hostKey portKey:(CFStringRef)portKey {
    BOOL enabled = [settings[(__bridge NSString *)enableKey] boolValue];
    if (port <= 0) { return !enabled; }
    return enabled &&
           [settings[(__bridge NSString *)hostKey] isEqual:@"127.0.0.1"] &&
           [settings[(__bridge NSString *)portKey] intValue] == port;
}

- (BOOL)proxySetting:(NSDictionary *)settings hasClashProxyPorts:(int)port socksPort:(int)socksPort {
    return (port > 0 || socksPort > 0) &&
    [self proxySetting:settings matchesPort:port
        enableKey:kCFNetworkProxiesHTTPEnable
          hostKey:kCFNetworkProxiesHTTPProxy
          portKey:kCFNetworkProxiesHTTPPort] &&
    [self proxySetting:settings matchesPort:port
        enableKey:kCFNetworkProxiesHTTPSEnable
          hostKey:kCFNetworkProxiesHTTPSProxy
          portKey:kCFNetworkProxiesHTTPSPort] &&
    [self proxySetting:settings matchesPort:socksPort
        enableKey:kCFNetworkProxiesSOCKSEnable
          hostKey:kCFNetworkProxiesSOCKSProxy
          portKey:kCFNetworkProxiesSOCKSPort] &&
    ![settings[(__bridge NSString *)kCFNetworkProxiesProxyAutoConfigEnable] boolValue];
}

- (NSDictionary *)getProxySetting:(BOOL)enable port:(int) port
                        socksPort: (int)socksPort pac:(NSString *)pac
                       ignoreList:(NSArray<NSString *>*)ignoreList {
    
    NSMutableDictionary *proxySettings = [NSMutableDictionary dictionary];
    BOOL enableHTTP = enable && port > 0 && port <= 65535;
    BOOL enableSOCKS = enable && socksPort > 0 && socksPort <= 65535;
    BOOL enablePac = [pac length] > 0;
    
    proxySettings[(__bridge NSString *)kCFNetworkProxiesHTTPProxy] = enableHTTP ? @"127.0.0.1" : @"";
    proxySettings[(__bridge NSString *)kCFNetworkProxiesHTTPEnable] = @(enableHTTP);
    proxySettings[(__bridge NSString *)kCFNetworkProxiesHTTPSProxy] = enableHTTP ? @"127.0.0.1" : @"";
    proxySettings[(__bridge NSString *)kCFNetworkProxiesHTTPSEnable] = @(enableHTTP);
    proxySettings[(__bridge NSString *)kCFNetworkProxiesSOCKSProxy] = enableSOCKS ? @"127.0.0.1" : @"";
    proxySettings[(__bridge NSString *)kCFNetworkProxiesSOCKSEnable] = @(enableSOCKS);
    if (enableHTTP) {
        proxySettings[(__bridge NSString *)kCFNetworkProxiesHTTPPort] = @(port);
        proxySettings[(__bridge NSString *)kCFNetworkProxiesHTTPSPort] = @(port);
    }
    if (enableSOCKS) {
        proxySettings[(__bridge NSString *)kCFNetworkProxiesSOCKSPort] = @(socksPort);
    }
    if (enable) {
        proxySettings[(__bridge NSString *)kCFNetworkProxiesExcludeSimpleHostnames] = @(YES);
    }

    proxySettings[(__bridge NSString *)kCFNetworkProxiesProxyAutoConfigEnable] = @(enablePac);
    if (enablePac) {
        proxySettings[(__bridge NSString *)kCFNetworkProxiesProxyAutoConfigURLString] = pac;
    } else {
        proxySettings[(__bridge NSString *)kCFNetworkProxiesProxyAutoConfigURLString] = nil;
    }
    
    if (enable) {
        proxySettings[(__bridge NSString *)kCFNetworkProxiesExceptionsList] = ignoreList;
    } else {
        proxySettings[(__bridge NSString *)kCFNetworkProxiesExceptionsList] = @[];
    }
    
    return proxySettings;
}

- (NSString *)proxySettingPathWithInterface:(NSString *)interfaceKey {
    return [NSString stringWithFormat:@"/%@/%@/%@",
            (NSString *)kSCPrefNetworkServices,
            interfaceKey,
            (NSString *)kSCEntNetProxies];
}

- (BOOL)enableProxySettings:(SCPreferencesRef)prefs
                  interface:(NSString *)interfaceKey
                       port:(int) port
                  socksPort:(int) socksPort
                 ignoreList:(NSArray<NSString *>*)ignoreList
                        pac:(NSString *)pac {
    
    NSDictionary *proxySettings = [self getProxySetting:YES port:port socksPort:socksPort pac:pac ignoreList:ignoreList];
    return [self setProxyConfig:prefs interface:interfaceKey proxySetting:proxySettings];
    
}

- (BOOL)disableProxySetting:(SCPreferencesRef)prefs
                  interface:(NSString *)interfaceKey {
    NSDictionary *proxySettings = [self getProxySetting:NO port:0 socksPort:0 pac:nil ignoreList:@[]];
    return [self setProxyConfig:prefs interface:interfaceKey proxySetting:proxySettings];
}

- (BOOL)setProxyConfig:(SCPreferencesRef)prefs
             interface:(NSString *)interfaceKey
          proxySetting:(NSDictionary *)proxySettings {
    NSString *path = [self proxySettingPathWithInterface:interfaceKey];
    return SCPreferencesPathSetValue(prefs,
                              (__bridge CFStringRef)path,
                              (__bridge CFDictionaryRef)proxySettings);
}

+ (void)getDiviceListWithPrefRef:(SCPreferencesRef)ref
                 filterInterface:(BOOL)filterInterface
                         devices:(void(^)(NSString *, NSDictionary *))callback {
    NSDictionary *sets = (__bridge NSDictionary *)SCPreferencesGetValue(ref, kSCPrefNetworkServices);
    for (NSString *key in [sets allKeys]) {
        NSMutableDictionary *dict = [sets objectForKey:key];
        NSString *hardware = [dict valueForKeyPath:@"Interface.Hardware"];
        if (!filterInterface || [hardware isEqualToString:@"AirPort"]
            || [hardware isEqualToString:@"Wi-Fi"]
            || [hardware isEqualToString:@"Ethernet"]
            ) {
            callback(key,dict);
        }
    }
}

- (BOOL)applySCNetworkSettingWithRef:(BOOL(^)(SCPreferencesRef))callback {
    SCPreferencesRef ref = SCPreferencesCreateWithAuthorization(nil, CFSTR("com.metacubex.ClashX.ProxyConfigHelper.config"), nil, self.authRef);
    if (!ref) {
        return NO;
    }

    // Commit and apply otherwise acquire a blocking preferences lock implicitly.
    // A busy writer must not hold the helper's main actor or stage any changes.
    if (!SCPreferencesLock(ref, false)) {
        const int status = SCError();
        NSLog(@"Could not lock system proxy preferences (SCError %d).", status);
        CFRelease(ref);
        return NO;
    }

    SCPreferencesSynchronize(ref);
    // Never apply partially staged changes, or report a commit/apply failure as success.
    BOOL succeeded = callback(ref) && SCPreferencesCommitChanges(ref) && SCPreferencesApplyChanges(ref);
    SCPreferencesUnlock(ref);
    CFRelease(ref);
    return succeeded;
}

- (AuthorizationFlags)authFlags {
    AuthorizationFlags authFlags = kAuthorizationFlagDefaults
    | kAuthorizationFlagExtendRights
    | kAuthorizationFlagInteractionAllowed
    | kAuthorizationFlagPreAuthorize;
    return authFlags;
}

- (void)localAuth {
    OSStatus myStatus;
    AuthorizationFlags myFlags = [self authFlags];
    myStatus = AuthorizationCreate(NULL, kAuthorizationEmptyEnvironment, myFlags, &_authRef);
    
    if (myStatus != errAuthorizationSuccess)
    {
        return;
    }
    
    AuthorizationItem myItems = {kAuthorizationRightExecute, 0, NULL, 0};
    AuthorizationRights myRights = {1, &myItems};
    myStatus = AuthorizationCopyRights (self.authRef, &myRights, NULL, myFlags, NULL );
}


- (void)freeAuth {
    if (self.authRef) {
        AuthorizationFree(self.authRef, [self authFlags]);
    }
}


@end
