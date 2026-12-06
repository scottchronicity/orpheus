#!/usr/bin/env bats
# The station host setup make services-install runs before any unit:
# deploy/host/install-packages.sh, deploy/storage/install-data-drive.sh,
# deploy/audio/install-alsa-alias.sh and deploy/models/install-models.sh.
# Every binary that would touch the host (apt-get, dpkg-query, python3.9, lsblk,
# findmnt, mount, systemctl, git lfs) is a stub, and every path is in a sandbox root.

load 'test_helper'
load 'station_stubs'

PKG="$REPO_ROOT/deploy/host/install-packages.sh"
DRIVE="$REPO_ROOT/deploy/storage/install-data-drive.sh"
ALSA="$REPO_ROOT/deploy/audio/install-alsa-alias.sh"
MODELS="$REPO_ROOT/deploy/models/install-models.sh"
ALL_PACKAGES="python3.9 python3.9-venv python3.8-venv git-lfs rsync libportaudio2 libsndfile1 ffmpeg bluez pulseaudio pulseaudio-utils pulseaudio-module-bluetooth"

setup() {
  SB="$BATS_TEST_TMPDIR"; R="$SB/root"
  host_stubs
}

models() {  # fetch then install, as make install-models does
  "$MODELS" --fetch "$SB/manifest" && "$MODELS" --install "$SB/manifest" /data/orpheus
}

# --- packages and uv ------------------------------------------------------------------

@test "packages: a fresh host gets every package and uv 0.11.3" {
  run "$PKG"
  assert_success
  grep -qx "apt-get install -y --no-install-recommends $ALL_PACKAGES" "$SB/calls"
  [ "$("$R/opt/orpheus/tools/uv/bin/uv" --version)" = "uv 0.11.3 (aarch64-unknown-linux-gnu)" ]
  grep -qx 'pip install --disable-pip-version-check --no-cache-dir uv==0.11.3' "$SB/calls"
}

@test "packages: only the missing ones are installed, and a second run installs nothing" {
  touch "$SB/state/pkg.python3.9" "$SB/state/pkg.rsync"
  run "$PKG"; assert_success
  grep -qx 'apt-get install -y --no-install-recommends python3.9-venv python3.8-venv git-lfs libportaudio2 libsndfile1 ffmpeg bluez pulseaudio pulseaudio-utils pulseaudio-module-bluetooth' "$SB/calls"
  : > "$SB/calls"
  run "$PKG"
  assert_success
  assert_output --partial "already"
  [ ! -s "$SB/calls" ] || fail "second run did: $(cat "$SB/calls")"
}

@test "packages: a uv of another version is replaced by the pinned one" {
  mkdir -p "$R/opt/orpheus/tools/uv/bin"
  printf '#!/bin/bash\necho "uv 0.9.0"\n' > "$R/opt/orpheus/tools/uv/bin/uv"; chmod +x "$R/opt/orpheus/tools/uv/bin/uv"
  run "$PKG"
  assert_success
  [[ "$("$R/opt/orpheus/tools/uv/bin/uv" --version)" == "uv 0.11.3"* ]]
}

@test "packages: apt failing stops with the reason" {
  touch "$SB/state/apt-fails"
  run "$PKG"
  assert_failure
  assert_output --partial "apt-get update failed"
  [ ! -e "$R/opt/orpheus/tools/uv" ]
}

# --- the data drive ---------------------------------------------------------------------

@test "drive: the one unmounted ext4 on a free disk goes into fstab by UUID and is mounted" {
  jetson_disks; root_fstab; cp "$R/etc/fstab" "$SB/before"
  run "$DRIVE"
  assert_success
  [ "$(data_line)" = "UUID=$T7 /data/orpheus ext4 defaults,nofail 0 2" ]
  cmp "$SB/before" "$R/etc/fstab.orpheus-before"
  grep -qx 'mount /data/orpheus' "$SB/calls"
  assert_output --partial "mounted read-write from UUID $T7"
}

@test "drive: a drive mounted at /data/orpheus by hand gets its fstab line, and no second mount" {
  jetson_disks; sed -i 's|UUID="'"$T7"'" MOUNTPOINT=""|UUID="'"$T7"'" MOUNTPOINT="/data/orpheus"|' "$SB/state/lsblk"
  echo "$T7 rw,relatime" > "$SB/state/mounted"; root_fstab; mkdir -p "$R/data/orpheus"; touch "$R/data/orpheus/on-the-drive"
  run "$DRIVE"
  assert_success
  [ "$(data_line)" = "UUID=$T7 /data/orpheus ext4 defaults,nofail 0 2" ]
  ! grep -q '^mount ' "$SB/calls"
}

