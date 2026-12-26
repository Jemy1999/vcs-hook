// VCHook.m —— 注入 dylib 的钩子层（MRC，手动引用计数）
// 职责：
//   1. swizzle AVCaptureVideoDataOutput 的采样回调，把真实帧替换成虚拟帧；
//   2. 给 AVCaptureVideoPreviewLayer 叠加一层虚拟画面（预览层直接出图，不走采样回调）；
//   3. 检测素材文件变化并刷新帧源缓存；
//   4. 可选悬浮球（点按切换开关，长按从相册选图）。

#import "VCHook.h"
#import "VCConfig.h"
#import "VCFrameSource.h"
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <sys/stat.h>
#import <CoreServices/CoreServices.h>
#if __IPHONE_OS_VERSION_MAX_ALLOWED >= 140000
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#endif

// 相册选择器用的媒体类型标识。
// iOS 14+ 走 UniformTypeIdentifiers 的 UTTypeImage/UTTypeMovie；
// 低版本 SDK 编译时退回 CoreServices 的 kUTTypeImage/kUTTypeMovie，保证能编过。
static NSString *VCImageMediaType(void) {
#if __IPHONE_OS_VERSION_MAX_ALLOWED >= 140000
    if (@available(iOS 14.0, *)) {
        return UTTypeImage.identifier;
    }
#endif
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    return (NSString *)kUTTypeImage;
#pragma clang diagnostic pop
}

static NSString *VCMovieMediaType(void) {
#if __IPHONE_OS_VERSION_MAX_ALLOWED >= 140000
    if (@available(iOS 14.0, *)) {
        return UTTypeMovie.identifier;
    }
#endif
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    return (NSString *)kUTTypeMovie;
#pragma clang diagnostic pop
}

// ---------------------------------------------------------------------------
// swizzle 工具
// ---------------------------------------------------------------------------

static void VCSwizzleInstanceMethod(Class cls, SEL origSel, SEL newSel) {
    if (!cls) return;
    Method origMethod = class_getInstanceMethod(cls, origSel);
    Method newMethod = class_getInstanceMethod(cls, newSel);
    if (!origMethod || !newMethod) return;
    BOOL didAdd = class_addMethod(cls, origSel,
                                  method_getImplementation(newMethod),
                                  method_getTypeEncoding(newMethod));
    if (didAdd) {
        // 原类没有实现 origSel（来自父类），把 origMethod 挪到 newSel
        class_replaceMethod(cls, newSel,
                            method_getImplementation(origMethod),
                            method_getTypeEncoding(origMethod));
    } else {
        method_exchangeImplementations(origMethod, newMethod);
    }
}

// ---------------------------------------------------------------------------
// 采样代理转发器
// ---------------------------------------------------------------------------

@interface VCHookProxy : NSObject <AVCaptureVideoDataOutputSampleBufferDelegate> {
    // MRC 文件不能用 __weak；原 delegate 的生命周期由宿主保证（输出对象持有我，
    // 我仅做不持有的转发，避免与宿主形成 retain cycle）。
    __unsafe_unretained id<AVCaptureVideoDataOutputSampleBufferDelegate> _originalDelegate;
}
- (void)setOriginalDelegate:(id<AVCaptureVideoDataOutputSampleBufferDelegate>)delegate;
- (id<AVCaptureVideoDataOutputSampleBufferDelegate>)originalDelegate;
@end

@implementation VCHookProxy

- (void)setOriginalDelegate:(id<AVCaptureVideoDataOutputSampleBufferDelegate>)delegate {
    _originalDelegate = delegate;
}

- (id<AVCaptureVideoDataOutputSampleBufferDelegate>)originalDelegate {
    return _originalDelegate;
}

- (void)captureOutput:(AVCaptureOutput *)output
didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
       fromConnection:(AVCaptureConnection *)connection {
    id<AVCaptureVideoDataOutputSampleBufferDelegate> target = _originalDelegate;
    if (!target) return;

    CMSampleBufferRef fake = NULL;
    if ([VCConfig shared].enabled) {
        [[VCHook shared] refreshMaterialIfNeeded];
        BOOL mirrored = connection.videoMirrored;
        fake = [[VCFrameSource shared] copySampleBufferForOriginal:sampleBuffer mirrored:mirrored];
    }

    if (fake) {
        if ([target respondsToSelector:@selector(captureOutput:didOutputSampleBuffer:fromConnection:)]) {
            [target captureOutput:output didOutputSampleBuffer:fake fromConnection:connection];
        }
        CFRelease(fake);
    } else {
        if ([target respondsToSelector:@selector(captureOutput:didOutputSampleBuffer:fromConnection:)]) {
            [target captureOutput:output didOutputSampleBuffer:sampleBuffer fromConnection:connection];
        }
    }
}

