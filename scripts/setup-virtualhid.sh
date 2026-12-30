#!/usr/bin/env bash
# Install/activate Karabiner VirtualHIDDevice for keys-layer (macOS).
#
# Usage:
#   ./scripts/setup-virtualhid.sh           # pkg if needed, forceActivate, start daemon
#   ./scripts/setup-virtualhid.sh --no-pkg  # only activate + start (already installed)
#
# Pins VirtualHIDDevice 6.x to match karabiner-driverkit 0.3.x (Karabiner-Elements ~6.x).
# Do not install standalone v8.0.0 unless you also bump the crate to 0.4.x.
#
# Still manual (Apple): System Settings → Driver Extensions → enable the pqrs dext.

set -euo pipefail

NO_PKG=0
for arg in "$@"; do
  case "$arg" in
    --no-pkg) NO_PKG=1 ;;
    -h|--help)
      sed -n '2,14p' "$0" | sed 's/^# \?//'
      exit 0
      ;;
    *)
      echo "unknown option: $arg (try --help)" >&2
      exit 1
      ;;
  esac
done

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "error: macOS only" >&2
  exit 1
fi

# 6.x matches crate 0.3.x. Override only if you know you need another 6.x pkg.
PKG_VERSION="${KEYS_LAYER_VHID_PKG_VERSION:-6.10.0}"
PKG_URL="https://github.com/pqrs-org/Karabiner-DriverKit-VirtualHIDDevice/releases/download/v${PKG_VERSION}/Karabiner-DriverKit-VirtualHIDDevice-${PKG_VERSION}.pkg"

MANAGER="/Applications/.Karabiner-VirtualHIDDevice-Manager.app/Contents/MacOS/Karabiner-VirtualHIDDevice-Manager"
DAEMON="/Library/Application Support/org.pqrs/Karabiner-DriverKit-VirtualHIDDevice/Applications/Karabiner-VirtualHIDDevice-Daemon.app/Contents/MacOS/Karabiner-VirtualHIDDevice-Daemon"
# pqrs.org's Apple team ID; the downloaded pkg must be signed by it.
PKG_TEAM_ID="G43BCU2T37"
DAEMON_LABEL="org.pqrs.Karabiner-VirtualHIDDevice-Daemon"

echo "==> keys-layer VirtualHID setup"
echo

install_pkg() {
  local dir tmp signature
  dir="$(mktemp -d)"
  tmp="${dir}/virtualhid.pkg"
  echo "==> downloading VirtualHIDDevice ${PKG_VERSION}"
  echo "    ${PKG_URL}"
  if ! curl -fL --retry 3 --retry-delay 1 -o "${tmp}" "${PKG_URL}"; then
    rm -rf "${dir}"
    echo "error: download failed. Get a 6.x pkg from:" >&2
    echo "  https://github.com/pqrs-org/Karabiner-DriverKit-VirtualHIDDevice/releases" >&2
    exit 1
  fi
  if ! signature="$(pkgutil --check-signature "${tmp}")" \
    || [[ "${signature}" != *"Developer ID Installer: "*"(${PKG_TEAM_ID})"* ]]; then
    rm -rf "${dir}"
    echo "error: downloaded pkg is not signed by pqrs.org (${PKG_TEAM_ID}); not installing" >&2
    exit 1
  fi
  echo "==> installing pkg (signature OK)"
  if ! sudo installer -pkg "${tmp}" -target /; then
    rm -rf "${dir}"
    echo "error: pkg install failed" >&2
    exit 1
  fi
  rm -rf "${dir}"
}

if [[ ! -x "${MANAGER}" || ! -x "${DAEMON}" ]]; then
  if [[ "${NO_PKG}" -eq 1 ]]; then
    echo "error: driver files missing; need both:" >&2
    echo "  ${MANAGER}" >&2
    echo "  ${DAEMON}" >&2
    echo "Install the 6.x pkg, or re-run without --no-pkg." >&2
    exit 1
  fi
  install_pkg
  if [[ ! -x "${MANAGER}" || ! -x "${DAEMON}" ]]; then
    echo "error: pkg installed but driver files are still missing" >&2
    exit 1
  fi
