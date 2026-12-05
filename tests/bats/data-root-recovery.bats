#!/usr/bin/env bats
# deploy/storage/install-data-root-recovery.sh and scripts/verify-data-root-recovery.sh:
# when the data drive drops out and comes back, Orpheus must come back too
# (jetson1, 2026-11-22: a USB drop 110 s after boot stopped every data-root
# service, the drive returned, and nothing remounted it or restarted them).
# A fake systemctl/udevadm stand in; the installer writes a sandbox root.

load 'test_helper'

INSTALL="$REPO_ROOT/deploy/storage/install-data-root-recovery.sh"
CHECK="$REPO_ROOT/scripts/verify-data-root-recovery.sh"
UUID=84ad2057-1fe4-4365-a76c-c4ebbd7dd5e8

setup() {
  SB="$BATS_TEST_TMPDIR"
  mkdir -p "$SB/state" "$SB/root/etc"
  # state/<unit>.<Property> is what `systemctl show` reports, state/<unit>.enabled
  # what is-enabled reports. Every systemctl and udevadm call is logged.
  cat > "$SB/systemctl" <<EOF2
#!/bin/bash
echo "systemctl \$*" >> "$SB/calls"
case "\$1" in
  is-enabled) cat "$SB/state/\$2.enabled" 2>/dev/null || echo disabled ;;
  show) cat "$SB/state/\$2.\$4" 2>/dev/null ;;
esac
EOF2
  printf '#!/bin/bash\necho "udevadm $*" >> "%s/calls"\n' "$SB" > "$SB/udevadm"
  # By default the drive is not present now: findfs finds nothing.
  printf '#!/bin/bash\necho "findfs $*" >> "%s/calls"\nexit 1\n' "$SB" > "$SB/findfs"
  chmod +x "$SB/systemctl" "$SB/udevadm" "$SB/findfs"
  export SYSTEMCTL="$SB/systemctl" UDEVADM="$SB/udevadm" FINDFS="$SB/findfs" ORPHEUS_RECOVERY_ROOT="$SB/root"
  unset ORPHEUS_DATA_DRIVE_TIMEOUT
  RULE="$SB/root/etc/udev/rules.d/90-orpheus-data-root.rules"
}

# present_drive <disk> <timeout> [whole]: the drive is attached now. findfs
# resolves the fstab identity to /dev/<disk>1, a partition (or to /dev/<disk>
# itself with "whole"), laid out as sysfs does: /sys/class/block/<name> links into
# /sys/devices/.../block/<disk>, whose device/timeout is the SCSI command timeout.
present_drive() {
  local disk="$1" dev="$1" sys="$SB/root/sys/devices/usb/host0/block/$1"
  [ "${3:-}" = whole ] || dev="${1}1"
  printf '#!/bin/bash\necho "findfs $*" >> "%s/calls"\necho /dev/%s\n' "$SB" "$dev" > "$SB/findfs"
  mkdir -p "$sys/device" "$SB/root/sys/class/block"
  echo "$2" > "$sys/device/timeout"
  ln -sfn "../../devices/usb/host0/block/$disk" "$SB/root/sys/class/block/$disk"
  if [ "$dev" != "$disk" ]; then
    mkdir -p "$sys/$dev"; echo 1 > "$sys/$dev/partition"
    ln -sfn "../../devices/usb/host0/block/$disk/$dev" "$SB/root/sys/class/block/$dev"
  fi
  TIMEOUT_FILE="$sys/device/timeout"
}
timeout_lines() { grep -E 'device/timeout' "$RULE"; }

fstab() { printf '%s\n' "/dev/root / ext4 defaults 0 1" "$1 /data/orpheus ext4 defaults,nofail 0 2" > "$SB/root/etc/fstab"; }
set_prop() { printf '%s\n' "$3" > "$SB/state/$1.$2"; }
service() {  # <name> <enabled|disabled>: an installed data-root service
  set_prop "$1.service" LoadState loaded
  echo "$2" > "$SB/state/$1.service.enabled"
}

# --- installer ---------------------------------------------------------------

@test "install: the drive named by UUID in fstab starts its mount when it appears" {
  fstab "UUID=$UUID"
  run "$INSTALL"
  [ "$status" -eq 0 ]
  grep -qx "ACTION!=\"remove\", SUBSYSTEM==\"block\", ENV{ID_FS_UUID}==\"$UUID\", ENV{SYSTEMD_WANTS}+=\"data-orpheus.mount\"" "$RULE"
}

