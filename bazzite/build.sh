#!/usr/bin/env bash
# Runs INSIDE the Containerfile build. Bakes the SYSTEM layer only — no network
# calls, no per-user state (that's first-boot's job). The shared payload was
# synced to /usr/share/lava-chicken by CI before build.
set -euo pipefail
PAY=/usr/share/lava-chicken
echo "[lava-chicken build] baking system layer for user '${LAVA_GITHUB_USER:-hartsock}'"

# Record the GitHub username the box pulls SSH keys from at first boot.
mkdir -p "$PAY"
echo "${LAVA_GITHUB_USER:-hartsock}" > "$PAY/github-user"
# Box + agent name (default nugget; e.g. arcade). Sets hostname + agent identity.
echo "${LAVA_BOX_NAME:-nugget}" > "$PAY/box-name"
# Variant marker (stable|deck) — provisioning branches on this (see #23).
echo "${LAVA_VARIANT:-stable}" > "$PAY/variant"
# GPU flavor (amd|nvidia): which image line this is; `lacos mode` refuses lines we do not build.
echo "${LAVA_GPU:-amd}" > "$PAY/gpu"
# VERSION is synced into $PAY by CI; also surface it for `bootc`/support.
[ -r "$PAY/VERSION" ] && install -D -m0644 "$PAY/VERSION" /etc/lava-chicken/version || true

