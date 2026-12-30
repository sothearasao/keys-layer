# Menu bar toggle (macOS)

Remapping is a root service the menu starts and stops. It stays **off across a full reboot** until you Turn On. After that it **keeps running through logout/login and sleep** (the menu is only UI; logging out does not stop the service). **Quit & Stop Remapping** is what actually stops it.

Related: [homebrew](./homebrew.md) · [installation](./installation.md) · [prerequisite](./prerequisite.md)

---

## Install (Homebrew — simplest)

```bash
brew install sothearasao/keys-layer/keys-layer
keys-layer-setup
```

**Turn On** in the menu also installs or repairs the driver when it is missing, and creates the config and LaunchDaemon. If macOS is blocking the keyboard, the menu shows **Fix Privacy**.

### From source

```bash
./scripts/install.sh   # → /Applications/Keys Layer.app, then keys-layer-setup
```

---

## Use

| Item | Action |
|------|--------|
| **Turn On** | Starts remapping (admin once; first time seeds config + plist) |
| **Turn Off** | Stops remapping |
| **Quit & Stop Remapping** | Quits the menu **and** stops the remapper |
| **Connected** | Lists **currently plugged-in** keyboards only (not your config allowlist). Toggle **Off** to mute that board completely. Writes `disabled_devices` — **no admin password**. `settings.devices` in config still controls which boards get remapped. |
| **Launch Menu at Login** | Menu icon comes back after login. Remapping itself stays up if you had turned it on (it does not depend on the menu staying open) |
| **Open Config** / **Open Log** | `~/.config/keys-layer/config.toml` / `/var/log/keys-layer.log` |

```bash
keys-layer-ctl status
sudo keys-layer-ctl on
sudo keys-layer-ctl off
sudo keys-layer-ctl devices
keys-layer-ctl device-disable "Apple Internal Keyboard / Trackpad"
keys-layer-ctl device-enable "Apple Internal"
```

---

## Notes

- Keep VirtualHID driver + daemon healthy ([prerequisite](./prerequisite.md)).
- Emergency: **Turn Remapping Off** or `keys-layer-emergency-stop`.
