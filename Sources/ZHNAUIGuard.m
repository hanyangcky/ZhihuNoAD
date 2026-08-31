//
//  ZHNAUIGuard.m
//
//  这是"保险丝"，不是主力。主力是网络层。
//  这一层只做两件事：
//   1. 名字明显是广告的视图，加到界面上时直接隐藏
//   2. 名字明显是开屏广告的控制器，出现时直接关掉
//  为了不误伤，规则做得非常保守，并且跳过所有系统类。
//

#import "ZHNAUIGuard.h"
#import "ZHNACommon.h"
#import "ZHNAConfig.h"
#import "ZHNARules.h"
#import "ZHNASwizzle.h"
#import <UIKit/UIKit.h>

static const void *kZHNAAdVerdictKey = &kZHNAAdVerdictKey;
static const void *kZHNASplashVerdictKey = &kZHNASplashVerdictKey;

/// 系统类前缀，一律跳过，避免把 App 自己的界面搞坏
static BOOL ZHNAIsSystemClassName(NSString *name) {
    static NSArray *prefixes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        prefixes = @[ @"UI", @"_UI", @"NS", @"_NS", @"CA", @"_CA", @"WK", @"_WK",
                      @"AV", @"SK", @"PK", @"MK", @"QL", @"TUI", @"RTI", @"SwiftUI" ];
    });
    for (NSString *p in prefixes) {
        if ([name hasPrefix:p]) return YES;
    }
    return NO;
}

/// 带缓存的类名判定（判定结果挂在 Class 对象上，只算一次）
static BOOL ZHNAClassIsAdCached(Class cls) {
    if (cls == Nil) return NO;
    id cached = objc_getAssociatedObject((id)cls, kZHNAAdVerdictKey);
    if (cached != nil) return [cached boolValue];

    NSString *name = NSStringFromClass(cls);
    BOOL isAd = NO;
    if (!ZHNAIsSystemClassName(name)) {
        isAd = ZHNAClassNameLooksLikeAd(name);
    }
    objc_setAssociatedObject((id)cls, kZHNAAdVerdictKey, @(isAd), OBJC_ASSOCIATION_RETAIN);

    if (isAd) {
        ZHNALog(@"识别到广告视图类: %@", name);
    }
    return isAd;
}

static BOOL ZHNAClassIsSplashCached(Class cls) {
    if (cls == Nil) return NO;
    id cached = objc_getAssociatedObject((id)cls, kZHNASplashVerdictKey);
    if (cached != nil) return [cached boolValue];

    NSString *name = NSStringFromClass(cls);
    BOOL isSplash = NO;
    if (!ZHNAIsSystemClassName(name)) {
        isSplash = ZHNAClassNameLooksLikeSplashAd(name);
    }
    objc_setAssociatedObject((id)cls, kZHNASplashVerdictKey, @(isSplash), OBJC_ASSOCIATION_RETAIN);

    if (isSplash) {
        ZHNALog(@"识别到开屏广告控制器: %@", name);
    }
    return isSplash;
}

/// 回答页底部"相关圈子"组件（v1.3.5 据视图树实测）：
///   ShortContainerFeature.RingSCCardCell
///     > RingSCCardView_RACSelectorSignal  (content, 含 UILabel("相关圈子") + UIButton("查看圈子"))
///   ShortContainerShareUI.SCFRelatedTipsCell (同类相关提示)
/// 注意：RingSCCardView 在运行期被 RAC 动态子类化为 RingSCCardView_RACSelectorSignal，
/// 故用"包含 RingSCCard"的子串匹配可同时覆盖两者。仅针对该特征类，
/// 绝不波及同树里的"相关搜索"(RelatedSearch*) 等用户未要求去除的内容。
static const void *kZHNARelatedCircleKey = &kZHNARelatedCircleKey;
static BOOL ZHNAClassIsRelatedCirclesCached(Class cls) {
    if (cls == Nil) return NO;
    id cached = objc_getAssociatedObject((id)cls, kZHNARelatedCircleKey);
    if (cached != nil) return [cached boolValue];
    NSString *name = NSStringFromClass(cls);
    BOOL hit = NO;
    if (!ZHNAIsSystemClassName(name)) {
        if ([name containsString:@"RingSCCard"] ||
            [name containsString:@"SCFRelatedTips"]) {
            hit = YES;
        }
    }
    objc_setAssociatedObject((id)cls, kZHNARelatedCircleKey, @(hit), OBJC_ASSOCIATION_RETAIN);
    if (hit) ZHNALog(@"识别到相关圈子组件类: %@", name);
    return hit;
}

