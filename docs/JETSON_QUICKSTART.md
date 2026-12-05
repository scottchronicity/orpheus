# Jetson Quick Start

Get the Orpheus Observe stack running on an NVIDIA Jetson Orin NX. This guide covers both **development** (run from the repo) and **production** (systemd services under `/opt/orpheus`).

For macOS development, see [macOS Quick Start](MACOS_QUICKSTART.md). For Windows (WSL2), see [Windows Quick Start](WINDOWS_QUICKSTART.md) (untested). For generic Linux, see [Linux Quick Start](LINUX_QUICKSTART.md) (untested). For full development guidelines, see [CONTRIBUTING.md](contributing.md).

---

## Prerequisites

| Requirement | Why | Install |
| --- | --- | --- |
| **NVIDIA Jetson Orin NX** | Edge GPU for real-time inference | [Yahboom dev board](https://www.yahboom.net/) or similar |
| **JetPack + L4T** | CUDA and cuDNN for the board | The version this project targets is recorded in [`platform/jetson-orin-nx-yahboom/README.md`](https://github.com/scottchronicity/orpheus/blob/main/platform/jetson-orin-nx-yahboom/README.md) — that file is the authority for the board's OS and JetPack, and this page does not restate it |
| **Python 3.9 and 3.12** | Components choose their own: most need 3.9 (at least 3.9.5); GPS and the event correlator need 3.12 | On a station, `make services-install` installs both; see the note below |
| **libportaudio2** | Audio I/O (sounddevice) | On a station, `make services-install` installs it; elsewhere `sudo apt install libportaudio2` |
| **libsndfile1** | Audio file reading/writing | On a station, `make services-install` installs it; elsewhere `sudo apt install libsndfile1` |
| **mosquitto** (optional) | Only for the `mqtt` fallback backplane — the default NATS broker is downloaded by the backplane's `make install` | `sudo apt install mosquitto mosquitto-clients` |
| **Git LFS** | ML model storage | On a station, `make services-install` installs it and fetches the models; elsewhere `sudo apt install git-lfs && git lfs install` |
| **Node.js 20+** | Only for a developer-style `make install` — `make install-service` fetches its own Node. See [Node.js: what needs it, and when](ORPHEUS_UI.md#nodejs-what-needs-it-and-when) | `curl -fsSL https://deb.nodesource.com/setup_20.x \| sudo -E bash - && sudo apt install nodejs` |
| **ffmpeg** | Timelapse video generation | On a station, `make services-install` installs it; elsewhere `sudo apt install ffmpeg` |

> **Where Python 3.9 comes from.** Components that retain the repository default
> look for `python3.9` and require at least 3.9.5. Prefer the JetPack interpreter
> for those agent environments when available; otherwise install a compatible
> interpreter with uv and set `PYTHON_SYSTEM`. The PANNs CUDA worker has its own
> isolated Python 3.8 environment and vendor stack. Do not use a standalone
> interpreter for that worker unless it has been validated against the installed
> JetPack/CUDA libraries.

GPS and the event correlator need Python 3.12, which `make provision-python`
installs at `/opt/orpheus/python` without replacing the Jetson's system Python
(`make services-install` runs it on a station). Which component uses which interpreter, and how to override it,
is in [Component Python environments](operator-manual/index.md#component-python-environments).

---

## Clone and Install

On a station, cloning is all this section needs: `make services-install`
([Production Mode](#production-mode-systemd)) installs the packages, fetches
the models and does the rest. The other commands set up a development checkout.

```bash
cd ~
git clone https://github.com/scottchronicity/orpheus.git
cd orpheus
git lfs pull          # Fetch ML models (~1.5 GB)
make install          # Create venvs, install all dependencies
```

This creates a Python virtual environment inside each component directory. Expect 5–10 minutes for the first install.

Verify:

```bash
make test-common      # Should pass
```

---

## Configure

Orpheus uses one canonical config (`config/orpheus.example.yaml`). On a production box
it lives at `/opt/orpheus/config/orpheus.yaml` — the first path in the search order, and
the one every runbook edits:

```bash
sudo mkdir -p /opt/orpheus/config
sudo cp config/orpheus.example.yaml /opt/orpheus/config/orpheus.yaml
sudo nano /opt/orpheus/config/orpheus.yaml
```

> **Note:** installing the platform library (Production Mode below) seeds this same
> file for you if it does not exist yet, and leaves it alone if it does — so doing it
> by hand now just lets you edit before anything starts. Every component resolves the
> config the same way: `$ORPHEUS_CONFIG_PATH` if you set it, then
> `/opt/orpheus/config/orpheus.yaml`, then `/etc/orpheus/orpheus.yaml`. Keep one copy.
> A stale `/etc/orpheus/orpheus.yaml` left over from an older install is harmless while
> the `/opt` copy exists, but delete it rather than editing it — every runbook, and the
> rollback procedure, assume the `/opt` copy is the live one.

Key settings to review:

| Setting | What to check |
| --- | --- |
| `site.lat` / `site.lon` | Your deployment coordinates |
| `cameras.auth` | RTSP camera credentials |
| `cameras.orpheus-eye-*` | Camera hostnames — update to match your network |
| `audio.channels` | Verify Behringer UMC404HD channel mapping |
| `storage.base_path` | Default `/data/orpheus` — ensure the drive is mounted |

### Storage setup

Orpheus writes audio clips, video, snapshots, and detection data continuously. An external SSD is recommended.

`make services-install` mounts the drive at `/data/orpheus` itself, not at
`/data` (the services restart with that mount), and gives its top directory
to the service user. Keep `storage.base_path` at `/data/orpheus` on a station;
the installed units require that path.

---

## Development Mode

Run agents directly from the repo (foreground, no systemd):

```bash
cd agents/orpheus-agent-audio-motion
make install       # Create venv, install deps
make run           # Run in foreground (Ctrl+C to stop)
make test          # Run tests
```

For development, point agents to the repo config:

```bash
export ORPHEUS_CONFIG_PATH="$(pwd)/config/orpheus.example.yaml"
```

---

## Production Mode (systemd)

For persistent, auto-starting services that survive reboots.

Run `make` as your normal user — never `sudo make`. Targets that need
root (like `install-service`) invoke `sudo` internally for just those
steps, and `make install` actively rejects running as root.

### 0. Before you install: the hardware and the network

The installer does all the software setup. What it cannot do is plug things in:

1. **The data drive**, connected over a powered USB 3 link (`lsusb -t` should
   show `Driver=uas` at `5000M` or more), with an ext4, xfs or btrfs
   filesystem. A new drive needs one first, because the installer never
   formats a drive: `sudo mkfs.ext4 -L orpheus-data /dev/sdX1` (check the
   device with `lsblk -f`). If `/etc/fstab` already mounts a drive at
   `/data/orpheus`, that line is kept.
2. **The audio interface** (the Behringer UMC), connected over USB.
3. **Network access** for apt, PyPI and the models' Git LFS download
   (about 1.5 GB), and `sudo`.

### 1. Install: one command

```bash
cd ~/orpheus
make services-install    # the host setup, then every component
make services-start
```

`make services-install` first sets up the host, in this order, and only then
installs the units. Each step changes nothing it finds already done, so running
it again is safe:

1. **Packages:** `python3.9`, `python3.9-venv`, `python3.8-venv`, `git-lfs`,
   `rsync`, `libportaudio2`, `libsndfile1`, `ffmpeg`, `bluez` and PulseAudio
   (only the missing ones), and a pinned `uv` at `/opt/orpheus/tools/uv`.
2. **Data drive:** finds it (the one unmounted ext4, xfs or btrfs filesystem on
   a disk not in use; `DATA_DRIVE_UUID=<uuid>` names it), adds
   `UUID=<uuid> /data/orpheus <type> defaults,nofail 0 2` to `/etc/fstab`,
   mounts it and checks it is mounted read-write. See
   [Data & retention](operator-manual/index.md#7-data-retention).
3. **System log size limit:** Ubuntu's own rotation rule also rotates syslog
   and the kernel log at 500 MB. See
   [Rotating the system logs by size](operator-manual/index.md#rotating-the-system-logs-by-size).
4. **Clock guard** (effective from the next boot): Orpheus starts only on a
   real clock after a cold boot.
5. **Data-drive recovery:** the drive is mounted again, and the services
   restarted, when it reconnects; its SCSI command timeout is set to 30 s
   whenever it appears (`DATA_DRIVE_TIMEOUT=<seconds>` to change it).
6. **Python 3.12** for GPS and the event correlator (`make provision-python`).
7. **ALSA alias** `orpheus_umc`, which the config's audio devices name, by the
   UMC interface's card id (`AUDIO_CARD=<id>` names another card).
8. **Models:** fetched from Git LFS, each checked against the SHA-256 its
   pointer records, and copied to `/data/orpheus/models`. A model already
   there with different content is kept, not overwritten.

It stops before installing any unit, saying what to do, when a person is
needed: no data drive or several possible ones, files on the system disk at
`/data/orpheus`, no audio interface, the models' download failing, another
logrotate rule for the same logs, or `/data/orpheus` being a directory on
another mount. Fix that and run it again. `make verify-deploy` checks the
result once the services run.

Optional, because it changes the whole host's journal and restarts journald:
`make install-log-bounds` (see
[Keeping the system disk safe](operator-manual/index.md#8-keeping-the-system-disk-safe)).

### Installing a subset

The per-component sequence below is the alternative for installing a subset
deliberately. Note that it leaves out `audio-events` — the PANNs classifier —
so a station built from it alone identifies birds but not other sounds. It does
none of the host setup above: install the subset with
`make install-host COMPONENTS="..."`, which sets the clock guard, data-drive
recovery and the log size limit, or run the steps you need, for example
`make install-host-packages install-data-drive provision-python install-models`.

```bash
# Platform library first: /opt/orpheus/platform/orpheus-common and the default
# config in /opt/orpheus/config/
cd ~/orpheus/platform/orpheus-common
make install-service

# Messaging backplane (NATS + JetStream by default; BACKPLANE_BROKER=mqtt for mosquitto)
cd ~/orpheus/services/orpheus-backplane
make install    # installs, enables + starts orpheus-backplane

# Dashboard
cd ~/orpheus/services/orpheus_ui
make install-service
sudo systemctl start orpheus-ui
```

```bash
# Audio motion detection
cd ~/orpheus/agents/orpheus-agent-audio-motion
make install-service
sudo systemctl start orpheus-agent-audio-motion

# General sound classification (PANNs / AudioSet)
cd ~/orpheus/agents/orpheus-agent-audio-events
make install-service
sudo systemctl start orpheus-agent-audio-events

# Bird detection (BirdNET ONNX)
cd ~/orpheus/agents/orpheus-agent-bird-detection
make install-service
sudo systemctl start orpheus-agent-bird-detection

# Crow detection (AVES classifier)
cd ~/orpheus/agents/orpheus-agent-crow-detection
make install-service
sudo systemctl start orpheus-agent-crow-detection

# Video motion detection
cd ~/orpheus/agents/orpheus-agent-video-motion
make install-service
sudo systemctl start orpheus-agent-video-motion

# Video snapshotter (periodic camera images)
cd ~/orpheus/agents/orpheus-agent-video-snapshotter
make install-service
sudo systemctl start orpheus-agent-video-snapshotter

# Video timelapser (generates timelapses from snapshots)
cd ~/orpheus/agents/orpheus-agent-video-timelapser
make install-service
sudo systemctl start orpheus-agent-video-timelapser

# Event correlator (fuses detections into entity-level events)
cd ~/orpheus/agents/orpheus-agent-event-correlator
make install-service
sudo systemctl start orpheus-agent-event-correlator
```

### Managing services

```bash
# Check status of all Orpheus services
systemctl list-units 'orpheus-*' --type=service

# View logs
sudo journalctl -u orpheus-agent-audio-motion -f
sudo journalctl -u orpheus-ui -f

# Restart a service after config change
sudo systemctl restart orpheus-agent-audio-motion

# Stop everything
sudo systemctl stop 'orpheus-*'
```

---

## See It Work

1. Open `http://<jetson-ip>:8082` in a browser (the Orpheus UI).

   When the dashboard opens it asks you to sign in. The seeded accounts and the
   environment variables that set their passwords are documented in
   [Signing in to the dashboard](INSTALLATION.md#signing-in-to-the-dashboard) — set
   those before you expose this to anyone else.

2. Make some noise near the microphones — audio motion events should appear within seconds.
3. If cameras are connected, video motion and snapshots will populate automatically.
4. BirdNET identifications appear when bird calls are detected.

> **Note:** BirdNET defaults to ONNX Runtime's best available supported
> provider. CUDA acceleration requires a compatible ONNX Runtime GPU package in
> the BirdNET agent environment; the standard CPU package remains the default.
> This setting does not itself validate a Jetson CUDA stack.

---

## Updating

```bash
cd ~/orpheus
git pull
git lfs pull

# Update platform library
cd platform/orpheus-common
make install-service

# Update an agent
cd ~/orpheus/agents/orpheus-agent-audio-motion
make install-service
sudo systemctl restart orpheus-agent-audio-motion
```

---

## Troubleshooting

### Service won't start

```bash
sudo systemctl status orpheus-agent-audio-motion
sudo journalctl -u orpheus-agent-audio-motion -n 50 --no-pager
```

### orpheus-common not found

Ensure you installed the platform library first:

```bash
cd ~/orpheus/platform/orpheus-common
make install-service
```

### No audio input device

Check the Behringer UMC404HD is connected and recognized:

```bash
arecord -l                          # List ALSA capture devices
cat /proc/asound/cards              # Check sound cards
```

### Config file not found

The full search order is documented once, in
[Installation](INSTALLATION.md#config-file-not-found) — it begins with
`$ORPHEUS_CONFIG_PATH` and `$ORPHEUS_CONFIG_DIR`, and notes that there is no
`~/.config/orpheus/` lookup.

### Permission errors

Services run as the `orpheus` user. Check permissions on the storage path:

```bash
ls -la /data/orpheus/
sudo chown -R orpheus:orpheus /data/orpheus/
```

### Camera RTSP connection failures

```bash
# Test RTSP connectivity
ffprobe "rtsp://<user>:<password>@orpheus-eye-1:554/cam/realmonitor?channel=1&subtype=0"
```

Check that cameras are powered, on the same network, and credentials are correct in `/opt/orpheus/config/orpheus.yaml`.

---

## Quick Reference

```bash
# Development
make install                    # Install all components
make test                       # Run all tests
make clean                      # Remove all venvs

# Single agent
cd agents/orpheus-agent-audio-motion
make run                        # Run in foreground
make test                       # Run tests

# Production (systemd)
make install-service            # Install systemd unit (from agent/service dir)
systemctl list-units 'orpheus-*' --type=service
sudo journalctl -u <service> -f
sudo systemctl restart <service>
```

---

*For full development guidelines, see [CONTRIBUTING.md](contributing.md). For architecture details, see [ARCHITECTURE.md](ARCHITECTURE.md). For detailed installation steps, see [INSTALLATION.md](INSTALLATION.md).*
