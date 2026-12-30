# Quick install

Minimal setup for **macOS**. Details: [prerequisite](./prerequisite.md) · [installation](./installation.md) · [homebrew](./homebrew.md) · [configuration](./configuration.md)

> **Always required:** Karabiner VirtualHID (driver + daemon) and Privacy permissions. That is by design on macOS — see [prerequisite.md](./prerequisite.md).
>
> **F-row:** On Apple keyboards, F1–F2 / F5–F12 act as brightness, backlight, media, and volume. **F3/F4 stay F-keys** (no Mission Control / Spotlight). Full table: [configuration.md](./configuration.md#f1f12-behavior-macos).

---

## Option A — Homebrew

```bash
brew tap sothearasao/keys-layer https://github.com/sothearasao/keys-layer.git
brew trust sothearasao/keys-layer
brew install sothearasao/keys-layer/keys-layer
keys-layer-setup
```

`keys-layer-setup` installs the driver, starts remapping and opens the menu bar app. It pauses for the two approvals only you can give (driver extension, then Input Monitoring + Accessibility).

Run it again after every `brew upgrade`. More: [homebrew.md](./homebrew.md).

---

## Option B — From source

Needs [Rust](https://rustup.rs) and the Xcode Command Line Tools.

```bash
cd /path/to/keys-layer
./scripts/install.sh
```

This builds everything, then runs the same `keys-layer-setup`. The binary to approve is `/usr/local/bin/keys-layer`.

---

## Check

```bash
keys-layer-ctl status          # on
tail -20 /var/log/keys-layer.log
```

You want `keys-layer (DriverKit) running` and **no** `not permitted`. If anything is off, run `keys-layer-setup` again.

Edit config: `~/.config/keys-layer/config.toml` — **hot-reloads on save** (watch the log for `config reloaded OK` or `FAILED`).

---

## Undo

```bash
./scripts/uninstall.sh           # keep config
./scripts/uninstall.sh --purge   # delete config too
```