/// 回答页底部"关联搜索"组件（v1.3.6 据视图树实测）：
///   ZHMiddlewareSearch.RelatedSearchCellV2  (单元格容器)
///     > RelatedSearchGridView  (Swift 混淆名, 网格容器)
///       > RelatedSearchGridItemCell (Swift 混淆名, 各搜索标签)
/// 共同特征：类名包含 "RelatedSearch" 子串。
/// 受 ZHNAKeyFeed 控制，经滚动/刷新安全网保护，不碰 RefreshCollectionView。
static const void *kZHNARelatedSearchKey = &kZHNARelatedSearchKey;
static BOOL ZHNAClassIsRelatedSearchCached(Class cls) {
    if (cls == Nil) return NO;
    id cached = objc_getAssociatedObject((id)cls, kZHNARelatedSearchKey);
    if (cached != nil) return [cached boolValue];
    NSString *name = NSStringFromClass(cls);
    BOOL hit = NO;
    if (!ZHNAIsSystemClassName(name)) {
        if ([name containsString:@"RelatedSearch"]) {
            hit = YES;
        }
    }
    objc_setAssociatedObject((id)cls, kZHNARelatedSearchKey, @(hit), OBJC_ASSOCIATION_RETAIN);
    if (hit) ZHNALog(@"识别到关联搜索组件类: %@", name);
    return hit;
}

static void ZHNAHideAdView(id view) {
    id<ZHNAUIShim> v = (id<ZHNAUIShim>)view;
    @try {
        v.hidden = YES;
        v.alpha = 0.0;
        v.userInteractionEnabled = NO;
    } @catch (__unused NSException *e) {
        // 某些视图可能没有这些属性，忽略即可
    }
}

/// 安全网（v1.3.1 修复下拉刷新丢失）：滚动 / 刷新 / 表格 / 网页类视图
/// 绝对不能被隐藏——一旦隐藏，其手势（如下拉刷新）会被一并禁用，导致
/// "下拉刷新功能消失"。系统类（UI 前缀）本就跳过，这里再补一道自定义类的安全网。
static BOOL ZHNAIsScrollOrRefreshClass(Class cls) {
    if (cls == Nil) return NO;
    if ([cls isSubclassOfClass:[UIScrollView class]]) return YES;
    if ([cls isSubclassOfClass:[UIRefreshControl class]]) return YES;
    NSString *l = NSStringFromClass(cls).lowercaseString;
    if ([l containsString:@"scrollview"] ||
        [l containsString:@"tableview"] ||
        [l containsString:@"collectionview"] ||
        [l containsString:@"refresh"] ||
        [l containsString:@"webview"]) {
        return YES;
    }
    return NO;
}

#pragma mark - UIView 钩子

