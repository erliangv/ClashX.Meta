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
            BOOL shouldIgnoreAndReset =
            (port > 0 || socksPort > 0) &&
            [self proxySetting:proxySetting matchesPort:port
                        enableKey:kCFNetworkProxiesHTTPEnable
                          hostKey:kCFNetworkProxiesHTTPProxy
                          portKey:kCFNetworkProxiesHTTPPort] &&
            [self proxySetting:proxySetting matchesPort:port
                        enableKey:kCFNetworkProxiesHTTPSEnable
                          hostKey:kCFNetworkProxiesHTTPSProxy
                          portKey:kCFNetworkProxiesHTTPSPort] &&
            [self proxySetting:proxySetting matchesPort:socksPort
                        enableKey:kCFNetworkProxiesSOCKSEnable
                          hostKey:kCFNetworkProxiesSOCKSProxy
                          portKey:kCFNetworkProxiesSOCKSPort] &&
            ![proxySetting[(__bridge NSString *)kCFNetworkProxiesProxyAutoConfigEnable] boolValue];

            if (shouldIgnoreAndReset) {
                staged = [self disableProxySetting:ref interface:key] && staged;
                return;
            }
            
            staged = [self setProxyConfig:ref interface:key proxySetting:proxySetting] && staged;
            
        }];
        return staged && hasService;
    }];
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

    // Never apply partially staged changes, or report a commit/apply failure as success.
    BOOL succeeded = callback(ref) && SCPreferencesCommitChanges(ref) && SCPreferencesApplyChanges(ref);
    SCPreferencesSynchronize(ref);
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
