#!/bin/bash
# 一键诊断：权限、服务状态、卡片识别、最近日志
set -uo pipefail
PROJ="$(cd "$(dirname "$0")/.." && pwd)"
SUP="$HOME/Library/Application Support/GeminiAutoConsent"
APP="$SUP/GeminiAutoConsent.app"
EXEC="$PROJ/bin/gemini-autoconsent"
UID_NUM="$(id -u)"

echo "== 1. 辅助功能授权 =="
if [ -x "$EXEC" ]; then
  "$EXEC" --list 2>&1 | sed 's/^/  /'
else
  echo "  未编译：先跑 scripts/install.sh"
fi

echo
echo "== 2. LaunchAgent 状态 =="
launchctl print "gui/$UID_NUM/local.gemini.autoconsent" 2>/dev/null \
  | grep -E "state =|runs =|last exit code|program =" | sed 's/^/  /' || echo "  未安装"

echo
echo "== 3. 进程与资源 =="
P=$(pgrep -f GeminiAutoConsent | head -1)
if [ -n "${P:-}" ]; then
  ps -o pid,rss,%cpu,etime,command -p "$P" | sed 's/^/  /'
else
  echo "  未运行"
fi

echo
echo "== 4. 签名（TCC 身份）=="
[ -d "$APP" ] && codesign -dv "$APP" 2>&1 | grep -E "Identifier|TeamIdentifier" | sed 's/^/  /' || echo "  未部署"

echo
echo "== 5. 配置 =="
cat "$SUP/rules.json" 2>/dev/null | sed 's/^/  /' || echo "  无配置"
[ -f "$SUP/PAUSED" ] && echo "  !! PAUSED 存在，当前处于暂停状态"

echo
echo "== 6. 最近 15 条日志 =="
tail -15 "$SUP/logs/consent.log" 2>/dev/null | sed 's/^/  /' || echo "  无日志"
