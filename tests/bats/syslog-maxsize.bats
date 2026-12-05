#!/usr/bin/env bats
# deploy/logrotate/install-syslog-maxsize.sh: Ubuntu's rsyslog rotation keeps
# its schedule and also rotates any log that reaches 500 MB.
#
# Ubuntu bounds /var/log/syslog and the kernel log by schedule only. jetson1
# had a hand-made /etc/logrotate.d/orpheus-safety that capped them by size, but
# it declared the same logs as Ubuntu's rule: logrotate rejected Ubuntu's copies
# and exited 1 every night from 2026-03-11 to 2026-11-24. The fix keeps one
# declaration per log, Ubuntu's, with `maxsize 500M` added. The installer writes
# into a sandbox root; the real logrotate checks the result where it is installed.

load 'test_helper'
load 'station_stubs'

INSTALL="$REPO_ROOT/deploy/logrotate/install-syslog-maxsize.sh"

setup() {
  SB="$BATS_TEST_TMPDIR"
  R="$SB/root"
  mkdir -p "$R/etc/logrotate.d"
  printf 'weekly\nrotate 4\ncreate\ninclude %s/etc/logrotate.d\n' "$R" > "$R/etc/logrotate.conf"
  export ORPHEUS_LOGROTATE_ROOT="$R"
  RULE="$R/etc/logrotate.d/rsyslog"
}

needs_logrotate() { command -v logrotate >/dev/null 2>&1 || skip "logrotate not installed"; }

# Ubuntu 20.04's rule (JetPack 5), byte for byte.
focal_rule() {
  printf '%s\n' '/var/log/syslog' '{' $'\trotate 7' $'\tdaily' $'\tmissingok' $'\tnotifempty' \
    $'\tdelaycompress' $'\tcompress' $'\tpostrotate' $'\t\t/usr/lib/rsyslog/rsyslog-rotate' \
    $'\tendscript' '}' '' \
    /var/log/mail.info /var/log/mail.warn /var/log/mail.err /var/log/mail.log \
    /var/log/daemon.log /var/log/kern.log /var/log/auth.log /var/log/user.log \
    /var/log/lpr.log /var/log/cron.log /var/log/debug /var/log/messages \
    '{' $'\trotate 4' $'\tweekly' $'\tmissingok' $'\tnotifempty' $'\tcompress' \
    $'\tdelaycompress' $'\tsharedscripts' $'\tpostrotate' $'\t\t/usr/lib/rsyslog/rsyslog-rotate' \
    $'\tendscript' '}' > "$RULE"
}

# What jetson1 runs since 2026-11-24: the same rule plus one line per block.
working_rule() {
  focal_rule
  sed -i -e '4s/^\tdaily$/\tdaily\n\tmaxsize 500M/' -e '28s/^\tweekly$/\tweekly\n\tmaxsize 500M/' "$RULE"
  cp "$RULE" "$SB/expected"
  focal_rule
}

# Ubuntu 22.04 and later: one block for every log.
jammy_rule() {
  printf '%s\n' /var/log/syslog /var/log/mail.info /var/log/mail.warn /var/log/mail.err \
    /var/log/mail.log /var/log/daemon.log /var/log/kern.log /var/log/auth.log \
    /var/log/user.log /var/log/lpr.log /var/log/cron.log /var/log/debug /var/log/messages \
    '{' $'\trotate 4' $'\tweekly' $'\tmissingok' $'\tnotifempty' $'\tcompress' \
    $'\tdelaycompress' $'\tsharedscripts' $'\tpostrotate' $'\t\t/usr/lib/rsyslog/rsyslog-rotate' \
    $'\tendscript' '}' > "$RULE"
}

# jetson1's hand-made rule from 2026-03-11.
legacy_safety_rule() {
  cat > "$R/etc/logrotate.d/orpheus-safety" <<'EOF'
/var/log/syslog /var/log/kern.log /var/log/daemon.log /var/log/auth.log /var/log/messages {
    size 500M
    rotate 4
    compress
    missingok
    notifempty
    postrotate
        /usr/lib/rsyslog/rsyslog-rotate
    endscript
}
EOF
}

dry_run() { logrotate -d -s "$SB/state" "$R/etc/logrotate.conf" 2>&1; }

