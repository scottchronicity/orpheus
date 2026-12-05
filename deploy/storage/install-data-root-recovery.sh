#!/usr/bin/env bash
# Bring Orpheus back by itself when the data drive drops out and returns.
#
# Every service that uses the data root requires its mount, so when the drive
# disconnects systemd stops them all: correctly, since they would otherwise
# write onto the root filesystem. But nothing mounts the drive again when it
# reappears, and nothing restarts the services. On jetson1 (2026-11-22) a USB
# drop 110 s after boot left the station not recording, with the kiosk showing
# "Station unreachable", until someone noticed.
#
# Two pieces close that loop:
#   1. this udev rule: when the drive (identified as /etc/fstab names it, so
#      any disk and any UUID) appears, systemd starts its mount. fsck runs
#      first, as at boot, and a failed check leaves the drive unmounted and the
#      services stopped;
#   2. each data-root unit's [Install] WantedBy=data-orpheus.mount, written by
#      its own install-service's `systemctl enable`: when the mount starts, it
#      starts the enabled services. A disabled service stays stopped.
#
# The same rule file also sets the drive's SCSI command timeout whenever it
# appears (ORPHEUS_DATA_DRIVE_TIMEOUT seconds, default 30). jetson1's T7 came
# up with 1 s, so every read slower than that under sustained load was aborted
# and the drive reset. If the drive is attached now, its timeout is set now too.
#
# Otherwise effective at the next time the drive appears (a replug or the next
# boot). Nothing is mounted, started, restarted or re-triggered now. Hosts this
# does not apply to (no separate data drive, a network share, a drive fstab
# names by kernel name) get a message and exit 0, so `make install-host` carries
# on; `make verify-deploy` reports the last one as a failure to fix in /etc/fstab.
#
#   sudo deploy/storage/install-data-root-recovery.sh [DATA_ROOT]   (default /data/orpheus)
#
# ORPHEUS_RECOVERY_ROOT prefixes /etc and /sys (tests); FSTAB names the fstab to
# read; SYSTEMCTL, UDEVADM and FINDFS override the binaries.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=../../scripts/data-root-source.sh
source "${here}/../../scripts/data-root-source.sh"

data_root="${1:-${ORPHEUS_DATA_ROOT:-${STATION_DATA_ROOT}}}"
root="${ORPHEUS_RECOVERY_ROOT:-}"
fstab="${FSTAB:-${root}/etc/fstab}"
systemctl="${SYSTEMCTL:-systemctl}"
udevadm="${UDEVADM:-udevadm}"
rules_dir="${root}/etc/udev/rules.d"
rule="${rules_dir}/90-orpheus-data-root.rules"
timeout_s="${ORPHEUS_DATA_DRIVE_TIMEOUT:-${DEFAULT_DATA_DRIVE_TIMEOUT}}"

if [[ ! "${timeout_s}" =~ ^[1-9][0-9]{0,3}$ ]]; then
    echo "ERROR: ORPHEUS_DATA_DRIVE_TIMEOUT='${timeout_s}' must be a whole number of seconds" >&2
    echo "       from 1 to 9999 (default ${DEFAULT_DATA_DRIVE_TIMEOUT}). Nothing installed." >&2
    exit 1
fi

if [[ -z "${root}" && "$(id -u)" -ne 0 ]]; then
    echo "ERROR: run with sudo — this writes ${rule}" >&2
    exit 1
fi

source_spec="$(data_root_source "${data_root}" "${fstab}")"
if [[ -z "${source_spec}" && "${data_root}" == "${STATION_DATA_ROOT}" ]]; then
    read -r parent parent_source <<< "$(data_root_parent "${data_root}" "${fstab}")"
    if [[ -n "${parent:-}" ]]; then
        parent_match=0; udev_match "${parent_source}" || parent_match=$?
        if (( parent_match == 2 )); then
            echo "${data_root} is on '${parent_source}' (mounted at ${parent}), not a local drive: nothing installed"
            exit 0
        fi
        echo "ERROR: /etc/fstab mounts ${parent} from '${parent_source}', and ${data_root} is a directory on it." >&2
        echo "       Orpheus's services restart with ${data_root}'s own mount (WantedBy=data-orpheus.mount)," >&2
        echo "       which then never exists. Mount the data drive at ${STATION_DATA_ROOT} instead. Nothing installed." >&2
        exit 1
    fi
