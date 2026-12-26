# vcs-hook（虚拟相机注入 dylib · 独立仓库）

一个**完全独立**的项目：编译出 `libvcshook.dylib`，用 TrollFools 注入到已安装的
钉钉 / 微信，让相机预览与拍照帧替换成你选定的图片或视频。

> 适用范围：已安装 **TrollStore** 的 iPhone（iOS 14+，arm64 / arm64e）。
> 本仓库**不包含**任何第三方 App 的代码或 IPA，产物只有一个 dylib。

## 目录

```
HookDylib/
  VCConfig.h/.m        配置与开关（NSUserDefaults 键 vcshook_*）
  VCFrameSource.h/.m   素材读取、帧生成、预览叠层用的图像源
  VCHook.h/.m          swizzle：AVCaptureVideoDataOutput delegate、AVCaptureVideoPreviewLayer、悬浮球
  build.sh             clang 逐架构编译 + lipo 合并 + ldid 自签
.github/workflows/
  build-dylib.yml      GitHub Actions：macos-15 上构建并上传 artifact libvcshook-dylib
```

## 在 GitHub 上编译（公开免费）

1. 在 GitHub 新建**空仓库**（Public，不要勾 README）。
2. 把本仓库全部文件推到该仓库（拖拽上传或 `git push`）。
3. 推上去后 Actions 自动跑 `Build libvcshook.dylib`（也可手动 Run workflow）。
4. 跑完在该 run 页面底部下载 artifact `libvcshook-dylib` → 解压得到
   `libvcshook.dylib`（arm64 + arm64e 通用二进制）。

本地 macOS 也可以直接：`cd HookDylib && ./build.sh`（需要 Xcode Command Line Tools + ldid 或 codesign）。

## 安装到手机（TrollFools）

1. 手机装 TrollFools（TrollStore 源）。
2. 在 TrollFools 里选择已安装的**钉钉**或**微信** → 注入 `libvcshook.dylib` → 重建并保留签名。
3. 重新打开 App，进入任意调用相机的界面：右下角出现悬浮球。
4. 点悬浮球 → 从相册选一张图片或一段视频 → 画面即被替换；长按悬浮球可关闭/恢复真实相机。

素材会复制到 `<App 容器>/tmp/vcshook/`，配置文件在 `NSUserDefaults`（键 `vcshook_enabled`、
`vcshook_show_button`、`vcshook_material_path`）。

## 声明

仅供个人学习与自用。注入后的 App 包含原 App 本体，**不得分发**；请遵守当地法律及原 App 的服务条款。