- (void)captureOutput:(AVCaptureOutput *)output
 didDropSampleBuffer:(CMSampleBufferRef)sampleBuffer
       fromConnection:(AVCaptureConnection *)connection {
    id<AVCaptureVideoDataOutputSampleBufferDelegate> target = _originalDelegate;
    if ([target respondsToSelector:@selector(captureOutput:didDropSampleBuffer:fromConnection:)]) {
        [target captureOutput:output didDropSampleBuffer:sampleBuffer fromConnection:connection];
    }
}

- (BOOL)respondsToSelector:(SEL)aSelector {
    if ([super respondsToSelector:aSelector]) return YES;
    return [_originalDelegate respondsToSelector:aSelector];
}

- (id)forwardingTargetForSelector:(SEL)aSelector {
    if ([_originalDelegate respondsToSelector:aSelector]) return _originalDelegate;
    return [super forwardingTargetForSelector:aSelector];
}

@end

// ---------------------------------------------------------------------------
// 钩子主体
// ---------------------------------------------------------------------------

static const void *kVCProxyAssocKey = &kVCProxyAssocKey;
static const void *kVCOverlayAssocKey = &kVCOverlayAssocKey;

@interface VCHook () <UIImagePickerControllerDelegate, UINavigationControllerDelegate> {
    BOOL _installed;
    BOOL _hasMaterialSnapshot;
    NSString *_lastMaterialPath;
    NSTimeInterval _lastMaterialMTime;
    NSInteger _lastMaterialKind;
    CFTimeInterval _lastMaterialCheck;

    NSHashTable *_overlayLayers;   // 弱引用，元素为挂在预览层上的 CALayer
    dispatch_source_t _overlayTimer;
    UIWindow *_floatingWindow;
    UIButton *_floatingButton;
    BOOL _suppressTap;             // 拖动过悬浮球后抑制这一次点按
}
@end

@implementation VCHook

+ (instancetype)shared {
    static VCHook *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[VCHook alloc] init];
    });
    return instance;
}

+ (void)load {
    // dylib 被 dyld 加载后立即安装钩子，尽量早于宿主创建 AVCaptureSession
    [[VCHook shared] installHooks];
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _overlayLayers = [[NSHashTable weakObjectsHashTable] retain];
    }
    return self;
}

- (void)dealloc {
    if (_overlayTimer) {
        dispatch_source_cancel(_overlayTimer);
        dispatch_release(_overlayTimer);
        _overlayTimer = NULL;
    }
    [_overlayLayers release];
    [_lastMaterialPath release];
    [_floatingWindow release];
    [_floatingButton release];
    [super dealloc];
}

// --- 安装钩子 ---------------------------------------------------------------

- (void)installHooks {
    @synchronized (self) {
        if (_installed) return;
        _installed = YES;

        Class outputCls = NSClassFromString(@"AVCaptureVideoDataOutput");
        if (outputCls) {
            VCSwizzleInstanceMethod(outputCls,
                                    @selector(setSampleBufferDelegate:queue:),
                                    @selector(vc_setSampleBufferDelegate:queue:));
        }

        Class previewCls = NSClassFromString(@"AVCaptureVideoPreviewLayer");
        if (previewCls) {
            // 预览层直接接收 session 的输出，不经过 sampleBufferDelegate，
            // 因此在布局时给它挂一层虚拟画面叠加层。
            VCSwizzleInstanceMethod(previewCls,
                                    @selector(layoutSublayers),
                                    @selector(vc_layoutSublayers));
            VCSwizzleInstanceMethod(previewCls,
                                    @selector(setFrame:),
                                    @selector(vc_setFrame:));
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            [self syncFloatingButton];
        });
    }
}

// --- 素材变更检测 -----------------------------------------------------------

