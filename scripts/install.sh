#!/bin/bash
# 安装 gemini-autoconsent：编译 -> 打包 .app -> 部署 -> 装 LaunchAgent
set -euo pipefail

PROJ="$(cd "$(dirname "$0")/.." && pwd)"
SUPPORT="$HOME/Library/Application Support/GeminiAutoConsent"
APP="$SUPPORT/GeminiAutoConsent.app"
EXEC="$APP/Contents/MacOS/GeminiAutoConsent"
PLIST="$HOME/Library/LaunchAgents/local.gemini.autoconsent.plist"
UID_NUM="$(id -u)"

echo "==> 1/6 编译"
mkdir -p "$PROJ/bin"
swiftc -O -o "$PROJ/bin/gemini-autoconsent" "$PROJ/src/main.swift"

echo "==> 2/6 打包 .app（稳定的 TCC 身份，重新编译后权限不丢）"
mkdir -p "$APP/Contents/MacOS" "$SUPPORT/logs"
cp -f "$PROJ/bin/gemini-autoconsent" "$EXEC"
chmod +x "$EXEC"

cat > "$APP/Contents/Info.plist" <<APPEOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key>
  <string>local.gemini.autoconsent</string>
  <key>CFBundleName</key>
  <string>GeminiAutoConsent</string>
  <key>CFBundleDisplayName</key>
  <string>GeminiAutoConsent</string>
  <key>CFBundleExecutable</key>
  <string>GeminiAutoConsent</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>1.0.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
</dict>
</plist>
APPEOF
plutil -lint "$APP/Contents/Info.plist"

echo "==> 3/6 签名"
# 稳定签名对 TCC 很关键：ad-hoc 每次重编签名都变，辅助功能授权会被重置。
# 优先用本机 Apple Development 证书，签名不变 → 授权只授一次。
SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(.*\)"/\1/p' | head -1)"
if [ -n "${SIGN_ID:-}" ]; then
  echo "    使用证书: $SIGN_ID"
  codesign --force --sign "$SIGN_ID" --identifier "local.gemini.autoconsent" --timestamp=none "$APP" 2>&1 | sed 's/^/    /'
else
  echo "    未找到证书，退回 ad-hoc 签名（重编后需重新授权）"
  codesign --force --sign - --identifier "local.gemini.autoconsent" "$APP" 2>&1 | sed 's/^/    /'
fi
codesign -dv "$APP" 2>&1 | grep -E "Identifier|Signature|TeamIdentifier" | sed 's/^/    /'

echo "==> 4/6 写入 LaunchAgent"
cat > "$PLIST" <<PLISTEOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>local.gemini.autoconsent</string>
  <key>ProgramArguments</key>
  <array>
    <string>$EXEC</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>StandardOutPath</key>
  <string>$SUPPORT/logs/stdout.log</string>
  <key>StandardErrorPath</key>
  <string>$SUPPORT/logs/stderr.log</string>
  <key>ProcessType</key>
  <string>Background</string>
  <key>ThrottleInterval</key>
  <integer>30</integer>
  <key>LowPriorityIO</key>
  <true/>
  <key>Nice</key>
  <integer>5</integer>
</dict>
</plist>
PLISTEOF
plutil -lint "$PLIST"

echo "==> 5/6 加载服务"
launchctl bootout "gui/$UID_NUM/local.gemini.autoconsent" 2>/dev/null || true
launchctl bootstrap "gui/$UID_NUM" "$PLIST"
launchctl enable "gui/$UID_NUM/local.gemini.autoconsent"

echo "==> 6/6 状态"
sleep 2
launchctl print "gui/$UID_NUM/local.gemini.autoconsent" 2>/dev/null | grep -E "^	state|last exit code|pid =" | head -5 || true

if grep -q "缺少辅助功能权限" "$SUPPORT/logs/consent.log" 2>/dev/null && ! pgrep -qf GeminiAutoConsent; then
  echo
  echo "!! 需要授权辅助功能"
  echo "   系统设置 > 隐私与安全性 > 辅助功能，点 + 添加："
  echo "   $APP"
  echo "   勾选后服务会自动在 30 秒内重试（或手动运行下面的命令）"
  echo "   launchctl kickstart -k gui/$UID_NUM/local.gemini.autoconsent"
  open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility" 2>/dev/null || true
fi

cat <<TIP

安装完成。

程序:      $APP
日志:      $SUPPORT/logs/consent.log
规则:      $SUPPORT/rules.json (改完即时生效)
暂停:      touch "$SUPPORT/PAUSED"   /  rm "$SUPPORT/PAUSED"
立即重试:  launchctl kickstart -k gui/$UID_NUM/local.gemini.autoconsent
卸载:      bash "$PROJ/scripts/uninstall.sh"
TIP
