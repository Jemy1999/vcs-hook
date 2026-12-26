#import "VCConfig.h"

static NSString *const kVCKeyEnabled = @"vcshook_enabled";
static NSString *const kVCKeyShowButton = @"vcshook_show_button";
static NSString *const kVCKeyMaterialPath = @"vcshook_material_path";

// 素材图片最长边上限，避免超大图撑爆内存
static const CGFloat kVCAdoptMaxEdge = 1920.0;

@interface VCConfig ()
@property (nonatomic, copy, readwrite) NSString *materialDirectory;
@end

@implementation VCConfig

+ (instancetype)shared {
    static VCConfig *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[self alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        NSFileManager *fm = [NSFileManager defaultManager];
        _materialDirectory = [NSTemporaryDirectory() stringByAppendingPathComponent:@"vcshook"];
        if (![fm fileExistsAtPath:_materialDirectory]) {
            [fm createDirectoryAtPath:_materialDirectory
          withIntermediateDirectories:YES
                           attributes:nil
                                error:nil];
        }
    }
    return self;
}

#pragma mark - 开关

- (BOOL)enabled {
    NSNumber *n = [[NSUserDefaults standardUserDefaults] objectForKey:kVCKeyEnabled];
    if (n == nil) {
        return YES; // 注入后默认生效
    }
    return [n boolValue];
}

- (void)setEnabled:(BOOL)enabled {
    [[NSUserDefaults standardUserDefaults] setBool:enabled forKey:kVCKeyEnabled];
}

- (BOOL)showFloatingButton {
    NSNumber *n = [[NSUserDefaults standardUserDefaults] objectForKey:kVCKeyShowButton];
    if (n == nil) {
        return YES;
    }
    return [n boolValue];
}

- (void)setShowFloatingButton:(BOOL)showFloatingButton {
    [[NSUserDefaults standardUserDefaults] setBool:showFloatingButton forKey:kVCKeyShowButton];
}

#pragma mark - 素材

- (NSString *)materialPath {
    NSString *p = [[NSUserDefaults standardUserDefaults] stringForKey:kVCKeyMaterialPath];
    if (p.length == 0) {
        return nil;
    }
    if (![[NSFileManager defaultManager] fileExistsAtPath:p]) {
        return nil;
    }
    return p;
}

- (void)setMaterialPath:(NSString *)materialPath {
    if (materialPath.length == 0) {
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:kVCKeyMaterialPath];
    } else {
        [[NSUserDefaults standardUserDefaults] setObject:materialPath forKey:kVCKeyMaterialPath];
    }
}

- (NSInteger)materialKind {
    NSString *p = self.materialPath;
    if (p == nil) {
        return 0;
    }
    NSString *ext = p.pathExtension.lowercaseString;
    if ([ext isEqualToString:@"mp4"] ||
        [ext isEqualToString:@"mov"] ||
        [ext isEqualToString:@"m4v"]) {
        return 2;
    }
    return 1;
}

- (NSString *)uniquePathWithExt:(NSString *)ext {
    NSString *name = [NSString stringWithFormat:@"mat_%.0f.%@",
                      CACurrentMediaTime() * 1000.0, ext];
    return [self.materialDirectory stringByAppendingPathComponent:name];
}

// 把 UIImage 规整为正向、限长边的位图
- (UIImage *)normalizedImage:(UIImage *)image {
    CGSize size = image.size;
    if (size.width <= 0 || size.height <= 0) {
        return image;
    }
    CGFloat maxEdge = MAX(size.width, size.height);
    CGFloat scale = 1.0;
    if (maxEdge > kVCAdoptMaxEdge) {
        scale = kVCAdoptMaxEdge / maxEdge;
    }
    CGSize target = CGSizeMake(floor(size.width * scale), floor(size.height * scale));
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 1.0;
    fmt.opaque = YES;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:target format:fmt];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [image drawInRect:CGRectMake(0, 0, target.width, target.height)];
    }];
}

- (NSString *)adoptImage:(UIImage *)image {
    if (image == nil) {
        return nil;
    }
    UIImage *normalized = [self normalizedImage:image];
    NSData *data = UIImageJPEGRepresentation(normalized, 0.92);
    if (data == nil) {
        return nil;
    }
    NSString *path = [self uniquePathWithExt:@"jpg"];
    if (![data writeToFile:path atomically:YES]) {
        return nil;
    }
    [self removePreviousMaterialIfNeeded];
    self.materialPath = path;
    return path;
}

- (NSString *)adoptVideoAtURL:(NSURL *)url error:(NSError **)error {
    if (url == nil) {
        return nil;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *ext = url.pathExtension.lowercaseString;
    if (ext.length == 0) {
        ext = @"mp4";
    }
    NSString *dst = [self uniquePathWithExt:ext];
    NSError *copyErr = nil;
    BOOL ok = [fm copyItemAtURL:url toURL:[NSURL fileURLWithPath:dst] error:&copyErr];
    if (!ok) {
        if (error) {
            *error = copyErr;
        }
        return nil;
    }
    [self removePreviousMaterialIfNeeded];
    self.materialPath = dst;
    return dst;
}

- (void)removePreviousMaterialIfNeeded {
    NSString *old = self.materialPath;
    if (old.length > 0) {
        [[NSFileManager defaultManager] removeItemAtPath:old error:nil];
    }
}

- (void)clearMaterial {
    [self removePreviousMaterialIfNeeded];
    self.materialPath = nil;
    // 目录里可能残留上次替换掉的素材，一并清掉
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:self.materialDirectory error:nil];
    for (NSString *item in items) {
        if ([item hasPrefix:@"mat_"]) {
            [fm removeItemAtPath:[self.materialDirectory stringByAppendingPathComponent:item] error:nil];
        }
    }
}

@end