else
  echo "==> driver files already installed"
fi

echo "==> forceActivate"
if sudo "${MANAGER}" forceActivate; then
  echo "    ok"
else
  echo "    forceActivate failed — enable the Driver Extension, then re-run this script" >&2
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PLIST_SRC=""
for c in \
  "${SCRIPT_DIR}/${DAEMON_LABEL}.plist" \
  "${SCRIPT_DIR}/../packaging/${DAEMON_LABEL}.plist"
do
  [[ -f "$c" ]] && PLIST_SRC="$c" && break
done
PLIST_DEST="/Library/LaunchDaemons/${DAEMON_LABEL}.plist"

install_daemon_plist() {
  if [[ ! -f "${PLIST_SRC}" ]]; then
    echo "    warning: ${DAEMON_LABEL}.plist not found — starting daemon without LaunchDaemon" >&2
    return 1
  fi
  if [[ ! -x "${DAEMON}" ]]; then
    echo "    warning: daemon binary not found: ${DAEMON}" >&2
    return 1
  fi

  echo "==> installing LaunchDaemon ${DAEMON_LABEL}"
  # Stop any ad-hoc background copy from an older setup-virtualhid run.
  sudo pkill -x Karabiner-VirtualHIDDevice-Daemon 2>/dev/null || true
  sudo cp "${PLIST_SRC}" "${PLIST_DEST}"
  sudo chown root:wheel "${PLIST_DEST}"
  sudo chmod 644 "${PLIST_DEST}"

  sudo launchctl bootout "system/${DAEMON_LABEL}" 2>/dev/null || true
  # macOS 26/27: bootstrap can fail with I/O error until the service is enabled.
  sudo launchctl enable "system/${DAEMON_LABEL}" 2>/dev/null || true
  if ! sudo launchctl bootstrap system "${PLIST_DEST}" 2>/dev/null; then
    sudo launchctl enable "system/${DAEMON_LABEL}" 2>/dev/null || true
    sudo launchctl bootstrap system "${PLIST_DEST}"
  fi
  sudo launchctl kickstart -k "system/${DAEMON_LABEL}" 2>/dev/null || true
  return 0
}

echo "==> starting VirtualHID daemon (persistent LaunchDaemon)"
if ! install_daemon_plist; then
  if [[ -x "${DAEMON}" ]]; then
    echo "    fallback: starting daemon in background (will NOT survive reboot)"
    sudo "${DAEMON}" >/tmp/karabiner-virtualhid-daemon.log 2>&1 &
    disown || true
  fi
fi
sleep 0.6

echo "==> disabling Karabiner-Core-Service if present (conflicts with keys-layer)"
osascript -e 'quit app "Karabiner-Elements"' 2>/dev/null || true
sudo launchctl bootout system/org.pqrs.service.daemon.Karabiner-Core-Service 2>/dev/null || true
sudo launchctl disable system/org.pqrs.service.daemon.Karabiner-Core-Service 2>/dev/null || true
sudo killall Karabiner-Core-Service 2>/dev/null || true

driver_enabled() {
  local list
  list="$(systemextensionsctl list 2>/dev/null || true)"
  printf '%s\n' "${list}" \
    | grep 'org.pqrs.Karabiner-DriverKit-VirtualHIDDevice' \
    | grep 'activated enabled' >/dev/null
}

echo
echo "==> status"
if pgrep -x Karabiner-VirtualHIDDevice-Daemon >/dev/null 2>&1; then
  echo "    daemon: running"
else
  echo "    daemon: NOT running"
fi
if driver_enabled; then
  echo "    driver: enabled"
  echo "==> VirtualHID is ready"
else
  echo "    driver: waiting for your approval"
  echo
  echo "==> opening System Settings (macOS requires you to allow this yourself):"
  echo "    General → Login Items & Extensions → Driver Extensions"
  echo "    → enable Karabiner-DriverKit-VirtualHIDDevice"
  open "x-apple.systempreferences:com.apple.LoginItems-Settings.extension" 2>/dev/null || true
fi
