#import "VCFrameSource.h"
#import "VCConfig.h"
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <time.h>

// 相机侧需要的帧格式：32 位 BGRA。CGBitmapContext 用 kCGBitmapByteOrder32Little|AlphaPremultipliedFirst
// 与之字节序完全一致，渲染结果可直接作为 CVPixelBuffer 使用。
static const OSType kVCVPFormat = kCVPixelFormatType_32BGRA;

@interface VCFrameSource () {
    NSRecursiveLock *_lock;

    // 图片/示例缓存
    NSString *_imagePath;
    NSTimeInterval _imageMTime;
    CGSize _imageSize;
    CVPixelBufferRef _imageBuffer;   // 按目标尺寸缓存的已渲染帧
    CGSize _imageBufferSize;

    // 视频读取状态
    NSString *_videoPath;
    NSTimeInterval _videoMTime;
    AVAssetReader *_reader;
    AVAssetReaderTrackOutput *_output;
    CMTime _videoDuration;
    CFTimeInterval _playStart;       // 本次播放起点（CACurrentMediaTime）
    CVPixelBufferRef _videoLastFrame;
    CMTime _videoLastPTS;
    BOOL _videoPrepared;
}

+ (instancetype)shared;
- (void)invalidate;
- (nullable CMSampleBufferRef)copySampleBufferForOriginal:(nullable CMSampleBufferRef)original
                                                 mirrored:(BOOL)mirrored CF_RETURNS_RETAINED;
- (nullable CVPixelBufferRef)copyPixelBufferOfSize:(CGSize)size
                                           mirrored:(BOOL)mirrored CF_RETURNS_RETAINED;

@end

@implementation VCFrameSource

+ (instancetype)shared {
    static VCFrameSource *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [[VCFrameSource alloc] init]; });
    return inst;
}

- (instancetype)init {
    if ((self = [super init])) {
        _lock = [[NSRecursiveLock alloc] init];
        _imageBufferSize = CGSizeZero;
        _playStart = 0;
    }
    return self;
}

- (void)dealloc {
    [self invalidate];
}

#pragma mark - 公共入口

- (void)invalidate {
    [_lock lock];
    [self resetImageLocked];
    [self resetVideoLocked];
    [_lock unlock];
}

- (nullable CVPixelBufferRef)copyPixelBufferOfSize:(CGSize)size mirrored:(BOOL)mirrored {
    if (size.width < 8 || size.height < 8) size = CGSizeMake(720, 1280);
    // 取偶，避免编码器对奇数尺寸报错
    size.width = ceil(size.width / 2.0) * 2.0;
    size.height = ceil(size.height / 2.0) * 2.0;

    [_lock lock];
    CVPixelBufferRef out = NULL;
    NSInteger kind = [VCConfig shared].materialKind;
    NSString *path = [VCConfig shared].materialPath;

    if (kind == 2 && path.length > 0) {
        CVPixelBufferRef src = [self copyVideoFrameLockedForPath:path];
        if (src) {
            out = [self copyScaledBufferFromBuffer:src size:size mirrored:mirrored];
            CVPixelBufferRelease(src);
        }
    }
    if (!out && kind == 1 && path.length > 0) {
        out = [self copyImageBufferLockedForPath:path size:size mirrored:mirrored];
    }
    if (!out) {
        out = [self copyDemoBufferLockedOfSize:size mirrored:mirrored];
    }
    [_lock unlock];
    return out;
}

