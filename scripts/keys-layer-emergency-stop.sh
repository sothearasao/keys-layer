#!/usr/bin/env bash
# Emergency: stop keys-layer and give the keyboard back to macOS.
#
# Use when the keyboard is dead (mouse still works — open Terminal and run this).
#
#   ./scripts/keys-layer-emergency-stop.sh
#   # or after brew install (if linked):
#   keys-layer-emergency-stop
#
# Remaps stay OFF until you start again:
#   sudo keys-layer-ctl on   # or the menu bar: Turn On

set -euo pipefail

echo "==> emergency stop: releasing keyboard from keys-layer"

sudo launchctl bootout system/local.keys-layer 2>/dev/null || true
# Exact process name only: matching on the path would also kill editors or shells
# that merely have a keys-layer folder open.
sudo pkill -9 -x keys-layer 2>/dev/null || true

sleep 0.3
if pgrep -x keys-layer >/dev/null 2>&1; then
  echo "warning: keys-layer still running:" >&2
  pgrep -lf keys-layer || true
  echo "try: sudo kill -9 \$(pgrep -x keys-layer)" >&2
  exit 1
fi

echo "==> stopped. Keyboard should work via macOS now."
echo "    Remaps are OFF. To start again later:"
echo "      menu bar → Turn On   (or: sudo keys-layer-ctl on)"
