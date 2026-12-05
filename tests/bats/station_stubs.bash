#!/usr/bin/env bash
# Stubs for the station host setup (tests/bats/station-host-setup.bats and the
# services-install tests in syslog-maxsize.bats). Each stands in for a binary
# that would touch the host, is named fake-*, so it never shadows a real one on
# PATH, and logs to $SB/calls. $SB is the test's tmpdir, $R the sandbox root.

# jetson1's T7 data drive.
T7=84ad2057-1fe4-4365-a76c-c4ebbd7dd5e8

host_stubs() {
  B="$SB/bin"; mkdir -p "$B" "$SB/state" "$R/etc"; export STUB_SB="$SB"
  # dpkg-query: a package is installed once state/pkg.<name> exists; apt-get creates it.
  cat > "$B/fake-dpkg-query" <<'EOF'
#!/bin/bash
[ -e "$STUB_SB/state/pkg.${@: -1}" ] && printf 'install ok installed' || printf 'unknown ok not-installed'
EOF
  cat > "$B/fake-apt-get" <<'EOF'
#!/bin/bash
echo "apt-get $*" >> "$STUB_SB/calls"
[ -e "$STUB_SB/state/apt-fails" ] && exit 100
[ "$1" = install ] && for p in "$@"; do case "$p" in -*|install) ;; *) touch "$STUB_SB/state/pkg.$p" ;; esac; done
exit 0
EOF
  # python3.9 -m venv DIR: a venv whose pip installs a uv that reports the version.
  cat > "$B/fake-python3.9" <<'EOF'
#!/bin/bash
echo "python3.9 $*" >> "$STUB_SB/calls"
[ "$1 $2" = "-m venv" ] || exit 1
mkdir -p "$3/bin"
cat > "$3/bin/pip" <<'PIP'
#!/bin/bash
echo "pip $*" >> "$STUB_SB/calls"
v="$(printf '%s\n' "$@" | sed -n 's/^uv==//p')"; [ -n "$v" ] || exit 1
d="$(dirname "$0")"; echo "$v" > "$d/uv.version"
cat > "$d/uv" <<'UV'
#!/bin/bash
# uv --version, and `uv python install ... <version>` as provision-python runs it.
d="$(dirname "$0")"
case "$1" in
  --version) echo "uv $(cat "$d/uv.version") (aarch64-unknown-linux-gnu)" ;;
  python) v="${@: -1}"; t="$UV_PYTHON_INSTALL_DIR/cpython-$v-linux-$(uname -m)-gnu/bin"; mkdir -p "$t"
          printf '#!/bin/bash\ncase "$*" in *python_version*) echo %s ;; esac\nexit 0\n' "$v" > "$t/python${v%.*}"
          chmod +x "$t/python${v%.*}" ;;
esac
UV
chmod +x "$d/uv"
PIP
chmod +x "$3/bin/pip"
EOF
  # lsblk: state/lsblk holds what it prints. findmnt: --verify passes unless
  # state/verify-fails; --mountpoint reports state/mounted. mount: state/mounted
  # gets the fstab line's UUID unless state/mount-fails.
  cat > "$B/fake-lsblk" <<'EOF'
#!/bin/bash
cat "$STUB_SB/state/lsblk"
EOF
  cat > "$B/fake-findmnt" <<'EOF'
#!/bin/bash
echo "findmnt $*" >> "$STUB_SB/calls"
case "$*" in
  *--verify*) [ ! -e "$STUB_SB/state/verify-fails" ] ;;
  *--mountpoint*) [ -s "$STUB_SB/state/mounted" ] && cat "$STUB_SB/state/mounted" ;;
  *) exit 1 ;;
esac
EOF
  cat > "$B/fake-mount" <<'EOF'
#!/bin/bash
echo "mount $*" >> "$STUB_SB/calls"
[ -e "$STUB_SB/state/mount-fails" ] && exit 32
u="$(awk -v t="$1" '$2 == t {print $1}' "$ORPHEUS_DRIVE_ROOT/etc/fstab" | sed 's/^UUID=//')"
echo "$u rw,relatime" > "$STUB_SB/state/mounted"
EOF
  printf '#!/bin/bash\necho "systemctl $*" >> "$STUB_SB/calls"\n' > "$B/fake-systemctl"
  chmod +x "$B"/fake-*
  export APT_GET="$B/fake-apt-get" DPKG_QUERY="$B/fake-dpkg-query" PYTHON39="$B/fake-python3.9"
  export LSBLK="$B/fake-lsblk" FINDMNT="$B/fake-findmnt" MOUNT="$B/fake-mount" SYSTEMCTL="$B/fake-systemctl"
  export ORPHEUS_HOST_ROOT="$R" ORPHEUS_DRIVE_ROOT="$R" ORPHEUS_AUDIO_ROOT="$R" ORPHEUS_MODELS_ROOT="$R"
  export ORPHEUS_USER="$(id -un)"
  unset ORPHEUS_DATA_DRIVE_UUID ORPHEUS_AUDIO_CARD ORPHEUS_DATA_ROOT
}

