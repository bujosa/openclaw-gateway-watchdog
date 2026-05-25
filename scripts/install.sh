#!/bin/bash
# Installer for openclaw-gateway-watchdog.
# Installs:
#   - ~/.openclaw/bin/watchdog.sh
#   - ~/Library/LaunchAgents/ai.openclaw.watchdog.plist          (user)
#   - /Library/LaunchDaemons/ai.openclaw.sysctl-tuning.plist     (root, via sudo)

set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
HOME_DIR="${HOME:-/Users/$(id -un)}"

WATCHDOG_LABEL="ai.openclaw.watchdog"
SYSCTL_LABEL="ai.openclaw.sysctl-tuning"

WATCHDOG_PLIST_SRC="$REPO_DIR/launchd/ai.openclaw.watchdog.plist"
SYSCTL_PLIST_SRC="$REPO_DIR/launchd/ai.openclaw.sysctl-tuning.plist"
WATCHDOG_SH_SRC="$REPO_DIR/scripts/watchdog.sh"

WATCHDOG_PLIST_DST="$HOME_DIR/Library/LaunchAgents/$WATCHDOG_LABEL.plist"
SYSCTL_PLIST_DST="/Library/LaunchDaemons/$SYSCTL_LABEL.plist"
WATCHDOG_SH_DST="$HOME_DIR/.openclaw/bin/watchdog.sh"

if [ "${1:-}" = "--uninstall" ]; then
  echo "==> uninstalling watchdog LaunchAgent"
  launchctl bootout "gui/$(id -u)/$WATCHDOG_LABEL" 2>/dev/null || true
  rm -f "$WATCHDOG_PLIST_DST"
  echo "==> uninstalling sysctl-tuning LaunchDaemon (requires sudo)"
  sudo launchctl bootout "system/$SYSCTL_LABEL" 2>/dev/null || true
  sudo rm -f "$SYSCTL_PLIST_DST"
  echo "==> leaving $WATCHDOG_SH_DST in place; remove manually if desired"
  echo "done."
  exit 0
fi

echo "==> installing watchdog.sh -> $WATCHDOG_SH_DST"
mkdir -p "$(dirname "$WATCHDOG_SH_DST")"
install -m 0755 "$WATCHDOG_SH_SRC" "$WATCHDOG_SH_DST"

echo "==> installing watchdog LaunchAgent"
mkdir -p "$HOME_DIR/Library/LaunchAgents"
install -m 0644 "$WATCHDOG_PLIST_SRC" "$WATCHDOG_PLIST_DST"
launchctl bootout "gui/$(id -u)/$WATCHDOG_LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$WATCHDOG_PLIST_DST"
launchctl kickstart -k "gui/$(id -u)/$WATCHDOG_LABEL" >/dev/null

echo "==> installing sysctl-tuning LaunchDaemon (requires sudo)"
sudo install -m 0644 -o root -g wheel "$SYSCTL_PLIST_SRC" "$SYSCTL_PLIST_DST"
sudo launchctl bootout "system/$SYSCTL_LABEL" 2>/dev/null || true
sudo launchctl bootstrap system "$SYSCTL_PLIST_DST"

echo "==> applying sysctl settings now (so we don't have to wait for reboot)"
sudo sysctl -w net.inet.ip.portrange.first=10000 net.inet.tcp.msl=1000

echo
echo "done. tail -f ~/.openclaw/logs/watchdog.log to watch the watchdog."