# --- a fresh installation ----------------------------------------------------

@test "a fresh Ubuntu 20.04 rule becomes exactly jetson1's working rule" {
  working_rule
  run "$INSTALL"
  assert_success
  cmp "$SB/expected" "$RULE" || fail "$(diff -u "$SB/expected" "$RULE")"
}

@test "only maxsize lines are added: every schedule and count stays as Ubuntu ships it" {
  focal_rule; cp "$RULE" "$SB/stock"
  run "$INSTALL"
  assert_success
  changed="$(diff "$SB/stock" "$RULE" | grep '^[<>]' || true)"
  [ "$changed" = $'> \tmaxsize 500M\n> \tmaxsize 500M' ] || fail "unexpected change: $changed"
  grep -A3 '^/var/log/syslog$' "$RULE" | grep -qx $'\tdaily' || fail "syslog lost its daily schedule"
  grep -qx $'\trotate 7' "$RULE" && grep -qx $'\tweekly' "$RULE" && grep -qx $'\trotate 4' "$RULE"
}

@test "logrotate reads a 500 MB limit and the original schedule for every block" {
  needs_logrotate
  focal_rule
  run "$INSTALL"
  assert_success
  out="$(dry_run)"
  [ "$(grep -c 'log files >= 524288000 are rotated earlier' <<<"$out")" = 2 ] || fail "$out"
  grep -q 'after 1 days (7 rotations)' <<<"$out" || fail "syslog no longer daily x7: $out"
  grep -q 'weekly (4 rotations)' <<<"$out" || fail "the other logs no longer weekly x4: $out"
}

@test "the installed configuration declares each log once" {
  needs_logrotate
  focal_rule
  run "$INSTALL"
  assert_success
  ! dry_run | grep -E 'duplicate log entry|found error in file' || fail "logrotate reports a conflict"
  [ -z "$(ls "$R/etc/logrotate.d" | grep -vx rsyslog)" ] || fail "extra rule files: $(ls "$R/etc/logrotate.d")"
}

@test "Ubuntu 22.04's single block gets the limit after its weekly schedule" {
  jammy_rule
  run "$INSTALL"
  assert_success
  [ "$(grep -c $'^\tmaxsize 500M$' "$RULE")" = 1 ]
  grep -A1 -x $'\tweekly' "$RULE" | grep -qx $'\tmaxsize 500M'
}

@test "a block with no schedule line gets the limit as its first directive" {
  printf '/var/log/syslog\n{\n\trotate 7\n\tcompress\n}\n' > "$RULE"
  run "$INSTALL"
  assert_success
  [ "$(sed -n 3p "$RULE")" = $'\tmaxsize 500M' ] || fail "$(cat "$RULE")"
}

@test "a one-line block opener is handled" {
  printf '/var/log/syslog /var/log/kern.log {\n    daily\n    rotate 7\n}\n' > "$RULE"
  run "$INSTALL"
  assert_success
  [ "$(sed -n 3p "$RULE")" = '    maxsize 500M' ] || fail "$(cat "$RULE")"
}

@test "the original rule is kept once for undo, outside logrotate's directory" {
  focal_rule; cp "$RULE" "$SB/stock"
  run "$INSTALL"
  assert_success
  cmp "$SB/stock" "$R/var/backups/logrotate.d-rsyslog.orpheus-before"
  assert_output --partial "var/backups/logrotate.d-rsyslog.orpheus-before"
}

@test "the rule keeps its permissions" {
  focal_rule; chmod 0640 "$RULE"
  run "$INSTALL"
  assert_success
  [ "$(stat -c %a "$RULE")" = 640 ]
}

# --- idempotence ---------------------------------------------------------------

@test "a second run changes nothing" {
  focal_rule
  run "$INSTALL"; assert_success
  cp "$RULE" "$SB/once"; cp "$R/var/backups/logrotate.d-rsyslog.orpheus-before" "$SB/backup"
  run "$INSTALL"
  assert_success
  assert_output --partial "already"
  cmp "$SB/once" "$RULE"
  cmp "$SB/backup" "$R/var/backups/logrotate.d-rsyslog.orpheus-before"
}