- (nullable CMSampleBufferRef)copySampleBufferForOriginal:(nullable CMSampleBufferRef)original
                                                 mirrored:(BOOL)mirrored {
    CGSize size = CGSizeMake(720, 1280);
    CMTime pts = CMTimeMakeWithSeconds(CACurrentMediaTime(), 600);
    CMTime dur = CMTimeMake(1, 30);
    CMVideoFormatDescriptionRef origFormat = NULL;

    if (original) {
        CMVideoFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(original);
        if (fmt) {
            CMVideoDimensions dim = CMVideoFormatDescriptionGetDimensions(fmt);
            if (dim.width > 0 && dim.height > 0) {
                size = CGSizeMake(dim.width, dim.height);
            }
            origFormat = fmt; // 仅借用，不持有
        }
        CMTime oPTS = CMSampleBufferGetPresentationTimeStamp(original);
        if (CMTIME_IS_VALID(oPTS)) pts = oPTS;
        CMTime oDur = CMSampleBufferGetDuration(original);
        if (CMTIME_IS_VALID(oDur) && oDur.value > 0) dur = oDur;
    }

    CVPixelBufferRef px = [self copyPixelBufferOfSize:size mirrored:mirrored];
    if (!px) return NULL;

    CMVideoFormatDescriptionRef fmt = NULL;
    OSStatus st = CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, px, &fmt);
    if (st != noErr || !fmt) {
        CVPixelBufferRelease(px);
        return NULL;
    }

    CMSampleTimingInfo timing;
    timing.presentationTimeStamp = pts;
    timing.duration = dur;
    timing.decodeTimeStamp = kCMTimeInvalid;

    CMSampleBufferRef sbuf = NULL;
    st = CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault,
                                                  px,
                                                  fmt,
                                                  &timing,
                                                  &sbuf);
    CFRelease(fmt);
    CVPixelBufferRelease(px);
    if (st != noErr || !sbuf) return NULL;
    return sbuf;
}

#pragma mark - 缓存清理

- (void)resetImageLocked {
    _imagePath = nil;
    _imageMTime = 0;
    _imageSize = CGSizeZero;
    if (_imageBuffer) { CVPixelBufferRelease(_imageBuffer); _imageBuffer = NULL; }
    _imageBufferSize = CGSizeZero;
}

- (void)resetVideoLocked {
    [_reader cancelReading];
    _reader = nil;
    _output = nil;
    _videoPath = nil;
    _videoMTime = 0;
    _videoPrepared = NO;
    _videoDuration = kCMTimeZero;
    _playStart = 0;
    if (_videoLastFrame) { CVPixelBufferRelease(_videoLastFrame); _videoLastFrame = NULL; }
    _videoLastPTS = kCMTimeInvalid;
}

#pragma mark - 像素缓冲创建 / 绘制

