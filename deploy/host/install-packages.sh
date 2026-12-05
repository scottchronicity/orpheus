#!/usr/bin/env bash
# The OS packages a station's installers need, and a pinned uv.
#
#   python3.9, python3.9-venv  every 3.9 component builds its /opt venv from these
#   python3.8-venv             the optional PANNs GPU worker (JetPack's torch is 3.8)
#   git-lfs                    the models are Git LFS objects (make install-models)
#   rsync                      the component installers copy their payload with it
#   libportaudio2, libsndfile1 audio capture and files (sounddevice, soundfile)
#   ffmpeg                     the video agents' clips and timelapses
#   bluez, pulseaudio, pulseaudio-utils, pulseaudio-module-bluetooth
#                              the audio-output service's speaker and server
#   uv (pinned, UV_VERSION)    make provision-python installs CPython 3.12 with it
#
# Only missing packages are installed (apt-get update first, then install); a
# second run changes nothing. uv goes into its own python3.9 venv under
# /opt/orpheus/tools/uv, owned by root, outside every home directory, and is
# replaced only when it is not exactly UV_VERSION. Fails, naming the package,
# when apt cannot install one (no network, or a release without python3.9:
# stations run JetPack 5, Ubuntu 20.04).
#
#   sudo deploy/host/install-packages.sh        (make install-host-packages)
#
# ORPHEUS_HOST_ROOT prefixes /opt (tests); APT_GET, DPKG_QUERY and PYTHON39
# override the binaries.
set -euo pipefail

PACKAGES=(python3.9 python3.9-venv python3.8-venv git-lfs rsync libportaudio2 libsndfile1 ffmpeg
          bluez pulseaudio pulseaudio-utils pulseaudio-module-bluetooth)
UV_VERSION=0.11.3
root="${ORPHEUS_HOST_ROOT:-}"
apt_get="${APT_GET:-apt-get}"
dpkg_query="${DPKG_QUERY:-dpkg-query}"
python39="${PYTHON39:-python3.9}"
uv_dir="${root}/opt/orpheus/tools/uv"

die() { echo "ERROR: $*" >&2; exit 1; }
[[ -n "${root}" || "$(id -u)" -eq 0 ]] || die "run with sudo — this installs packages and writes ${uv_dir}"

installed() { [[ "$("${dpkg_query}" -W -f='${Status}' "$1" 2>/dev/null)" == "install ok installed" ]]; }

missing=()
for p in "${PACKAGES[@]}"; do installed "${p}" || missing+=("${p}"); done
if (( ${#missing[@]} )); then
    echo "Installing ${missing[*]}"
    DEBIAN_FRONTEND=noninteractive "${apt_get}" update \
        || die "apt-get update failed: check the network and /etc/apt/sources.list. Nothing else was installed."
    DEBIAN_FRONTEND=noninteractive "${apt_get}" install -y --no-install-recommends "${missing[@]}" \
        || die "apt-get could not install ${missing[*]}. Stations run JetPack 5 (Ubuntu 20.04), which has them all."
    for p in "${missing[@]}"; do installed "${p}" || die "${p} is still not installed after apt-get install"; done
else
    echo "Packages already installed: ${PACKAGES[*]}"
fi

uv_ok() { [[ -x "${uv_dir}/bin/uv" && "$("${uv_dir}/bin/uv" --version 2>/dev/null)" == "uv ${UV_VERSION}"* ]]; }
if uv_ok; then
    echo "uv ${UV_VERSION} already at ${uv_dir}/bin/uv"
else
    echo "Installing uv ${UV_VERSION} into ${uv_dir}"
    rm -rf "${uv_dir}.new"
    install -d -m 0755 "$(dirname "${uv_dir}")"
    "${python39}" -m venv "${uv_dir}.new" || die "${python39} -m venv failed"
    "${uv_dir}.new/bin/pip" install --disable-pip-version-check --no-cache-dir "uv==${UV_VERSION}" \
        || { rm -rf "${uv_dir}.new"; die "pip could not install uv==${UV_VERSION} (check the network)"; }
    rm -rf "${uv_dir}"
    mv "${uv_dir}.new" "${uv_dir}"
    chmod -R go-w "${uv_dir}"
    uv_ok || die "${uv_dir}/bin/uv does not report uv ${UV_VERSION}"
fi
echo "✅ host packages and uv ${UV_VERSION} ready"
