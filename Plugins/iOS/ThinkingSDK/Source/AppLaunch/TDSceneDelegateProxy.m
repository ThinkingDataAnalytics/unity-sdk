#import "TDSceneDelegateProxy.h"
#import "TDAppLaunchReason.h"
#import <objc/runtime.h>

#if __has_include(<ThinkingDataCore/TDCorePresetDisableConfig.h>)
#import <ThinkingDataCore/TDCorePresetDisableConfig.h>
#else
#import "TDCorePresetDisableConfig.h"
#endif

@implementation TDSceneDelegateProxy

+ (void)startWithApplication:(UIApplication *)application {
    if ([TDCorePresetDisableConfig disableStartReason]) {
        return;
    }
    // 连接通知没有 connectionOptions。静态配置须在 willConnect 之前安装，
    // 动态配置则在 AppDelegate 返回 UISceneConfiguration 时安装。
    NSDictionary *manifest = [NSBundle.mainBundle objectForInfoDictionaryKey:@"UIApplicationSceneManifest"];
    NSDictionary *roles = [manifest isKindOfClass:NSDictionary.class] ? manifest[@"UISceneConfigurations"] : nil;
    NSArray *configurations = [roles isKindOfClass:NSDictionary.class] ? roles[UIWindowSceneSessionRoleApplication] : nil;
    if ([configurations isKindOfClass:NSArray.class]) {
        for (NSDictionary *configuration in configurations) {
            NSString *name = [configuration isKindOfClass:NSDictionary.class] ? configuration[@"UISceneDelegateClassName"] : nil;
            if ([name isKindOfClass:NSString.class] && name.length) {
                [self installForDelegateClass:NSClassFromString(name)];
            }
        }
    }
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        [center addObserver:self selector:@selector(sceneConnected:) name:UISceneWillConnectNotification object:nil];
    });
    // 补充处理已恢复的窗口及延迟加载 SDK 的宿主。
    for (UIScene *scene in application.connectedScenes) {
        [self installForScene:scene];
    }
}

+ (void)sceneConnected:(NSNotification *)notification {
    [self installForScene:notification.object];
}

+ (void)installForScene:(UIScene *)scene {
    if ([scene isKindOfClass:UIWindowScene.class] && [scene.session.role isEqualToString:UIWindowSceneSessionRoleApplication]) {
        [self installForDelegateClass:[scene.delegate class]];
    }
}

// 仅包装宿主已有实现，保留可选方法的响应能力和自定义消息转发路径。
+ (void)installForDelegateClass:(Class)cls {
    if (!cls || cls == NSObject.class || ![cls isSubclassOfClass:NSObject.class] || [TDCorePresetDisableConfig disableStartReason]) {
        return;
    }
    NSString *bundleID = [NSBundle bundleForClass:cls].bundleIdentifier;
    if ([bundleID hasPrefix:@"com.apple."]) {
        return;
    }

    SEL connect = @selector(scene:willConnectToSession:options:);
    SEL activity = @selector(scene:continueUserActivity:);
    SEL selectors[] = {connect, activity, @selector(scene:openURLContexts:)};
    Class superclass = class_getSuperclass(cls);
    // 在 UIKit 主线程按类、方法去重，允许后续连接时补装新出现的实现。
    static char installedKeys[sizeof(selectors) / sizeof(SEL)];
    for (NSUInteger i = 0; i < sizeof(selectors) / sizeof(SEL); i++) {
        SEL selector = selectors[i];
        Method method = class_getInstanceMethod(cls, selector);
        if (!method || objc_getAssociatedObject(cls, &installedKeys[i])) {
            continue;
        }
        const char *types = method_getTypeEncoding(method);
        IMP original = method_getImplementation(method);
        if (!types || !original) {
            continue;
        }
        // 子类只继承该方法时，转发要跟随父类后续的 Hook。子类自有实现仍调用保存的 IMP。
        BOOL inherited = method == class_getInstanceMethod(superclass, selector);
        IMP replacement;
        if (selector == connect) {
            replacement = imp_implementationWithBlock(^(id target, UIScene *scene, UISceneSession *session, UISceneConnectionOptions *options) {
                if ([session.role isEqualToString:UIWindowSceneSessionRoleApplication]) {
                    [self recordConnectionOptions:options];
                }
                IMP forward = inherited ? class_getMethodImplementation(superclass, connect) : original;
                ((void (*)(id, SEL, UIScene *, UISceneSession *, UISceneConnectionOptions *))forward)(target, connect, scene, session, options);
            });
        } else {
            replacement = imp_implementationWithBlock(^(id target, UIScene *scene, id value) {
                if ([scene.session.role isEqualToString:UIWindowSceneSessionRoleApplication]) {
                    if (selector == activity && value) {
                        [self recordActivities:[NSSet setWithObject:value] contexts:nil];
                    } else if (selector != activity) {
                        [self recordActivities:nil contexts:value];
                    }
                }
                IMP forward = inherited ? class_getMethodImplementation(superclass, selector) : original;
                ((void (*)(id, SEL, UIScene *, id))forward)(target, selector, scene, value);
            });
        }
        class_replaceMethod(cls, selector, replacement, types);
        objc_setAssociatedObject(cls, &installedKeys[i], @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

+ (void)recordConnectionOptions:(UISceneConnectionOptions *)options {
    [self recordActivities:options.userActivities contexts:options.URLContexts];
}

// 同一次连接优先使用 Universal Link，忽略 Handoff、文件打开和空集合，避免覆盖推送来源。
+ (void)recordActivities:(NSSet<NSUserActivity *> *)activities contexts:(NSSet<UIOpenURLContext *> *)contexts {
    if ([TDCorePresetDisableConfig disableStartReason]) {
        return;
    }
    for (NSUserActivity *activity in activities) {
        if ([activity.activityType isEqualToString:NSUserActivityTypeBrowsingWeb] && activity.webpageURL.absoluteString.length) {
            [[TDAppLaunchReason sharedInstance] recordSceneURL:activity.webpageURL];
            return;
        }
    }
    for (UIOpenURLContext *context in contexts) {
        if (context.URL.scheme.length && !context.URL.isFileURL) {
            [[TDAppLaunchReason sharedInstance] recordSceneURL:context.URL];
            return;
        }
    }
}

@end