static CVPixelBufferRef VCCreatePixelBuffer(CGSize size, CGContextRef *outCtx) CF_RETURNS_RETAINED;
static CVPixelBufferRef VCCreatePixelBuffer(CGSize size, CGContextRef *outCtx) {
    size_t w = (size_t)MAX(2.0, round(size.width));
    size_t h = (size_t)MAX(2.0, round(size.height));
    NSDictionary *attrs = @{
        (id)kCVPixelBufferIOSurfacePropertiesKey : @{},
        (id)kCVPixelBufferMetalCompatibilityKey : @YES,
    };
    CVPixelBufferRef pb = NULL;
    CVReturn cv = CVPixelBufferCreate(kCFAllocatorDefault, w, h, kVCVPFormat,
                                      (__bridge CFDictionaryRef)attrs, &pb);
    if (cv != kCVReturnSuccess || !pb) return NULL;

    CVPixelBufferLockBaseAddress(pb, 0);
    void *base = CVPixelBufferGetBaseAddress(pb);
    size_t bpr = CVPixelBufferGetBytesPerRow(pb);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(base, w, h, 8, bpr, cs,
                                             kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(cs);
    if (!ctx) {
        CVPixelBufferUnlockBaseAddress(pb, 0);
        CVPixelBufferRelease(pb);
        return NULL;
    }
    // 翻转坐标系：之后按 UIKit 习惯（左上原点）绘制
    CGContextTranslateCTM(ctx, 0, (CGFloat)h);
    CGContextScaleCTM(ctx, 1, -1);
    CGContextSetInterpolationQuality(ctx, kCGInterpolationMedium);
    if (outCtx) *outCtx = ctx; else CGContextRelease(ctx);
    return pb;
}

static void VCReleaseContextForBuffer(CGContextRef ctx, CVPixelBufferRef pb) {
    if (ctx) CGContextRelease(ctx);
    if (pb) CVPixelBufferUnlockBaseAddress(pb, 0);
}

// 在已翻转的 UIKit 坐标系里按 aspect-fill 绘制图片，可选水平镜像
static void VCDrawImageFilled(CGContextRef ctx, CGImageRef img, CGSize dstSize, BOOL mirrored) {
    if (!ctx || !img) return;
    CGFloat iw = (CGFloat)CGImageGetWidth(img);
    CGFloat ih = (CGFloat)CGImageGetHeight(img);
    if (iw < 1 || ih < 1) return;

    CGFloat W = dstSize.width, H = dstSize.height;
    CGFloat scale = MAX(W / iw, H / ih);
    CGFloat rw = iw * scale, rh = ih * scale;
    CGRect rect = CGRectMake((W - rw) / 2.0, (H - rh) / 2.0, rw, rh);

    CGContextSaveGState(ctx);
    if (mirrored) {
        CGContextTranslateCTM(ctx, W, 0);
        CGContextScaleCTM(ctx, -1, 1);
    }
    CGContextDrawImage(ctx, rect, img);
    CGContextRestoreGState(ctx);
}

- (CVPixelBufferRef)copyScaledBufferFromBuffer:(CVPixelBufferRef)src
                                          size:(CGSize)size
                                      mirrored:(BOOL)mirrored CF_RETURNS_RETAINED {
    if (!src) return NULL;
    CGSize srcSize = CGSizeMake(CVPixelBufferGetWidth(src), CVPixelBufferGetHeight(src));
    CVPixelBufferLockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
    void *base = CVPixelBufferGetBaseAddress(src);
    size_t bpr = CVPixelBufferGetBytesPerRow(src);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef srcCtx = CGBitmapContextCreate(base, (size_t)srcSize.width, (size_t)srcSize.height,
                                                8, bpr, cs,
                                                kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(cs);
    CGImageRef img = NULL;
    if (srcCtx) {
        img = CGBitmapContextCreateImage(srcCtx);
        CGContextRelease(srcCtx);
    }
    CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
    if (!img) return NULL;

    CGContextRef ctx = NULL;
    CVPixelBufferRef dst = VCCreatePixelBuffer(size, &ctx);
    if (dst) {
        VCDrawImageFilled(ctx, img, size, mirrored);
        VCReleaseContextForBuffer(ctx, dst);
    }
    CGImageRelease(img);
    return dst;
}

#pragma mark - 图片素材

- (CVPixelBufferRef)copyImageBufferLockedForPath:(NSString *)path
                                             size:(CGSize)size
                                         mirrored:(BOOL)mirrored CF_RETURNS_RETAINED {
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) return NULL;
    NSDictionary *attr = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
    NSTimeInterval mtime = [attr fileModificationDate].timeIntervalSince1970;

    if (![_imagePath isEqualToString:path] || _imageMTime != mtime) {
        [self resetImageLocked];
        _imagePath = path;
        _imageMTime = mtime;
    }

    // 缓存只对「未镜像」且尺寸相同的请求生效；镜像帧按需重绘，开销很小
    if (!mirrored && _imageBuffer && CGSizeEqualToSize(_imageBufferSize, size)) {
        CVPixelBufferRef ret = _imageBuffer;
        CVPixelBufferRetain(ret);
        return ret;
    }

    UIImage *ui = [UIImage imageWithContentsOfFile:path];
    CGImageRef img = ui ? ui.CGImage : NULL;
    if (!img) {
        // 回退到 CGImageSource，兼容部分扩展名/颜色配置
        CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
        if (src) {
            img = CGImageSourceCreateImageAtIndex(src, 0, NULL);
            CFRelease(src);
        }
    }

    CGContextRef ctx = NULL;
    CVPixelBufferRef pb = VCCreatePixelBuffer(size, &ctx);
    if (!pb) { if (img) CGImageRelease(img); return NULL; }
    if (img) {
        VCDrawImageFilled(ctx, img, size, mirrored);
    } else {
        // 文件存在但解码失败：用示例画面兜底，保证画面不是黑的
        [self drawDemoLockedIntoContext:ctx size:size];
    }
    VCReleaseContextForBuffer(ctx, pb);

    if (mirrored) {           // 镜像帧不进缓存，直接返回
        return pb;
    }
    if (_imageBuffer) CVPixelBufferRelease(_imageBuffer);
    _imageBuffer = pb;
    CVPixelBufferRetain(_imageBuffer);
    _imageBufferSize = size;
    return pb;
}

#pragma mark - 内置示例画面

- (void)drawDemoLockedIntoContext:(CGContextRef)ctx size:(CGSize)size {
    CGFloat W = size.width, H = size.height;
    if (!ctx) return;

    // 天空渐变
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGFloat top[4] = {0.36f, 0.62f, 0.92f, 1.0f};
    CGFloat bottom[4] = {0.78f, 0.90f, 0.99f, 1.0f};
    CGColorRef cTop = CGColorCreate(cs, top);
    CGColorRef cBot = CGColorCreate(cs, bottom);
    CFArrayRef colors = CFArrayCreate(kCFAllocatorDefault,
                                      (const void *[]){ (__bridge const void *)cTop, (__bridge const void *)cBot },
                                      2, &kCFTypeArrayCallBacks);
    CGGradientRef grad = CGGradientCreateWithColors(cs, colors, NULL);
    if (grad) {
        CGContextDrawLinearGradient(ctx, grad, CGPointMake(0, 0), CGPointMake(0, H * 0.72), 0);
        CGGradientRelease(grad);
    }
    CFRelease(colors);
    CGColorRelease(cTop);
    CGColorRelease(cBot);
    CGColorSpaceRelease(cs);

    // 太阳
    CGContextSetRGBFillColor(ctx, 1.0, 0.86, 0.35, 1.0);
    CGContextFillEllipseInRect(ctx, CGRectMake(W * 0.66, H * 0.12, W * 0.16, W * 0.16));

    // 远山
    CGContextSetRGBFillColor(ctx, 0.42, 0.58, 0.68, 1.0);
    CGContextMoveToPoint(ctx, 0, H * 0.78);
    CGContextAddLineToPoint(ctx, W * 0.30, H * 0.52);
    CGContextAddLineToPoint(ctx, W * 0.58, H * 0.78);
    CGContextClosePath(ctx);
    CGContextFillPath(ctx);

    CGContextSetRGBFillColor(ctx, 0.30, 0.48, 0.56, 1.0);
    CGContextMoveToPoint(ctx, W * 0.40, H * 0.78);
    CGContextAddLineToPoint(ctx, W * 0.72, H * 0.44);
    CGContextAddLineToPoint(ctx, W, H * 0.72);
    CGContextAddLineToPoint(ctx, W, H * 0.78);
    CGContextClosePath(ctx);
    CGContextFillPath(ctx);

    // 草地
    CGContextSetRGBFillColor(ctx, 0.36, 0.70, 0.42, 1.0);
    CGContextFillRect(ctx, CGRectMake(0, H * 0.76, W, H * 0.24));

    // 小树
    CGContextSetRGBFillColor(ctx, 0.52, 0.36, 0.24, 1.0);
    CGContextFillRect(ctx, CGRectMake(W * 0.20, H * 0.74, W * 0.03, H * 0.10));
    CGContextSetRGBFillColor(ctx, 0.16, 0.56, 0.32, 1.0);
    CGContextFillEllipseInRect(ctx, CGRectMake(W * 0.135, H * 0.62, W * 0.16, H * 0.15));

    // 说明文字：UIKit 文字绘制必须绑定为目标上下文，否则在裸 CGBitmapContext 上不生效
    NSString *text = @"示例取景画面";
    NSDictionary *attrs = @{
        NSFontAttributeName : [UIFont boldSystemFontOfSize:MAX(18.0, W * 0.055)],
        NSForegroundColorAttributeName : [UIColor colorWithWhite:1.0 alpha:0.92],
    };
    CGSize ts = [text sizeWithAttributes:attrs];
    UIGraphicsPushContext(ctx);
    // 当前上下文已翻转（左上原点），文字需要再翻回正立
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, 0, H);
    CGContextScaleCTM(ctx, 1, -1);
    [text drawAtPoint:CGPointMake((W - ts.width) / 2.0, H * 0.88) withAttributes:attrs];
    CGContextRestoreGState(ctx);
    UIGraphicsPopContext();
}