@test "jetson1's working rule is left as it is" {
  working_rule; cp "$SB/expected" "$RULE"
  run "$INSTALL"
  assert_success
  cmp "$SB/expected" "$RULE"
  [ ! -e "$R/var/backups/logrotate.d-rsyslog.orpheus-before" ]
}

@test "a size limit the operator already chose is kept, never loosened" {
  printf '/var/log/syslog\n{\n\tdaily\n\tmaxsize 100M\n}\n\n/var/log/kern.log\n{\n\tsize 50M\n}\n' > "$RULE"
  cp "$RULE" "$SB/before"
  run "$INSTALL"
  assert_success
  cmp "$SB/before" "$RULE"
}

# --- layouts it does not expect: change nothing --------------------------------

@test "a host without Ubuntu's rsyslog rule gets a message and nothing written" {
  run "$INSTALL"
  assert_success
  assert_output --partial "nothing installed"
  [ -z "$(ls -A "$R/etc/logrotate.d")" ]
  [ ! -e "$R/var/backups" ]
}

@test "another rule declaring the same logs stops the install: the 2026-11-24 conflict" {
  needs_logrotate
  focal_rule; legacy_safety_rule; cp "$RULE" "$SB/stock"
  # An unrelated rule read last, as wtmp is on Ubuntu: the report must still name the culprit.
  printf '/var/log/wtmp {\n\tmonthly\n}\n' > "$R/etc/logrotate.d/wtmp"
  run "$INSTALL"
  assert_failure
  assert_output --partial "duplicate log entry"
  assert_output --partial "orpheus-safety"
  assert_output --partial "Nothing installed"
  cmp "$SB/stock" "$RULE"
  [ -f "$R/etc/logrotate.d/orpheus-safety" ]
}

@test "a block it cannot read safely is left alone" {
  for bad in $'/var/log/syslog\n{\n\tdaily\n' $'/var/log/syslog\n{\n\tdaily\n\t{\n}\n}\n' $'}\n/var/log/syslog\n{\n}\n'; do
    printf '%s' "$bad" > "$RULE"; cp "$RULE" "$SB/before"
    run "$INSTALL"
    assert_failure
    assert_output --partial "Nothing installed"
    cmp "$SB/before" "$RULE"
  done
}

@test "a result logrotate rejects is rolled back" {
  focal_rule; cp "$RULE" "$SB/stock"
  # The first dry run (before the change) is clean; the second reports an error.
  cat > "$SB/logrotate" <<EOF
#!/bin/bash
n=\$(cat "$SB/n" 2>/dev/null || echo 0); echo \$((n+1)) > "$SB/n"
[ "\$n" = 0 ] || echo "error: rsyslog:3 unknown option 'maxsize' -- ignoring line"
EOF
  chmod +x "$SB/logrotate"
  LOGROTATE="$SB/logrotate" run "$INSTALL"
  assert_failure
  assert_output --partial "restored"
  cmp "$SB/stock" "$RULE"
}

@test "without a sandbox it needs root" {
  [ "$(id -u)" -ne 0 ] || skip "running as root"
  ORPHEUS_LOGROTATE_ROOT= run "$INSTALL"
  assert_failure
  assert_output --partial "sudo"
}

# --- the check verify-deploy runs ------------------------------------------------

@test "--check fails on Ubuntu's rule as shipped and passes once installed" {
  focal_rule
  run "$INSTALL" --check
  assert_failure
  assert_output --partial "make install-syslog-maxsize"
  run "$INSTALL"
  run "$INSTALL" --check
  assert_success
  assert_output --partial "500M"
}

@test "--check fails when another rule declares the same logs" {
  needs_logrotate
  working_rule; cp "$SB/expected" "$RULE"; legacy_safety_rule
  run "$INSTALL" --check
  assert_failure
  assert_output --partial "orpheus-safety"
}

@test "--check writes nothing and needs no root" {
  focal_rule; cp "$RULE" "$SB/stock"
  run "$INSTALL" --check
  cmp "$SB/stock" "$RULE"
  [ ! -e "$R/var/backups" ]
}

# --- wiring ------------------------------------------------------------------------

@test "make install-syslog-maxsize runs the installer with sudo" {
  run make -s -n -C "$REPO_ROOT" install-syslog-maxsize
  assert_success
  assert_output --partial "sudo deploy/logrotate/install-syslog-maxsize.sh"
}