@test "drive: never the boot disk, a disk in use, or a filesystem services cannot own" {
  jetson_disks; root_fstab
  add_disk sdb1 ext4 3333-busy /media/usb; add_disk sdc1 vfat 4444-fat; add_disk sdd1 exfat 5555-ex
  run "$DRIVE"
  assert_success
  [ "$(data_line)" = "UUID=$T7 /data/orpheus ext4 defaults,nofail 0 2" ]
}

@test "drive: an existing fstab line is never edited, only mounted and verified" {
  jetson_disks; root_fstab; echo "UUID=$T7 /data/orpheus ext4 defaults,nofail 0 2" >> "$R/etc/fstab"
  cp "$R/etc/fstab" "$SB/before"
  run "$DRIVE"
  assert_success
  cmp "$SB/before" "$R/etc/fstab"
  [ ! -e "$R/etc/fstab.orpheus-before" ]
  grep -qx 'mount /data/orpheus' "$SB/calls"
}

@test "drive: already mounted, a second run changes nothing and mounts nothing" {
  jetson_disks; root_fstab
  run "$DRIVE"; assert_success
  cp "$R/etc/fstab" "$SB/once"; : > "$SB/calls"
  run "$DRIVE"
  assert_success
  cmp "$SB/once" "$R/etc/fstab"
  ! grep -q '^mount ' "$SB/calls"
}

@test "drive: no candidate stops, says it never formats, and changes nothing" {
  jetson_disks; sed -i '/sda1/d' "$SB/state/lsblk"; root_fstab; cp "$R/etc/fstab" "$SB/before"
  run "$DRIVE"
  assert_failure
  assert_output --partial "no data drive found"
  assert_output --partial "never formats"
  cmp "$SB/before" "$R/etc/fstab"
  ! grep -qE 'mkfs|parted|wipefs|^mount ' "$SB/calls" 2>/dev/null
}

@test "drive: two candidates stop and ask for DATA_DRIVE_UUID; naming one picks it" {
  jetson_disks; add_disk sdb1 xfs 6666-other; root_fstab; cp "$R/etc/fstab" "$SB/before"
  run "$DRIVE"
  assert_failure
  assert_output --partial "DATA_DRIVE_UUID"
  assert_output --partial "UUID=6666-other"
  cmp "$SB/before" "$R/etc/fstab"
  ORPHEUS_DATA_DRIVE_UUID=6666-other run "$DRIVE"
  assert_success
  [ "$(data_line)" = "UUID=6666-other /data/orpheus xfs defaults,nofail 0 2" ]
}

@test "drive: a named UUID that is not attached stops" {
  jetson_disks; root_fstab
  ORPHEUS_DATA_DRIVE_UUID=9999-gone run "$DRIVE"
  assert_failure
  assert_output --partial "no filesystem with UUID=9999-gone"
  [ -z "$(data_line)" ]
}

@test "drive: files already at /data/orpheus on the system disk are never hidden" {
  jetson_disks; root_fstab; mkdir -p "$R/data/orpheus"; touch "$R/data/orpheus/recording.wav"
  run "$DRIVE"
  assert_failure
  assert_output --partial "would hide them"
  [ -z "$(data_line)" ]
}

@test "drive: a line findmnt --verify rejects is not written" {
  jetson_disks; root_fstab; cp "$R/etc/fstab" "$SB/before"; touch "$SB/state/verify-fails"
  run "$DRIVE"
  assert_failure
  cmp "$SB/before" "$R/etc/fstab"
}

@test "drive: a failed or read-only mount is reported" {
  jetson_disks; root_fstab; touch "$SB/state/mount-fails"
  run "$DRIVE"
  assert_failure
  assert_output --partial "mount /data/orpheus failed"
  rm "$SB/state/mount-fails"; echo "$T7 ro,relatime" > "$SB/state/mounted"
  run "$DRIVE"
  assert_failure
  assert_output --partial "read-only"
}

# --- the ALSA alias ------------------------------------------------------------------------

@test "alsa: the UMC interface gets the orpheus_umc alias by its card id" {
  umc_cards; printf 'pcm.!default {\n\ttype hw\n\tcard APE\n}\n' > "$R/etc/asound.conf"; cp "$R/etc/asound.conf" "$SB/before"
  run "$ALSA"
  assert_success
  grep -A3 '^pcm.orpheus_umc {' "$R/etc/asound.conf" | grep -qx '    card U192k'
  grep -A2 '^ctl.orpheus_umc {' "$R/etc/asound.conf" | grep -qx '    card U192k'
  cmp "$SB/before" "$R/etc/asound.conf.orpheus-before"
  head -4 "$R/etc/asound.conf" | cmp - "$SB/before"
}