- (CVPixelBufferRef)copyDemoBufferLockedOfSize:(CGSize)size
                                       mirrored:(BOOL)mirrored CF_RETURNS_RETAINED {
    CGContextRef ctx = NULL;
    CVPixelBufferRef pb = VCCreatePixelBuffer(size, &ctx);
    if (!pb) return NULL;
    [self drawDemoLockedIntoContext:ctx size:size];
    if (mirrored) {
        // 示例画面文字镜像会反，不做镜像处理，保持可读
    }
    VCReleaseContextForBuffer(ctx, pb);
    return pb;
}

#pragma mark - 视频素材

- (BOOL)prepareVideoReaderLockedForPath:(NSString *)path {
    if (_reader && _videoPath && [_videoPath isEqualToString:path] && _videoPrepared) return YES;

    [self resetVideoLocked];
    NSURL *url = [NSURL fileURLWithPath:path];
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) return NO;

    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:@{
        AVURLAssetPreferPreciseDurationAndTimingKey : @YES,
    }];
    NSArray<AVAssetTrack *> *tracks = [asset tracksWithMediaType:AVMediaTypeVideo];
    AVAssetTrack *track = tracks.firstObject;
    if (!track) return NO;

    NSError *err = nil;
    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&err];
    if (!reader || err) return NO;

    NSDictionary *settings = @{
        (id)kCVPixelBufferPixelFormatTypeKey : @(kVCVPFormat),
        (id)kCVPixelBufferIOSurfacePropertiesKey : @{},
    };
    AVAssetReaderTrackOutput *output = [[AVAssetReaderTrackOutput alloc] initWithTrack:track
                                                                            outputSettings:settings];
    output.alwaysCopiesSampleData = NO;
    if (![reader canAddOutput:output]) return NO;
    [reader addOutput:output];
    if (![reader startReading]) return NO;

    _reader = reader;
    _output = output;
    _videoPath = path;
    NSDictionary *attr = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
    _videoMTime = [attr fileModificationDate].timeIntervalSince1970;
    _videoDuration = asset.duration;
    _videoPrepared = YES;
    _playStart = 0;
    _videoLastPTS = kCMTimeInvalid;
    if (_videoLastFrame) { CVPixelBufferRelease(_videoLastFrame); _videoLastFrame = NULL; }
    return YES;
}

