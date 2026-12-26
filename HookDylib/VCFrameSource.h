#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>

NS_ASSUME_NONNULL_BEGIN

// 把「图片 / 视频 / 内置示例画面」统一渲染成相机帧（CVPixelBuffer / CMSampleBuffer）
@interface VCFrameSource : NSObject

+ (instancetype)shared;

// 素材变化后调用，丢弃缓存并重建视频读取线程
- (void)invalidate;

// 按原相机帧的尺寸与时间戳生成替换帧（保留原 PTS/Duration，避免播放侧时间错乱）
// original 可为 NULL：此时用 720x1280 与当前时间戳兜底
- (nullable CMSampleBufferRef)copySampleBufferForOriginal:(nullable CMSampleBufferRef)original
                                                 mirrored:(BOOL)mirrored CF_RETURNS_RETAINED;

// 仅取像素缓冲（调试/备用）
- (nullable CVPixelBufferRef)copyPixelBufferOfSize:(CGSize)size
                                           mirrored:(BOOL)mirrored CF_RETURNS_RETAINED;

@end

NS_ASSUME_NONNULL_END
