#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// 虚拟相机开关与素材配置（存放在宿主 App 的 NSUserDefaults 里，随 App 沙盒走）
@interface VCConfig : NSObject

+ (instancetype)shared;

// 总开关：YES = 用素材帧替换相机画面；NO = 放行真实相机（透传）
@property (nonatomic, assign) BOOL enabled;

// 是否显示悬浮球（默认 YES，设为 NO 后需重进 App 才能恢复，谨慎）
@property (nonatomic, assign) BOOL showFloatingButton;

// 当前素材文件路径（图片或视频），nil 表示使用内置示例画面
@property (nonatomic, copy, nullable) NSString *materialPath;

// 素材目录：<tmp>/vcshook/
@property (nonatomic, copy, readonly) NSString *materialDirectory;

// 素材类型：0 示例 / 1 图片 / 2 视频
@property (nonatomic, assign, readonly) NSInteger materialKind;

// 保存新素材：把 picker 给的临时 URL 复制进素材目录并设为当前素材
- (nullable NSString *)adoptImage:(UIImage *)image;
- (nullable NSString *)adoptVideoAtURL:(NSURL *)url error:(NSError **)error;

// 清空素材，回到内置示例画面
- (void)clearMaterial;

@end

NS_ASSUME_NONNULL_END