// 按墙上时间取当前应显示的视频帧，读到结尾自动从头循环
- (CVPixelBufferRef)copyVideoFrameLockedForPath:(NSString *)path CF_RETURNS_RETAINED {
    if (![self prepareVideoReaderLockedForPath:path]) return NULL;

    if (_playStart <= 0) _playStart = CACurrentMediaTime();
    CFTimeInterval elapsed = CACurrentMediaTime() - _playStart;
    double durSec = CMTIME_IS_VALID(_videoDuration) ? CMTimeGetSeconds(_videoDuration) : 0.0;
    if (!(durSec > 0.05)) durSec = 0.05;

    CMTime target = CMTimeMakeWithSeconds(fmod(elapsed, durSec), 600);
    // latest 始终持有 +1 引用，最终作为返回值交给调用方
    CVPixelBufferRef latest = NULL;

    // 先以「上一帧」作为兜底，避免本次循环一帧未取到时黑屏
    if (_videoLastFrame) {
        latest = (CVPixelBufferRef)CVPixelBufferRetain(_videoLastFrame);
    }

    // 最多读 240 帧，防止长 GOP/异常时间戳造成卡顿
    for (int i = 0; i < 240; i++) {
        CMSampleBufferRef sbuf = [_output copyNextSampleBuffer];
        if (!sbuf) {
            // 读到结尾：销毁读取器，从头循环
            [_reader cancelReading];
            _reader = nil; _output = nil; _videoPrepared = NO;
            _playStart = CACurrentMediaTime();
            _videoLastPTS = kCMTimeInvalid;
            if (![self prepareVideoReaderLockedForPath:path]) {
                // 重新打开失败：若手里还有上一帧就照常返回，否则返回 NULL
                if (latest) { CVPixelBufferRelease(latest); latest = NULL; }
                return NULL;
            }
            // latest 仍额外持有一份引用，即使 _videoLastFrame 在 resetVideoLocked 中被释放也安全
            break;
        }
        CMTime pts = CMSampleBufferGetPresentationTimeStamp(sbuf);
        CVPixelBufferRef px = CMSampleBufferGetImageBuffer(sbuf);
        BOOL reached = (CMTIME_IS_VALID(pts) && CMTimeCompare(pts, target) >= 0);
        if (px) {
            CVPixelBufferRetain(px);
            if (latest) CVPixelBufferRelease(latest);
            latest = px;
            _videoLastPTS = pts;
        }
        CFRelease(sbuf);
        if (reached) break;
    }

    // 把本次选中的帧同步为缓存：旧值释放、新值另持一份引用，避免悬垂指针与泄漏
    if (latest && _videoLastFrame != latest) {
        if (_videoLastFrame) CVPixelBufferRelease(_videoLastFrame);
        _videoLastFrame = (CVPixelBufferRef)CVPixelBufferRetain(latest);
    }
    return latest;
}

@end
