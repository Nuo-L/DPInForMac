#!/usr/bin/env bash
set -e

DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" >/dev/null 2>&1 && pwd )"
TARGET_DIR="/Applications"

echo "==> 正在安装 PadDisplayBar 至 $TARGET_DIR..."
rm -rf "$TARGET_DIR/PadDisplayBar.app"
cp -R "$DIR/PadDisplayBar.app" "$TARGET_DIR/"

echo "✅ 安装完成！你可以在 Launchpad（启动台）或应用程序目录中找到 PadDisplayBar。"
echo "正在启动应用..."
open "$TARGET_DIR/PadDisplayBar.app"
