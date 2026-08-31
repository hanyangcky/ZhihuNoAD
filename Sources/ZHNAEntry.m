//
//  ZHNAEntry.m
//  插件入口
//

#import "ZHNACommon.h"
#import "ZHNAConfig.h"
#import "ZHNAObserver.h"
#import "ZHNASettingsPanel.h"

/// 只在知乎里生效。哪怕被误注入到别的 App，也什么都不做。
static BOOL ZHNAShouldActivate(void) {
    if (getenv("ZHNA_FORCE") != NULL) return YES;

    NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
    if (bundleID.length == 0) return NO;

    NSString *lower = bundleID.lowercaseString;
    if ([lower hasPrefix:@"com.zhihu."]) return YES;
    if ([lower isEqualToString:@"com.zhihu.ios"]) return YES;
    // 部分自签/改名版本
    if ([lower containsString:@"zhihu"]) return YES;

    return NO;
}

static void ZHNAInstallUILayers(void) {
    if (ZHNAClass("UIView") == Nil) return;   // UIKit 还没加载，等通知
    // 诊断观察版：不装任何拦截逻辑，只装设置面板（悬浮钮 + 摇一摇拦截）
    ZHNAInstallSettingsPanel();
}

/// 进程级幂等锁：即使 dylib 被加载两次（例如同时存在于两个注入目录），也只初始化一次，
/// 避免 swizzle 被重复执行导致原始实现链断裂。用 mainBundle 上的关联对象作为跨镜像标记。
static BOOL ZHNAEnsureFirstRun(void) {
    static const void *kZHNARunOnce = &kZHNARunOnce;
    NSBundle *main = [NSBundle mainBundle];
    if (objc_getAssociatedObject(main, kZHNARunOnce) != nil) return NO;
    objc_setAssociatedObject(main, kZHNARunOnce, @(YES), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return YES;
}

__attribute__((constructor))
static void ZHNABootstrap(void) {
    @autoreleasepool {
        @try {
            if (!ZHNAShouldActivate()) return;
            if (!ZHNAEnsureFirstRun()) return;   // 已经初始化过，直接退出

            ZHNALog(@"%@ v%@ 启动（诊断观察版：默认不拦截广告，只记录行为），宿主 %@",
                    ZHNA_DISPLAY_NAME, ZHNA_VERSION, [[NSBundle mainBundle] bundleIdentifier]);

            // 观察者：只记录网络 / WKWebView / 控制器，不拦截任何内容
            ZHNAInstallObserver();

            // 可选：openURL 深链观察（需用户在设置里开启后重启才生效）
            if (ZHNAConfigRawBool(ZHNAKeyObserveURL)) {
                ZHNAInstallOpenURLObserver();
            }

            // UIKit 可能还没就绪，先试一次，再挂一个通知兜底
            ZHNAInstallUILayers();

            [[NSNotificationCenter defaultCenter]
                addObserverForName:@"UIApplicationDidFinishLaunchingNotification"
                            object:nil
                             queue:nil
                        usingBlock:^(NSNotification *note) {
                ZHNAInstallUILayers();
                if (ZHNAConfigRawBool(ZHNAKeyObserveURL)) ZHNAInstallOpenURLObserver();
                ZHNALog(@"启动完成，观察者就位");
            }];

        } @catch (NSException *e) {
            // 插件自己出问题，绝不能连累 App 启动
            NSLog(@"[ZhihuNoAds] 初始化异常: %@", e);
        }
    }
}
