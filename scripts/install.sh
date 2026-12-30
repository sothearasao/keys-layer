#!/usr/bin/env bash
# Install keys-layer from source: build, install, then run keys-layer-setup
# (driver, config, LaunchDaemon, permissions, start).
#
# Usage (from repo root or any cwd):
#   ./scripts/install.sh              # everything; remapping ON at the end
#   ./scripts/install.sh --no-daemon  # binary + config only

set -euo pipefail

NO_DAEMON=0
for arg in "$@"; do
  case "$arg" in
    --no-daemon) NO_DAEMON=1 ;;
    -h|--help)
      sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "unknown option: $arg (try --help)" >&2
      exit 1
      ;;
  esac
done

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "error: keys-layer install is macOS-only" >&2
  exit 1
fi

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

# Real user when invoked via sudo (don't install into /var/root).
REAL_USER="${SUDO_USER:-${USER}}"
if [[ "$REAL_USER" == "root" ]]; then
  echo "error: run as your login user (use sudo only when the script asks), e.g.:" >&2
  echo "  ./scripts/install.sh" >&2
  exit 1
fi
REAL_HOME="$(dscl . -read "/Users/${REAL_USER}" NFSHomeDirectory 2>/dev/null | awk '{print $2}')"
if [[ -z "${REAL_HOME}" || ! -d "${REAL_HOME}" ]]; then
  REAL_HOME="$(eval echo "~${REAL_USER}")"
fi

BIN_DIR="/usr/local/bin"
BIN_PATH="${BIN_DIR}/keys-layer"
SHARE_DIR="/usr/local/share/keys-layer"

echo "==> keys-layer install"
echo "    user:   ${REAL_USER}"
echo "    home:   ${REAL_HOME}"
echo "    binary: ${BIN_PATH}"
echo

# --- build ---
if ! command -v cargo >/dev/null 2>&1; then
  echo "error: cargo not found. Install Rust from https://rustup.rs" >&2
  exit 1
fi

echo "==> building release binary"
# Homebrew rust may ship a broken rust-objcopy; disable strip so release builds work.
export CARGO_PROFILE_RELEASE_STRIP=none
# Build as the login user so cargo cache stays in their home.
if [[ "$(id -un)" == "root" ]]; then
  sudo -u "${REAL_USER}" -H bash -lc "cd $(printf %q "$ROOT") && export CARGO_PROFILE_RELEASE_STRIP=none && cargo build --release -p keys-layer"
else
  cargo build --release -p keys-layer
fi

BUILT="${ROOT}/target/release/keys-layer"
if [[ ! -x "${BUILT}" ]]; then
  echo "error: build succeeded but ${BUILT} is missing" >&2
  exit 1
fi

echo "==> installing binary to ${BIN_PATH}"
sudo mkdir -p "${BIN_DIR}"
sudo cp "${BUILT}" "${BIN_PATH}"
sudo chown root:wheel "${BIN_PATH}"
sudo chmod 755 "${BIN_PATH}"

echo "==> installing helper scripts"
for f in keys-layer-ctl keys-layer-setup; do
  sudo install -o root -g wheel -m 755 "${ROOT}/scripts/${f}" "${BIN_DIR}/${f}"
done
sudo mkdir -p "${SHARE_DIR}/examples"
sudo install -o root -g wheel -m 755 "${ROOT}/scripts/setup-virtualhid.sh" "${SHARE_DIR}/"
sudo install -o root -g wheel -m 644 \
  "${ROOT}/packaging/local.keys-layer.plist.in" \
  "${ROOT}/packaging/org.pqrs.Karabiner-VirtualHIDDevice-Daemon.plist" "${SHARE_DIR}/"
sudo install -o root -g wheel -m 644 "${ROOT}/config.example.toml" "${SHARE_DIR}/examples/"

if command -v swift >/dev/null 2>&1; then
  echo "==> building menu bar app (Keys Layer.app)"
  DEST="${ROOT}/dist" "${ROOT}/scripts/build-menubar-app.sh"
  APP_SRC="${ROOT}/dist/Keys Layer.app"
  APP_DEST="/Applications/Keys Layer.app"
  if [[ -d "${APP_SRC}" ]]; then
    pkill -x KeysLayerMenu 2>/dev/null || true
    sudo rm -rf "${APP_DEST}"
    sudo cp -R "${APP_SRC}" "${APP_DEST}"
    sudo chown -R "${REAL_USER}:staff" "${APP_DEST}" 2>/dev/null || true
    echo "    installed ${APP_DEST}"
  fi
else
  echo "==> skipping menu bar app (swift not found)"
fi

echo
SETUP_ARGS=()
[[ "${NO_DAEMON}" -eq 1 ]] && SETUP_ARGS+=(--no-daemon)
RUN_AS=()
[[ "$(id -u)" -eq 0 ]] && RUN_AS=(sudo -u "${REAL_USER}" -H)
${RUN_AS[@]+"${RUN_AS[@]}"} env KEYS_LAYER_BIN="${BIN_PATH}" \
  "${BIN_DIR}/keys-layer-setup" ${SETUP_ARGS[@]+"${SETUP_ARGS[@]}"}
echo
echo "Uninstall:  ./scripts/uninstall.sh"
