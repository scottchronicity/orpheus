#!/usr/bin/env bash
# Mount the station's data drive at /data/orpheus, by UUID, from /etc/fstab.
#
# Every shipped unit requires /data/orpheus (RequiresMountsFor), and
# data-root recovery reads the drive from its fstab line, so the line comes
# first. This never formats, partitions or writes to a drive, and never edits
# or replaces an fstab line that is already there:
#
#   - /data/orpheus already has an fstab line: mount it if it is not mounted,
#     then verify it. Nothing in fstab changes.
#   - no line: find the drive. DATA_DRIVE_UUID=<uuid> names it; otherwise it is
#     the one filesystem that is ext4, xfs or btrfs, has a UUID, is not mounted
#     (or is mounted at /data/orpheus by hand), and is on a disk none of whose
#     other partitions is mounted (so never the boot
#     disk, and never a disk in use). None, or more than one: stop, listing what
#     was found, and change nothing. Then: check /data/orpheus is empty (a mount
#     would hide files there), add `UUID=<uuid> /data/orpheus <type>
#     defaults,nofail 0 2` (the old fstab saved once as fstab.orpheus-before,
#     the new one checked with findmnt --verify first), mount it and verify.
#
# Verified means mounted read-write at /data/orpheus from that UUID. A drive's
# top directory owned by root is handed to the service user (not recursively),
# because the services run as that user and write there.
#
#   sudo deploy/storage/install-data-drive.sh [DATA_ROOT]      (make install-data-drive)
#
# ORPHEUS_DRIVE_ROOT prefixes /etc and the data root (tests); ORPHEUS_DATA_DRIVE_UUID
# names the drive; ORPHEUS_USER the service user (default orpheus); LSBLK,
# FINDMNT, MOUNT and SYSTEMCTL override the binaries for live queries.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=../../scripts/data-root-source.sh
source "${here}/../../scripts/data-root-source.sh"

data_root="${1:-${ORPHEUS_DATA_ROOT:-${STATION_DATA_ROOT}}}"
root="${ORPHEUS_DRIVE_ROOT:-}"
fstab="${root}/etc/fstab"
mnt="${root}${data_root}"
want_uuid="${ORPHEUS_DATA_DRIVE_UUID:-}"
user="${ORPHEUS_USER:-orpheus}"
lsblk="${LSBLK:-lsblk}"
findmnt_live="${FINDMNT:-findmnt}"
mount_bin="${MOUNT:-mount}"
systemctl="${SYSTEMCTL:-systemctl}"
FS_TYPES=" ext4 xfs btrfs "

die() { echo "ERROR: $*" >&2; exit 1; }
[[ -n "${root}" || "$(id -u)" -eq 0 ]] || die "run with sudo — this edits ${fstab} and mounts ${data_root}"

# "UUID OPTIONS" of what is mounted at data_root now, or nothing.
mounted() { "${findmnt_live}" -rn -o UUID,OPTIONS --mountpoint "${data_root}" 2>/dev/null || true; }

verify() {  # [expected uuid]
    local now uuid opts
    now="$(mounted)"
    [[ -n "${now}" ]] || die "${data_root} is not mounted after 'mount ${data_root}'. Check the drive is connected (lsblk -f), then run this again."
    read -r uuid opts <<< "${now}"
    [[ -z "${1:-}" || "${uuid}" == "$1" ]] || die "${data_root} is mounted from UUID ${uuid}, not ${1}"
    [[ ",${opts}," == *",rw,"* ]] || die "${data_root} is mounted read-only (${opts}): check the drive (dmesg, fsck) before installing"
    if [[ "$(stat -c %u "${mnt}")" == 0 && "${user}" != root ]]; then
        id -u "${user}" >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin "${user}"
        chown "${user}:${user}" "${mnt}"
        echo "Gave ${data_root} (the drive's top directory only) to ${user}"
    fi
    echo "✅ ${data_root} mounted read-write from UUID ${uuid}"
}

mount_now() {
    install -d -m 0755 "${mnt}"
    "${systemctl}" daemon-reload
    "${mount_bin}" "${data_root}" || die "mount ${data_root} failed: check the drive is connected (lsblk -f) and the fstab line, then run this again"
}

# 1. Already in fstab: mount and verify, never edit.
source_spec="$(data_root_source "${data_root}" "${fstab}")"
if [[ -n "${source_spec}" ]]; then
    case "${source_spec}" in UUID=*) expected="${source_spec#UUID=}" ;; *) expected="" ;; esac
    [[ -z "${want_uuid}" || -z "${expected}" || "${want_uuid}" == "${expected}" ]] \
        || die "${fstab} already mounts ${data_root} from ${source_spec}, not UUID=${want_uuid}. Edit that line yourself if the drive changed. Nothing changed."
    echo "${fstab} already mounts ${data_root} from ${source_spec}; leaving it as it is"
    [[ -n "$(mounted)" ]] || mount_now
    verify "${expected}"
    exit 0