@test "verify-deploy runs the read-only check" {
  grep -q 'install-syslog-maxsize.sh --check' "$REPO_ROOT/Makefile"
}

# --- the fresh-station install: one command, the whole host setup ----------------
#
# These run the real top-level targets. Only the components' own installs are
# stubbed: every recursive $(MAKE) goes to a logging stub, except the host-setup
# targets, which run for real: the packages and uv, the data drive, the three
# safeguards, provision-python, the ALSA alias and the models. sudo is a stub that
# runs only those installers, and only when every root, prefix and binary they
# use points into the sandbox, so nothing outside it can be touched.

HOST_TARGETS="install-host-packages install-data-drive install-syslog-maxsize install-clock-guard install-data-root-recovery provision-python install-audio-alias install-models"

station_stubs() {
  local real_make; real_make="$(command -v make)"
  host_stubs; jetson_disks; root_fstab; umc_cards; models_repo
  cat > "$SB/bin/sudo" <<'EOF'
#!/bin/bash
echo "sudo $*" >> "$STUB_SB/calls"
ok=
for a in "$@"; do
  case "$a" in
    deploy/logrotate/install-syslog-maxsize.sh|deploy/clock/install-clock-guard.sh|deploy/storage/install-data-root-recovery.sh|\
    deploy/host/install-packages.sh|deploy/storage/install-data-drive.sh|deploy/audio/install-alsa-alias.sh|\
    deploy/models/install-models.sh|scripts/provision-python.sh) ok=1 ;;
  esac
