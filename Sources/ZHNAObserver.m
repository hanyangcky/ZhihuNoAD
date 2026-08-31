//
//  ZHNAObserver.m
//  ZhihuNoAD 诊断/观察版 —— 只记录，不拦截
//
//  四个观察面：
//   1) NSURLProtocol 观察者：canInitWithRequest: 只记录 URL 然后返回 NO（从不接管），
//      因此 App 的网络行为 100% 不受影响，但所有 http/https 请求的 URL 都被记下来。
//      通过 hook NSURLSessionConfiguration 把我们的 Protocol 塞进每个 session，
//      这样 App 自建的 NSURLSession 请求也能被看到。
//   2) WKWebView 观察者：hook WKWebView 的 setNavigationDelegate:，拿到 delegate 后
//      动态 hook 它的 webView:didStartProvisionalNavigation:，记录 WebView 加载的 URL。
//      这是关键 —— 开屏广告创意多半用 WKWebView 加载，NSURLProtocol 看不到，
//      只有这里能抓到真实广告 URL。
//   3) UIViewController 观察者：记录每个弹出的控制器类名，用于发现开屏广告控制器。
//   4) openURL 观察者（可选开关）：记录所有 openURL: 跳转（如 taobao://），
//      仅记录，绝不拦截，因此不会像 1.1.12 那样误伤知乎内部路由。
//

#import "ZHNAObserver.h"
#import "ZHNACommon.h"
#import "ZHNAConfig.h"
#import "ZHNASwizzle.h"
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

#pragma mark - 诊断日志文件（持续追加，写进 App Documents，方便 Filza 导出）

static NSObject *gObsLock;
static NSFileHandle *gObsFile;

static NSString *ZHNAObsDocPath(void) {
    NSArray *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    NSString *dir = (docs.count > 0) ? docs[0] : NSTemporaryDirectory();
    return [dir stringByAppendingPathComponent:@"ZhihuNoAD-observe.log"];
}

static void ZHNAObsInit(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gObsLock = [NSObject new];
        NSString *path = ZHNAObsDocPath();
        // 启动时清空，便于对照每一次会话
        [@"" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
        gObsFile = [NSFileHandle fileHandleForWritingAtPath:path];
        [gObsFile seekToEndOfFile];
    });
}

static void ZHNAObsLog(NSString *tag, NSString *detail) {
    // 诊断模式关闭时不写任何文件，保持安静（默认值即为关闭，平时不应产生日志文件）
    if (!ZHNAConfigBool(ZHNAKeyDebug)) return;
    ZHNAObsInit();
    static NSDateFormatter *df;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        df = [NSDateFormatter new];
        df.dateFormat = @"HH:mm:ss.SSS";
        df.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    });
    NSString *line = [NSString stringWithFormat:@"[%@][%@] %@\n",
                     [df stringFromDate:[NSDate date]], tag, detail ?: @""];
    @synchronized (gObsLock) {
        // 自愈：若单例句柄因故为 nil，则就地重建，避免静默丢日志
        if (gObsFile == nil) {
            NSString *p = ZHNAObsDocPath();
            if (![[NSFileManager defaultManager] fileExistsAtPath:p]) {
                [@"" writeToFile:p atomically:YES encoding:NSUTF8StringEncoding error:nil];
            }
            gObsFile = [NSFileHandle fileHandleForWritingAtPath:p];
        }
        if (gObsFile) {
            [gObsFile writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
            [gObsFile synchronizeFile];
        }
    }
}

NSString *ZHNAObserveLogPath(void) { return ZHNAObsDocPath(); }

#pragma mark - 1) NSURLProtocol 观察者（canInit 返回 NO，从不接管，只记录）

@interface ZHNAObserveURLProtocol : NSURLProtocol
@end

@implementation ZHNAObserveURLProtocol

