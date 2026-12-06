#!/usr/bin/env bash
# Define the orpheus_umc ALSA alias that the station config's audio devices name
# (alsa://orpheus_umc?channel=N), by the capture card's ALSA id, which stays the
# same across reboots and USB ports where the card number does not.
#
# Already defined in /etc/asound.conf: nothing changes. Otherwise the card is
# AUDIO_CARD=<id> or, without it, the one Behringer UMC interface listed in
# /proc/asound/cards. None connected, or several: stop and say so, nothing
# written. The block (pcm and ctl, as the audio-motion README describes) is
# appended to /etc/asound.conf, which is saved once as asound.conf.orpheus-before.
#
#   sudo deploy/audio/install-alsa-alias.sh          (make install-audio-alias)
#
# ORPHEUS_AUDIO_ROOT prefixes /etc and /proc (tests); ORPHEUS_AUDIO_CARD names the card.
set -euo pipefail

root="${ORPHEUS_AUDIO_ROOT:-}"
conf="${root}/etc/asound.conf"
cards="${root}/proc/asound/cards"
card="${ORPHEUS_AUDIO_CARD:-}"

die() { echo "ERROR: $*" >&2; exit 1; }
[[ -n "${root}" || "$(id -u)" -eq 0 ]] || die "run with sudo — this edits ${conf}"

if [[ -f "${conf}" ]] && grep -qE '^[[:space:]]*pcm\.orpheus_umc([[:space:]{]|$)' "${conf}"; then
    echo "orpheus_umc is already defined in ${conf}; nothing changed"
    exit 0
fi

# " 0 [U192k          ]: USB-Audio - UMC404HD 192k" -> U192k
ids="$(sed -n 's/^ *[0-9]* \[\([^] ]*\) *\]: .*/\1/p' "${cards}" 2>/dev/null || true)"
if [[ -n "${card}" ]]; then
    [[ "${card}" =~ ^[A-Za-z0-9_]+$ ]] || die "AUDIO_CARD='${card}' is not an ALSA card id. Nothing changed."
    grep -qx -- "${card}" <<< "${ids}" || die "no ALSA card '${card}' is connected; connected: ${ids//$'\n'/, }. Nothing changed."
else
    umc="$(sed -n 's/^ *[0-9]* \[\([^] ]*\) *\]: .*UMC.*/\1/p' "${cards}" 2>/dev/null || true)"
    case "$(grep -c . <<< "${umc}")" in
        1) card="${umc}" ;;
        0) die "no Behringer UMC audio interface is connected (${cards}: ${ids//$'\n'/, }). Connect it over USB and run this again, or name the capture card with AUDIO_CARD=<id>. Nothing changed." ;;
        *) die "several UMC interfaces are connected (${umc//$'\n'/, }); name one with AUDIO_CARD=<id>. Nothing changed." ;;
    esac
fi

if [[ -f "${conf}" ]]; then
    [[ -e "${conf}.orpheus-before" ]] || cp -p "${conf}" "${conf}.orpheus-before"
else
    install -d -m 0755 "$(dirname "${conf}")"
    install -m 0644 /dev/null "${conf}"
fi
{
    [[ ! -s "${conf}" || -z "$(tail -c1 "${conf}")" ]] || echo
    printf '\n# Orpheus: the station config names this alias (alsa://orpheus_umc?channel=N).\n'
    printf 'pcm.orpheus_umc {\n    type hw\n    card %s\n    device 0\n}\n' "${card}"
    printf 'ctl.orpheus_umc {\n    type hw\n    card %s\n}\n' "${card}"
} >> "${conf}"
echo "✅ orpheus_umc -> ALSA card ${card}, defined in ${conf}"
