#!/usr/bin/env bash
# Phase D bring-up for a freshly flashed alioth: the DEVICE side of the
# hardware video decode stack that the image build cannot ship, because it
# lives in userdata and dies with a --install reflash. Idempotent -- safe to
# re-run; steps that are already done are skipped, and a re-run with the
# Steam shortcut already present does NOT bounce steam.service.
#
# Run on the device (it configures flatpak user installs, the hub and
# Steam's own library), as the steamos user:
#   scripts/alioth-phaseD-bringup.sh                          # on the phone
#   scripts/alioth-ssh.sh 'bash -s' < scripts/alioth-phaseD-bringup.sh
#
# The image build (make-steamos-alioth.sh phase 4f) ships, and this script
# does NOT: /usr/lib/steamos-arm/va/*.so, /usr/lib/dri/msm_drv_video.so, the
# hub, steamos-arm-video-accel.service + its enable link. A build without
# qemu binfmt on the build host ships none of those -- step 2 says so.
#
# This script ships (userdata):
#   1. the Moonlight flatpak itself (user mode -- the image's system repo
#      /var/lib/flatpak/repo is missing; user installs work and the hub's
#      sync targets ~/.var/app/<ref>, i.e. user installs)
#   2. video-accel-sync: the decoder .so's into the sandbox data folder
#   3. the persistent flatpak override (also re-applied at every login now
#      that Moonlight is in VIDEO_ACCEL_EXTRA)
#   4. the Steam library shortcut, written with steam.service stopped
#      (Steam owns shortcuts.vdf while it runs and rewrites it from its
#      in-memory copy on exit -- docs/alioth.md "Steam 运行时独占
#      shortcuts.vdf")
#
# Every step below was performed by hand on the device first, 2026-12-18;
# the full story is in docs/superpowers/plans/2026-12-15-alioth-video-decode.md.
set -euo pipefail

REF=com.moonlight_stream.Moonlight
log() { printf '[phaseD] %s\n' "$*"; }
warn() { printf '[phaseD] WARN: %s\n' "$*" >&2; }

# 1. Moonlight (flatpak user install).
flatpak --user remote-add --if-not-exists flathub \
  https://flathub.org/repo/flathub.flatpakrepo
if flatpak --user list --app --columns=application 2>/dev/null | grep -qx "$REF"; then
  log "Moonlight already installed"
else
  log "installing Moonlight (a few hundred MB with the runtime)"
  flatpak --user install -y flathub "$REF"
fi

# 2. Decoder files into the sandbox. Needs the image's va dir + hub (phase
#    4f); without them the sync has nothing to copy -- say so loudly.
if [[ -f /usr/lib/steamos-arm/va/msm_drv_video.so && -f /usr/lib/steamos-arm/hub/hub.py ]]; then
  python3 /usr/lib/steamos-arm/hub/hub.py video-accel-sync
  log "video-accel-sync done"
else
  warn "/usr/lib/steamos-arm/va/msm_drv_video.so or the hub is missing --"
  warn "this image was built without phase 4f (the container build needs"
  warn "qemu binfmt on the build host). Rebuild the image with binfmt"
  warn "registered, or the decoder files never reach the sandbox."
fi

# 3. Persistent override: the env the decoder needs. video-accel-sync (and
#    thus the login service) re-applies it via VIDEO_ACCEL_EXTRA; setting it
#    here too means the stack works before the next login.
flatpak override --user "$REF" \
  --env=LIBVA_DRIVERS_PATH="$HOME/.var/app/$REF/.steamos-arm-va" \
  --env=LIBVA_DRIVER_NAME=msm \
  --env=LD_LIBRARY_PATH="$HOME/.var/app/$REF/.steamos-arm-va/lib"
log "flatpak override set"

# 4. Steam library shortcut. Only touches steam.service when the shortcut is
#    not already in shortcuts.vdf.
SHORTCUTS="$(ls -d "$HOME"/.local/share/Steam/userdata/*/config 2>/dev/null | head -1 || true)"
if [[ -n "$SHORTCUTS" ]] && grep -aq "Moonlight" "$SHORTCUTS/shortcuts.vdf" 2>/dev/null; then
  log "Steam shortcut already present -- not touching steam.service"
else
  log "adding the Steam shortcut (briefly stopping steam.service)"
  systemctl --user stop steam.service
  for _ in $(seq 1 20); do
    pgrep -x steam >/dev/null 2>&1 || pgrep -x steamwebhelper >/dev/null 2>&1 || break
    sleep 0.5
  done
  python3 - "$REF" <<'PY'
import sys
sys.path.insert(0, "/usr/lib/steamos-arm/hub")
import hub
ref = sys.argv[1]

def seed(s):
    s.setdefault("custom", {})
    s["custom"]["moonlight"] = {
        "name": "Moonlight",
        "exe": "/usr/bin/flatpak",
        "dir": str(hub.HOME),
        "options": f"run {ref}",
        "tag": "Apps",
    }

hub.update_json(hub.STEAM_FILE, seed)
hub.want_shortcut("custom:moonlight")  # flushes to shortcuts.vdf iff steam is down
PY
  systemctl --user start steam.service
  log "shortcut written; steam.service restarted"
fi

log "done. Test: stream from a host forced to H.264; audio + low phone CPU"
log "during decode are the pass criteria (plan phase E step 16)."