fi
if [[ -z "${source_spec}" ]]; then
    echo "${data_root} is not its own entry in ${fstab}: no separate drive to recover, nothing installed"
    exit 0
fi
if [[ "${data_root}" != "${STATION_DATA_ROOT}" ]]; then
    echo "ERROR: ${data_root} is a separate drive, but Orpheus's services require and restart" >&2
    echo "       with ${STATION_DATA_ROOT} (RequiresMountsFor, WantedBy=data-orpheus.mount)." >&2
    echo "       Mount the data drive at ${STATION_DATA_ROOT} instead. Nothing installed." >&2
    exit 1
fi
match=0; udev_match "${source_spec}" || match=$?
if (( match == 1 )); then
    echo "WARNING: /etc/fstab mounts ${data_root} from '${source_spec}', a kernel name that can"
    echo "         change when the drive reconnects (it did on jetson1). Name it by UUID=..."
    echo "         (see: lsblk -f), then run this again. Nothing installed."
    exit 0
elif (( match == 2 )); then
    echo "${data_root} is mounted from '${source_spec}', not a local drive: nothing installed"
    exit 0
fi
mount_unit="$(systemd-escape -p --suffix=mount "${data_root}")"

install -d -m 0755 "${rules_dir}"
cat > "${rule}.tmp" <<EOF
# Installed by deploy/storage/install-data-root-recovery.sh from the Orpheus
# repository. When the Orpheus data drive (${source_spec} in /etc/fstab)
# appears, start its mount; the mount then starts the Orpheus services that
# stopped when the drive went away. Remove this file to undo.
ACTION!="remove", SUBSYSTEM=="block", ENV{${UDEV_KEY}}=="${UDEV_VALUE}", ENV{SYSTEMD_WANTS}+="${mount_unit}"
# And set its SCSI command timeout to ${timeout_s} s (ORPHEUS_DATA_DRIVE_TIMEOUT):
# with a 1 s timeout, slow reads under sustained load are aborted and the drive reset.
$(data_drive_timeout_rules "${UDEV_KEY}" "${UDEV_VALUE}" "${timeout_s}")
EOF
chmod 0644 "${rule}.tmp"
mv -f "${rule}.tmp" "${rule}"
echo "Installed ${rule} (${UDEV_KEY}=${UDEV_VALUE} -> ${mount_unit}; command timeout ${timeout_s} s)"

device="$(data_drive_device "${source_spec}")"
timeout_file=""
[[ -z "${device}" ]] || timeout_file="$(data_drive_timeout_file "${device}" "${root}/sys")"
if [[ -z "${device}" ]]; then
    echo "The drive is not attached now: its command timeout is set when it next appears."
elif [[ -z "${timeout_file}" ]]; then
    echo "${device} is not a SCSI disk: it has no command timeout to set."
elif echo "${timeout_s}" > "${timeout_file}" 2>/dev/null; then
    echo "Set ${device}'s drive SCSI command timeout to ${timeout_s} s now."
else
    echo "WARNING: could not set ${device}'s command timeout now; it is set when the drive next appears."
fi

"${udevadm}" control --reload
"${systemctl}" daemon-reload

echo
echo "Done. Effective the next time the drive appears; nothing was restarted."
echo "The services come back only if they are enabled with the current unit files"
echo "(WantedBy=... ${mount_unit}); their install-service does that."
echo "Undo: sudo rm ${rule} && sudo udevadm control --reload"