static void (*orig_didMoveToWindow)(id, SEL) = NULL;
static void new_didMoveToWindow(id self, SEL _cmd) {
    if (orig_didMoveToWindow) orig_didMoveToWindow(self, _cmd);
    if (!ZHNAConfigBool(ZHNAKeyUIGuard)) return;
    if (((id<ZHNAUIShim>)self).window == nil) return;

    if (ZHNAClassIsAdCached(object_getClass(self))) {
        // 安全网：滚动/刷新/表格/网页类视图绝不可隐藏，否则破坏下拉刷新
        if (ZHNAIsScrollOrRefreshClass(object_getClass(self))) {
            if (ZHNAConfigBool(ZHNAKeyDebug)) {
                ZHNALog(@"安全网放行(滚动/刷新视图): %@", NSStringFromClass(object_getClass(self)));
            }
            return;
        }
        ZHNAHideAdView(self);
        ZHNACount(@"隐藏·广告视图");
        if (ZHNAConfigBool(ZHNAKeyDebug)) {
            ZHNALog(@"隐藏广告视图: %@", NSStringFromClass(object_getClass(self)));
        }
    }

    // 回答页底部"相关圈子"组件（v1.3.5 据视图树实测类名）：
    //   RingSCCardCell / RingSCCardView(_RACSelectorSignal) / SCFRelatedTipsCell
    // 仅隐藏该特征单元格，不影响其所在的 RefreshCollectionView（故不会破坏下拉刷新）。
    if (ZHNAConfigBool(ZHNAKeyFeed) &&
        ZHNAClassIsRelatedCirclesCached(object_getClass(self))) {
        if (ZHNAIsScrollOrRefreshClass(object_getClass(self))) return;
        ZHNAHideAdView(self);
        ZHNACount(@"隐藏·相关圈子");
        if (ZHNAConfigBool(ZHNAKeyDebug)) {
            ZHNALog(@"隐藏相关圈子组件: %@", NSStringFromClass(object_getClass(self)));
        }
        return;
    }

    // 回答页底部"关联搜索"组件（v1.3.6 据视图树实测类名）：
    //   RelatedSearchCellV2 / RelatedSearchGridView / RelatedSearchGridItemCell
    // 同上，仅隐藏特征单元格/网格项，不碰 RefreshCollectionView。
    if (ZHNAConfigBool(ZHNAKeyFeed) &&
        ZHNAClassIsRelatedSearchCached(object_getClass(self))) {
        if (ZHNAIsScrollOrRefreshClass(object_getClass(self))) return;
        ZHNAHideAdView(self);
        ZHNACount(@"隐藏·关联搜索");
        if (ZHNAConfigBool(ZHNAKeyDebug)) {
            ZHNALog(@"隐藏关联搜索组件: %@", NSStringFromClass(object_getClass(self)));
        }
        return;
    }
}

static void (*orig_didMoveToSuperview)(id, SEL) = NULL;
static void new_didMoveToSuperview(id self, SEL _cmd) {
    if (orig_didMoveToSuperview) orig_didMoveToSuperview(self, _cmd);
    if (!ZHNAConfigBool(ZHNAKeyUIGuard)) return;
    if (((id<ZHNAUIShim>)self).superview == nil) return;

    if (ZHNAClassIsAdCached(object_getClass(self))) {
        // 安全网：同上，绝不隐藏滚动/刷新类视图
        if (ZHNAIsScrollOrRefreshClass(object_getClass(self))) return;
        ZHNAHideAdView(self);
    }

    // 回答页底部"相关圈子"组件（与上方同逻辑，仅类名判定不同）
    if (ZHNAConfigBool(ZHNAKeyFeed) &&
        ZHNAClassIsRelatedCirclesCached(object_getClass(self))) {
        if (ZHNAIsScrollOrRefreshClass(object_getClass(self))) return;
        ZHNAHideAdView(self);
        ZHNACount(@"隐藏·相关圈子");
        if (ZHNAConfigBool(ZHNAKeyDebug)) {
            ZHNALog(@"隐藏相关圈子组件: %@", NSStringFromClass(object_getClass(self)));
        }
        return;
    }

    // 回答页底部"关联搜索"组件（v1.3.6，与上方同逻辑）
    if (ZHNAConfigBool(ZHNAKeyFeed) &&
        ZHNAClassIsRelatedSearchCached(object_getClass(self))) {
        if (ZHNAIsScrollOrRefreshClass(object_getClass(self))) return;
        ZHNAHideAdView(self);
        ZHNACount(@"隐藏·关联搜索");
        if (ZHNAConfigBool(ZHNAKeyDebug)) {
            ZHNALog(@"隐藏关联搜索组件: %@", NSStringFromClass(object_getClass(self)));
        }
        return;
    }
}

#pragma mark - UIViewController 钩子（开屏广告）

static void (*orig_viewDidAppear)(id, SEL, BOOL) = NULL;
static void new_viewDidAppear(id self, SEL _cmd, BOOL animated) {
    if (orig_viewDidAppear) orig_viewDidAppear(self, _cmd, animated);
    if (!ZHNAConfigBool(ZHNAKeySplash)) return;

    Class cls = object_getClass(self);
    if (!ZHNAClassIsSplashCached(cls)) return;

    ZHNACount(@"跳过·开屏广告");
    ZHNALog(@"跳过开屏广告: %@", NSStringFromClass(cls));

    id<ZHNAUIShim> vc = (id<ZHNAUIShim>)self;
    @try {
        id view = vc.view;
        if (view != nil) {
            UIView *v = (UIView *)view;
            // 彻底拆除：禁用交互 + 移除手势，避免隐藏/移除后广告视图仍能触发点击跳转
            [v setUserInteractionEnabled:NO];
            NSArray *grs = [v gestureRecognizers];
            for (id g in grs) { [v removeGestureRecognizer:(UIGestureRecognizer *)g]; }
            [v removeFromSuperview];
        }
        [vc dismissViewControllerAnimated:NO completion:nil];
        if (vc.parentViewController != nil) {
            [vc removeFromParentViewController];
        }
    } @catch (__unused NSException *e) {
    }
}