fi
read -r parent parent_source <<< "$(data_root_parent "${data_root}" "${fstab}")"
if [[ -n "${parent:-}" ]]; then
    echo "${data_root} is a directory on ${parent} (from ${parent_source}); no fstab line added"
    exit 0
fi

# 2. Find the drive.
declare -A in_use=()
rows=()
while IFS= read -r line; do
    field() { [[ "${line}" =~ (^|\ )$1=\"([^\"]*)\" ]] && echo "${BASH_REMATCH[2]}"; return 0; }
    name="$(field NAME)" type="$(field TYPE)" fstype="$(field FSTYPE)" uuid="$(field UUID)"
    mp="$(field MOUNTPOINT)" pk="$(field PKNAME)"
    disk="${pk:-${name}}"
    [[ -n "${mp}" && "${mp}" != "${data_root}" ]] && in_use["${disk}"]=1
    rows+=("${name}|${type}|${fstype}|${uuid}|${mp}|${disk}")
done < <("${lsblk}" -P -o NAME,TYPE,FSTYPE,UUID,MOUNTPOINT,PKNAME)

candidates=() seen=()
for row in "${rows[@]}"; do
    IFS='|' read -r name type fstype uuid mp disk <<< "${row}"
    [[ "${type}" == part || "${type}" == disk ]] || continue
    [[ -n "${uuid}" && -n "${fstype}" ]] || continue
    seen+=("/dev/${name} ${fstype} UUID=${uuid}${mp:+ mounted at ${mp}}")
    if [[ -n "${want_uuid}" ]]; then
        [[ "${uuid}" == "${want_uuid}" ]] || continue
        [[ "${FS_TYPES}" == *" ${fstype} "* ]] || die "UUID=${want_uuid} (/dev/${name}) is ${fstype}; the data drive needs ext4, xfs or btrfs. Nothing changed."
        [[ -z "${in_use[${disk}]:-}" ]] || die "UUID=${want_uuid} (/dev/${name}) is on /dev/${disk}, which has a mounted filesystem. Nothing changed."
    else
        [[ "${FS_TYPES}" == *" ${fstype} "* && ( -z "${mp}" || "${mp}" == "${data_root}" ) \
           && -z "${in_use[${disk}]:-}" ]] || continue
    fi
    candidates+=("${name}|${fstype}|${uuid}")
done

if (( ${#candidates[@]} != 1 )); then
    if [[ -n "${want_uuid}" ]]; then
        echo "ERROR: no filesystem with UUID=${want_uuid} is attached." >&2
    elif (( ${#candidates[@]} == 0 )); then
        echo "ERROR: no data drive found: no unmounted ext4, xfs or btrfs filesystem on a disk that is not in use." >&2
        echo "       Connect the drive. If it is new, create its filesystem yourself (for example" >&2
        echo "       sudo mkfs.ext4 -L orpheus-data /dev/sdX1): this installer never formats a drive." >&2
    else
        echo "ERROR: more than one drive could be the data drive. Name it: make services-install DATA_DRIVE_UUID=<uuid>" >&2
    fi
    echo "       Filesystems found:" >&2
    printf '         %s\n' "${seen[@]:-none}" >&2
    echo "       Nothing changed." >&2
    exit 1
fi
IFS='|' read -r name fstype uuid <<< "${candidates[0]}"
echo "Data drive: /dev/${name} (${fstype}, UUID=${uuid})"

# 3. The mount point must not hide anything, then fstab, mount, verify.
if [[ -d "${mnt}" && -z "$(mounted)" && -n "$(ls -A "${mnt}")" ]]; then
    die "${data_root} already has files on the system disk; mounting the drive there would hide them. Move them away, then run this again. Nothing changed."
fi
new="$(mktemp)"
trap 'rm -f "${new}"' EXIT
cat "${fstab}" > "${new}"
[[ -z "$(tail -c1 "${new}")" ]] || echo >> "${new}"
echo "UUID=${uuid} ${data_root} ${fstype} defaults,nofail 0 2" >> "${new}"
"${findmnt_live}" --verify --tab-file "${new}" >/dev/null \
    || die "findmnt --verify rejects the new fstab line; ${fstab} was not changed"
[[ -e "${fstab}.orpheus-before" ]] || cp -p "${fstab}" "${fstab}.orpheus-before"
cat "${new}" > "${fstab}"
echo "Added to ${fstab}: UUID=${uuid} ${data_root} ${fstype} defaults,nofail 0 2 (old file: ${fstab}.orpheus-before)"
[[ -n "$(mounted)" ]] || mount_now
verify "${uuid}"
