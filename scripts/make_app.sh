#!/bin/bash
# make_app.sh — 组装并 codesign MacLocker.app（T4.2）
#
# 用法:
#   scripts/make_app.sh [--identity "MacLocker Dev"] [--config release] [--version 0.1.0]
#
# 说明:
#   - identity 缺省为 "-"（ad-hoc）。ad-hoc 签名时不加 --options runtime。
#   - --config 透传给 swift build（release/debug）。
#   - SMAppService daemon 模式：helper 位于 Contents/Library/LaunchServices/，
#     daemon plist 位于 Contents/Library/LaunchDaemons/，不使用 SMPrivilegedExecutables。
#   - Resources/bin/dislocker 保持 build/dist 的 ad-hoc 签名（不重签）。

set -euo pipefail

APP_ID="com.alanwang.MacLocker"
HELPER_ID="com.alanwang.MacLocker.helper"
HELPER_MACH_SERVICE="com.alanwang.MacLocker.helper"
DAEMON_PLIST_NAME="${HELPER_ID}.plist"
VERSION="0.1.1"
IDENTITY="-"
CONFIG="release"

cd "$(dirname "$0")/.."
REPO_ROOT="$(pwd)"

err() { echo "[make_app] ERROR: $*" >&2; exit 1; }
info() { echo "[make_app] $*"; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --identity) IDENTITY="$2"; shift 2 ;;
    --config)   CONFIG="$2"; shift 2 ;;
    --version)  VERSION="$2"; shift 2 ;;
    *) err "未知参数: $1" ;;
  esac
done

# ---------------------------------------------------------------
# 1. swift build + 定位 bin 目录
# ---------------------------------------------------------------
# Universal 双架构：arm64 + x86_64 一包通吃（Intel 无需本机构建）。
info "swift build -c ${CONFIG} --arch arm64 --arch x86_64 --disable-sandbox ..."
swift build -c "$CONFIG" --arch arm64 --arch x86_64 --disable-sandbox || err "swift build 失败"

BIN_DIR="$(swift build -c "$CONFIG" --arch arm64 --arch x86_64 --disable-sandbox --show-bin-path)"
APP_BIN="${BIN_DIR}/MacLockerApp"
HELPER_BIN="${BIN_DIR}/MacLockerHelper"

[[ -x "$APP_BIN" ]]    || err "构建产物缺失: $APP_BIN"
[[ -x "$HELPER_BIN" ]] || err "构建产物缺失: $HELPER_BIN"

DIST_DIR="${REPO_ROOT}/build/dist"
DISLOCKER="${DIST_DIR}/dislocker"
LIBDISLOCKER="${DIST_DIR}/libdislocker.0.7.dylib"
[[ -x "$DISLOCKER" ]]     || err "缺少 ${DIST_DIR}/dislocker（先跑 scripts/build_disloader.sh / T4.1）"
[[ -f "$LIBDISLOCKER" ]]  || err "缺少 ${DIST_DIR}/libdislocker.0.7.dylib（先跑 T4.1）"

# ---------------------------------------------------------------
# 2. 组装 build/MacLocker.app
# ---------------------------------------------------------------
APP="${REPO_ROOT}/build/MacLocker.app"
CONTENTS="${APP}/Contents"
rm -rf "$APP"
mkdir -p "${CONTENTS}/MacOS" \
         "${CONTENTS}/Library/LaunchServices" \
         "${CONTENTS}/Library/LaunchDaemons" \
         "${CONTENTS}/Resources/bin"

ICON_KEY=""
ICON_SRC="${REPO_ROOT}/assets/icon/AppIcon.icns"
if [[ -f "$ICON_SRC" ]]; then
  cp "$ICON_SRC" "${CONTENTS}/Resources/AppIcon.icns"
  ICON_KEY="  <key>CFBundleIconFile</key>\n  <string>AppIcon</string>\n"
  info "已包含 AppIcon.icns"
else
  info "提示: assets/icon/AppIcon.icns 不存在，Info.plist 不写 CFBundleIconFile"
fi

info "写入 Info.plist"
printf '%b' "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
  <key>CFBundleIdentifier</key>
  <string>${APP_ID}</string>
  <key>CFBundleName</key>
  <string>MacLocker</string>
  <key>CFBundleExecutable</key>
  <string>MacLocker</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
${ICON_KEY}  <key>NSHumanReadableCopyright</key>
  <string>Copyright © 2026 Alan Wang. All rights reserved.</string>
  <key>CFBundleDevelopmentRegion</key>
  <string>zh-Hans</string>
  <key>NSPrincipalClass</key>
  <string>NSApplication</string>