- (void)refreshMaterialIfNeeded {
    CFTimeInterval now = CACurrentMediaTime();
    if (now - _lastMaterialCheck < 1.0 && _hasMaterialSnapshot) return;

    @synchronized (self) {
        if (now - _lastMaterialCheck < 1.0 && _hasMaterialSnapshot) return;
        _lastMaterialCheck = now;

        VCConfig *cfg = [VCConfig shared];
        NSString *path = cfg.materialPath;
        NSInteger kind = cfg.materialKind;
        NSTimeInterval mtime = 0;
        if (path.length > 0) {
            struct stat st;
            if (stat([path fileSystemRepresentation], &st) == 0) {
                mtime = (NSTimeInterval)st.st_mtime;
            }
        }

        BOOL changed = !_hasMaterialSnapshot
            || kind != _lastMaterialKind
            || mtime != _lastMaterialMTime
            || ((path == nil) != (_lastMaterialPath == nil))
            || (path && ![_lastMaterialPath isEqualToString:path]);

        if (changed) {
            _hasMaterialSnapshot = YES;
            _lastMaterialKind = kind;
            _lastMaterialMTime = mtime;
            [_lastMaterialPath release];
            _lastMaterialPath = [path copy];
            [[VCFrameSource shared] invalidate];
        }
    }
}

// --- 预览层叠加层 -----------------------------------------------------------

- (void)attachOverlayToPreviewLayer:(CALayer *)previewLayer {
    if (!previewLayer) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self attachOverlayToPreviewLayer:previewLayer];
        });
        return;
    }

    CALayer *overlay = objc_getAssociatedObject(previewLayer, kVCOverlayAssocKey);
    if (overlay) {
        // 已挂过：宿主可能重建了子层，补挂并同步尺寸
        if (overlay.superlayer != previewLayer) {
            [previewLayer addSublayer:overlay];
        }
        overlay.frame = previewLayer.bounds;
        [_overlayLayers addObject:overlay];
        [self startOverlayTimerIfNeeded];
        return;
    }

    overlay = [CALayer layer];
    overlay.name = @"vcshook.overlay";
    overlay.backgroundColor = [UIColor blackColor].CGColor;
    overlay.contentsGravity = kCAGravityResizeAspectFill;
    overlay.masksToBounds = YES;
    overlay.zPosition = 1000.0f;
    overlay.frame = previewLayer.bounds;
    [previewLayer addSublayer:overlay];
    objc_setAssociatedObject(previewLayer, kVCOverlayAssocKey, overlay,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [_overlayLayers addObject:overlay];
    [self startOverlayTimerIfNeeded];
    [self tickOverlay];
}

- (void)startOverlayTimerIfNeeded {
    if (_overlayTimer) return;
    _overlayTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                           dispatch_get_main_queue());
    if (!_overlayTimer) return;
    uint64_t interval = (uint64_t)(NSEC_PER_SEC / 30.0);
    dispatch_source_set_timer(_overlayTimer,
                              dispatch_time(DISPATCH_TIME_NOW, 0),
                              interval, interval / 2);
    dispatch_source_set_event_handler(_overlayTimer, ^{
        [self tickOverlay];
    });
    dispatch_resume(_overlayTimer);
}

- (void)stopOverlayTimer {
    if (!_overlayTimer) return;
    dispatch_source_cancel(_overlayTimer);
    dispatch_release(_overlayTimer);
    _overlayTimer = NULL;
}

- (void)tickOverlay {
    // 定时器在主队列，天然在主线程
    NSArray *layers = [[_overlayLayers allObjects] retain];
    if (layers.count == 0) {
        [layers release];
        [self stopOverlayTimer];
        return;
    }

    BOOL enabled = [VCConfig shared].enabled;
    if (enabled) {
        [self refreshMaterialIfNeeded];
    }

    BOOL anyAttached = NO;
    for (CALayer *layer in layers) {
        if (layer.superlayer == nil) {
            [_overlayLayers removeObject:layer];
            continue;
        }
        anyAttached = YES;
        if (!enabled) {
            layer.contents = nil;
            layer.hidden = YES;
            continue;
        }
        layer.hidden = NO;
        CGSize bounds = layer.bounds.size;
        CGFloat scale = layer.contentsScale > 0 ? layer.contentsScale : 2.0;
        CGSize pixelSize = CGSizeMake(bounds.width * scale, bounds.height * scale);
        if (pixelSize.width < 8 || pixelSize.height < 8) continue;

        CVPixelBufferRef buffer = [[VCFrameSource shared] copyPixelBufferOfSize:pixelSize
                                                                      mirrored:NO];
        if (buffer) {
            layer.contents = (id)buffer;
            CVPixelBufferRelease(buffer);
        }
    }
    [layers release];

    if (!anyAttached) {
        [self stopOverlayTimer];
    }
}