#pragma mark - 安装

void ZHNAInstallUIGuard(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        ZHNASwizzleInstanceMethodNamed("UIView", "didMoveToWindow",
                                       (IMP)new_didMoveToWindow,
                                       (IMP *)&orig_didMoveToWindow);
        ZHNASwizzleInstanceMethodNamed("UIView", "didMoveToSuperview",
                                       (IMP)new_didMoveToSuperview,
                                       (IMP *)&orig_didMoveToSuperview);
        ZHNASwizzleInstanceMethodNamed("UIViewController", "viewDidAppear:",
                                       (IMP)new_viewDidAppear,
                                       (IMP *)&orig_viewDidAppear);
        ZHNALog(@"界面兜底已安装");
    });
}

#pragma mark - 广告深链拦截（openURL:）

// 开屏/信息流广告常用 taobao://、tmall:// 等自定义 scheme 拉起外部 App（如点屏跳淘宝）。
// 这类跳转走 UIApplication openURL:，既不被网络层拦截、也不受视图隐藏影响，
// 因此在这里单独拦掉。只拦自定义 scheme，放行 http/https（交给 webview 正常处理）。
static BOOL ZHNAIsBlockedScheme(NSURL *url) {
    if (url == nil) return NO;
    NSString *scheme = [[url scheme] lowercaseString];
    if (scheme.length == 0) return NO;
    if ([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"]) return NO;
    static NSSet *blocked = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        blocked = [NSSet setWithArray:@[
            @"taobao", @"tmall", @"tbopen", @"taobao4iphone",
            @"jd", @"openapp.jdmobile", @"pinduoduo", @"pdd",
            @"snssdk1128", @"douyin", @"aweme", @"kwai",
            @"eleme", @"meituan"
        ]];
    });
    return [blocked containsObject:scheme];
}

static BOOL (*orig_openURL)(id, SEL, id) = NULL;
static BOOL new_openURL(id self, SEL _cmd, id url) {
    if (ZHNAConfigBool(ZHNAKeySplash) && ZHNAIsBlockedScheme(url)) {
        ZHNACount(@"拦截·广告深链");
        if (ZHNAConfigBool(ZHNAKeyDebug)) ZHNALog(@"拦截广告深链跳转: %@", [url absoluteString]);
        return NO;
    }
    if (orig_openURL) return orig_openURL(self, _cmd, url);
    return NO;
}

static void (*orig_openURLOpts)(id, SEL, id, id, id) = NULL;
static void new_openURLOpts(id self, SEL _cmd, id url, id opts, id completion) {
    if (ZHNAConfigBool(ZHNAKeySplash) && ZHNAIsBlockedScheme(url)) {
        ZHNACount(@"拦截·广告深链");
        if (ZHNAConfigBool(ZHNAKeyDebug)) ZHNALog(@"拦截广告深链跳转: %@", [url absoluteString]);
        if (completion) {
            void (^blk)(BOOL) = (void (^)(BOOL))completion;
            blk(NO);
        }
        return;
    }
    if (orig_openURLOpts) orig_openURLOpts(self, _cmd, url, opts, completion);
}

void ZHNAInstallURLSchemeGuard(void) {
    static BOOL done = NO;
    if (done) return;
    id app = [UIApplication sharedApplication];
    if (app == nil) return;
    Class appCls = object_getClass(app);
    if (appCls == Nil) appCls = [UIApplication class];
    ZHNASwizzleInstanceMethod(appCls, @selector(openURL:),
                               (IMP)new_openURL, (IMP *)&orig_openURL);
    ZHNASwizzleInstanceMethod(appCls, @selector(openURL:options:completionHandler:),
                               (IMP)new_openURLOpts, (IMP *)&orig_openURLOpts);
    done = YES;
    ZHNALog(@"广告深链拦截已安装（点屏跳淘宝等将被屏蔽）");
}

// [build] clean 1.1.12 labeling (no code change)