# A Jetson: the NVMe boot disk, zram swap, and the T7 with an unmounted ext4.
jetson_disks() {
  cat > "$SB/state/lsblk" <<EOF
NAME="nvme0n1" TYPE="disk" FSTYPE="" UUID="" MOUNTPOINT="" PKNAME=""
NAME="nvme0n1p1" TYPE="part" FSTYPE="ext4" UUID="1111-root" MOUNTPOINT="/" PKNAME="nvme0n1"
NAME="nvme0n1p2" TYPE="part" FSTYPE="vfat" UUID="2222-efi" MOUNTPOINT="" PKNAME="nvme0n1"
NAME="zram0" TYPE="disk" FSTYPE="swap" UUID="" MOUNTPOINT="[SWAP]" PKNAME=""
NAME="sda" TYPE="disk" FSTYPE="" UUID="" MOUNTPOINT="" PKNAME=""
NAME="sda1" TYPE="part" FSTYPE="ext4" UUID="$T7" MOUNTPOINT="" PKNAME="sda"
EOF
}
add_disk() {  # <name> <fstype> <uuid> [mountpoint]
  echo "NAME=\"$1\" TYPE=\"part\" FSTYPE=\"$2\" UUID=\"$3\" MOUNTPOINT=\"${4:-}\" PKNAME=\"${1%1}\"" >> "$SB/state/lsblk"
}
root_fstab() { printf '%s\n' "UUID=1111-root / ext4 defaults 0 1" > "$R/etc/fstab"; }
data_line() { grep -E '[[:space:]]/data/orpheus[[:space:]]' "$R/etc/fstab"; }

umc_cards() {
  mkdir -p "$R/proc/asound"
  cat > "$R/proc/asound/cards" <<'EOF'
 0 [U192k          ]: USB-Audio - UMC404HD 192k
                      BEHRINGER UMC404HD 192k at usb-3610000.xhci-2.4, high speed
 1 [HDA            ]: tegra-hda - NVIDIA Jetson Orin NX HDA
                      NVIDIA Jetson Orin NX HDA at 0x3518000 irq 111
 2 [APE            ]: tegra-ape - NVIDIA Jetson Orin NX APE
                      NVIDIA Jetson Orin NX APE
EOF
}

# A checkout whose artifacts/models holds Git LFS pointers; `git lfs pull`
# (stubbed) replaces them with the content in lfs-store/.
models_repo() {
  M="$SB/repo"; mkdir -p "$M/artifacts/models" "$SB/lfs-store"
  local n
  for n in birdnet.onnx mt_70.pt labels.json README.md; do
    printf 'content of %s\n' "$n" > "$SB/lfs-store/$n"
    printf 'version https://git-lfs.github.com/spec/v1\noid sha256:%s\nsize %s\n' \
      "$(sha256sum "$SB/lfs-store/$n" | cut -d' ' -f1)" "$(stat -c %s "$SB/lfs-store/$n")" > "$M/artifacts/models/$n"
  done
  git -C "$M" init -q && git -C "$M" add -A && git -C "$M" -c user.name=t -c user.email=t@t commit -qm models
  cat > "$B/fake-git" <<'EOF'
#!/bin/bash
if [ "$3 $4" = "lfs pull" ]; then
  echo "git lfs pull $5" >> "$STUB_SB/calls"
  [ -e "$STUB_SB/state/lfs-fails" ] && exit 2
  cp "$STUB_SB"/lfs-store/* "$2/artifacts/models/"; exit 0
fi
exec /usr/bin/env -u GIT git "$@"
EOF
  chmod +x "$B/fake-git"
  export ORPHEUS_MODELS_REPO="$M" GIT="$B/fake-git"
  mkdir -p "$R/data/orpheus"
}