// --- 悬浮球 -----------------------------------------------------------------

- (void)syncFloatingButton {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self syncFloatingButton];
        });
        return;
    }
    if (![VCConfig shared].showFloatingButton) {
        _floatingWindow.hidden = YES;
        return;
    }
    if (!_floatingWindow) {
        [self buildFloatingWindow];
    }
    _floatingWindow.hidden = NO;
    [self updateFloatingButtonAppearance];
}

- (void)buildFloatingWindow {
    CGRect screenBounds = [UIScreen mainScreen].bounds;
    UIWindow *window = nil;
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            if (scene.activationState != UISceneActivationStateForegroundActive) continue;
            window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
            break;
        }
    }
    if (window) {
        window.frame = screenBounds;
    } else {
        window = [[UIWindow alloc] initWithFrame:screenBounds];
    }
    window.backgroundColor = [UIColor clearColor];
    window.windowLevel = UIWindowLevelAlert + 100.0;
    window.hidden = YES;

    // 透传触控：根控制器只用来承载相册选择器的 present，不拦截宿主手势
    UIViewController *root = [[UIViewController alloc] init];
    root.view.backgroundColor = [UIColor clearColor];
    root.view.userInteractionEnabled = NO;
    window.rootViewController = root;
    [root release];

    UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
    button.frame = CGRectMake(24.0, 120.0, 56.0, 56.0);
    button.layer.cornerRadius = 28.0;
    button.layer.masksToBounds = YES;
    button.layer.borderWidth = 1.5;
    button.layer.borderColor = [UIColor whiteColor].CGColor;
    button.titleLabel.font = [UIFont boldSystemFontOfSize:15.0];
    button.titleLabel.adjustsFontSizeToFitWidth = YES;
    [button addTarget:self
               action:@selector(onButtonTap)
     forControlEvents:UIControlEventTouchUpInside];

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self
                                                                          action:@selector(handlePan:)];
    [button addGestureRecognizer:pan];
    [pan release];

    UILongPressGestureRecognizer *press = [[UILongPressGestureRecognizer alloc] initWithTarget:self
                                                                                        action:@selector(handleLongPress:)];
    press.minimumPressDuration = 0.6;
    [button addGestureRecognizer:press];
    [press release];

    _floatingWindow = window;   // 持有 window 的一次 +1
    _floatingButton = [button retain];
    [window addSubview:button];
    [window bringSubviewToFront:button];
    [self updateFloatingButtonAppearance];
}

- (void)updateFloatingButtonAppearance {
    if (!_floatingButton) return;
    BOOL enabled = [VCConfig shared].enabled;
    if (enabled) {
        _floatingButton.backgroundColor = [UIColor colorWithRed:1.0 green:0.45 blue:0.1 alpha:0.92];
        [_floatingButton setTitle:@"虚拟" forState:UIControlStateNormal];
    } else {
        _floatingButton.backgroundColor = [UIColor colorWithWhite:0.25 alpha:0.85];
        [_floatingButton setTitle:@"真实" forState:UIControlStateNormal];
    }
    [_floatingButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
}

- (void)onButtonTap {
    if (_suppressTap) {   // 刚拖过位置，不当成一次点按
        _suppressTap = NO;
        return;
    }
    VCConfig *cfg = [VCConfig shared];
    cfg.enabled = !cfg.enabled;
    if (cfg.enabled) {
        _lastMaterialCheck = 0;
        [self refreshMaterialIfNeeded];
    }
    [self updateFloatingButtonAppearance];
}

- (void)handlePan:(UIPanGestureRecognizer *)pan {
    UIView *view = pan.view;
    UIView *parent = view.superview;
    if (!parent) return;
    CGPoint translation = [pan translationInView:parent];
    if (pan.state == UIGestureRecognizerStateBegan) {
        _suppressTap = NO;
    }
    if (pan.state == UIGestureRecognizerStateChanged || pan.state == UIGestureRecognizerStateEnded) {
        if (fabs(translation.x) > 3.0 || fabs(translation.y) > 3.0) {
            _suppressTap = YES;
        }
    }
    if (pan.state == UIGestureRecognizerStateEnded || pan.state == UIGestureRecognizerStateCancelled) {
        // 结束后让下一次触摸重新判断，避免持续吞掉点按
        if (pan.state == UIGestureRecognizerStateCancelled) _suppressTap = NO;
    }
    view.center = CGPointMake(view.center.x + translation.x, view.center.y + translation.y);
    [pan setTranslation:CGPointZero inView:parent];
}

- (void)handleLongPress:(UILongPressGestureRecognizer *)press {
    if (press.state != UIGestureRecognizerStateBegan) return;
    [self presentMaterialPicker];
}

- (void)presentMaterialPicker {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self presentMaterialPicker];
        });
        return;
    }
    UIViewController *root = _floatingWindow.rootViewController;
    if (!root || root.presentedViewController) return;
    if (![UIImagePickerController isSourceTypeAvailable:UIImagePickerControllerSourceTypePhotoLibrary]) return;

    UIImagePickerController *picker = [[UIImagePickerController alloc] init];
    picker.sourceType = UIImagePickerControllerSourceTypePhotoLibrary;
    picker.mediaTypes = @[VCImageMediaType(), VCMovieMediaType()];
    picker.allowsEditing = NO;
    picker.delegate = self;
    [root presentViewController:picker animated:YES completion:nil];
    [picker release];
}

