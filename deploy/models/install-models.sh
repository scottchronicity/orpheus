#!/usr/bin/env bash
# Put the repository's models on the data drive, each checked against the
# SHA-256 its Git LFS pointer records.
#
# Two steps, because Git must run as the checkout's owner and the copy as root:
#
#   deploy/models/install-models.sh --fetch MANIFEST
#       as you: fetches artifacts/models/ from Git LFS when a file is not yet its
#       real content, checks every file against its pointer's sha256, and writes
#       "<sha256>  <name>" lines to MANIFEST. Nothing outside the checkout changes.
#   sudo deploy/models/install-models.sh --install MANIFEST [DATA_ROOT]
#       checks each file again, copies the missing ones into DATA_ROOT/models
#       (owner ORPHEUS_USER, default orpheus, mode 0644), and verifies the copies.
#
# A model already in DATA_ROOT/models with the same content is left alone; one
# with different content is kept, never overwritten, and reported. Fails with
# the file's name when the download fails (network, or the repository's LFS
# quota) or a file does not match its pointer: copy the right file into
# artifacts/models/ (for example from another station) and run it again.
# README.md is documentation, not a model.
#
#   make install-models      (both steps)
#
# ORPHEUS_MODELS_REPO is the checkout (default: this one); ORPHEUS_MODELS_ROOT
# prefixes the data root (tests); GIT overrides git.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo="${ORPHEUS_MODELS_REPO:-$(cd "${here}/../.." && pwd)}"
git_bin="${GIT:-git}"
src="${repo}/artifacts/models"
user="${ORPHEUS_USER:-orpheus}"

die() { echo "ERROR: $*" >&2; exit 1; }
sha() { sha256sum "$1" | cut -d' ' -f1; }

case "${1:-}" in
--fetch)
    manifest="${2:?usage: --fetch MANIFEST}"
    [[ "$(id -u)" -ne 0 || -n "${ORPHEUS_MODELS_REPO:-}" ]] || die "run --fetch as the checkout's owner, not root"
    names=() oids=()
    while IFS= read -r name; do
        [[ "${name}" == README.md ]] && continue
        oid="$("${git_bin}" -C "${repo}" cat-file -p "HEAD:artifacts/models/${name}" | sed -n 's/^oid sha256:\([0-9a-f]\{64\}\)$/\1/p')"
        [[ -n "${oid}" ]] || die "artifacts/models/${name} is not a Git LFS object in HEAD"
        names+=("${name}") oids+=("${oid}")
    done < <("${git_bin}" -C "${repo}" ls-tree --name-only HEAD artifacts/models/ | sed 's#^artifacts/models/##')
    (( ${#names[@]} )) || die "no models in ${src}"
    stale=0
    for i in "${!names[@]}"; do
        [[ -f "${src}/${names[i]}" && "$(sha "${src}/${names[i]}")" == "${oids[i]}" ]] || stale=1
    done
    if (( stale )); then
        echo "Fetching the models from Git LFS (about 1.5 GB the first time)..."
        "${git_bin}" -C "${repo}" lfs pull --include="artifacts/models/*" --exclude="" \
            || die "git lfs pull failed (network, or the repository's LFS bandwidth quota). Copy the models into ${src}/ yourself, for example from another station's /data/orpheus/models, and run this again."
    fi
    : > "${manifest}"
    for i in "${!names[@]}"; do
        f="${src}/${names[i]}"
        [[ -f "${f}" ]] || die "${f} is missing after git lfs pull"
        got="$(sha "${f}")"
        [[ "${got}" == "${oids[i]}" ]] || die "${f} has sha256 ${got}, but its Git LFS pointer records ${oids[i]}: replace it with the right file and run this again"
        echo "${oids[i]}  ${names[i]}" >> "${manifest}"
    done
    echo "✅ ${#names[@]} models in ${src} match their Git LFS pointers"
    ;;
--install)
    manifest="${2:?usage: --install MANIFEST [DATA_ROOT]}"
    data_root="${3:-${ORPHEUS_DATA_ROOT:-/data/orpheus}}"
    dest="${ORPHEUS_MODELS_ROOT:-}${data_root}/models"
    [[ -n "${ORPHEUS_MODELS_ROOT:-}" || "$(id -u)" -eq 0 ]] || die "run with sudo — this writes ${dest}"
    [[ -s "${manifest}" ]] || die "${manifest} is empty: run the --fetch step first"
    [[ -d "${dest%/models}" ]] || die "${data_root} does not exist: mount the data drive first (make install-data-drive)"
    id -u "${user}" >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin "${user}"
    install -d -m 0755 -o "${user}" -g "${user}" "${dest}"
    installed=0 kept=()
    while read -r oid name; do
        [[ "${oid}" =~ ^[0-9a-f]{64}$ && "${name}" != */* && -n "${name}" ]] || die "bad manifest line: ${oid} ${name}"
        [[ "$(sha "${src}/${name}")" == "${oid}" ]] || die "${src}/${name} changed since it was checked; run this again"
        if [[ -e "${dest}/${name}" ]]; then
            [[ "$(sha "${dest}/${name}")" == "${oid}" ]] || kept+=("${name}")
            continue
        fi
        install -m 0644 -o "${user}" -g "${user}" "${src}/${name}" "${dest}/${name}.orpheus-new"
        [[ "$(sha "${dest}/${name}.orpheus-new")" == "${oid}" ]] || { rm -f "${dest}/${name}.orpheus-new"; die "the copy of ${name} does not match; is ${data_root} healthy?"; }
        mv "${dest}/${name}.orpheus-new" "${dest}/${name}"
        installed=$((installed + 1))
    done < "${manifest}"
    for name in "${kept[@]}"; do
        echo "NOTE: kept this station's own ${dest}/${name}; it differs from the repository's, and is not overwritten"
    done
    echo "✅ models in ${dest}: ${installed} installed, $(( $(wc -l < "${manifest}") - installed - ${#kept[@]} )) already there and verified, ${#kept[@]} kept as they were"
    ;;
*)
    die "usage: $0 --fetch MANIFEST | --install MANIFEST [DATA_ROOT]"
    ;;
esac
