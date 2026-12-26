#!/usr/bin/env bash
# =============================================================================
# 易教虚拟相机 · HookDylib 构建脚本
#
# 产物: build/libvcshook.dylib （arm64 + arm64e 胖二进制，已 ad-hoc 签名）
#
# 依赖: macOS + Xcode Command Line Tools（提供 xcrun / clang / lipo / otool）
#       ldid（可选，没有则退回 codesign -s -）
#
# 用法:
#   cd HookDylib
#   chmod +x build.sh
#   ./build.sh
#
# 注意: 本工程是 MRC（手动引用计数），绝对不要加 -fobjc-arc。
# =============================================================================
set -euo pipefail

# ---------- 路径 ----------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD_DIR="${SCRIPT_DIR}/build"
OBJ_DIR="${BUILD_DIR}/obj"
OUT_DYLIB="${BUILD_DIR}/libvcshook.dylib"

SOURCES=(
  "${SCRIPT_DIR}/VCConfig.m"
  "${SCRIPT_DIR}/VCFrameSource.m"
  "${SCRIPT_DIR}/VCHook.m"
)

# 要编译的架构：真机 App Store 包通常同时含 arm64 与 arm64e 分片，
# 两个都编出来用 lipo 合并，覆盖 A11 及更早设备（arm64）与 A12+（arm64e）。
ARCHS=(arm64 arm64e)

# ---------- 环境检查 ----------
if ! command -v xcrun >/dev/null 2>&1; then
  echo "[!] 未找到 xcrun：请在装有 Xcode / Command Line Tools 的 macOS 上运行本脚本。" >&2
  exit 1
fi

SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path 2>/dev/null || true)"
if [[ -z "${SDK_PATH}" || ! -d "${SDK_PATH}" ]]; then
  echo "[!] 找不到 iphoneos SDK，请确认 Xcode 已安装并在 Preferences > Locations 里指定命令行工具。" >&2
  exit 1
fi

echo "[*] SDK: ${SDK_PATH}"
echo "[*] 源文件: ${SOURCES[*]}"

# 源文件存在性检查
for f in "${SOURCES[@]}"; do
  if [[ ! -f "${f}" ]]; then
    echo "[!] 缺少源文件: ${f}" >&2
    exit 1
  fi
done

rm -rf "${OBJ_DIR}"
mkdir -p "${OBJ_DIR}"

# ---------- 公共编译参数 ----------
# -fno-objc-arc : 全工程 MRC（源码里用了 retain/release/__unsafe_unretained）
# -fobjc-runtime=ios-14.0 : 与 -miphoneos-version-min=14.0 匹配
# -Wno-deprecated-declarations : kUTTypeImage / UIImageJPEGRepresentation 等在旧 iOS 上仍要能用
COMMON_CFLAGS=(
  -isysroot "${SDK_PATH}"
  -miphoneos-version-min=14.0
  -fno-objc-arc
  -fobjc-runtime=ios-14.0
  -O2
  -Wall
  -Wno-deprecated-declarations
  -Wno-unused-function
  -I "${SCRIPT_DIR}"
)

LDFLAGS=(
  -isysroot "${SDK_PATH}"
  -miphoneos-version-min=14.0
  -dynamiclib
  -install_name "@executable_path/libvcshook.dylib"
  -framework Foundation
  -framework UIKit
  -framework AVFoundation
  -framework CoreMedia
  -framework CoreVideo
  -framework CoreGraphics
  -framework QuartzCore
  -framework ImageIO
  -framework CoreServices
  -framework MobileCoreServices
)

# iOS 14+ 才有 UniformTypeIdentifiers 框架；用 SDK 版本判断，老 SDK 自动跳过
SDK_VERSION="$(xcrun --sdk iphoneos --show-sdk-version 2>/dev/null || echo 0)"
SDK_MAJOR="${SDK_VERSION%%.*}"
if [[ "${SDK_MAJOR}" -ge 14 ]]; then
  LDFLAGS+=(-framework UniformTypeIdentifiers)
else
  echo "[*] SDK 版本 ${SDK_VERSION} < 14，跳过 UniformTypeIdentifiers（源码内已用 kUTType* 回退）"
fi

# ---------- 逐架构编译 ----------
SLICE_FILES=()
for ARCH in "${ARCHS[@]}"; do
  echo "[*] 编译架构: ${ARCH}"
  OBJS=()
  for SRC in "${SOURCES[@]}"; do
    BASE="$(basename "${SRC}" .m)"
    OBJ="${OBJ_DIR}/${BASE}.${ARCH}.o"
    xcrun --sdk iphoneos clang "${COMMON_CFLAGS[@]}" -arch "${ARCH}" -c "${SRC}" -o "${OBJ}"
    OBJS+=("${OBJ}")
  done
  SLICE="${BUILD_DIR}/libvcshook.${ARCH}.dylib"
  xcrun --sdk iphoneos clang "${LDFLAGS[@]}" -arch "${ARCH}" "${OBJS[@]}" -o "${SLICE}"
  SLICE_FILES+=("${SLICE}")
done

# ---------- 合并为胖二进制 ----------
if [[ "${#SLICE_FILES[@]}" -gt 1 ]]; then
  echo "[*] lipo 合并: ${SLICE_FILES[*]}"
  xcrun lipo -create "${SLICE_FILES[@]}" -output "${OUT_DYLIB}"
else
  cp "${SLICE_FILES[0]}" "${OUT_DYLIB}"
fi
rm -f "${BUILD_DIR}"/libvcshook.*.dylib

# ---------- 签名 ----------
if command -v ldid >/dev/null 2>&1; then
  echo "[*] 使用 ldid -S 做伪签名"
  ldid -S "${OUT_DYLIB}"
else
  echo "[*] 未找到 ldid，改用 codesign -s - 做 ad-hoc 签名（TrollStore 同样接受）"
  codesign -s - --force --timestamp=none "${OUT_DYLIB}"
fi

# ---------- 自检输出 ----------
echo ""
echo "===== 构建完成 ====="
echo "产物: ${OUT_DYLIB}"
echo "大小: $(du -h "${OUT_DYLIB}" | cut -f1)"
echo ""
echo "--- 架构 ---"
xcrun lipo -info "${OUT_DYLIB}"
echo ""
echo "--- 依赖库 ---"
xcrun otool -L "${OUT_DYLIB}"
echo ""
echo "--- 入口符号（应能看到 _OBJC_CLASS_$_VCHook 相关）---"
xcrun nm -gU "${OUT_DYLIB}" 2>/dev/null | grep -i "VCHook" | head -5 || true
echo ""
echo "下一步: 参考 README-Hook.md 注入微信 / 钉钉的砸壳 IPA。"