@test "alsa: an existing alias is left alone, and a second run changes nothing" {
  umc_cards
  run "$ALSA"; assert_success
  cp "$R/etc/asound.conf" "$SB/once"
  run "$ALSA"
  assert_success
  assert_output --partial "already defined"
  cmp "$SB/once" "$R/etc/asound.conf"
}

@test "alsa: no interface connected stops with what to do, and writes nothing" {
  umc_cards; sed -i '/UMC/,+1d' "$R/proc/asound/cards"
  run "$ALSA"
  assert_failure
  assert_output --partial "no Behringer UMC audio interface is connected"
  assert_output --partial "AUDIO_CARD"
  [ ! -e "$R/etc/asound.conf" ]
}

@test "alsa: AUDIO_CARD names another card; an unknown or malformed one stops" {
  umc_cards
  ORPHEUS_AUDIO_CARD='bad id' run "$ALSA"; assert_failure
  ORPHEUS_AUDIO_CARD=Missing run "$ALSA"; assert_failure; assert_output --partial "no ALSA card 'Missing'"
  [ ! -e "$R/etc/asound.conf" ]
  ORPHEUS_AUDIO_CARD=HDA run "$ALSA"
  assert_success
  grep -A3 '^pcm.orpheus_umc {' "$R/etc/asound.conf" | grep -qx '    card HDA'
}

# --- the models ---------------------------------------------------------------------------

@test "models: pointers are fetched, checked against their sha256, installed and verified" {
  models_repo
  run models
  assert_success
  grep -q 'git lfs pull --include=artifacts/models/\*' "$SB/calls"
  for n in birdnet.onnx mt_70.pt labels.json; do cmp "$SB/lfs-store/$n" "$R/data/orpheus/models/$n"; done
  [ ! -e "$R/data/orpheus/models/README.md" ]
  [ "$(stat -c %a "$R/data/orpheus/models/birdnet.onnx")" = 644 ]
  assert_output --partial "3 installed"
}

@test "models: a second run downloads nothing and copies nothing" {
  models_repo
  run models; assert_success
  : > "$SB/calls"
  run models
  assert_success
  ! grep -q 'lfs pull' "$SB/calls"
  assert_output --partial "0 installed, 3 already there and verified"
}

@test "models: a station's own different file is kept, never overwritten" {
  models_repo; mkdir -p "$R/data/orpheus/models"; echo "station labels" > "$R/data/orpheus/models/labels.json"
  run models
  assert_success
  [ "$(cat "$R/data/orpheus/models/labels.json")" = "station labels" ]
  assert_output --partial "kept this station's own"
  cmp "$SB/lfs-store/birdnet.onnx" "$R/data/orpheus/models/birdnet.onnx"
}

@test "models: a download failure or a wrong file stops with the file named" {
  models_repo; touch "$SB/state/lfs-fails"
  run models
  assert_failure
  assert_output --partial "git lfs pull failed"
  [ ! -e "$R/data/orpheus/models" ]
  rm "$SB/state/lfs-fails"; echo "corrupt" > "$SB/lfs-store/mt_70.pt"
  run models
  assert_failure
  assert_output --partial "mt_70.pt has sha256"
  [ ! -e "$R/data/orpheus/models" ]
}

@test "models: no data root means the drive is not mounted, and nothing is written" {
  models_repo; rmdir "$R/data/orpheus"
  run models
  assert_failure
  assert_output --partial "mount the data drive first"
}

# --- wiring ----------------------------------------------------------------------------------

@test "make runs each installer with sudo, and the models fetch as the caller" {
  run make -s -n -C "$REPO_ROOT" install-host-packages install-data-drive install-audio-alias install-models
  assert_success
  assert_output --partial "sudo deploy/host/install-packages.sh"
  assert_output --partial "sudo env ORPHEUS_DATA_DRIVE_UUID=\"\" deploy/storage/install-data-drive.sh \"/data/orpheus\""
  assert_output --partial "sudo env ORPHEUS_AUDIO_CARD=\"\" deploy/audio/install-alsa-alias.sh"
  assert_output --regexp '[^o] deploy/models/install-models.sh --fetch'
  assert_output --partial "sudo deploy/models/install-models.sh --install"
}
