
#import "TDApplicationDelegateProxy.h"
#import "NSObject+TDDelegateProxy.h"
#import "UIApplication+TDPushClick.h"
#import <objc/message.h>
#import <objc/runtime.h>
#import "TDAppLaunchReason.h"
#import "TDSceneDelegateProxy.h"
#import "TDCommonUtil.h"
#import "TDLogging.h"

#if __has_include(<ThinkingDataCore/TDClassHelper.h>)
#import <ThinkingDataCore/TDClassHelper.h>
#else
#import "TDClassHelper.h"
#endif

#if __has_include(<ThinkingDataCore/TDCorePresetDisableConfig.h>)
#import <ThinkingDataCore/TDCorePresetDisableConfig.h>
#else
#import "TDCorePresetDisableConfig.h"
#endif


// 每个 AppDelegate 独立保存安装前的实现。UIKit 在主线程同步请求窗口配置。
API_AVAILABLE(ios(13.0))
@interface TDSceneConfigurationForwarding : NSObject
@property (nonatomic, assign) IMP original;
@property (nonatomic, strong, nullable) UISceneSession *activeSession;
@end

@implementation TDSceneConfigurationForwarding
@end

static char kTDSceneConfigurationForwardingKey;

@implementation TDApplicationDelegateProxy

// 只在首次安装动态 Scene 配置代理前保存，重复注册时不能把代理自身当作原实现。
+ (void)proxyDelegate:(id)delegate selectors:(NSSet<NSString *> *)selectors {
    if (@available(iOS 13.0, *)) {
        SEL selector = @selector(application:configurationForConnectingSceneSession:options:);
        if ([selectors containsObject:NSStringFromSelector(selector)] &&
            !objc_getAssociatedObject(delegate, &kTDSceneConfigurationForwardingKey)) {
            Method method = class_getInstanceMethod(object_getClass(delegate), selector);
            if (method) {
                TDSceneConfigurationForwarding *state = [TDSceneConfigurationForwarding new];
                state.original = method_getImplementation(method);
                objc_setAssociatedObject(delegate, &kTDSceneConfigurationForwardingKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
        }
    }
    [super proxyDelegate:delegate selectors:selectors];
}

// 配置由宿主决定。在 UIKit 创建窗口前接入实际的委托类，并原样返回配置。
- (UISceneConfiguration *)application:(UIApplication *)application
    configurationForConnectingSceneSession:(UISceneSession *)session
    options:(UISceneConnectionOptions *)options API_AVAILABLE(ios(13.0)) {
    // 第三方在代理类上交换方法后，_cmd 可能是仅代理类持有的别名。
    SEL selector = @selector(application:configurationForConnectingSceneSession:options:);
    TDSceneConfigurationForwarding *state = objc_getAssociatedObject(self, &kTDSceneConfigurationForwardingKey);
    UISceneSession *previous = state.activeSession;
    if (previous && previous == session && state.original) {
        // 第三方可能缓存代理 IMP 后替换宿主类的方法。重入时再查父类会回到该第三方。
        UISceneConfiguration *(*original)(id, SEL, UIApplication *, UISceneSession *, UISceneConnectionOptions *) = (void *)state.original;
        return original(self, selector, application, session, options);
    }

    state.activeSession = session;
    @try {
        // 宿主可能在配置窗口时初始化 SDK，先读取 UIKit 已经交付的连接参数。
        BOOL isApplicationWindow = [session.role isEqualToString:UIWindowSceneSessionRoleApplication];
        if (isApplicationWindow) {
            [TDSceneDelegateProxy recordConnectionOptions:options];
        }
        struct objc_super target = { self, self.thinkingdata_delegateObject.delegateISA };
        UISceneConfiguration *(*invoke)(struct objc_super *, SEL, UIApplication *, UISceneSession *, UISceneConnectionOptions *) = (void *)objc_msgSendSuper;
        UISceneConfiguration *configuration = invoke(&target, selector, application, session, options);
        if (isApplicationWindow) {
            [TDSceneDelegateProxy installForDelegateClass:configuration.delegateClass];
        }
        return configuration;
    } @finally {
        // 嵌套配置其他窗口或宿主抛出异常时，也要恢复外层调用的状态。
        state.activeSession = previous;
    }
}

- (void)application:(UIApplication *)application didReceiveRemoteNotification:(NSDictionary *)userInfo fetchCompletionHandler:(void (^)(UIBackgroundFetchResult))completionHandler {
    SEL selector = @selector(application:didReceiveRemoteNotification:fetchCompletionHandler:);
    [TDApplicationDelegateProxy invokeWithTarget:self selector:selector, application, userInfo, completionHandler];
    [TDApplicationDelegateProxy trackEventWithTarget:self application:application remoteNotification:userInfo];
}

- (void)application:(UIApplication *)application didReceiveLocalNotification:(UILocalNotification *)notification API_DEPRECATED("Use UserNotifications Framework's -[UNUserNotificationCenterDelegate willPresentNotification:withCompletionHandler:] or -[UNUserNotificationCenterDelegate didReceiveNotificationResponse:withCompletionHandler:]", ios(4.0, 10.0)) {
    SEL selector = @selector(application:didReceiveLocalNotification:);
    [TDApplicationDelegateProxy invokeWithTarget:self selector:selector, application, notification];
    [TDApplicationDelegateProxy trackEventWithTarget:self application:application localNotification:notification];
}

- (BOOL)application:(UIApplication *)application continueUserActivity:(NSUserActivity *)userActivity restorationHandler:(void (^)(NSArray<id<UIUserActivityRestoring>> * _Nullable))restorationHandler {
    SEL selector = @selector(application:continueUserActivity:restorationHandler:);
    if (![TDCorePresetDisableConfig disableStartReason])  {
        [[TDAppLaunchReason sharedInstance] clearAppLaunchParams];
        [TDAppLaunchReason sharedInstance].appLaunchParams = @{@"url": [TDCommonUtil string: userActivity.webpageURL.absoluteString],@"data":@{}};
    }
    return [TDApplicationDelegateProxy invokeReturnBOOLWithTarget:self selector:selector arg1:application arg2:userActivity arg3:restorationHandler];
}

- (BOOL)application:(UIApplication *)app openURL:(NSURL *)url options:(NSDictionary<UIApplicationOpenURLOptionsKey,id> *)options {
    SEL selector = @selector(application:openURL:options:);
    if (![TDCorePresetDisableConfig disableStartReason])  {
        [[TDAppLaunchReason sharedInstance] clearAppLaunchParams];
        [TDAppLaunchReason sharedInstance].appLaunchParams = @{@"url": [TDCommonUtil string:url.absoluteString],@"data":@{}};
    }
    return [TDApplicationDelegateProxy invokeReturnBOOLWithTarget:self selector:selector arg1:app arg2:url arg3:options];
}

- (BOOL)application:(UIApplication *)application handleOpenURL:(NSURL *)url {
    SEL selector = @selector(application:handleOpenURL:);
    if (![TDCorePresetDisableConfig disableStartReason])  {
        [[TDAppLaunchReason sharedInstance] clearAppLaunchParams];
        [TDAppLaunchReason sharedInstance].appLaunchParams = @{@"url": [TDCommonUtil string:url.absoluteString], @"data":@{}};
    }
    return [TDApplicationDelegateProxy invokeReturnBOOLWithTarget:self selector:selector arg1:application arg2:url];
}

- (void)application:(UIApplication *)application performActionForShortcutItem:(UIApplicationShortcutItem *)shortcutItem completionHandler:(void (^)(BOOL))completionHandler API_AVAILABLE(ios(9.0)){
    SEL selector = @selector(application:performActionForShortcutItem:completionHandler:);
    [TDApplicationDelegateProxy invokeWithTarget:self selector:selector, application, shortcutItem, completionHandler];
    if (![TDCorePresetDisableConfig disableStartReason])  {
        [[TDAppLaunchReason sharedInstance] clearAppLaunchParams];
        [TDAppLaunchReason sharedInstance].appLaunchParams = @{@"url": @"",@"data": [TDCommonUtil dictionary:shortcutItem.userInfo]};
    }
}


+ (void)trackEventWithTarget:(NSObject *)target application:(UIApplication *)application remoteNotification:(NSDictionary *)userInfo {
    
    if (target != application.delegate) {
        return;
    }

    if ([[UIDevice currentDevice].systemVersion floatValue] >= 10.0) {
        TDLogInfo(@"iOS version >= 10.0, callback for %@ was ignored.", @"application:didReceiveRemoteNotification:fetchCompletionHandler:");
        return;
    }
    
    if (application.applicationState != UIApplicationStateInactive) {
        return;
    }
    
    if (![TDCorePresetDisableConfig disableStartReason])  {
        [[TDAppLaunchReason sharedInstance] clearAppLaunchParams];
        [TDAppLaunchReason sharedInstance].appLaunchParams = @{@"url": @"", @"data": [TDCommonUtil dictionary:userInfo]};
    }

}

+ (void)trackEventWithTarget:(NSObject *)target application:(UIApplication *)application localNotification:(UILocalNotification *)notification API_DEPRECATED("Use UserNotifications Framework's -[UNUserNotificationCenterDelegate willPresentNotification:withCompletionHandler:] or -[UNUserNotificationCenterDelegate didReceiveNotificationResponse:withCompletionHandler:]", ios(4.0, 10.0)){

    if (target != application.delegate) {
        return;
    }

    BOOL isValidPushClick = NO;
    if (application.applicationState == UIApplicationStateInactive) {
        isValidPushClick = YES;
    }
    
    if (!isValidPushClick) {
        return;
    }
    
    if (![TDCorePresetDisableConfig disableStartReason]) {
        NSMutableDictionary *properties = [[NSMutableDictionary alloc] init];
        properties[@"alertBody"] = notification.alertBody;
        if (@available(iOS 8.2, *)) {
            properties[@"alertTitle"] = notification.alertTitle;
        }
        [[TDAppLaunchReason sharedInstance] clearAppLaunchParams];
        [TDAppLaunchReason sharedInstance].appLaunchParams = @{@"url": @"", @"data": [TDCommonUtil dictionary:properties]};
    }
}

+ (NSSet<NSString *> *)optionalSelectors {
    return [NSSet setWithArray:@[@"application:didReceiveLocalNotification:",
                                  @"application:didReceiveRemoteNotification:fetchCompletionHandler:",
                                  @"application:handleOpenURL:",
                                  @"application:openURL:options:",
                                  @"application:continueUserActivity:restorationHandler:",
                                  @"application:performActionForShortcutItem:completionHandler:"]];
}

@end
