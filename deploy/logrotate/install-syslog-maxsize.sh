#!/usr/bin/env bash
# Rotate the system logs by size as well as by schedule.
#
# Ubuntu's /etc/logrotate.d/rsyslog rotates /var/log/syslog daily and the kernel,
# auth and daemon logs weekly, with no size limit: between rotations a flooding
# service or a USB reset storm can grow them until the system disk is full. This
# adds `maxsize 500M` to each block of that rule. Its schedules, counts and
# scripts stay as Ubuntu ships them; a log is also rotated at the first daily
# logrotate run after it reaches 500 MB.
#
# Ubuntu's rule stays the only one that declares these logs. A second rule for
# the same logs makes logrotate reject Ubuntu's copies and exit 1 every night:
# jetson1's hand-made /etc/logrotate.d/orpheus-safety did that from 2026-03-11
# to 2026-11-24. So the installer changes nothing if the configuration already
# has such a conflict, and it restores the original if logrotate rejects the
# result.
#
# Changes nothing, and exits 0 with a message, on a host without the rule (no
# rsyslog). Changes nothing, and exits 1, on a block it cannot read safely. A
# block that already has a size limit (size, maxsize) is kept as it is. The
# original rule is saved once, outside logrotate's directory, for undo.
# Nothing is rotated, restarted or reloaded: the next scheduled run uses it.
#
#   sudo deploy/logrotate/install-syslog-maxsize.sh       install (make install-syslog-maxsize;
#                                                         also run by services-install and install-host)
#   deploy/logrotate/install-syslog-maxsize.sh --check    read-only check (make verify-deploy)
#
# ORPHEUS_LOGROTATE_ROOT prefixes /etc and /var/backups (tests); LOGROTATE
# overrides the binary.
set -euo pipefail

MAXSIZE=500M
root="${ORPHEUS_LOGROTATE_ROOT:-}"
logrotate_bin="${LOGROTATE:-logrotate}"
conf="${root}/etc/logrotate.conf"
rules_dir="${root}/etc/logrotate.d"
rule="${rules_dir}/rsyslog"
backup="${root}/var/backups/logrotate.d-rsyslog.orpheus-before"
mode=install
[[ "${1:-}" == --check ]] && mode=check

