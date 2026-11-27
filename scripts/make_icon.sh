#!/bin/bash
# make_icon.sh —— 从 1024px 主图生成 macOS AppIcon.icns
# 用法：scripts/make_icon.sh [源图路径]
#   源图默认取 assets/icon/ 下最新的 1024px PNG。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ICON_DIR="$PROJECT_ROOT/assets/icon"

# 默认源图：目录里最新的非 iconset PNG
SRC="${1:-$(ls -t "$ICON_DIR"/*.png 2>/dev/null | grep -v iconset | head -1)}"
[ -n "$SRC" ] || { echo "错误：assets/icon/ 下没有源 PNG，请先放置 1024x1024 主图"; exit 1; }
[ -f "$SRC" ] || { echo "错误：源图不存在：$SRC"; exit 1; }

SIZE=$(sips -g pixelWidth "$SRC" | awk '/pixelWidth/{print $2}')
[ "$SIZE" = "1024" ] || { echo "警告：源图为 ${SIZE}px（推荐 1024），继续处理"; }

ICONSET="$ICON_DIR/AppIcon.iconset"
rm -rf "$ICONSET"
mkdir -p "$ICONSET"

# Apple 官方尺寸表（macOS iconutil）：16/32/64/128/256/512/1024 及 @2x
for spec in "16 icon_16x16.png" "32 icon_16x16@2x.png" "32 icon_32x32.png" \
            "64 icon_32x32@2x.png" "128 icon_128x128.png" "256 icon_128x128@2x.png" \
            "256 icon_256x256.png" "512 icon_256x256@2x.png" "512 icon_512x512.png" \
            "1024 icon_512x512@2x.png"; do
    px="${spec%% *}"; name="${spec##* }"
    sips -z "$px" "$px" "$SRC" --out "$ICONSET/$name" >/dev/null
done

iconutil -c icns "$ICONSET" -o "$ICON_DIR/AppIcon.icns"
rm -rf "$ICONSET"

[ -f "$ICON_DIR/AppIcon.icns" ] || { echo "错误：icns 生成失败"; exit 1; }
echo "完成：$ICON_DIR/AppIcon.icns ($(du -h "$ICON_DIR/AppIcon.icns" | cut -f1))"