@test "install: reloads udev and systemd, and starts, restarts or re-triggers nothing" {
  fstab "UUID=$UUID"
  run "$INSTALL"
  [ "$status" -eq 0 ]
  grep -qx "udevadm control --reload" "$SB/calls"
  grep -qx "systemctl daemon-reload" "$SB/calls"
  ! grep -qE 'trigger|systemctl (start|stop|restart|try-restart|reload-or-restart)|--now' "$SB/calls"
}

@test "install: a LABEL= or PARTUUID= entry maps to the matching udev property" {
  fstab "LABEL=orpheus-data"
  run "$INSTALL"
  grep -q 'ENV{ID_FS_LABEL}=="orpheus-data"' "$RULE"
  fstab "PARTUUID=6a90dd88-aacf-4fa5-980b-0ce993528484"
  run "$INSTALL"
  grep -q 'ENV{ID_PART_ENTRY_UUID}=="6a90dd88-aacf-4fa5-980b-0ce993528484"' "$RULE"
}

@test "install: a kernel device name gets no rule, and install-host carries on" {
  # The name changes when the drive reconnects (sde -> sdf). Exit 0 so the rest
  # of make install-host still runs; verify-deploy reports it instead.
  fstab "/dev/sde1"
  run "$INSTALL"
  [ "$status" -eq 0 ]
  [[ "$output" == *"WARNING"*"UUID="* ]]
  [ ! -e "$RULE" ]
}

@test "install: a network share is not a drive to recover" {
  fstab "nas:/export/orpheus"
  run "$INSTALL"
  [ "$status" -eq 0 ]
  [[ "$output" == *"not a local drive"* ]]
  [ ! -e "$RULE" ]
}

@test "install: /dev/disk/by-* paths map to the same stable identifiers" {
  fstab "/dev/disk/by-uuid/$UUID"
  run "$INSTALL"
  grep -q "ENV{ID_FS_UUID}==\"$UUID\"" "$RULE"
  fstab "/dev/disk/by-partuuid/6a90dd88-aacf-4fa5-980b-0ce993528484"
  run "$INSTALL"
  grep -q 'ENV{ID_PART_ENTRY_UUID}=="6a90dd88-aacf-4fa5-980b-0ce993528484"' "$RULE"
}

@test "install: a data root that is not its own fstab entry needs nothing" {
  printf '/dev/root / ext4 defaults 0 1\n' > "$SB/root/etc/fstab"
  run "$INSTALL"
  [ "$status" -eq 0 ]
  [[ "$output" == *"nothing installed"* ]]
  [ ! -e "$RULE" ]
}

@test "install: any disk UUID works; nothing about jetson1 is built in" {
  other=0b1c2d3e-4f50-6172-8394-a5b6c7d8e9f0
  fstab "UUID=$other"
  run "$INSTALL"
  [ "$status" -eq 0 ]
  grep -q "ENV{ID_FS_UUID}==\"$other\"" "$RULE"
  ! grep -q "$UUID" "$RULE"
}

@test "install: refuses a data drive mounted anywhere but /data/orpheus" {
  # The units require and restart with data-orpheus.mount; a rule for another
  # mount would remount the drive but never bring the services back.
  printf 'UUID=%s /srv/orpheus-data ext4 defaults,nofail 0 2\n' "$UUID" > "$SB/root/etc/fstab"
  run "$INSTALL" /srv/orpheus-data
  [ "$status" -eq 1 ]
  [[ "$output" == *"Mount the data drive at /data/orpheus"* ]]
  [ ! -e "$RULE" ]
}

@test "install: refuses a drive mounted at /data, with /data/orpheus a directory on it" {
  # data-orpheus.mount never exists then, so nothing would restart the services.
  printf '%s\n' "/dev/root / ext4 defaults 0 1" "UUID=$UUID /data ext4 defaults,nofail 0 2" > "$SB/root/etc/fstab"
  run "$INSTALL"
  [ "$status" -eq 1 ]
  [[ "$output" == *"mounts /data"*"Mount the data drive at /data/orpheus"* ]]
  [ ! -e "$RULE" ]
}

@test "install: a network share at /data is still nothing to recover" {
  printf '%s\n' "/dev/root / ext4 defaults 0 1" "nas:/export /data nfs defaults 0 0" > "$SB/root/etc/fstab"
  run "$INSTALL"
  [ "$status" -eq 0 ]
  [[ "$output" == *"not a local drive"* ]]
  [ ! -e "$RULE" ]
}

