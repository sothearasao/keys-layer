# Homebrew (macOS)

Install `keys-layer` with Homebrew. The menu bar app lands in **`/Applications`** like a normal Mac app.

Related: [quickstart](./quickstart.md) · [prerequisite](./prerequisite.md) · [menubar](./menubar.md) · [installation](./installation.md)

---

## Install

```bash
brew tap sothearasao/keys-layer https://github.com/sothearasao/keys-layer.git
brew trust sothearasao/keys-layer
brew install sothearasao/keys-layer/keys-layer
keys-layer-setup
```

`keys-layer-setup` does the rest:

1. Installs (or repairs) the Karabiner VirtualHID driver. The download is checked against pqrs.org's Apple signature.
2. Creates `~/.config/keys-layer/config.toml` and the LaunchDaemon.
3. Turns remapping on and opens **Keys Layer** in the menu bar.

macOS makes you approve two things yourself. The command opens the right Settings page and waits:

- **Driver extension** (first time only)
- **Input Monitoring** and **Accessibility** for `$(brew --prefix)/opt/keys-layer/bin/keys-layer`

After that, use the menu bar icon. Remapping stays **off** after a reboot until you turn it on.

For unreleased `main`: `brew install --HEAD sothearasao/keys-layer/keys-layer`

CLI:

```bash
keys-layer-ctl status
sudo keys-layer-ctl on
sudo keys-layer-ctl off
sudo keys-layer-ctl devices
```

---

## Upgrade

```bash
brew update && brew upgrade keys-layer
keys-layer-setup
```

The upgrade replaces the binary, so macOS usually drops its Input Monitoring permission. `keys-layer-setup` detects that and walks you through it.

---

## Troubleshooting

| Symptom | Fix |
|---------|-----|
| `unable to run rust-objcopy` during `brew install` | Fixed in the formula (`CARGO_PROFILE_RELEASE_STRIP=none`). Update the tap / reinstall `--HEAD`. Or: `export CARGO_PROFILE_RELEASE_STRIP=none` and use `./scripts/install.sh`. |
| `A full installation of Xcode.app is required` | Fixed: formula no longer requires Xcode.app. Command Line Tools + `swift` are enough for the menu bar. `brew update` then `brew install --HEAD …` again. |
| `sandbox-exec: sandbox_apply: Operation not permitted` while building menu bar | Fixed: menu bar builds with `swiftc` (no SwiftPM). `brew update` then `brew install --HEAD …` again. |
| Key left of `1` types `§`/`±` instead of `` ` ``/`~` | Fixed in **v0.1.6+** (`iso_grave_swap` off by default). `brew update && brew upgrade keys-layer`, then toggle Off/On. If you still need the old swap: `iso_grave_swap = true` in config. |
| Keyboard freezes every few seconds after macOS upgrade; log shows `connect_failed asio.system:2` | VirtualHID **daemon** not running. `keys-layer-emergency-stop`, then `keys-layer-setup` (repairs the driver and starts again). |
| Dead keyboard after logout/login | VirtualHID’s user daemon restarts after the remapper. Current builds wait and reseize instead of exiting. `brew upgrade --fetch-HEAD keys-layer`, then Turn Off and Turn On once so the new binary and plist (`KeepAlive=true`) load. Logout no longer stops remapping; only **Quit & Stop Remapping** does. |
| Keyboard lag / log fills with `virtual_hid_keyboard_ready` | Fixed: no sink check on every key. Upgrade + Turn Off/On. |
| `keys-layer-setup: command not found` | Install failed — fix the build first, then `brew install …` again |
| Cursor stuck / keyboard dies with BT mouse | Set `devices = ["Apple Internal"]` (see [configuration.md](./configuration.md#listing-devices)); upgrade past the seize filter fix |
| Keyboard dead after sleep / remapper wedged | **Emergency (mouse OK):** `keys-layer-emergency-stop` or menu **Turn Remapping Off**. |

### Keyboard dead right now

```bash
sudo launchctl bootout system/local.keys-layer
sudo pkill -9 -x keys-layer
```

---

## Uninstall

```bash
keys-layer-emergency-stop 2>/dev/null || true
brew uninstall keys-layer
sudo rm -f /Library/LaunchDaemons/local.keys-layer.plist
rm -rf "/Applications/Keys Layer.app"
# optional: brew untap sothearasao/keys-layer
```

Homebrew removes the Cellar copy; delete `/Applications/Keys Layer.app` yourself (or leave it — it will call missing brew paths).
