# 易教虚拟相机 · HookDylib

让 **微信 / 钉钉** 等 App 在调用相机时，预览画面变成你从相册选的照片或视频。

> 适用设备：已安装 **TrollStore** 的 iPhone（iOS 14.0 – 16.6.1 / 17.0，arm64 / arm64e）
> 覆盖范围：**仅预览画面**（`AVCaptureVideoPreviewLayer` 叠加层 + `AVCaptureVideoDataOutput` 采样缓冲）。

---

## 一、原理（为什么必须走注入）

iOS 系统没有任何向第三方 App 注册"虚拟摄像头"的公开接口，所以只能把代码注入到宿主 App 进程内部，在它创建相机预览时动手脚：

| 时机 | Hook 点 | 作用 |
| --- | --- | --- |
| 预览层布局 | `AVCaptureVideoPreviewLayer` 的 `layoutSublayers` / `setFrame:` | 给预览层叠加一个 `CALayer`（`zPosition = 1000`），用 30fps 主队列定时器把素材帧塞进 `layer.contents` |
| 视频流输出 | `AVCaptureVideoDataOutput` 的 `setSampleBufferDelegate:queue:` | 用一个 `VCHookProxy` 包住原 delegate，回传前把 `CMSampleBufferRef` 换成素材帧 |
| 悬浮球 | 最高层级透明 `UIWindow`（`UIWindowLevelAlert + 100`） | 点按切换「虚拟 / 真实」，拖动移位，长按 0.6 秒从相册选素材 |

素材保存在 `<宿主 App>/tmp/vcshook/`，开关状态存在 `NSUserDefaults`（键 `vcshook_enabled`、`vcshook_show_button`、`vcshook_material_path`），默认开启、默认显示悬浮球。

## 二、目录结构

```
HookDylib/
├── VCConfig.h / VCConfig.m         配置与素材入库（图片压缩到 JPEG 0.92、最长边 ≤1920；视频原样拷贝）
├── VCFrameSource.h / VCFrameSource.m  帧源：图片解码缓存 + AVAssetReader 按墙上时间循环取帧 + CMSampleBuffer 封装
├── VCHook.h / VCHook.m             注入入口：swizzle、预览层叠加、悬浮球、相册选择、素材变更检测
├── build.sh                        macOS 一键编译（arm64 + arm64e → lipo → ldid 签名）
└── README-Hook.md                  本文档
```

全工程是 **MRC（手动引用计数）**，`build.sh` 里显式传 `-fno-objc-arc`，不要改成 ARC。

## 三、环境准备

1. 一台 **macOS** 电脑，安装 Xcode 或至少 Command Line Tools（提供 `xcrun clang`、`lipo`、`otool`、`codesign`）。
2. **ldid**（推荐，TrollStore 生态标准签名工具）：`brew install ldid`，或从 Procursus 源安装；没有也能用 `codesign -s -` 兜底。
3. iPhone 已通过 **TrollStore** 安装，并确认能打开 TrollStore。
4. **砸壳后的** 微信 / 钉钉 IPA（App Store 原版带 FairPlay 加密，直接注入无法运行）。获取途径自备（如 TrollStore 生态常用的砸壳工具），**不要在公开渠道传播砸壳包**。
5. 可选：`insert_dylib`（手写注入用）或 **TrollFools**（图形化注入，最省事）。

## 四、编译

```bash
cd HookDylib
chmod +x build.sh
./build.sh
```

产物：`HookDylib/build/libvcshook.dylib`

脚本会依次输出架构（`arm64 arm64e`）、依赖库（`otool -L`）和导出的 `VCHook` 符号。链接的框架：`Foundation`、`UIKit`、`AVFoundation`、`CoreMedia`、`CoreVideo`、`QuartzCore`、`ImageIO`、`CoreServices`、`MobileCoreServices`；iOS 14+ SDK 自动追加 `UniformTypeIdentifiers`。

> 最低系统版本 `-miphoneos-version-min=14.0`，与 TrollStore 支持范围一致。
> `install_name` 为 `@executable_path/libvcshook.dylib`：注入后 dylib 要放在 `.app` 根目录、和主二进制同级。

## 五、注入宿主 App

### 方法 A：TrollFools（推荐，免命令行）

1. iPhone 上用 TrollStore 安装 **TrollFools**。
2. 把 `libvcshook.dylib` 传到手机（隔空投送 / 文件 App / 网盘均可）。
3. 打开 TrollFools，选择已安装的**微信**（或钉钉）→ 「注入」→ 选中 `libvcshook.dylib`。
4. 等 TrollFools 提示完成后，直接从桌面启动微信即可。

TrollFools 会自己处理签名与加载命令；若它提示放到 `Frameworks/` 下，请按其默认行为执行，不必手动改。

### 方法 B：insert_dylib + ldid（手动注入 IPA）

