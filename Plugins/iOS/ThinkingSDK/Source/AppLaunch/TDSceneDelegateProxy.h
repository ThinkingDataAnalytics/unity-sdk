#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 在首个窗口连接前接入宿主的 SceneDelegate，保留原有路由处理。
API_AVAILABLE(ios(13.0))
@interface TDSceneDelegateProxy : NSObject

+ (void)startWithApplication:(UIApplication *)application;
+ (void)installForDelegateClass:(nullable Class)delegateClass;
+ (void)recordConnectionOptions:(UISceneConnectionOptions *)options;

@end

NS_ASSUME_NONNULL_END