- (void)imagePickerController:(UIImagePickerController *)picker
didFinishPickingMediaWithInfo:(NSDictionary<UIImagePickerControllerInfoKey, id> *)info {
    NSString *mediaType = info[UIImagePickerControllerMediaType];
    VCConfig *cfg = [VCConfig shared];
    if ([mediaType isEqualToString:VCImageMediaType()]) {
        UIImage *image = info[UIImagePickerControllerOriginalImage];
        if ([image isKindOfClass:[UIImage class]]) {
            [cfg adoptImage:image];
        }
    } else if ([mediaType isEqualToString:VCMovieMediaType()]) {
        NSURL *url = info[UIImagePickerControllerMediaURL];
        if ([url isKindOfClass:[NSURL class]]) {
            NSError *error = nil;
            if (![cfg adoptVideoAtURL:url error:&error]) {
                NSLog(@"[VCShook] 导入视频失败: %@", error);
            }
        }
    }
    _lastMaterialCheck = 0;   // 绕过 1 秒节流，立刻让新素材生效
    [self refreshMaterialIfNeeded];
    [picker dismissViewControllerAnimated:YES completion:nil];
}

- (void)imagePickerControllerDidCancel:(UIImagePickerController *)picker {
    [picker dismissViewControllerAnimated:YES completion:nil];
}

@end

// ---------------------------------------------------------------------------
// 类别：替身方法必须定义在对应类上，swizzle 才能把原实现换到替身 selector
// ---------------------------------------------------------------------------

@implementation AVCaptureVideoDataOutput (VCHook)

- (void)vc_setSampleBufferDelegate:(id<AVCaptureVideoDataOutputSampleBufferDelegate>)delegate
                             queue:(dispatch_queue_t)queue {
    if (delegate == nil || [delegate isKindOfClass:[VCHookProxy class]]) {
        if (delegate == nil) {
            objc_setAssociatedObject(self, kVCProxyAssocKey, nil,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        [self vc_setSampleBufferDelegate:delegate queue:queue];
        return;
    }

    VCHookProxy *proxy = objc_getAssociatedObject(self, kVCProxyAssocKey);
    if (!proxy) {
        proxy = [[VCHookProxy alloc] init];
        objc_setAssociatedObject(self, kVCProxyAssocKey, proxy,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [proxy release];
    }
    [proxy setOriginalDelegate:delegate];
    [self vc_setSampleBufferDelegate:proxy queue:queue];
}

@end

@implementation AVCaptureVideoPreviewLayer (VCHook)

- (void)vc_setFrame:(CGRect)frame {
    [self vc_setFrame:frame];
    [[VCHook shared] attachOverlayToPreviewLayer:self];
}

- (void)vc_layoutSublayers {
    [self vc_layoutSublayers];
    [[VCHook shared] attachOverlayToPreviewLayer:self];
}

@end