```bash
# 1. 解压砸壳 IPA
unzip WeChat.decrypted.ipa -d wechat_payload
APP="wechat_payload/Payload/WeChat.app"

# 2. 拷贝 dylib 到 .app 根目录（与可执行文件同级）
cp HookDylib/build/libvcshook.dylib "$APP/libvcshook.dylib"

# 3. 给主二进制加上 LC_LOAD_DYLIB
insert_dylib --strip-codesig --inplace \
  "@executable_path/libvcshook.dylib" \
  "$APP/WeChat"

# 4. 对所有 Mach-O 重新伪签名（主二进制 + dylib + 扩展/插件）
find "$APP" -type f -perm +111 -exec ldid -S {} \;
# 或简单起见：find "$APP" -name "*.dylib" -o -name "*.framework" ... 逐个 ldid -S

# 5. 重新打包
cd wechat_payload && zip -qry ../WeChat.vcshook.ipa Payload
```

钉钉同理：可执行文件为 `Payload/DingTalk.app/DingTalk`，`install_name` 路径一致。

> `insert_dylib` 的 `--strip-codesig` 会去掉原签名段，之后必须用 `ldid -S` 重新签名，否则 TrollStore 拒绝安装。
> 如果 App 内含 App Extension / Watch App，也需要一并 `ldid -S`。

### 安装

把注入好的 IPA 传到手机 → 用 **TrollStore** 打开 → 「安装」（TrollStore 会自动完成永久签名）。微信与钉钉**二选一或都装**均可，两个包互不影响。

## 六、使用说明

启动被注入的微信 / 钉钉，界面左上角会出现一个 **56×56 圆形悬浮球**：

| 操作 | 效果 |
| --- | --- |
| **点按** | 切换「虚拟」/「真实」。橙色 +「虚拟」= 相机预览显示素材；灰色 +「真实」= 原始相机画面 |
| **拖动** | 移动悬浮球位置（位移 > 3pt 时不会误触发切换） |
| **长按 0.6 秒** | 打开系统相册，选一张图片或一段视频作为素材（选完立即生效） |

默认状态是**虚拟 + 显示悬浮球**，首次注入后没有任何素材，此时预览为黑帧（安全兜底），选一次素材即可。

素材规则：
- 图片：自动缩放到最长边 ≤ 1920，转 JPEG 0.92 后存入 `<App>/tmp/vcshook/`，带缓存（按 `st_mtime` 失效）。
- 视频：原样拷贝入库，`AVAssetReader` 按墙上时间循环播放（`mp4 / mov / m4v`）。
- 三个状态（开关、是否显示悬浮球、素材路径）写在 `NSUserDefaults`，重装 App 后恢复默认。

## 七、限制与风险（请务必阅读）

1. **只替换预览，不保证成片**。当前实现让「看到的画面」是假的：预览层与视频流输出都换成了素材帧。但微信/钉钉若使用 `AVCapturePhotoOutput` 拍照，成片（JPEG/HEIC）可能仍来自真实摄像头；部分场景（如人脸核身、活体检测、扫码识别）读取的是另一条管线。**不要用于支付核验、实名认证等场景**。
2. **微信有注入 / 越狱环境检测与风控**。注入后可能触发「环境异常」「账号存在安全风险」等提示，甚至限制部分功能。这是宿主 App 的反作弊机制，与本工程代码无关；建议只在小号上验证，不要在主号上使用。
3. **Hook 点随版本失效**。上表三个 hook 点以当前微信 / 钉钉的相机封装路径为前提；宿主大版本更新后若改用了 `AVCaptureSession` 的其它入口（如直接 `AVCaptureMetadataOutput` 扫码）可能不再生效。失效时请先用方法 A 卸载注入再重装原版。
4. **无法在 Windows 上编译校验**。本工程在 Windows 上编写，缺少 Xcode/iOS SDK，因此**没有做过真机编译与运行验证**；第一次在 macOS 上跑 `build.sh` 时若报编译错误（例如 SDK 头文件差异），需要按报错就地修正。
5. **合规**。仅限自有设备上的学习与调试；用虚假画面对他人或平台实施欺骗（包括远程会议、拍照打卡、凭证上传）可能违反平台规则甚至法律法规，后果自负。

## 八、排错

| 现象 | 可能原因 | 处理 |
| --- | --- | --- |
| 启动即闪退 | dylib 架构与宿主不匹配；未签名；注入路径不对 | `lipo -info libvcshook.dylib` 确认含 `arm64/arm64e`；确认 dylib 在 `.app` 根目录；重新 `ldid -S` |
| 悬浮球不出现 | 宿主把窗口层级改掉；`showFloatingButton` 为 NO | 清理宿主 App 的 `NSUserDefaults` 中 `vcshook_show_button`；确认注入成功（见控制台 `[VCShook]` 日志） |
| 显示悬浮球但预览是黑的 | 没选素材（默认黑帧）；hook 未命中 | 长按悬浮球选图片；用 `oslog`/Xcode 查看是否有 `[VCShook]` 相关输出 |
| 预览是素材，拍照成片却是真人 | 成片走 `AVCapturePhotoOutput`，当前未替换 | 符合第七节第 1 条，属已知边界 |
| 微信提示环境异常 | 风控 | 卸载注入版、重装原版；不要在常用账号上测试 |

调试日志前缀统一为 `[VCShook]`，可在 Xcode Devices & Simulators 的 Console 或用 Console.app 过滤查看。