@test "install: a development data root under a separately mounted /home needs nothing" {
  printf '%s\n' "/dev/root / ext4 defaults 0 1" "UUID=$UUID /home ext4 defaults 0 2" > "$SB/root/etc/fstab"
  run "$INSTALL" /home/dev/data/orpheus
  [ "$status" -eq 0 ]
  [ ! -e "$RULE" ]
}

@test "install: a development data root outside fstab needs nothing" {
  printf '/dev/root / ext4 defaults 0 1\n' > "$SB/root/etc/fstab"
  run "$INSTALL" "$HOME/data/orpheus"
  [ "$status" -eq 0 ]
  [ ! -e "$RULE" ]
}

@test "install: is idempotent and leaves no temporary file in rules.d" {
  fstab "UUID=$UUID"
  run "$INSTALL"
  run "$INSTALL"
  [ "$status" -eq 0 ]
  [ "$(ls "$SB/root/etc/udev/rules.d")" = "90-orpheus-data-root.rules" ]
}

# --- the data drive's SCSI command timeout -------------------------------------
# jetson1's T7 came up with a 1 s command timeout: under sustained reads (the
# 8.35 GB database backup, 2026-11-23) every slow read was aborted and the drive
# reset four times in 15 s. At 30 s the same backup finished with no error.

@test "timeout: the drive's SCSI command timeout defaults to 30 s, for a partition or a whole-disk filesystem" {
  fstab "UUID=$UUID"
  run "$INSTALL"
  [ "$status" -eq 0 ]
  grep -qxF "ACTION!=\"remove\", SUBSYSTEM==\"block\", ENV{DEVTYPE}==\"partition\", ENV{ID_FS_UUID}==\"$UUID\", SUBSYSTEMS==\"scsi\", RUN+=\"/bin/sh -c 'echo 30 > /sys%p/../device/timeout'\"" "$RULE"
  grep -qxF "ACTION!=\"remove\", SUBSYSTEM==\"block\", ENV{DEVTYPE}==\"disk\", ENV{ID_FS_UUID}==\"$UUID\", SUBSYSTEMS==\"scsi\", ATTR{device/timeout}=\"30\"" "$RULE"
  [ "$(timeout_lines | wc -l)" -eq 2 ]
}

@test "timeout: ORPHEUS_DATA_DRIVE_TIMEOUT sets the value" {
  fstab "UUID=$UUID"
  ORPHEUS_DATA_DRIVE_TIMEOUT=120 run "$INSTALL"
  [ "$status" -eq 0 ]
  [ "$(timeout_lines | grep -cE "echo 120 >|=\"120\"")" -eq 2 ]
  ! grep -qE 'echo 30 >|="30"' "$RULE"
}

@test "timeout: refuses a value that is not a whole number of seconds, before writing anything" {
  fstab "UUID=$UUID"
  present_drive sdq 1
  for bad in 0 -5 abc 1.5 "30 " 007; do
    ORPHEUS_DATA_DRIVE_TIMEOUT="$bad" run "$INSTALL"
    [ "$status" -eq 1 ] || fail "accepted '$bad'"
    [[ "$output" == *"ORPHEUS_DATA_DRIVE_TIMEOUT"* ]] || fail "no reason given for '$bad'"
    [ ! -e "$RULE" ] || fail "wrote a rule for '$bad'"
  done
  [ "$(cat "$TIMEOUT_FILE")" = 1 ]
}

@test "timeout: applies to the data drive only, by its fstab identity, never by kernel name" {
  fstab "PARTUUID=6a90dd88-aacf-4fa5-980b-0ce993528484"
  run "$INSTALL"
  [ "$status" -eq 0 ]
  [ "$(timeout_lines | wc -l)" -eq 2 ]
  while read -r line; do
    [[ "$line" == *'ENV{ID_PART_ENTRY_UUID}=="6a90dd88-aacf-4fa5-980b-0ce993528484"'* ]] || fail "not scoped to the drive: $line"
    [[ "$line" == *'SUBSYSTEMS=="scsi"'* ]] || fail "not limited to SCSI disks: $line"
  done < <(timeout_lines)
  ! grep -qE 'KERNEL|sd[a-z]|/dev/' "$RULE"
}

