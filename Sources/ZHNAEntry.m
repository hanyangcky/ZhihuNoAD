//
//  ZHNAEntry.m
//  插件入口
//

#import "ZHNACommon.h"
#import "ZHNAConfig.h"
#import "ZHNANetworkGuard.h"
#import "ZHNAUIGuard.h"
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
    // 界面兜底（保险丝）：只隐藏"名字明显是广告"的视图、关闭开屏广告控制器，
    // 不碰 openURL（v1.1.12 的 openURL swizzle 因未捕获到原始实现导致所有点击失效，已弃用）。
    ZHNAInstallUIGuard();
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

            ZHNALog(@"%@ v%@ 启动（精准拦截版：基于日志实证规则），宿主 %@",
                    ZHNA_DISPLAY_NAME, ZHNA_VERSION, [[NSBundle mainBundle] bundleIdentifier]);

            // 网络层精准拦截（第一道防线）：基于日志实测绘制的 URL 规则，
            // 只命中开屏广告接口与第三方广告 SDK/追踪/落地域名，不误伤正常业务。
            ZHNAInstallNetworkGuard();

            // 观察者：仅「诊断模式」开启时安装（默认关闭，零开销、零日志文件）。
            // 用于验证拦截效果 / 复测时回传日志，平时完全不工作。
            if (ZHNAConfigBool(ZHNAKeyDebug)) {
                ZHNAInstallObserver();
            }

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
                ZHNALog(@"启动完成，拦截与兜底就位");
            }];

        } @catch (NSException *e) {
            // 插件自己出问题，绝不能连累 App 启动
            NSLog(@"[ZhihuNoAds] 初始化异常: %@", e);
        }
    }
}
