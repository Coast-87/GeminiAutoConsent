#!/bin/bash
# 卸载 gemini-autoconsent
set -uo pipefail

SUPPORT="$HOME/Library/Application Support/GeminiAutoConsent"
PLIST="$HOME/Library/LaunchAgents/local.gemini.autoconsent.plist"

echo "==> 停止并移除 LaunchAgent"
launchctl bootout "gui/$(id -u)/local.gemini.autoconsent" 2>/dev/null || true
rm -f "$PLIST"

echo "==> 结束残留进程"
pkill -f "gemini-autoconsent" 2>/dev/null || true

echo "==> 删除程序（保留日志与规则）"
rm -f "$SUPPORT/bin/gemini-autoconsent"
rmdir "$SUPPORT/bin" 2>/dev/null || true

echo "完成。日志与规则仍保留在: $SUPPORT"
