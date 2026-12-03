#!/bin/bash
# Install / uninstall network_monitor as per-user LaunchAgents (start at login).
#   - collector (python3 main.py): restarted automatically if it crashes
#   - menu bar app (menubar/build/NetMonBar.app): built here; restarted on crash,
#     but stays closed if you choose 退出 from its menu
#
#   scripts/install.sh              install both, copy the app to /Applications, start at login
#   scripts/install.sh --uninstall  stop and remove (keeps the database)
#   scripts/install.sh --swiftbar   also link the SwiftBar menu bar plugin
#   scripts/install.sh --status     show whether it is running
set -euo pipefail

LABEL="com.local.network-monitor"
PROJECT="$(cd "$(dirname "$0")/.." && pwd)"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/network_monitor.log"
PY="/usr/bin/python3"
DOMAIN="gui/$(id -u)"
BAR_LABEL="com.local.network-monitor.menubar"
BAR_PLIST="$HOME/Library/LaunchAgents/$BAR_LABEL.plist"
BAR_BUILD="$PROJECT/menubar/build/网络流量.app"
BAR_APP="/Applications/网络流量.app"
[ -w /Applications ] || BAR_APP="$HOME/Applications/网络流量.app"

# bootout is asynchronous: wait for the old job to go away, then load the new one
reload_agent() {
  local label="$1" plist="$2" i
  launchctl bootout "$DOMAIN/$label" 2>/dev/null || true
  for i in $(seq 1 50); do
    launchctl print "$DOMAIN/$label" >/dev/null 2>&1 || break
    sleep 0.2
  done
  for i in 1 2 3 4 5; do
    launchctl bootstrap "$DOMAIN" "$plist" 2>/dev/null && return 0
    sleep 1
  done
  echo "无法加载 $label" >&2
  return 1
}

uninstall() {
  launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
  launchctl bootout "$DOMAIN/$BAR_LABEL" 2>/dev/null || true
  pkill -f "Contents/MacOS/NetMonBar" 2>/dev/null || true
  rm -f "$PLIST" "$BAR_PLIST"
  rm -rf "$BAR_APP"
  echo "已卸载 LaunchAgent（数据库保留在 ~/Library/Application Support/network_monitor）"
}

status() {
  for l in "$LABEL" "$BAR_LABEL"; do
    echo "$l"
    if launchctl print "$DOMAIN/$l" >/dev/null 2>&1; then
      launchctl print "$DOMAIN/$l" | grep -E "^\s*(state|pid) =" | sed 's/^\s*/  /'
    else
      echo "  未安装"
    fi
  done
  curl -s -o /dev/null -w "  API: HTTP %{http_code}\n" http://127.0.0.1:8787/api/summary || echo "  API: 无响应"
}

install_swiftbar() {
  local dir
  dir="$(defaults read com.ameba.SwiftBar PluginDirectory 2>/dev/null || true)"
  if [ -z "$dir" ]; then
    echo "没有找到 SwiftBar 的插件目录。先安装并打开一次 SwiftBar（brew install --cask swiftbar），再运行 $0 --swiftbar"
    return 1
  fi
  dir="${dir/#\~/$HOME}"
  chmod +x "$PROJECT/swiftbar/netmon.py"
  ln -sf "$PROJECT/swiftbar/netmon.py" "$dir/netmon.py"
  echo "已链接 SwiftBar 插件：$dir/netmon.py"
}

case "${1:-}" in
  --uninstall) uninstall; exit 0 ;;
  --status) status; exit 0 ;;
  --swiftbar) install_swiftbar; exit $? ;;
  "") ;;
  *) echo "用法: $0 [--uninstall|--status|--swiftbar]"; exit 2 ;;
esac

mkdir -p "$HOME/Library/LaunchAgents" "$(dirname "$LOG")"

# Background services may not read ~/Documents, ~/Desktop or ~/Downloads (macOS
# privacy protection), so the collector runs from a copy in Application Support.
RUNTIME="$HOME/Library/Application Support/network_monitor/app"
rm -rf "$RUNTIME"
mkdir -p "$RUNTIME"
ditto "$PROJECT/main.py" "$RUNTIME/main.py"
ditto "$PROJECT/collector" "$RUNTIME/collector"
ditto "$PROJECT/web" "$RUNTIME/web"
find "$RUNTIME" -name "__pycache__" -type d -prune -exec rm -rf {} +
echo "已复制采集程序到：$RUNTIME"

cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>$PY</string>
    <string>-u</string>
    <string>$RUNTIME/main.py</string>
  </array>
  <key>WorkingDirectory</key><string>$RUNTIME</string>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>ProcessType</key><string>Background</string>
  <key>Nice</key><integer>5</integer>
  <key>StandardOutPath</key><string>$LOG</string>
  <key>StandardErrorPath</key><string>$LOG</string>
</dict>
</plist>
EOF

# a manually started copy would hold the port
lsof -ti tcp:8787 -sTCP:LISTEN 2>/dev/null | xargs kill 2>/dev/null || true
reload_agent "$LABEL" "$PLIST"
echo "已安装并启动：$PLIST"

# ---- menu bar app ----
"$PROJECT/menubar/build.sh" >/dev/null
pkill -f "Contents/MacOS/NetMonBar" 2>/dev/null || true
mkdir -p "$(dirname "$BAR_APP")"
rm -rf "$BAR_APP"
ditto "$BAR_BUILD" "$BAR_APP"
# register with Launch Services so it shows up in Launchpad / Spotlight right away
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$BAR_APP" 2>/dev/null || true
echo "已安装应用：$BAR_APP"
cat > "$BAR_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$BAR_LABEL</string>
  <key>ProgramArguments</key>
  <array><string>$BAR_APP/Contents/MacOS/NetMonBar</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ProcessType</key><string>Interactive</string>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
</dict>
</plist>
EOF

reload_agent "$BAR_LABEL" "$BAR_PLIST"
echo "已安装并启动菜单栏：$BAR_PLIST"
echo "仪表盘：http://127.0.0.1:8787    日志：$LOG"