@test "timeout: set on every appearance of the drive (boot and replug), with the mount rule's match" {
  # Udev applies the rule on the drive's add event, at boot (coldplug) and on
  # a replug alike: the setting persists without anything re-run.
  fstab "UUID=$UUID"
  run "$INSTALL"
  [ "$status" -eq 0 ]
  [ "$(timeout_lines | wc -l)" -eq 2 ]
  while read -r line; do
    [[ "$line" == 'ACTION!="remove", SUBSYSTEM=="block", '* ]] || fail "not applied on every appearance: $line"
  done < <(timeout_lines)
  grep -qx "ACTION!=\"remove\", SUBSYSTEM==\"block\", ENV{ID_FS_UUID}==\"$UUID\", ENV{SYSTEMD_WANTS}+=\"data-orpheus.mount\"" "$RULE"
}

@test "timeout: applied now to the drive that is attached, found by its fstab identity" {
  fstab "UUID=$UUID"
  present_drive sdq 1
  run "$INSTALL"
  [ "$status" -eq 0 ]
  [ "$(cat "$TIMEOUT_FILE")" = 30 ]
  grep -qx "findfs UUID=$UUID" "$SB/calls"
  [[ "$output" == *"/dev/sdq1"*"30 s"* ]]
  ! grep -qE 'trigger' "$SB/calls"
}

@test "timeout: applied now to a whole-disk filesystem too" {
  fstab "UUID=$UUID"
  present_drive sdr 1 whole
  run "$INSTALL"
  [ "$status" -eq 0 ]
  [ "$(cat "$TIMEOUT_FILE")" = 30 ]
}

@test "timeout: a drive that is not attached now gets it when it next appears" {
  fstab "UUID=$UUID"
  run "$INSTALL"
  [ "$status" -eq 0 ]
  [ "$(timeout_lines | wc -l)" -eq 2 ]
  [[ "$output" == *"not attached now"*"next appears"* ]]
}

@test "timeout: re-running is idempotent, and a new value replaces the old one" {
  fstab "UUID=$UUID"
  present_drive sdq 1
  "$INSTALL" >/dev/null
  cp "$RULE" "$SB/first"
  run "$INSTALL"
  [ "$status" -eq 0 ]
  cmp -s "$RULE" "$SB/first"
  ORPHEUS_DATA_DRIVE_TIMEOUT=45 run "$INSTALL"
  [ "$status" -eq 0 ]
  [ "$(timeout_lines | wc -l)" -eq 2 ]
  [ "$(timeout_lines | grep -cE 'echo 45 >|="45"')" -eq 2 ]
  [ "$(cat "$TIMEOUT_FILE")" = 45 ]
  [ "$(ls "$SB/root/etc/udev/rules.d")" = "90-orpheus-data-root.rules" ]
}

@test "timeout: make install-data-root-recovery passes DATA_DRIVE_TIMEOUT through sudo (default 30)" {
  run make -s -n -C "$REPO_ROOT" install-data-root-recovery
  [[ "$output" == *'ORPHEUS_DATA_DRIVE_TIMEOUT="30"'*"deploy/storage/install-data-root-recovery.sh"* ]]
  run make -s -n -C "$REPO_ROOT" install-data-root-recovery DATA_DRIVE_TIMEOUT=60
  [[ "$output" == *'ORPHEUS_DATA_DRIVE_TIMEOUT="60"'* ]]
}

# --- verify ------------------------------------------------------------------

@test "verify: passes when the rule is in place and the mount wants every enabled service" {
  fstab "UUID=$UUID"
  "$INSTALL" >/dev/null
  service orpheus-agent-audio-motion enabled
  service orpheus-ui enabled
  set_prop data-orpheus.mount Wants "orpheus-agent-audio-motion.service orpheus-ui.service systemd-fsck@x.service"
  run "$CHECK"
  [ "$status" -eq 0 ]
  [[ "$output" == *"✅ the drive (UUID=$UUID) starts data-orpheus.mount when it reappears"* ]]
  [[ "$output" == *"restarts all 2 enabled data-root services"* ]]
}

@test "verify: fails as jetson1 stood on 2026-11-22, naming what would stay down" {
  fstab "UUID=$UUID"
  service orpheus-agent-audio-motion enabled
  service orpheus-ui enabled
  set_prop data-orpheus.mount Wants "systemd-fsck@x.service"
  run "$CHECK"
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ nothing mounts /data/orpheus again when the drive reappears"* ]]
  [[ "$output" == *"❌ data-orpheus.mount would not restart"*"orpheus-agent-audio-motion.service orpheus-ui.service"* ]]
  [[ "$output" == *"make install-data-root-recovery"* ]]
}

