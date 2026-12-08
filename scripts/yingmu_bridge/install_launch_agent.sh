#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
PYTHON="$(command -v python3)"
BRIDGE_TOKEN="${YINGMU_BRIDGE_TOKEN:-yingmu-bridge-7f3c9a1e2b6d4c80}"
INSTALL_DIR="$HOME/Library/Application Support/YingMuBridge"
RUNTIME_DIR="$INSTALL_DIR/runtime"
CACHE_DIR="$INSTALL_DIR/cache"
PLIST="$HOME/Library/LaunchAgents/com.gnoix.yingmu-bridge.plist"
LOG_DIR="$HOME/Library/Logs"

if [[ ! -f "$ROOT_DIR/build/yingmu-bridge/host.jar" ]]; then
    echo "❌ 未找到运行时，请先运行 scripts/yingmu_bridge/setup.sh"
    exit 1
fi

mkdir -p "$INSTALL_DIR" "$CACHE_DIR" "$LOG_DIR" "$HOME/Library/LaunchAgents"
# 复制到非 Desktop 路径，避免 launchd 被 macOS 的桌面访问权限拦住。
cp "$ROOT_DIR/scripts/yingmu_bridge/bridge.py" "$INSTALL_DIR/bridge.py"
rm -f "$INSTALL_DIR/jar_to_js.py"
rm -rf "$INSTALL_DIR/yingmu-runtime-tools"
rm -f "$INSTALL_DIR/llm.env"
rm -rf "$RUNTIME_DIR"
cp -R "$ROOT_DIR/build/yingmu-bridge" "$RUNTIME_DIR"

cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>com.gnoix.yingmu-bridge</string>
    <key>ProgramArguments</key>
    <array>
        <string>/usr/bin/caffeinate</string>
        <string>-imsu</string>
        <string>$PYTHON</string>
        <string>$INSTALL_DIR/bridge.py</string>
        <string>--host</string><string>0.0.0.0</string>
        <string>--port</string><string>9980</string>
    </array>
    <key>EnvironmentVariables</key>
    <dict>
        <key>YINGMU_BRIDGE_BUILD</key><string>$RUNTIME_DIR</string>
        <key>YINGMU_BRIDGE_CACHE</key><string>$CACHE_DIR</string>
        <key>YINGMU_BRIDGE_TOKEN</key><string>$BRIDGE_TOKEN</string>
    </dict>
    <key>WorkingDirectory</key><string>$INSTALL_DIR</string>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
    <key>StandardOutPath</key><string>$LOG_DIR/yingmu-bridge.log</string>
    <key>StandardErrorPath</key><string>$LOG_DIR/yingmu-bridge.err.log</string>
</dict>
</plist>
EOF

launchctl unload "$PLIST" 2>/dev/null || true
launchctl load "$PLIST"
echo "✅ 已安装并启动: $PLIST"
echo "   安装目录: $INSTALL_DIR"
echo "   日志: $LOG_DIR/yingmu-bridge.log"
echo "   局域网 IP: $(ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1 2>/dev/null || echo '<Mac IP>')"