+ (BOOL)canInitWithRequest:(NSURLRequest *)request {
    NSURL *url = request.URL;
    if (url == nil) return NO;
    NSString *scheme = [[url scheme] lowercaseString];
    if (!([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"])) return NO;
    NSString *host = [url host] ?: @"?";
    NSString *path = [url path] ?: @"";
    NSString *q = [url query];
    if (q.length) path = [path stringByAppendingFormat:@"?%@", q];
    NSString *method = [request HTTPMethod] ?: @"GET";
    ZHNAObsLog(@"NET", [NSString stringWithFormat:@"%@ %@%@", method, host, path]);
    return NO;
}

+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request { return request; }
+ (BOOL)requestIsCacheEquivalent:(NSURLRequest *)a toRequest:(NSURLRequest *)b { return NO; }

@end

#pragma mark - 让自定义 NSURLSession 也走我们的观察者 Protocol

static NSArray *ZHNAObsEnsureProtocol(NSArray *classes) {
    Class p = [ZHNAObserveURLProtocol class];
    NSMutableArray *m = classes ? [classes mutableCopy] : [NSMutableArray array];
    [m removeObject:p];
    [m insertObject:p atIndex:0];
    return [m copy];
}
static void ZHNAObsFixupConfig(id config) {
    if ([config isKindOfClass:[NSURLSessionConfiguration class]]) {
        NSURLSessionConfiguration *c = (NSURLSessionConfiguration *)config;
        c.protocolClasses = ZHNAObsEnsureProtocol(c.protocolClasses);
    }
}
static id (*orig_obs_defaultCfg)(id, SEL) = NULL;
static id new_obs_defaultCfg(id s, SEL c) {
    id cfg = orig_obs_defaultCfg ? orig_obs_defaultCfg(s, c) : nil;
    ZHNAObsFixupConfig(cfg); return cfg;
}
static id (*orig_obs_ephemeralCfg)(id, SEL) = NULL;
static id new_obs_ephemeralCfg(id s, SEL c) {
    id cfg = orig_obs_ephemeralCfg ? orig_obs_ephemeralCfg(s, c) : nil;
    ZHNAObsFixupConfig(cfg); return cfg;
}
static id (*orig_obs_session)(id, SEL, id) = NULL;
static id new_obs_session(id s, SEL c, id config) {
    ZHNAObsFixupConfig(config);
    return orig_obs_session ? orig_obs_session(s, c, config) : nil;
}
static id (*orig_obs_sessionDel)(id, SEL, id, id, id) = NULL;
static id new_obs_sessionDel(id s, SEL c, id config, id d, id q) {
    ZHNAObsFixupConfig(config);
    return orig_obs_sessionDel ? orig_obs_sessionDel(s, c, config, d, q) : nil;
}

#pragma mark - 2) WKWebView 观察者（记录 WebView 加载的 URL，含开屏广告创意）

static NSObject *gObsWKLock;
static NSMutableDictionary *gObsOrigDidStart;   // Class -> NSValue(IMP)
static NSMutableSet *gObsSwizzledDelegates;

// 前向声明：new_obs_wk_setNavDelegate 里会引用它
static void new_obs_wk_didStart(id self, SEL _cmd, id webView, id navigation);

static void (*orig_obs_wk_setNavDelegate)(id, SEL, id) = NULL;
static void new_obs_wk_setNavDelegate(id self, SEL _cmd, id delegate) {
    if (orig_obs_wk_setNavDelegate) orig_obs_wk_setNavDelegate(self, _cmd, delegate);
    if (delegate == nil) return;
    Class dcls = object_getClass(delegate);
    @synchronized (gObsWKLock) {
        if (gObsSwizzledDelegates == nil) gObsSwizzledDelegates = [NSMutableSet set];
        if (gObsOrigDidStart == nil) gObsOrigDidStart = [NSMutableDictionary dictionary];
        if ([gObsSwizzledDelegates containsObject:dcls]) return;
        [gObsSwizzledDelegates addObject:dcls];
    }
    SEL sel = sel_registerName("webView:didStartProvisionalNavigation:");
    if (class_respondsToSelector(dcls, sel)) {
        IMP orig = NULL;
        ZHNASwizzleInstanceMethod(dcls, sel, (IMP)new_obs_wk_didStart, (IMP *)&orig);
        @synchronized (gObsWKLock) {
            gObsOrigDidStart[dcls] = [NSValue valueWithPointer:orig];
        }
    }
}

static void new_obs_wk_didStart(id self, SEL _cmd, id webView, id navigation) {
    @try {
        id url = ((id (*)(id, SEL))objc_msgSend)(webView, sel_registerName("URL"));
        if (url) ZHNAObsLog(@"WK", [url absoluteString]);
    } @catch (__unused NSException *e) {}
    IMP orig = NULL;
    @synchronized (gObsWKLock) {
        NSValue *v = gObsOrigDidStart[object_getClass(self)];
        if ([v isKindOfClass:[NSValue class]]) orig = (IMP)[v pointerValue];
    }
    if (orig) ((void (*)(id, SEL, id, id))orig)(self, _cmd, webView, navigation);
}

#pragma mark - 3) UIViewController 观察者（记录弹出的控制器类名，捕获开屏广告 VC）

static void (*orig_obs_vc_appear)(id, SEL, BOOL) = NULL;
static void new_obs_vc_appear(id self, SEL _cmd, BOOL animated) {
    if (orig_obs_vc_appear) orig_obs_vc_appear(self, _cmd, animated);
    @try {
        NSString *name = NSStringFromClass(object_getClass(self));
        if (name) ZHNAObsLog(@"VC", name);
    } @catch (__unused NSException *e) {}
}

#pragma mark - 4) openURL 观察者（可选，默认关闭；开启后重启知乎才生效；仅记录不拦截）

static BOOL (*orig_obs_openURL)(id, SEL, id) = NULL;
static BOOL new_obs_openURL(id self, SEL _cmd, id url) {
    if (url) ZHNAObsLog(@"OPENURL", [url absoluteString]);
    if (orig_obs_openURL) return orig_obs_openURL(self, _cmd, url);
    return NO;
}
static void (*orig_obs_openURLOpts)(id, SEL, id, id, id) = NULL;
static void new_obs_openURLOpts(id self, SEL _cmd, id url, id opts, id completion) {
    if (url) ZHNAObsLog(@"OPENURL", [url absoluteString]);
    if (orig_obs_openURLOpts) orig_obs_openURLOpts(self, _cmd, url, opts, completion);
}

void ZHNAInstallOpenURLObserver(void) {
    static BOOL done = NO;
    if (done) return;
    done = YES;
    Class appCls = ZHNAClass("UIApplication");
    if (appCls == Nil) return;
    id app = ((id (*)(id, SEL))objc_msgSend)(appCls, sel_registerName("sharedApplication"));
    if (app == nil) return;
    Class realCls = object_getClass(app);
    if (realCls == Nil) realCls = appCls;
    ZHNASwizzleInstanceMethod(realCls, @selector(openURL:),
                               (IMP)new_obs_openURL, (IMP *)&orig_obs_openURL);
    ZHNASwizzleInstanceMethod(realCls, @selector(openURL:options:completionHandler:),
                               (IMP)new_obs_openURLOpts, (IMP *)&orig_obs_openURLOpts);
    ZHNALog(@"openURL 观察者已安装（仅记录，不拦截）");
}

#pragma mark - 视图树快照（定位"相关圈子"等具体 UI 元素）

static NSUInteger gObsTreeCount = 0;

// 抓取视图的可读文案（仅前 40 字符）：text / title / accessibilityLabel
static NSString *ZHNAViewText(UIView *v) {
    if (v == nil) return nil;
    NSString *t = nil;
    @try {
        if ([v respondsToSelector:@selector(text)]) {
            t = ((NSString *(*)(id, SEL))objc_msgSend)(v, sel_registerName("text"));
        }
        if (t.length == 0 && [v respondsToSelector:@selector(titleForState:)]) {
            t = ((NSString *(*)(id, SEL, NSInteger))objc_msgSend)(v, sel_registerName("titleForState:"), 0);
        }
        if (t.length == 0) t = [v accessibilityLabel];
    } @catch (__unused NSException *e) {}
    if (t.length > 40) t = [t substringToIndex:40];
    return t;
}

// 关键词：聚焦搜索"相关圈子"这类 UI 元素（避免全树快照过大、且保证抓到树底）
static NSArray *ZHNAObsKeywords(void) {
    static NSArray *kw; static dispatch_once_t once;
    dispatch_once(&once, ^{
        kw = @[@"相关圈子", @"圈子", @"circle", @"Circle", @"club", @"Club",
               @"related", @"Related", @"社群", @"小组"];
    });
    return kw;
}
static BOOL ZHNAObsTextHit(NSString *t) {
    if (t.length == 0) return NO;
    for (NSString *k in ZHNAObsKeywords()) {
        if ([t rangeOfString:k].location != NSNotFound) return YES;
    }
    return NO;
}
static BOOL ZHNAObsClassHit(NSString *cls) {
    if (cls.length == 0) return NO;
    for (NSString *k in ZHNAObsKeywords()) {
        if ([cls rangeOfString:k options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    }
    return NO;
}

// 聚焦搜索：命中关键词的视图，输出其「祖先链」（类名 + 文案），便于精准定位容器
static void ZHNASearchLevel(UIView *view, NSMutableString *out) {
    if (view == nil) return;
    if (gObsTreeCount > 20000) return;   // 遍历保护，避免极端情况死循环
    gObsTreeCount++;
    NSString *cls = NSStringFromClass(object_getClass(view));
    NSString *txt = ZHNAViewText(view);
    BOOL hit = (txt.length && ZHNAObsTextHit(txt)) || ZHNAObsClassHit(cls);
    if (hit) {
        NSMutableArray *chain = [NSMutableArray array];
        id p = view;
        while (p) {
            NSString *pc = NSStringFromClass(object_getClass(p));
            NSString *pt = ZHNAViewText((UIView *)p);
            [chain addObject:(pt.length ? [NSString stringWithFormat:@"%@(\"%@\")", pc, pt]
                                         : pc)];
            p = [p superview];
            if (chain.count > 24) break;
        }
        [out appendFormat:@"[命中] %@\n", [chain componentsJoinedByString:@" > "]];
    }
    for (UIView *sub in [view subviews]) {
        ZHNASearchLevel(sub, out);
    }
}

NSString *ZHNADumpViewTree(void) {
    // 视图树快照属于诊断信息，仅在「诊断模式」开启时写入文件，避免安静模式下产生日志文件
    if (!ZHNAConfigBool(ZHNAKeyDebug)) {
        ZHNALog(@"视图树导出需要先开启「诊断模式」（设置里），否则不写文件");
        return nil;
    }
    gObsTreeCount = 0;
    NSMutableString *out = [NSMutableString string];
    [out appendString:@"\n========== 视图树快照(聚焦搜索) 开始 ==========\n"];

    // 关键修复：iOS13+ 通过 connectedScenes 枚举所有 windowScene 的 windows，
    // 旧写法 [app windows] 在知乎这种多自定义窗口 App 中会漏掉主内容窗口，
    // 导致只抓到设置面板 + ZHVVideoPlayerWindow，看不到回答页正文（含"相关圈子"）。
    NSMutableArray *windows = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    @try {
        id app = [UIApplication sharedApplication];
        NSArray *scenes = nil;
        if ([app respondsToSelector:sel_registerName("connectedScenes")]) {
            scenes = ((NSArray *(*)(id, SEL))objc_msgSend)(app, sel_registerName("connectedScenes"));
        }
        for (id scene in scenes) {
            NSString *sn = NSStringFromClass(object_getClass(scene));
            if ([sn isEqualToString:@"UIWindowScene"]) {
                NSArray *wins = ((NSArray *(*)(id, SEL))objc_msgSend)(scene, sel_registerName("windows"));
                for (id w in wins) {
                    NSValue *k = [NSValue valueWithNonretainedObject:w];
                    if (![seen containsObject:k]) { [seen addObject:k]; [windows addObject:w]; }
                }
            }
        }
        // 兜底：keyWindow
        id kw = nil;
        @try { kw = [app keyWindow]; } @catch (__unused NSException *e) {}
        if (kw) {
            NSValue *k = [NSValue valueWithNonretainedObject:kw];
            if (![seen containsObject:k]) { [seen addObject:k]; [windows addObject:kw]; }
        }
        // 再兜底：connectedScenes 取不到时退回 [app windows]
        if (windows.count == 0) {
            @try { NSArray *ws = [app windows]; if (ws.count) [windows addObjectsFromArray:ws]; }
            @catch (__unused NSException *e) {}
        }
    } @catch (__unused NSException *e) {}

    if (windows.count == 0) {
        [out appendString:@"(未找到任何 window)\n"];
    }
    for (id w in windows) {
        [out appendFormat:@"--- Window: %@ ---\n", NSStringFromClass(object_getClass(w))];
        ZHNASearchLevel((UIView *)w, out);
    }
    [out appendString:@"========== 视图树快照(聚焦搜索) 结束 ==========\n"];

    // 直接、可靠地写入沙盒 Documents，不依赖 gObsFile 单例；回显确切路径
    NSArray *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    if (docs.count == 0) {
        ZHNALog(@"视图树快照失败：找不到 Documents 目录");
        return nil;
    }
    NSString *path = [docs.firstObject stringByAppendingPathComponent:@"ZhihuNoAD-observe.log"];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:path]) {
        if (![@"" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil]) {
            ZHNALog(@"视图树快照失败：无法创建文件 %@", path);
            return nil;
        }
    }
    BOOL ok = NO;
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (fh) {
        @try {
            [fh seekToEndOfFile];
            [fh writeData:[out dataUsingEncoding:NSUTF8StringEncoding]];
            [fh synchronizeFile];
            ok = YES;
        } @catch (__unused NSException *e) {}
        [fh closeFile];
    }
    if (!ok) {
        // 兜底：读取已有内容整体重写（应对句柄异常）
        NSError *err = nil;
        NSString *old = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
        NSString *all = old ? [old stringByAppendingString:out] : out;
        ok = [all writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:&err];
    }
    if (ok) {
        ZHNALog(@"视图树快照已写入: %@", path);
        return path;
    }
    ZHNALog(@"视图树快照写入失败: %@", path);
    return nil;
}

#pragma mark - 安装

void ZHNAInstallObserver(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // 诊断模式关闭时不安装任何观察者：零开销、不记录网络/WebView/控制器、不产生日志文件。
        // 需开启「诊断模式」并重启知乎后才生效（与「记录深链跳转」一致）。
        if (!ZHNAConfigBool(ZHNAKeyDebug)) {
            ZHNALog(@"诊断模式关闭，观察者未安装（不记录网络 / WebView / 控制器，不产生日志文件）");
            return;
        }
        gObsWKLock = [NSObject new];

        // 1) NSURLProtocol 观察者
        [NSURLProtocol registerClass:[ZHNAObserveURLProtocol class]];
        Class cfgCls = [NSURLSessionConfiguration class];
        ZHNASwizzleClassMethod(cfgCls, @selector(defaultSessionConfiguration),
                               (IMP)new_obs_defaultCfg, (IMP *)&orig_obs_defaultCfg);
        ZHNASwizzleClassMethod(cfgCls, @selector(ephemeralSessionConfiguration),
                               (IMP)new_obs_ephemeralCfg, (IMP *)&orig_obs_ephemeralCfg);
        Class sessCls = [NSURLSession class];
        ZHNASwizzleClassMethod(sessCls, @selector(sessionWithConfiguration:),
                               (IMP)new_obs_session, (IMP *)&orig_obs_session);
        ZHNASwizzleClassMethod(sessCls, @selector(sessionWithConfiguration:delegate:delegateQueue:),
                               (IMP)new_obs_sessionDel, (IMP *)&orig_obs_sessionDel);

        // 2) WKWebView 观察者
        Class wkCls = ZHNAClass("WKWebView");
        if (wkCls != Nil) {
            ZHNASwizzleInstanceMethod(wkCls, @selector(setNavigationDelegate:),
                                       (IMP)new_obs_wk_setNavDelegate,
                                       (IMP *)&orig_obs_wk_setNavDelegate);
        }

        // 3) UIViewController 观察者
        ZHNASwizzleInstanceMethodNamed("UIViewController", "viewDidAppear:",
                                       (IMP)new_obs_vc_appear, (IMP *)&orig_obs_vc_appear);

        ZHNALog(@"观察者已安装（只记录网络 / WKWebView / 控制器，不拦截任何内容）");
    });
}
