//
//  ZHNAObserver.h
//  ZhihuNoAD 诊断/观察版 —— 只记录，不拦截
//
//  设计目标：在"完全不干扰知乎"的前提下，把知乎加载广告相关的所有行为
//  记成日志，写进 App 沙盒 Documents/ZhihuNoAD-observe.log，
//  用户用 Filza 导出后回传，我们再据此写"外科手术式"的精准拦截。
//
//  本模块绝不修改/阻断任何请求、视图或跳转，因此不会像 1.1.12 那样
//  因为盲拦系统级 API 把界面搞卡死。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 安装观察者（只记录网络请求 / WKWebView 加载 / 控制器弹出，不拦截）
void ZHNAInstallObserver(void);

/// 可选：观察 openURL 深链跳转（默认关闭；开启后需重启知乎才生效；仅记录不拦截）
void ZHNAInstallOpenURLObserver(void);

/// 观察日志在沙盒里的绝对路径（供设置面板提示用户去 Filza 取）
NSString *ZHNAObserveLogPath(void);

/// 导出当前界面视图树快照到观察日志（用于定位"相关圈子"等具体 UI 元素的类名/文案）。
/// 直接、可靠地写入沙盒 Documents/ZhihuNoAD-observe.log，返回写入的文件路径；失败返回 nil。
NSString *ZHNADumpViewTree(void);

NS_ASSUME_NONNULL_END