@test "verify: a service the operator disabled is not expected back" {
  fstab "UUID=$UUID"
  "$INSTALL" >/dev/null
  service orpheus-agent-audio-motion enabled
  service orpheus-agent-crow-detection disabled
  set_prop data-orpheus.mount Wants "orpheus-agent-audio-motion.service"
  run "$CHECK"
  [ "$status" -eq 0 ]
}

@test "verify: a rule for a different drive does not count" {
  fstab "UUID=$UUID"
  "$INSTALL" >/dev/null
  fstab "UUID=00000000-0000-0000-0000-000000000000"
  run "$CHECK"
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ nothing mounts /data/orpheus again"* ]]
}

@test "verify: a kernel device name in fstab fails with the fix" {
  fstab "/dev/sde1"
  run "$CHECK"
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌"*"kernel name"*"use UUID="* ]]
}

@test "verify: a network share passes, as nothing to recover" {
  fstab "nas:/export/orpheus"
  run "$CHECK"
  [ "$status" -eq 0 ]
  [[ "$output" == *"not a local drive"* ]]
}

@test "verify: a data drive mounted elsewhere fails" {
  printf 'UUID=%s /srv/orpheus-data ext4 defaults,nofail 0 2\n' "$UUID" > "$SB/root/etc/fstab"
  run "$CHECK" /srv/orpheus-data
  [ "$status" -eq 1 ]
  [[ "$output" == *"mount the drive there"* ]]
}

@test "verify: a drive mounted at /data, with /data/orpheus a directory on it, fails" {
  printf '%s\n' "/dev/root / ext4 defaults 0 1" "UUID=$UUID /data ext4 defaults,nofail 0 2" > "$SB/root/etc/fstab"
  run "$CHECK"
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌"*"/data"*"mount the drive at /data/orpheus"* ]]
}

@test "verify: reports the drive's command timeout when the rule sets it and the drive has it" {
  fstab "UUID=$UUID"
  present_drive sdq 1
  "$INSTALL" >/dev/null
  run "$CHECK"
  [ "$status" -eq 0 ]
  [[ "$output" == *"✅ the drive's SCSI command timeout is 30 s, and the rule sets it whenever the drive appears"* ]]
}

@test "verify: a rule from before the timeout fails, with the fix" {
  fstab "UUID=$UUID"
  mkdir -p "$(dirname "$RULE")"
  echo "ACTION!=\"remove\", SUBSYSTEM==\"block\", ENV{ID_FS_UUID}==\"$UUID\", ENV{SYSTEMD_WANTS}+=\"data-orpheus.mount\"" > "$RULE"
  run "$CHECK"
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ nothing sets the drive's SCSI command timeout"*"make install-data-root-recovery"* ]]
}

@test "verify: an attached drive whose timeout differs from the rule fails" {
  # jetson1 before the fix: the kernel's 1 s, which aborted slow reads.
  fstab "UUID=$UUID"
  present_drive sdq 1
  "$INSTALL" >/dev/null
  echo 1 > "$TIMEOUT_FILE"
  run "$CHECK"
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ the drive's SCSI command timeout is 1 s, but the rule sets 30 s"* ]]
}

@test "verify: a drive that is not attached is judged by its rule alone" {
  fstab "UUID=$UUID"
  "$INSTALL" >/dev/null
  run "$CHECK"
  [ "$status" -eq 0 ]
  [[ "$output" == *"✅ the rule sets the drive's SCSI command timeout to 30 s whenever it appears"* ]]
}

@test "verify: a data root on the system disk passes" {
  printf '/dev/root / ext4 defaults 0 1\n' > "$SB/root/etc/fstab"
  run "$CHECK"
  [ "$status" -eq 0 ]
  [[ "$output" == *"not a separate drive"* ]]
}

# --- shipped units ---------------------------------------------------------

@test "every long-running data-root service in the repo is wanted by the data mount" {
  source "$REPO_ROOT/scripts/data-root-units.sh"
  for name in "${DATA_ROOT_SERVICES[@]}"; do
    unit="$(find "$REPO_ROOT/agents" "$REPO_ROOT/services" -name "$name.service" -path '*/systemd/*' | head -1)"
    [ -n "$unit" ] || fail "$name.service not found"
    grep -qE '^WantedBy=(.*\s)?data-orpheus\.mount(\s|$)' "$unit" || fail "$name: no WantedBy=data-orpheus.mount"
    grep -qE '^WantedBy=(.*\s)?multi-user\.target(\s|$)' "$unit" || fail "$name: lost WantedBy=multi-user.target"
  done
}
