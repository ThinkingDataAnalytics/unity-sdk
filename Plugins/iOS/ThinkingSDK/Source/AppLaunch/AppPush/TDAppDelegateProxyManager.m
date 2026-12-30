
#import "TDAppDelegateProxyManager.h"
#import "TDApplicationDelegateProxy.h"
#import "NSObject+TDDelegateProxy.h"
#import "UIApplication+TDPushClick.h"
#import "TDLogging.h"
#import <objc/runtime.h>

#if __has_include(<ThinkingDataCore/TDCorePresetDisableConfig.h>)
#import <ThinkingDataCore/TDCorePresetDisableConfig.h>
#else
#import "TDCorePresetDisableConfig.h"
#endif

#if __has_include(<ThinkingDataCore/TDMethodHelper.h>)
#import <ThinkingDataCore/TDMethodHelper.h>
#else
#import "TDMethodHelper.h"
#endif

#if __has_include(<ThinkingDataCore/TDNewSwizzle.h>)
#import <ThinkingDataCore/TDNewSwizzle.h>
#else
#import "TDNewSwizzle.h"
#endif

#if __IPHONE_OS_VERSION_MAX_ALLOWED >= __IPHONE_10_0
#import "TDUNUserNotificationCenterDelegateProxy.h"
#endif

@implementation TDAppDelegateProxyManager

+ (instancetype)defaultManager {
    static dispatch_once_t onceToken;
    static TDAppDelegateProxyManager *manager = nil;
    dispatch_once(&onceToken, ^{
        manager = [[TDAppDelegateProxyManager alloc] init];
    });
    return manager;
}

// 原有 AppDelegate 回调始终注册，动态 Scene 配置仅在可安全转发时接入。
- (void)proxyApplicationDelegate:(id)delegate {
    [TDApplicationDelegateProxy resolveOptionalSelectorsForDelegate:delegate];
    NSMutableSet *selectors = [[TDApplicationDelegateProxy optionalSelectors] mutableCopy];
    if (@available(iOS 13.0, *)) {
        SEL configuration = @selector(application:configurationForConnectingSceneSession:options:);
        Class delegateClass = object_getClass(delegate);
        // KVO 代理会向父类转发，可能跳过动态类上的第三方实现。此时只跳过 Scene 配置方法。
        if (delegateClass && ![TDCorePresetDisableConfig disableStartReason] &&
            ![TDDelegateProxyObject isKVOClass:delegateClass] && ![delegate thinkingdata_delegateObject].kvoClass &&
            class_getInstanceMethod(delegateClass, configuration)) {
            [selectors addObject:NSStringFromSelector(configuration)];
        }
    }
    [TDApplicationDelegateProxy proxyDelegate:delegate selectors:selectors];
}

- (void)proxyNotifications NS_EXTENSION_UNAVAILABLE_IOS(""){

    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        [TDMethodHelper swizzleRespondsToSelector];
        
        [self proxyApplicationDelegate:UIApplication.sharedApplication.delegate];
        if (@available(iOS 10.0, *)) {
            if ([UNUserNotificationCenter currentNotificationCenter].delegate) {
                [TDUNUserNotificationCenterDelegateProxy resolveOptionalSelectorsForDelegate:[UNUserNotificationCenter currentNotificationCenter].delegate];
                [TDUNUserNotificationCenterDelegateProxy proxyDelegate:[UNUserNotificationCenter currentNotificationCenter].delegate selectors:[NSSet setWithArray:@[@"userNotificationCenter:didReceiveNotificationResponse:withCompletionHandler:",@"userNotificationCenter:willPresentNotification:withCompletionHandler:"]]];
            }
            NSError *error = NULL;
            [UNUserNotificationCenter td_new_swizzleMethod:@selector(setDelegate:) withMethod:@selector(thinkingdata_setDelegate:) error:&error];
            if (error) {
                TDLogInfo(@"proxy notification delegate error: %@", error);
            }
        }
    });
}

@end
