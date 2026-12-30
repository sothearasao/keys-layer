# Homebrew formula for keys-layer (macOS only).
#
#   brew tap sothearasao/keys-layer https://github.com/sothearasao/keys-layer.git
#   brew trust sothearasao/keys-layer
#   brew install sothearasao/keys-layer/keys-layer
#   # or, for unreleased main: brew install --HEAD sothearasao/keys-layer/keys-layer
#
# After install or upgrade: keys-layer-setup

class KeysLayer < Formula
  desc "Hold-to-layer keyboard remapper for macOS (Karabiner VirtualHID)"
  homepage "https://github.com/sothearasao/keys-layer"
  # Stable snapshot of main (one-command setup, driver self-repair, reseize leak fix).
  # v0.1.3 / v0.1.4 archives are missing keys-layer-emergency-stop.sh.
  url "https://github.com/sothearasao/keys-layer/archive/948be9e1c9e14f5da3ce6e5a0ed01a395ed8a3ea.tar.gz"
  sha256 "dc976313d4b902b9b97e48d537146b56e9d1f1c53e5a54623c304c46771bea85"
  version "0.1.13"
  license "MIT"
  head "https://github.com/sothearasao/keys-layer.git", branch: "main"

  depends_on :macos
  depends_on "rust" => :build
  # Menu bar builds with Swift from Xcode *or* Command Line Tools — do not
  # depends_on xcode (that forces full Xcode.app and breaks CLT-only Macs).

  def install
    # Homebrew's rust bottle ships `rust-objcopy` as a symlink to `llvm-objcopy`.
    # On current llvm bottles that tool is often missing / the symlink breaks after
    # relocation, and `cargo install --release` then fails with:
    #   unable to run `rust-objcopy`: No such file or directory
    # Disable release stripping so the build does not need rust-objcopy.
    ENV["CARGO_PROFILE_RELEASE_STRIP"] = "none"

    system "cargo", "install", *std_cargo_args(path: "crates/keys-layer")

    # Build the menu bar BEFORE pkgshare.install — Homebrew moves installed
    # sources out of the buildpath, which broke embedding keys-layer-ctl.
    if which("swift")
      system "./scripts/build-menubar-app.sh"
      prefix.install "dist/Keys Layer.app"
      (bin/"keys-layer-menu").write <<~SH
        #!/bin/bash
        set -euo pipefail
        export KEYS_LAYER_CTL="#{opt_bin}/keys-layer-ctl"
        SRC="#{opt_prefix}/Keys Layer.app"
        DEST="/Applications/Keys Layer.app"
        if [[ -d "${SRC}" ]]; then
          # Always refresh /Applications — brew post_install often cannot write
          # there, so an old copy would otherwise stick around forever.
          pkill -x KeysLayerMenu 2>/dev/null || true
          rm -rf "${DEST}"
          cp -R "${SRC}" "${DEST}"
          open "${DEST}"
        else
          echo "error: Keys Layer.app not found at ${SRC}" >&2
          exit 1
        fi
      SH
      chmod 0755, bin/"keys-layer-menu"
    else
      opoo "swift not found; skipping Keys Layer.app (install Xcode CLT to build it)"
    end

    (pkgshare/"examples").install "config.example.toml"
    pkgshare.install "packaging/local.keys-layer.plist.in"
    pkgshare.install "packaging/org.pqrs.Karabiner-VirtualHIDDevice-Daemon.plist"
    pkgshare.install "scripts/setup-virtualhid.sh"
    pkgshare.install "scripts/keys-layer-setup"
    pkgshare.install "scripts/keys-layer-emergency-stop.sh"
    pkgshare.install "scripts/keys-layer-ctl"

    # Wrappers so helpers find share files / binary via env (stable across upgrades).
    (bin/"keys-layer-setup").write <<~SH
      #!/bin/bash
      set -euo pipefail
      export KEYS_LAYER_BIN="#{opt_bin}/keys-layer"
      export KEYS_LAYER_EXAMPLE="#{pkgshare}/examples/config.example.toml"
      export KEYS_LAYER_PLIST_IN="#{pkgshare}/local.keys-layer.plist.in"
      exec "#{pkgshare}/keys-layer-setup" "$@"
    SH
    chmod 0755, bin/"keys-layer-setup"
    chmod 0755, pkgshare/"keys-layer-setup"

    (bin/"keys-layer-ctl").write <<~SH
      #!/bin/bash
      set -euo pipefail
      export KEYS_LAYER_BIN="#{opt_bin}/keys-layer"
      export KEYS_LAYER_EXAMPLE="#{pkgshare}/examples/config.example.toml"
      export KEYS_LAYER_PLIST_IN="#{pkgshare}/local.keys-layer.plist.in"
      exec "#{pkgshare}/keys-layer-ctl" "$@"
    SH
    chmod 0755, bin/"keys-layer-ctl"
    chmod 0755, pkgshare/"keys-layer-ctl"

    (bin/"keys-layer-emergency-stop").write <<~SH
      #!/bin/bash
      set -euo pipefail
      exec "#{pkgshare}/keys-layer-emergency-stop.sh" "$@"
    SH
    chmod 0755, bin/"keys-layer-emergency-stop"
    chmod 0755, pkgshare/"keys-layer-emergency-stop.sh"
  end

  def post_install
    app_src = prefix/"Keys Layer.app"
    return unless app_src.directory?

    # Prefer /Applications; brew post_install often cannot write there — fall back
    # is opt_prefix (keys-layer-menu copies into /Applications on first open).
    dest = Pathname.new("/Applications/Keys Layer.app")
    begin
      FileUtils.rm_rf(dest) if dest.exist?
      FileUtils.cp_r(app_src, dest)
      ohai "Installed Keys Layer.app → #{dest}"
    rescue StandardError => e
      opoo "Could not copy to /Applications (#{e.message}). Run: keys-layer-menu"
    end
  end

  def caveats
    <<~EOS
      Finish setup, and run again after every upgrade:
        keys-layer-setup

      It installs the Karabiner VirtualHID driver if needed, starts remapping and
      opens the menu bar app. macOS asks you to approve two things yourself:
        • the driver extension (first time only)
        • Input Monitoring + Accessibility for
            #{opt_bin}/keys-layer
          (again after an upgrade, because the binary changed)

      Remapping stays off after a reboot until you turn it on in the menu bar.
      Emergency stop: keys-layer-emergency-stop
      Docs: #{homepage}
    EOS
  end

  test do
    assert_path_exists bin/"keys-layer"
    assert_predicate bin/"keys-layer-setup", :executable?
    assert_predicate bin/"keys-layer-emergency-stop", :executable?
    assert_predicate bin/"keys-layer-ctl", :executable?
    assert_path_exists pkgshare/"setup-virtualhid.sh"
    assert_path_exists pkgshare/"org.pqrs.Karabiner-VirtualHIDDevice-Daemon.plist"
    assert_match "keys-layer-setup", shell_output("#{bin}/keys-layer-setup --help")
  end
end
