#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 注入 dylib 的全局入口：负责安装 AVFoundation 钩子、维护素材变更刷新、
/// 以及给 AVCaptureVideoPreviewLayer 挂叠加层。
@interface VCHook : NSObject

+ (instancetype)shared;

/// 幂等安装所有 method swizzle，重复调用无副作用。
- (void)installHooks;

/// 对比上次记录的素材路径 / mtime / 类型，发生变化则 invalidate 帧源缓存。
/// 由采样回调与预览叠加层刷新时调用，内部带 1 秒节流。
- (void)refreshMaterialIfNeeded;

/// 把虚拟画面叠加层挂到预览层上（内部会切到主线程），重复调用无副作用。
- (void)attachOverlayToPreviewLayer:(CALayer *)previewLayer;

/// 根据 showFloatingButton 显示/隐藏悬浮球（内部会切到主线程）。
- (void)syncFloatingButton;

@end

NS_ASSUME_NONNULL_END