# Configuration errors from a dry run, with the other rules that declare a
# duplicated log. Only parse errors count: run without root, the dry run also
# fails to switch to the `su` user, which says nothing about the configuration.
config_errors() {
    local tmp out
    tmp="$(mktemp -d)"
    out="$("${logrotate_bin}" -d -s "${tmp}/state" "${conf}" 2>&1 || true)"
    rm -rf "${tmp}"
    grep -E '^error: .*:[0-9]+ |^error: found error in file' <<< "${out}" || return 0
    local path f
    while read -r path; do
        for f in "${rules_dir}"/*; do
            [[ "${f}" == "${rule}" || ! -f "${f}" ]] && continue
            if grep -qF -- "${path}" "${f}"; then echo "  ${path} is also declared in ${f}"; fi
        done
    done < <(sed -n 's/^error: .* duplicate log entry for \(.*\)$/\1/p' <<< "${out}") | sort -u
}

# Print the rule with `maxsize` added to every block that has no size limit,
# after the block's schedule line, else as its first directive. Exit 3 on a
# layout it does not expect: a nested or unclosed block, a stray `}`.
add_maxsize() {
    awk -v maxsize="${MAXSIZE}" '
        function flush(   i, done) {
            for (i = 1; i <= n; i++) {
                print buf[i]
                if (!bounded && !done && i == at) { print indent "maxsize " maxsize; done = 1; added++ }
            }
            n = 0
        }
        BEGIN { depth = 0; script = 0; added = 0 }
        {
            line = $0
            if (depth == 0) {
                if (line ~ /^[[:space:]]*}/) exit 3
                if (line ~ /{[[:space:]]*$/) {
                    depth = 1; n = 0; bounded = 0; at = 1; indent = "\t"; first = 1
                    buf[++n] = line; next
                }
                print line; next
            }
            buf[++n] = line
            if (script) { if (line ~ /^[[:space:]]*endscript[[:space:]]*$/) script = 0; next }
            if (line ~ /^[[:space:]]*(postrotate|prerotate|firstaction|lastaction|preremove)[[:space:]]*$/) { script = 1; next }
            if (line ~ /{/) exit 3
            if (line ~ /^[[:space:]]*}[[:space:]]*$/) { flush(); depth = 0; next }
            if (line ~ /}/) exit 3
            if (line ~ /^[[:space:]]*(size|maxsize)([[:space:]=]|$)/) bounded = 1
            if (first && line ~ /^[[:space:]]+[^[:space:]#]/) { indent = line; sub(/[^[:space:]].*$/, "", indent); first = 0 }
            if (line ~ /^[[:space:]]*(hourly|daily|weekly|monthly|yearly)[[:space:]]*$/) {
                at = n; indent = line; sub(/[^[:space:]].*$/, "", indent)
            }
        }
        END { if (depth != 0 || script) exit 3; if (added == 0) exit 4 }
    ' "${rule}"
}

if [[ "${mode}" != check && -z "${root}" && "$(id -u)" -ne 0 ]]; then
    echo "ERROR: run with sudo — this edits ${rule}" >&2
    exit 1
fi
if [[ ! -f "${rule}" ]]; then
    echo "No ${rule} (rsyslog's rotation rule): nothing installed"
    exit 0
fi
if ! command -v "${logrotate_bin}" >/dev/null 2>&1; then
    echo "ERROR: ${rule} exists but logrotate is not installed, so the result cannot be checked. Nothing installed." >&2
    exit 1
fi

if [[ "${mode}" == check ]]; then
    errors="$(config_errors)"
    if [[ -n "${errors}" ]]; then
        echo "logrotate rejects part of its configuration, so it fails every night:"
        echo "${errors}"
        exit 1
    fi
    rc=0; add_maxsize > /dev/null || rc=$?
    case "${rc}" in
        4) echo "every block of ${rule} rotates by size as well as schedule (maxsize ${MAXSIZE} unless set otherwise)"; exit 0 ;;
        0) echo "${rule} rotates by schedule only: a log can grow without limit between rotations."
           echo "Fix with: make install-syslog-maxsize"; exit 1 ;;
        *) echo "${rule} has a layout this check cannot read; check its size limits by hand"; exit 1 ;;
    esac
fi

errors="$(config_errors)"
if [[ -n "${errors}" ]]; then
    echo "ERROR: logrotate already rejects part of its configuration:" >&2
    echo "${errors}" >&2
    echo "       Each log must be declared by one rule only. Remove the duplicate rule first. Nothing installed." >&2
    exit 1
fi

tmp="$(mktemp "${rules_dir}/.rsyslog.XXXXXX.disabled")"   # *.disabled: logrotate never reads it
trap 'rm -f "${tmp}"' EXIT
rc=0; add_maxsize > "${tmp}" || rc=$?
case "${rc}" in
    0) ;;
    4) echo "${rule}: every block already rotates by size; nothing changed"; exit 0 ;;
    *) echo "ERROR: ${rule} has a layout this installer does not expect (a nested, unclosed or stray brace)." >&2
       echo "       Add 'maxsize ${MAXSIZE}' to each of its blocks by hand. Nothing installed." >&2
       exit 1 ;;
esac

chmod --reference="${rule}" "${tmp}"
chown --reference="${rule}" "${tmp}" 2>/dev/null || true
if [[ ! -e "${backup}" ]]; then
    install -d -m 0755 "$(dirname "${backup}")"
    cp -p "${rule}" "${backup}"
fi
orig="$(mktemp)"   # outside logrotate's directory, which reads every other name
trap 'rm -f "${tmp}" "${orig}"' EXIT
cp -p "${rule}" "${orig}"
mv -f "${tmp}" "${rule}"

errors="$(config_errors)"
if [[ -n "${errors}" ]]; then
    cp -p "${orig}" "${rule}"
    echo "ERROR: logrotate rejected the result, so ${rule} was restored as it was:" >&2
    echo "${errors}" >&2
    exit 1
fi

echo "Added 'maxsize ${MAXSIZE}' to ${rule}; its schedules are unchanged:"
diff "${backup}" "${rule}" | sed -n 's/^> /  + /p' || true
echo "The next scheduled logrotate run uses it. Original saved as ${backup}."
echo "Undo: sudo cp -p ${backup} ${rule}"