</dict>
</plist>
" > "${CONTENTS}/Info.plist"
# 注意：不写 SMPrivilegedExecutables —— 那是 SMJobBless 的键；
# 本项目使用 SMAppService daemon 模式注册 helper。

info "写入 PkgInfo"
printf 'APPL????' > "${CONTENTS}/PkgInfo"

info "拷贝主程序与 helper"
cp "$APP_BIN"    "${CONTENTS}/MacOS/MacLocker"
cp "$HELPER_BIN" "${CONTENTS}/Library/LaunchServices/MacLockerHelper"

info "写入 LaunchDaemons/${DAEMON_PLIST_NAME}"
cat > "${CONTENTS}/Library/LaunchDaemons/${DAEMON_PLIST_NAME}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${HELPER_ID}</string>
  <key>BundleProgram</key>
  <string>Contents/Library/LaunchServices/MacLockerHelper</string>
  <key>AssociatedBundleIdentifiers</key>
  <array>
    <string>${APP_ID}</string>
  </array>
  <key>MachServices</key>
  <dict>
    <key>${HELPER_MACH_SERVICE}</key>
    <true/>
  </dict>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
</dict>
</plist>
EOF

info "拷贝 dislocker 工具（保持其 ad-hoc 签名，不重签）"
cp "$DISLOCKER"    "${CONTENTS}/Resources/bin/dislocker"
cp "$LIBDISLOCKER" "${CONTENTS}/Resources/bin/libdislocker.0.7.dylib"

# ---------------------------------------------------------------
# 3. 签名（顺序固定：先 helper，后 app）
# ---------------------------------------------------------------
HELPER="${CONTENTS}/Library/LaunchServices/MacLockerHelper"

if [[ "$IDENTITY" == "-" ]]; then
  info "ad-hoc 签名（不加 --options runtime）"
  codesign --force --timestamp=none --sign - "$HELPER" || err "helper ad-hoc 签名失败"
  codesign --force --timestamp=none --sign - "$APP"    || err "app ad-hoc 签名失败"
else
  info "使用 identity \"${IDENTITY}\" 签名（含 --options runtime）"
  codesign --force --options runtime --timestamp=none --sign "$IDENTITY" "$HELPER" || err "helper 签名失败（identity=${IDENTITY}）"
  codesign --force --options runtime --timestamp=none --sign "$IDENTITY" "$APP"    || err "app 签名失败（identity=${IDENTITY}）"
fi

# ---------------------------------------------------------------
# 4. 校验
# ---------------------------------------------------------------
info "plutil -lint 校验 3 个 plist"
plutil -lint "${CONTENTS}/Info.plist" || err "Info.plist 格式错误"
plutil -lint "${CONTENTS}/Library/LaunchDaemons/${DAEMON_PLIST_NAME}" || err "daemon plist 格式错误"
plutil -lint "${CONTENTS}/PkgInfo" >/dev/null 2>&1 || true   # PkgInfo 非 plist，仅存在性断言见下

info "codesign --verify --strict"
codesign --verify --strict "$APP" || err "app codesign 校验失败"

info "签名 identity 确认（codesign -dv）"
codesign -dv "$APP" 2>&1 | grep -E "^(Identifier|Signature|TeamIdentifier)=" || true

info "结构断言（五类产物齐全）"
for f in \
  "Contents/Info.plist" \
  "Contents/PkgInfo" \
  "Contents/MacOS/MacLocker" \
  "Contents/Library/LaunchServices/MacLockerHelper" \
  "Contents/Library/LaunchDaemons/${DAEMON_PLIST_NAME}" \
  "Contents/Resources/bin/dislocker" \
  "Contents/Resources/bin/libdislocker.0.7.dylib"; do
  [[ -e "${APP}/${f}" ]] || err "结构缺失: ${APP}/${f}"
done
echo "  全部产物齐全: Info.plist / PkgInfo / MacOS/MacLocker / helper / daemon plist / dislocker / dylib"

# 冒烟：entitlements 不强制要求；spctl 不校验 —— 自签证书默认不被 Gatekeeper 信任，
# spctl -a 必然返回 "rejected"，对本地开发/自签流程没有诊断价值，故跳过。
# （分发场景需 Developer ID + notarization，不在本脚本范围。）

# ---------------------------------------------------------------
# 5. zip 产物
# ---------------------------------------------------------------
ZIP_PATH="${REPO_ROOT}/build/MacLocker-${VERSION}.zip"
rm -f "$ZIP_PATH"
( cd "${REPO_ROOT}/build" && zip -qry "$(basename "$ZIP_PATH")" MacLocker.app )
[[ -s "$ZIP_PATH" ]] || err "zip 生成失败: $ZIP_PATH"

info "完成: ${APP}"
info "完成: ${ZIP_PATH}"