done
for v in ORPHEUS_LOGROTATE_ROOT ORPHEUS_CLOCK_ROOT ORPHEUS_RECOVERY_ROOT ORPHEUS_HOST_ROOT ORPHEUS_DRIVE_ROOT \
         ORPHEUS_AUDIO_ROOT ORPHEUS_MODELS_ROOT ORPHEUS_MODELS_REPO ORPHEUS_UV PREFIX SYSTEMCTL UDEVADM FINDFS \
         APT_GET DPKG_QUERY PYTHON39 LSBLK FINDMNT MOUNT GIT; do
  case "${!v:-}" in "$STUB_SB"/*) ;; *) ok= ;; esac
done
[ -n "$ok" ] || { echo "sudo stub: refusing $*" >&2; exit 99; }
exec "$@"
EOF
  cat > "$SB/bin/submake" <<EOF
#!/bin/bash
echo "make \$*" >> "$SB/calls"
for a in "\$@"; do
  case " $HOST_TARGETS " in *" \$a "*) exec "$real_make" "\$@" ;; esac
done
exit 0
EOF
  # A Jetson's systemd: NVIDIA's RTC unit is installed. The drive is not attached.
  cat > "$SB/bin/fake-systemctl" <<'EOF'
#!/bin/bash
echo "systemctl $*" >> "$STUB_SB/calls"
[ "$1 $2" = "show nvrtc-sync-boot.service" ] && echo loaded
exit 0
EOF
  printf '#!/bin/bash\necho "udevadm $*" >> "$STUB_SB/calls"\n' > "$SB/bin/fake-udevadm"
  printf '#!/bin/bash\nexit 1\n' > "$SB/bin/fake-findfs"
  chmod +x "$SB/bin/"*
  export PATH="$SB/bin:$PATH"
  export ORPHEUS_CLOCK_ROOT="$R" ORPHEUS_RECOVERY_ROOT="$R" ORPHEUS_DATA_ROOT=/data/orpheus
  export SYSTEMCTL="$SB/bin/fake-systemctl" UDEVADM="$SB/bin/fake-udevadm" FINDFS="$SB/bin/fake-findfs"
  export PREFIX="$R/opt/orpheus/python" ORPHEUS_UV="$R/opt/orpheus/tools/uv/bin/uv"
  # PYTHON_VERSION: CI exports 3.9 for setup-python; provision-python reads it.
  unset ORPHEUS_DATA_DRIVE_TIMEOUT DATA_DRIVE_TIMEOUT UV PYTHON_VERSION
  rmdir "$R/data/orpheus" "$R/data"   # a fresh host: nothing at /data until the drive is mounted
  STUB_MAKE="$SB/bin/submake"
}

# A fresh JetPack 5 station: nothing installed, the data drive connected but not
# in fstab, the UMC interface plugged in, Ubuntu's stock rsyslog rule.
fresh_station() { station_stubs; working_rule; }

station_install() { run make -s -C "$REPO_ROOT" "$@" MAKE="$STUB_MAKE"; }

# The line of the calls log where the pattern first matches (empty if none).
first_call() { grep -n -m1 -- "$1" "$SB/calls" | cut -d: -f1 || true; }

before_units() {  # <pattern of the step's call> <pattern of the first unit install>
  local s u; s="$(first_call "$1")"; u="$(first_call "$2")"
  [ -n "$s" ] && [ -n "$u" ] && [ "$s" -lt "$u" ] || fail "$1 not before $2: $(cat "$SB/calls")"
}

# The three safeguards as a fresh station must have them.
assert_three_safeguards() {
  cmp "$SB/expected" "$RULE" || fail "syslog limit: $(diff -u "$SB/expected" "$RULE")"
  [ -f "$R/etc/systemd/system/systemd-time-wait-sync.service.d/10-orpheus.conf" ] || fail "no time-wait-sync drop-in"
  [ -f "$R/etc/systemd/system/nvrtc-sync-boot.service.d/10-orpheus.conf" ] || fail "no RTC ordering drop-in"
  grep -q 'systemctl enable systemd-time-wait-sync.service' "$SB/calls" || fail "time-wait-sync not enabled"
  local udev="$R/etc/udev/rules.d/90-orpheus-data-root.rules"
  grep -q 'ENV{ID_FS_UUID}=="84ad2057-1fe4-4365-a76c-c4ebbd7dd5e8".*SYSTEMD_WANTS}+="data-orpheus.mount"' "$udev" \
    || fail "no data-drive recovery rule"
  grep -q 'ATTR{device/timeout}="30"' "$udev" || fail "no 30 s command timeout"
}

# Everything else the host setup does, as a fresh station must have it.
assert_host_setup() {
  for p in python3.9 python3.9-venv python3.8-venv git-lfs rsync libportaudio2 libsndfile1 ffmpeg \
           bluez pulseaudio pulseaudio-utils pulseaudio-module-bluetooth; do
    [ -e "$SB/state/pkg.$p" ] || fail "package $p not installed"
  done
  [[ "$("$ORPHEUS_UV" --version)" == "uv 0.11.3"* ]] || fail "no pinned uv"
  [ "$(data_line)" = "UUID=84ad2057-1fe4-4365-a76c-c4ebbd7dd5e8 /data/orpheus ext4 defaults,nofail 0 2" ] \
    || fail "fstab: $(cat "$R/etc/fstab")"
  grep -q '^84ad2057-1fe4-4365-a76c-c4ebbd7dd5e8 rw' "$SB/state/mounted" || fail "data drive not mounted"
  [ "$("$PREFIX/bin/python3.12" -c 'import platform; print(platform.python_version())')" = 3.12.13 ] \
    || fail "no CPython 3.12.13 at $PREFIX/bin/python3.12"
  grep -A3 '^pcm.orpheus_umc {' "$R/etc/asound.conf" | grep -qx '    card U192k' || fail "no orpheus_umc alias"
  for n in birdnet.onnx mt_70.pt labels.json; do
    cmp "$SB/lfs-store/$n" "$R/data/orpheus/models/$n" || fail "model $n not installed"
  done
}

tree_sum() { (cd "$R" && find . -type f -print0 | sort -z | xargs -0 sha256sum); }

@test "the quickstart's one-line station install is make services-install" {
  grep -q '^make services-install' "$REPO_ROOT/docs/JETSON_QUICKSTART.md"
}

@test "make services-install alone sets up a fresh station's whole host" {
  fresh_station
  station_install services-install
  assert_success
  assert_host_setup
  assert_three_safeguards
  grep -q 'make -C agents/orpheus-agent-event-correlator install-service' "$SB/calls" \
    || fail "services-install stopped early: $(cat "$SB/calls")"
}

@test "services-install runs every host step, in order, before it installs any unit" {
  fresh_station
  station_install services-install
  assert_success
  local prev=0 t n
  for t in $HOST_TARGETS; do
    n="$(first_call "make $t")"
    [ -n "$n" ] && [ "$n" -gt "$prev" ] || fail "$t out of order: $(cat "$SB/calls")"
    prev="$n"
  done
  before_units "make install-models" install-service
  before_units "make install-data-drive" "make install-data-root-recovery"
}

@test "running services-install again changes nothing the host setup wrote" {
  fresh_station
  station_install services-install; assert_success
  tree_sum > "$SB/once"; : > "$SB/calls"
  station_install services-install
  assert_success
  tree_sum | diff "$SB/once" - || fail "a second run changed the host"
  ! grep -qE 'apt-get|lfs pull|^mount ' "$SB/calls" || fail "a second run did: $(grep -E 'apt-get|lfs pull|^mount ' "$SB/calls")"
  assert_host_setup
  assert_three_safeguards
}

@test "services-install stops before any unit when another rule declares the same logs" {
  needs_logrotate
  fresh_station; legacy_safety_rule; focal_rule; cp "$RULE" "$SB/stock"
  station_install services-install
  assert_failure
  assert_output --partial "orpheus-safety"
  cmp "$SB/stock" "$RULE"
  ! grep -q install-service "$SB/calls" || fail "units were installed: $(cat "$SB/calls")"
}

@test "services-install stops before any unit when the data root is a directory on another mount" {
  fresh_station
  echo "UUID=84ad2057-1fe4-4365-a76c-c4ebbd7dd5e8 /data ext4 defaults,nofail 0 2" >> "$R/etc/fstab"
  station_install services-install
  assert_failure
  assert_output --partial "Mount the data drive at /data/orpheus"
  [ ! -e "$R/etc/udev/rules.d/90-orpheus-data-root.rules" ]
  ! grep -q install-service "$SB/calls" || fail "units were installed: $(cat "$SB/calls")"
}

@test "services-install stops before any unit when no data drive is connected" {
  fresh_station; sed -i '/sda1/d' "$SB/state/lsblk"; cp "$R/etc/fstab" "$SB/before"
  station_install services-install
  assert_failure
  assert_output --partial "no data drive found"
  cmp "$SB/before" "$R/etc/fstab"
  ! grep -q install-service "$SB/calls" || fail "units were installed: $(cat "$SB/calls")"
}

@test "services-install stops before any unit when the audio interface is not connected" {
  fresh_station; sed -i '/UMC/,+1d' "$R/proc/asound/cards"
  station_install services-install
  assert_failure
  assert_output --partial "no Behringer UMC audio interface is connected"
  ! grep -q install-service "$SB/calls" || fail "units were installed: $(cat "$SB/calls")"
}

@test "services-install stops before any unit when the models cannot be fetched" {
  fresh_station; touch "$SB/state/lfs-fails"
  station_install services-install
  assert_failure
  assert_output --partial "git lfs pull failed"
  ! grep -q install-service "$SB/calls" || fail "units were installed: $(cat "$SB/calls")"
}

@test "services-install carries on where there is no rsyslog rule" {
  station_stubs
  station_install services-install
  assert_success
  assert_output --partial "nothing installed"
  [ -z "$(ls -A "$R/etc/logrotate.d")" ]
  grep -q 'make -C agents/orpheus-agent-event-correlator install-service' "$SB/calls"
}

@test "make install-host sets all three safeguards before its own units" {
  fresh_station
  echo "UUID=84ad2057-1fe4-4365-a76c-c4ebbd7dd5e8 /data/orpheus ext4 defaults,nofail 0 2" >> "$R/etc/fstab"
  station_install install-host COMPONENTS=ui
  assert_success
  assert_three_safeguards
  for s in install-syslog-maxsize install-clock-guard install-data-root-recovery; do
    before_units "make $s" 'services/orpheus_ui install-service'
  done
}

@test "make install, the development install, sets nothing on the host" {
  fresh_station; focal_rule; cp "$RULE" "$SB/stock"
  run make -n -C "$REPO_ROOT" install MAKE="$STUB_MAKE"
  assert_success
  for t in $HOST_TARGETS; do
    ! grep -qx "make $t" "$SB/calls" || fail "make install ran $t"
  done
  cmp "$SB/stock" "$RULE"
  [ ! -e "$R/etc/systemd" ] && [ ! -e "$R/etc/udev" ] && [ ! -e "$R/opt" ] && [ ! -e "$R/data" ]
}