# Payload executables must be executable in the image.
chmod +x "$PAY"/provision/*.sh "$PAY"/bin/* "$PAY"/libexec/* 2>/dev/null || true

# bootc-image-builder depsolves the image's dnf repos when generating the ISO/
# qcow2; Bazzite's Terra repos reference GPG keys not present in the image, which
# breaks the depsolve ("Failed to retrieve GPG key for repo 'terra-mesa'"). Drop
# them — a bootc image updates by rebasing (not dnf), and mesa is already baked in.
rm -f /etc/yum.repos.d/terra*.repo || true

# --- ollama: BAKE the model server into the image (#28) ----------------------
# v0.0.1 shipped no ollama installer at all — the resident agent was dead on
# arrival. Bake it here: the official tarball's layout (bin/, lib/ollama/)
# extracts straight into REAL /usr (NOT /usr/local, which is a /var/usrlocal
# symlink on ostree and is not part of the committed image). Unit + sysusers
# are ours (loopback-only, models in /var/lib/ollama). Weekly rebuilds track
# the latest release, same policy as newt.
if [ ! -x /usr/bin/ollama ]; then
  echo "[lava-chicken build] baking ollama (official linux-amd64, zstd tarball)"
  # Official release layout is bin/ollama + lib/ollama/ -> extracts straight into
  # REAL /usr. Artifact is .tar.zst (NOT .tgz — ollama switched formats; the old
  # ollama.com/download/*.tgz URL 404s). Stable 'latest' URL, weekly rebuilds
  # track releases (same policy as newt). Needs zstd (Fedora/Bazzite ships it).
  command -v zstd >/dev/null 2>&1 || rpm-ostree install --idempotent zstd 2>/dev/null || dnf install -y zstd 2>/dev/null || true
  curl -fsSL --retry 3 \
    https://github.com/ollama/ollama/releases/latest/download/ollama-linux-amd64.tar.zst \
    | tar --zstd -x -C /usr
  test -x /usr/bin/ollama || { echo "FATAL: ollama bake failed (url/format?)"; exit 1; }
fi
install -D -m0644 "$PAY/systemd/ollama.service"  /usr/lib/systemd/system/ollama.service
install -D -m0644 "$PAY/sysusers/ollama.conf"    /usr/lib/sysusers.d/ollama.conf

# aplay for the pre-session boot sound (Bazzite may already ship alsa-utils).
rpm-ostree install --idempotent alsa-utils 2>/dev/null \
  || dnf install -y alsa-utils 2>/dev/null || true

# Plymouth SCRIPT plugin (#31): our theme is a script theme and Bazzite does NOT
# ship the plugin — real hardware failed with "/usr/lib64/plymouth/script.so
# does not exist". Bake it, and fail the build loudly if it cannot be installed
# (a silent miss here means no boot splash on every box).
rpm-ostree install --idempotent plymouth-plugin-script 2>/dev/null \
  || dnf install -y plymouth-plugin-script 2>/dev/null || true
[ -e /usr/lib64/plymouth/script.so ] \
  || { echo "FATAL: plymouth script plugin missing after install"; exit 1; }

# --- Plymouth boot splash (nugget + "Lava Chicken OS") ----------------------
# Install the theme and make it the default. Regenerating the initramfs (-R) in
# a bootc build depends on dracut being available here. VERIFY on a real build;
# if -R can't run at build time, a first-boot `plymouth-set-default-theme -R` or
# an initramfs rebuild in the image pipeline is the fallback.
if [ -d "$PAY/plymouth/lava-chicken" ]; then
  install -d -m0755 /usr/share/plymouth/themes/lava-chicken
  cp -f "$PAY"/plymouth/lava-chicken/* /usr/share/plymouth/themes/lava-chicken/
  plymouth-set-default-theme -R lava-chicken 2>/dev/null \
    || plymouth-set-default-theme lava-chicken 2>/dev/null \
    || echo "[lava-chicken build] VERIFY: set plymouth theme + rebuild initramfs on-box"
fi

# Place payload files into their system locations.
install -D -m0644 "$PAY/sysusers/nugget.conf"            /usr/lib/sysusers.d/nugget.conf
install -D -m0644 "$PAY/tmpfiles/lava-chicken.conf"      /usr/lib/tmpfiles.d/lava-chicken.conf
install -D -m0644 "$PAY/polkit/50-nugget-tui.rules"      /etc/polkit-1/rules.d/50-nugget-tui.rules
install -D -m0644 "$PAY/desktop/nugget-agent.desktop"    /usr/share/applications/nugget-agent.desktop
install -D -m0755 "$PAY/libexec/nugget-grant-tui"        /usr/libexec/nugget-grant-tui
install -D -m0755 "$PAY/bin/nugget-agentctl"             /usr/bin/nugget-agentctl
install -D -m0755 "$PAY/bin/lacos"                       /usr/bin/lacos
install -D -m0755 "$PAY/bin/nugget"                      /usr/bin/nugget
# lacos-pull-models / lacos-install-apps / lacos-setup already live under
# $PAY/bin (= /usr/share/lava-chicken/bin) from the payload sync — no install
# needed (installing onto themselves errors "same file"). The units + find_bin
# reference them there directly.
install -D -m0644 "$PAY/desktop/lacos-setup.desktop"     /usr/share/applications/lacos-setup.desktop
install -D -m0644 "$PAY/profile.d/lava-chicken.sh"       /etc/profile.d/lava-chicken.sh
# Default wallpaper: bake to a standard KDE location + a first-login autostart
# that applies it once (so it's the default for every user, incl. the kids).
# Nugget launcher icon (#40): install the mascot avatar into the icon theme so
# the desktop entry's Icon=nugget resolves to the real face, not a stock smiley.
[ -r "$PAY/brand/nugget-avatar.png" ] && install -D -m0644 "$PAY/brand/nugget-avatar.png" /usr/share/icons/hicolor/256x256/apps/nugget.png
[ -r "$PAY/brand/wallpaper.png" ] && install -D -m0644 "$PAY/brand/wallpaper.png" /usr/share/wallpapers/lava-chicken/wallpaper.png
install -D -m0644 "$PAY/autostart/lava-chicken-wallpaper.desktop" /etc/skel/.config/autostart/lava-chicken-wallpaper.desktop

# --- Login-screen background (plasma-login-manager greeter, #50) --------------
# The greeter reads /usr/lib/plasmalogin/defaults.conf; per the package README,
# MANAGED images set the default wallpaper there. Point it at our login art
# (ships in the payload brand dir). A user's own choice via System Settings ->
# Login Screen writes /etc/plasmalogin.conf and overrides this — so it's only
# the DEFAULT. Guarded: the deck variant / any base without plasma-login-manager
# simply skips (defaults.conf absent).
LOGIN_IMG="$PAY/brand/lava_chicken_os_login.png"
PLD=/usr/lib/plasmalogin/defaults.conf
if [ -r "$LOGIN_IMG" ] && [ -f "$PLD" ]; then
  # plasmalogin's plugin selector key is WallpaperPluginId (NOT WallpaperPlugin —
  # that typo is silently ignored, leaving the default background). file:// + an
  # absolute path yields the required three slashes.
  sed -i "s|^WallpaperPlugin=|WallpaperPluginId=|" "$PLD" 2>/dev/null || true
  if grep -q '^Image=file://' "$PLD"; then
    sed -i "s|^Image=file://.*|Image=file://$LOGIN_IMG|; s|^PreviewImage=file://.*|PreviewImage=file://$LOGIN_IMG|" "$PLD"
  else
    printf '\n[Greeter]\nWallpaperPluginId=org.kde.image\n\n[Greeter][Wallpaper][org.kde.image][General]\nImage=file://%s\nPreviewImage=file://%s\n' \
      "$LOGIN_IMG" "$LOGIN_IMG" >> "$PLD"
  fi
  echo "[lava-chicken build] plasma-login background -> $LOGIN_IMG"
fi
for u in lava-chicken-boot-sound.service nugget-agent-tmux.service nugget-agent-grant@.service \
         lava-chicken-models.service lava-chicken-apps.service lava-chicken-skills.service; do
  install -D -m0644 "$PAY/systemd/$u" "/usr/lib/systemd/system/$u"
done

# Enable system services.
#  - sshd + firstboot: enabled directly (their /etc symlinks are committed).
#  - boot-sound + nugget-agent-tmux: via the baked 80-lava-chicken.preset, which
#    `systemctl preset` applies here (preferred over enable for baked units).
systemctl enable sshd.service
systemctl enable lava-chicken-firstboot.service
systemctl preset lava-chicken-boot-sound.service nugget-agent-tmux.service \
  lava-chicken-models.service lava-chicken-apps.service lava-chicken-skills.service \
  ollama.service 2>/dev/null || true

# --- never idle-suspend (#33): this is an always-on console/streamer/agent box.
# KDE default idle-suspend put a real box to SLEEP mid-provisioning and would
# equally kill Sunshine sessions and SSH admin. Mask the sleep path in the image.
systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target 2>/dev/null || true

# --- LaCOS branding in os-release (neofetch / `cat /etc/os-release` flex) ----
# Rebrand PRETTY_NAME + add LaCOS fields; keep ID (Bazzite-derived) so nothing
# downstream breaks. /usr/lib/os-release is the source; /etc/os-release links it.
OSR=/usr/lib/os-release
[ -f "$OSR" ] || OSR=/etc/os-release
if [ -f "$OSR" ]; then
  sed -i 's/^PRETTY_NAME=.*/PRETTY_NAME="Lava Chicken OS (LaCOS)"/' "$OSR" || true
  grep -q '^VARIANT_ID=lacos' "$OSR" || {
    printf 'VARIANT="Lava Chicken OS"\nVARIANT_ID=lacos\nLACOS_VERSION="%s"\n' \
      "$(cat "$PAY/VERSION" 2>/dev/null || echo 0.0.1)" >> "$OSR"
  }
fi

echo "[lava-chicken build] system layer done"
