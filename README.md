# Hermes — Dockerized Sunshine game streaming host

A container image that installs and runs [**Hermes**](https://github.com/Open-Pantheon/Hermes)
— an Apollo/Sunshine-derived, Moonlight-compatible game streaming host — on top of
the official `cachyos/cachyos` (Arch/CachyOS) image.

Rather than compiling from source, the image downloads the prebuilt **Arch
package** (`hermes-*-x86_64.pkg.tar.zst`) from the Hermes GitHub releases and
installs it with `pacman -U`, which pulls in every runtime dependency (FFmpeg,
boost, VAAPI, …) from the repos. The build is therefore tiny and fast.

The image is self-contained: it starts a **Wayland** session (the
[sway](https://swaywm.org/) wlroots compositor), a PipeWire virtual sink, and
mDNS discovery, then launches the host. The virtual monitor comes from the
[**Hermes-KMS**](https://github.com/Open-Pantheon/Hermes-KMS) kernel module loaded on
the **host**: the session compositor drives its DRM output (connector `Virtual-1`) and Hermes captures the
scanout zero-copy from the `hermes_kms` render node straight into the GPU
encoder. You pair and configure everything from the web UI, exactly like stock
Sunshine. Clients: **Moonlight**, **Artemis**, or **Hestia**.

> **Host kernel module required.** The virtual display is created by the
> Hermes-KMS module on the host (see [Virtual display](#virtual-display--hermes-kms)).
> Pass `/dev/dri` through so the container sees both the virtual card and the
> real GPU. If the module is absent the container automatically falls back to a
> wlroots **headless** (software) output — usable for testing, but not the
> low-latency path. XWayland is included for X11-only applications.

## How it compares

The popular ways to run a headless Steam/desktop over **Moonlight** are this
image, **[Wolf](https://github.com/games-on-whales/wolf)** (Games-on-Whales), and
**[steam-headless](https://github.com/Steam-Headless/docker-steam-headless)**.
They aim at different trade-offs:

|                   | **Hermes-Sunshine** (this image)                                                               | **Wolf** (Games-on-Whales)                                   | **steam-headless**                                                  |
| ----------------- | ---------------------------------------------------------------------------------------------- | ------------------------------------------------------------ | ------------------------------------------------------------------- |
| Display backend   | **Wayland** (sway/wlroots) on a real **KMS** virtual card                                                      | **Wayland** (custom micro-compositor)                        | **X11** (Xorg virtual output)                                       |
| Capture path      | **Zero-copy** DMA-BUF from the `hermes_kms` scanout into the encoder                           | Raw compositor framebuffer → GStreamer encode                | Sunshine grabs the X11 framebuffer                                  |
| Client resolution | Rendered at the client's **negotiated native** res per session — no upscaling, no dummy plug   | Adaptive per session                                         | Fixed virtual output; adaptive res needs xrandr overlays            |
| Audio             | **PipeWire** virtual sink                                                                      | PulseAudio (embedded / sidecar)                              | PulseAudio                                                          |
| Out of the box    | Boots into **Steam Big Picture** (console-like); desktop fallback                              | Generic app runner — pick/define apps (Steam image incl.)    | Full **Xfce desktop** + NoVNC browser access; launch Steam yourself |
| Concurrency       | Single session per container (**multi-session ready via multi-container**)    | **Multiple** isolated sessions / users                       | Single session                                                      |
| Configuration     | Stock **Sunshine web UI** (pair by PIN)                                                        | TOML file + Wolf UI app                                      | Sunshine web UI + NoVNC                                             |
| Orchestration     | One self-contained container                                                                   | Spawns per-app containers — needs **`/var/run/docker.sock`** | One container                                                       |
| Main dependency   | **Host kernel module** (Hermes-KMS) for the low-latency path; auto software fallback otherwise | No kernel module                                             | No kernel module                                                    |
| Base image        | **CachyOS** (perf-tuned Arch)                                                                  | Ubuntu-based                                                 | Debian + Xfce                                                       |

**Choose this image if** you want a Steam-console experience that streams a
**true KMS scanout, zero-copy** into the GPU encoder at the client's native
resolution, driven from the familiar Sunshine web UI, in a **single container
that never touches your Docker socket**.

**Consider [Wolf](https://github.com/games-on-whales/wolf) instead if** you need
several people streaming different apps at once, or a solution that needs no host
kernel module — at the cost of running per-app containers through the Docker
socket.

**Consider [steam-headless](https://github.com/Steam-Headless/docker-steam-headless)
instead if** you mainly want a full, always-on Linux desktop you can also reach
from a browser (NoVNC) and don't mind X11's resolution quirks.

## Contents

```
Dockerfile                                single-stage build (download + install pkg)
docker-compose.yml                        ready-to-run service definition
docker-compose.multi-session.yml          ready-to-run multi-session / multi-seat definition
scripts/patch-clipboard-leak.sh           one-shot hotfix script for clipboard FD leak & port 47999 release
host-module/build-hermes-kms.sh           host kernel module builder, DKMS installer & live UAPI verifier
rootfs/usr/local/bin/entrypoint.sh        session bring-up + launch + multi-GPU discovery
rootfs/usr/local/bin/hermes-steam-session per-session Steam Big Picture launcher & lifecycle reaper
rootfs/usr/local/bin/hermes-focus-watch   display plug/unplug watcher & idle daemon cleaner
rootfs/usr/bin/wl-copy, wl-paste, xclip   FD-sanitizing wrappers blocking descriptor leaks
rootfs/etc/sway/config                    Wayland session template
rootfs/etc/wireplumber/wireplumber.conf.d/ disable hardware audio monitors (keep Hermes' loopback sinks)
```

## Requirements

- Docker with the **Linux** engine (native Linux, Docker Desktop, or Docker-in-WSL).
- A real GPU exposed via `/dev/dri` for rendering + hardware encoding (AMD/Intel
  VAAPI, or NVIDIA with the NVIDIA Container Toolkit).
- The [**Hermes-KMS**](https://github.com/Open-Pantheon/Hermes-KMS) kernel module loaded
  on the **host** for the low-latency virtual display (see
  [Virtual display](#virtual-display--hermes-kms)). Without it the container
  falls back to a software headless output.

## Virtual display — Hermes-KMS

The virtual monitor is **not** created inside the container. It is provided by
the [Hermes-KMS](https://github.com/Open-Pantheon/Hermes-KMS) DRM/KMS kernel module,
which must be built and loaded on the **host** (it is an out-of-tree module and
cannot be loaded from a container):

```bash
# On the HOST — automated install (recommended). Fetches the pinned release,
# patches the source if the kernel headers are trimmed (e.g. no
# drm/drm_dumb_buffers.h), builds via DKMS, swaps the loaded module (stopping
# the container first) and verifies the LIVE driver version + UAPI with a
# static hermes-kmsctl:
sudo ./host-module/build-hermes-kms.sh            # installs v0.5.0 (UAPI 15; pairs with Hermes 0.8.1+)
sudo ./host-module/build-hermes-kms.sh verify    # re-check the running module any time

# Manual equivalent — IMPORTANT: pin the tag. Each Hermes release speaks one
# Hermes-KMS UAPI line: 0.5.x wants UAPI 9 (Hermes-KMS 0.3.x), 0.6.x/0.7.x wants UAPI
# 14 (Hermes-KMS 0.4.1), 0.8.x wants UAPI 15 (Hermes-KMS 0.5.0). A mismatching module loads fine but capture ioctls
# fail or degrade, and sessions die with "Failed to initialize video capture/
# encoding" / "no active scanout geometry yet" in the container log.
git clone --branch v0.5.0 --depth 1 https://github.com/Open-Pantheon/Hermes-KMS
cd Hermes-KMS
sudo make dkms-install          # or: make && sudo insmod kernel/hermes-kms/hermes_kms.ko

# Load it enabled so a compositor can adopt the output:
sudo modprobe hermes_kms initial_enabled=0
ls -l /dev/dri                  # a new virtual card + render node appears
```

> **Upgrading the host module?** Each Hermes release expects a specific
> Hermes-KMS UAPI line (Hermes 0.5.x ↔ UAPI 7/8/9, i.e. Hermes-KMS 0.3.x;
> Hermes 0.6.x/0.7.x ↔ UAPI 14, i.e. Hermes-KMS 0.4.1; Hermes 0.8.x ↔ UAPI 15, i.e.
> Hermes-KMS 0.5.0, which adds SET_OUTPUT SDR_ONLY so an SDR client on an HDR-loaded
> module gets a real SDR output instead of a failed capture). The script above derives the expected
> UAPI from the tag and refuses to pass verification on a mismatch, so the same
> command keeps working for future releases — but the container image must be
> updated to the matching Hermes release in the same step. Never install from
> the default branch; always check out the release tag matching your container
> image, and reload the module (`modprobe -r hermes_kms && modprobe hermes_kms
> initial_enabled=0`) before restarting the container.

### Host readiness preflight (optional)

`scripts/hermes-kms-guard` is a read-only wrapper around the module's runtime
state. Its `install` is the one write path: it runs upstream's
`make dkms-install`, then builds upstream's small `hermes-kmsctl` helper and
installs it to `/usr/local/bin/hermes-kmsctl` (falling back to its state
directory). The module has no sysfs attribute for its UAPI number, so without
that helper `status`/`verify` can only warn that the live ABI is unverified;
with it, they compare the running UAPI against the one this release expects and
fail on a mismatch. `hermes-kms-guard helper` builds that tool on demand from a
checkout that is already on disk — no network, no module touch — which is what
an already-installed host runs at start-up to turn a "can't read the UAPI"
warning into a real check. Its `preflight` command answers "would a DKMS build
work on this host right now?" without modifying anything:

```bash
./scripts/hermes-kms-guard preflight
./scripts/hermes-kms-guard preflight --json
```

It checks the running kernel's header tree
(`/lib/modules/$(uname -r)/build/Makefile`), `dkms`/`make` availability, whether
the host is immutable (`/run/ostree-booted`), Secure Boot state (via `mokutil`),
and read/write access to `/dev/uinput` and `/dev/uhid`. Exit `0` means ready,
`11` means a hard blocker (missing headers/tools or immutable host), and `20`
means warnings only (for example Secure Boot enabled or a missing input device).
The same probe gates `install` and `rebuild`; `rebuild` additionally requires an
existing DKMS build for the running kernel before it unloads anything. Pass
`--skip-preflight` to bypass the gate on an unusual host (not recommended).

### HDR (Hermes-KMS ≥ 0.4.0 / Hermes ≥ 0.6.0; SDR+HDR 并存需 Hermes ≥ 0.8.1 / Hermes-KMS ≥ 0.5.0)

Hermes-KMS ≥ 0.4.0 speaks UAPI 14 and is the first line that can carry HDR: with
`hdr_enable=1` (default off, load-time only) the synthetic EDID grows a CTA-861
extension with HDR Static Metadata + BT2020 Colorimetry blocks and the connector
exposes `HDR_OUTPUT_METADATA` and `Colorspace`; `ACQUIRE_FRAME2` then returns
each frame together with its EOTF, static metadata and full-range flag, which is
what lets Hermes 0.6.0+ put 10-bit PQ/BT.2020 HEVC Main10 or AV1 into the stream.
`color_depth=10` is the scanout half of the same switch — the module flags that
pairing as untested, so validate it before deploying.

Two things still gate it:

- the compositor has to drive the output in HDR — the session compositor is the
  one that owns the connector, so a compositor without an HDR output path keeps
  the stream SDR no matter how the module is loaded. sway does have one
  (`output <name> hdr on`, sway ≥ 1.12: BT2020 primaries + PQ, implies a 10-bit
  render surface), which is what this image uses, and
- the module and the container must be the matching pair (≥ 0.4.0 ↔ Hermes ≥ 0.6.0,
  UAPI 14; ≥ 0.5.0 ↔ Hermes ≥ 0.8.1, UAPI 15 for SDR-only per-session negotiation) —
  a 0.3.x module has no `hdr_enable` at all and UAPI 9 without the colour metadata.

So HDR needs exactly two things:

- Hermes-KMS **0.5.0** loaded with `hdr_enable=1 color_depth=10` (the module flags
  that pairing as untested — validate it), and
- a Moonlight client that asked for HDR.

The entrypoint reads `hdr_enable` from the loaded module and, when it is `Y`,
writes `output "Virtual-1" hdr on` into the sway config (`/run/hermes/sway.config`);
with an SDR module that line is not emitted at all, so an older module is never
asked for HDR it cannot scan out. Rendering stays on the real GPU — HDR costs
nothing in the capture path. Hermes then logs `Display is HDR: true`, `Color
depth: 10-bit` and `Virtual-1 scanout confirmed HDR`.

The renderer choice has a failure mode worth knowing: the Vulkan renderer exits
the whole compositor when an amdgpu buffer allocation fails
(`radv/amdgpu: Failed to allocate a buffer`), which used to leave the container
running with a stale Wayland socket and every later stream failing with
"Couldn't connect to Wayland display". sway is therefore supervised: if it exits,
the entrypoint restarts it and redoes the output/`DISPLAY` setup. The renderer
is deliberately *not* downgraded on restart -- HDR is the reason Vulkan is used,
so the allocation failure has to be fixed instead of papered over.

HDR also constrains the renderer: sway refuses to enable it on the gles2
renderer ("Cannot enable HDR on output Virtual-1: renderer doesn't support output
color transforms"), so the entrypoint selects `WLR_RENDERER=vulkan` automatically
when the module is in HDR mode (an explicit `WLR_RENDERER` still wins). If Vulkan
cannot initialise, it retries once with gles2 and drops the HDR directive — the
stream keeps working, only HDR is lost.

To make the module load **automatically on system boot**:

```bash
# Create module auto-load configuration
echo "hermes_kms" | sudo tee /etc/modules-load.d/hermes-kms.conf

# HDR needs the module parameters, and they must survive boot: if hermes_kms is
# pulled in from the initramfs the options below are read too late and the module
# comes up with hdr_enable=N color_depth=8 (no HDR, and the entrypoint falls back
# to the gles2 renderer). Run mkinitcpio -P after writing the file.
echo "options hermes_kms initial_enabled=0 hdr_enable=1 color_depth=10" | sudo tee /etc/modprobe.d/hermes-kms.conf

# Set default module parameters. Leave the connector disconnected (0 — the
# packaged default): this container hotplugs the virtual output per session
# via headless_mode, and hermes 0.5.1 disconnects unowned enabled outputs at
# startup anyway.
echo "options hermes_kms initial_enabled=0" | sudo tee /etc/modprobe.d/hermes-kms.conf
```

Without this, the module must be reloaded manually after each reboot (`sudo modprobe hermes_kms initial_enabled=0`), otherwise the container will fall back to the slower headless (software) output.

Then pass `/dev/dri` into the container (the compose file already does). The data
flow is:

1. `hermes_kms.ko` on the host exposes a virtual DRM card whose connector is
   named `Virtual-1` (the driver's internal output label is `HERMES-1`), plus a
   render node.
2. **sway** (wlroots) takes DRM master on that card and scans the
   desktop out to the `Virtual-1` output; a **real GPU** does the rendering.
3. **Hermes** opens the `hermes_kms` render node (masterless) and pulls the
   scanout as DMA-BUFs, which the real GPU encodes — the frame never leaves the
   GPU.

Set the `HERMES_KMS` variable to `on`/`off`/`auto` (default `auto`) to force or
disable this path.

### Xwayland and Steam

Steam's Big Picture UI is an X11 client (CEF), so it needs a working Xwayland.
Three things have to hold, and each of them failed at some point:

* **`xwayland enable`, never `force`.** `force` starts Xwayland during compositor
  init, before the Vulkan renderer has a usable DRM fd and before `Virtual-1` is
  hotplugged; it then never comes up at all and Steam loops with "Unable to open
  a connection to X". The lazy start is pre-warmed instead: right after the
  compositor is up the entrypoint connects once as root, which is what makes sway
  spawn Xwayland, and retries until the grant below succeeds.
* **Socket permissions.** wlroots creates the X socket with the compositor's
  umask, so root's `022` yields `0755` — and connecting to a UNIX socket needs
  write permission. The non-root `steam` user therefore cannot reach the server.
  The entrypoint chmods `/tmp/.X11-unix` to `1777` and every `X*` socket to `0666`
  (again after a compositor restart).
* **Authorization.** Xwayland runs without `-auth`, and an X server in that state
  only accepts connections from its own uid. Root works, uid 1000 gets
  "Authorization required, but no authorization protocol specified". The
  entrypoint runs `xhost +SI:localuser:steam` (that user only — not `xhost +`,
  which would also let other containers on the shared host network reach the
  server).

Every app must have `virtual-display` enabled on the KMS path (`apps.json` ships
`false`). The only real output is the per-session `Virtual-1` connector, so an app
that does not ask for a virtual display makes Hermes capture the headless
placeholder - a 1x1 stream that reports `Display is HDR: false`. The entrypoint
turns the flag on for all apps at startup.

New toplevels are pinned to the captured output (`for_window ... move container to
output Virtual-1, fullscreen enable`). Without it, a game started from Big Picture
mapped onto the idle headless placeholder output: it kept running (Steam showed
"Continue") while Hermes captured `Virtual-1`, so the client only ever saw Steam.

The placeholder output itself needs a **sane mode** (`1280x720`, parked next to
`Virtual-1`). With a 1x1 mode the X screen is degenerate during the window
between a stream starting and `Virtual-1` being hotplugged, and `steamwebhelper`
dies with `trap divide error ... in libGLX_mesa.so.0.0.0`: the client hears Steam
start, sees nothing, and only gets a picture after Steam relaunches. Parking it at
`999999,0` is equally bad — that makes the X screen a million pixels wide.

### Clipboard FD leak prevention & port 47999 hardening

A subtle but critical failure mode on Linux game streaming hosts involves clipboard
synchronization: utilities like `wl-copy`, `wl-paste`, and `xclip` fork into
background daemon processes to serve clipboard selections to other applications.

* **The Problem:** In Linux, child processes inherit all open file descriptors from
  their parent unless explicitly flagged with `O_CLOEXEC`. When Hermes invokes a
  clipboard command, the resulting background daemon inherits Hermes' active network
  sockets — most critically the **ENet UDP 47999** socket used for client
  connection control and streaming handshakes. When the streaming session ends and
  Hermes shuts down or attempts to re-bind port 47999 for the next stream, the
  leaked background daemon continues holding the socket in the kernel. Subsequent
  connection attempts then immediately fail with:
  ```
  Couldn't create an ENet host on [:::47999]; the port is most likely already in use.
  ```
  causing Moonlight/Artemis clients to fail with **RTSP handshake error 500**.
* **Binary FD-sanitizing wrappers:** The image moves the real binaries to
  `/usr/bin/{wl-copy,wl-paste,xclip}.real` and replaces them with shell wrappers
  (mirrored in `/usr/local/bin`). Before `exec`ing the real binary, each wrapper
  inspects `/proc/self/fd` and systematically closes every inherited file
  descriptor `>= 3` (standard input, output, and error are preserved; all leaked
  sockets are severed).
* **Multi-tier automatic lifecycle reaping:**
  - `hermes-steam-session`: Traps `EXIT INT TERM` to proactively kill any
    background `wl-copy`, `wl-paste`, and `xclip` processes when a session ends,
    and terminates residual `steam` user processes so GPU/VRAM resources are
    instantly reclaimed.
  - `hermes-focus-watch`: When `Virtual-1` unplugs and the session transitions to
    idle, background clipboard daemons are reaped automatically.
  - `entrypoint.sh`: Verifies UDP 47999 availability prior to launching Hermes and
    clears any rogue clipboard processes if an unexpected conflict is detected.
* **One-shot host hotfix script (`scripts/patch-clipboard-leak.sh`):**
  If you have an existing running container and encounter a locked port 47999 or
  RTSP 500 without wanting to recreate the container or rebuild the image:
  ```bash
  sudo ./scripts/patch-clipboard-leak.sh [CONTAINER_NAME]
  ```
  The script clears conflicting host/container clipboard daemons, frees UDP 47999,
  diverts the real binaries, and applies the FD-sanitizing wrappers live to the
  running container.

## X11 and `network_mode: host`

The abstract X11 namespace (`@/tmp/.X11-unix/X<n>`) follows the **network**
namespace, so with `network_mode: host` this container shares it with the host and
every other host-network container on the machine. libxcb tries the abstract
socket before the filesystem one, and wlroots' Xwayland binds both, so
`DISPLAY=:0` here can be answered by *another* X server — one that will then
refuse our clients for lack of its cookie.

That is why the entrypoint asks sway which display it actually created instead of
assuming `:0`, keeps the X socket directory clean, and grants the `steam` user
explicit access to our own server (`xhost +SI:localuser:steam`, plus the socket
permissions described above). A truly isolated setup (its own network namespace)
removes the whole class of problem at the cost of mDNS discovery.

> **Seat activation in a container.** Driving the DRM output needs an _active_
> seat session, which a VT-bound seat can only get from a foreground virtual
> terminal — absent in a container. The entrypoint therefore starts seatd with
> `SEATD_VTBOUND=0`, creating a VT-free seat that activates immediately, so the
> KMS path works without a `/dev/tty0`.
>
> **Automatic headless fallback.** If sway still fails to bring up a Wayland
> socket on the DRM output (it logs `Timeout waiting session to become active` /
> `Failed to start a DRM session`), the entrypoint automatically retries on the
> wlroots **headless** backend, so a Wayland session always comes up and Hermes
> can capture. Set `HERMES_KMS=off` to skip the KMS attempt and go straight to
> headless.

## Quick start

The compose file pulls the prebuilt image from GHCR — no local build needed:

```bash
# pull + run
docker compose up -d

# follow logs
docker compose logs -f
```

**China users:** for a much faster pull, edit `docker-compose.yml` and switch the
`image:` line to the Nanjing University GHCR mirror:

```yaml
# image: ghcr.io/sovlookup/hermes-sunshine:latest
image: ghcr.nju.edu.cn/sovlookup/hermes-sunshine:latest
```

To build the image yourself instead of pulling it, uncomment the `build:` block
at the bottom of `docker-compose.yml` and run `docker compose up -d --build`.

Then open the web UI and set an admin username/password:

```
https://<host-ip>:47990
```

Pair a Moonlight/Artemis/Hestia client by entering the PIN it shows into
_The PIN page_ of the web UI.

## Build arguments

| Arg             | Default                  | Purpose                                                                                          |
| --------------- | ------------------------ | ------------------------------------------------------------------------------------------------ |
| `BASE_IMAGE`    | `cachyos/cachyos:latest` | Base rootfs.                                                                                     |
| `HERMES_REPO`   | `Open-Pantheon/Hermes`  | GitHub `owner/repo` to pull the release from.                                                    |
| `HERMES_REF`    | `latest`                 | Release to install: `latest` or a specific tag (e.g. `v0.8.1`).                                  |
| `USE_CN_MIRROR` | `true`                   | Use fast China mirrors (USTC + Tsinghua) for pacman. Set to `false` when building outside China. |

> **Mirrors.** `USE_CN_MIRROR` defaults to `true` so local builds in China are
> fast (USTC primary, Tsinghua secondary; the global CDN stays as fallback).
> When building **outside China** — including the bundled **GitHub Actions**
> workflow (`.github/workflows/docker-build.yml`), which runs on GitHub-hosted
> runners abroad — pass `USE_CN_MIRROR=false` to use the default global CDN.

Build manually without compose:

```bash
# In China (default): fast USTC/Tsinghua mirrors, latest Hermes release
docker build -t hermes-sunshine:latest .

# Pin a specific release
docker build -t hermes-sunshine:latest \
  --build-arg HERMES_REF=v0.8.1 .

# Outside China: use the global CDN
docker build -t hermes-sunshine:latest \
  --build-arg USE_CN_MIRROR=false .
```

## Published images & auto-updates

The bundled **GitHub Actions** workflow
([`.github/workflows/docker-build.yml`](.github/workflows/docker-build.yml))
builds and pushes images to **GHCR** (`ghcr.io/sovlookup/hermes-sunshine`) and **Docker Hub** (`gonorth/hermes-sunshine`):

```bash
# Pull from GHCR
docker pull ghcr.io/sovlookup/hermes-sunshine:latest          # newest build
docker pull ghcr.io/sovlookup/hermes-sunshine:v0.8.1          # pinned to a Hermes release

# Pull from Docker Hub
docker pull gonorth/hermes-sunshine:latest                    # newest build
docker pull gonorth/hermes-sunshine:v0.8.1                    # pinned to a Hermes release

# China: use the Nanjing University GHCR mirror for a faster pull
docker pull ghcr.nju.edu.cn/sovlookup/hermes-sunshine:latest
```

> **Note on Docker Hub push**: GHCR push uses the automatic `GITHUB_TOKEN`. To enable Docker Hub push from the GitHub Actions workflow, add `DOCKERHUB_USERNAME` and `DOCKERHUB_TOKEN` (a Docker Hub Personal Access Token with Read & Write access) to your repository's GitHub Secrets. If the secrets are omitted, the workflow will log a notice and push to GHCR only without failing.

Each build publishes a single image (tags `latest` and `<tag>`) that boots
straight into **Steam Big Picture** (see below).

It runs on three triggers:

- **push / pull request** — normal CI for changes to this repo.
- **daily schedule** — follows upstream [Hermes](https://github.com/Open-Pantheon/Hermes)
  releases: it resolves the latest release tag and, only if no image has been
  published for it yet, builds one tagged `<tag>` and refreshes `latest`.
  So a new Hermes release is picked up automatically within a day, and unchanged
  days are skipped (no needless rebuilds).
- **manual** (`workflow_dispatch`) — build a specific `hermes_ref` on demand, with
  a `force` toggle to rebuild even when the tag already exists.

Each build pins the resolved `HERMES_REF`, so the image content always matches
its `<tag>` tag. Runners are outside China, so the workflow passes
`USE_CN_MIRROR=false` automatically.

## Steam Big Picture

The image boots straight into **Steam Big Picture** on the streamed display —
plug in a controller and it behaves like a console. It bundles Steam,
[gamescope](https://github.com/ValveSoftware/gamescope), and the 32-bit AMD
graphics stack on top of the headless streaming host.

```bash
docker compose up -d
```

How it works and what to know:

- **Per-session launch (native resolution).** "Steam Big Picture" is registered
  as a Hermes app, not a boot-time autostart. When a client streams it, Hermes
  runs `steam -gamepadui` **nested inside gamescope** on the session compositor,
  at the stream's **negotiated resolution/refresh** (`SUNSHINE_CLIENT_WIDTH`/
  `HEIGHT`/`FPS` — Hermes sizes the `Virtual-1` output to it, so the picture is
  native, no upscaling). gamescope gives steadier CEF compositing (no more
  `failed to create drawable` freezes) plus FSR and HDR passthrough. Set
  `STEAM_GAMESCOPE=false` to run Steam directly on the sway session instead —
  the compatible fallback for the few native Linux ports that cannot get a
  usable GL drawable from gamescope's Xwayland. Either way the session is **relaunched fresh per
  connection** (Steam is not kept warm); set `AUTOSTART_STEAM=false` to leave the
  app unregistered and boot to the plain desktop instead.
- **Steam client ships pre-installed.** The image bootstraps the Steam client at
  build time and keeps it in `/opt/steam-seed`; the first session copies it into
  `/config/steam` instead of downloading ~500 MB behind an empty desktop (the
  seed is built once, into the image). After that the client data lives in
  `/config/steam`, so every subsequent connection comes up fast. Steam can still
  fetch its own incremental updates on launch, as usual.
- **D-Bus session bus.** Since the 2026-10-16 client build Steam boots through the
  SteamRT3 client: the updater re-execs the client into the Steam Linux Runtime,
  and `steam-runtime-launcher-service` needs a D-Bus *session* bus for that
  hand-off. The container only runs a system bus (for avahi), so the per-session
  launcher starts the session through `dbus-run-session`, with the bus socket in
  the `steam` user's runtime dir. Without it the client exits immediately
  (`Steam exited (rc=125) after 0s` in `/var/log/steam.log`, and
  `Can't find session bus` / `Couldn't start subprocess launcher` in
  `/config/steam/.local/share/Steam/logs/console-linux.txt`) and the stream shows
  only the plain desktop.
- **Big Picture must not minimize itself.** `SDL_VIDEO_MINIMIZE_ON_FOCUS_LOSS=0` is
  exported by the per-session launcher. Without it, Big Picture minimizes the
  moment a game window takes focus; in gamescope mode it then has no focused
  window to show and paints its root window, so the stream falls back to the
  desktop while the game keeps running in the background (its `Gamescope WSI`
  surface stays alive).
  See "Big Picture Mode minimizes itself after losing focus" in the ArchWiki
  Steam/Troubleshooting page.
- **Compositor: sway (wlroots).** The entrypoint starts `sway` on the Hermes-KMS
  card with `WLR_DRM_DEVICES=<virtual card>` for scanout and
  `WLR_RENDER_DRM_DEVICE=<render node>` for rendering, so the log reads
  "a **real GPU** does the rendering" literally: the virtual card has no render
  engine, and a compositor that renders on it falls back to llvmpipe (software
  compositing — fine for a menu, hopeless at 4K). wlroots is the only
  compositor here that supports that split, which is why it is the only session
  this image ships. Hermes drives the output over `wlr-output-management`.
  KMS zero-copy capture works because the compositor scans out of the
  `hermes_kms` render node, and HDR works because sway ≥ 1.12 sets BT2020/PQ
  on the connector (see [HDR](#hdr-module-040--hermes-060)).
- **Non-root `steam` user.** Steam refuses to run as root (its `pressure-vessel`
  container runtime misbehaves and pollutes config ownership), so it runs as a
  dedicated `steam` user (uid 1000). sway and Hermes stay root; only the Wayland
  and PipeWire (pulse-compatible) sockets are shared across to the `steam` user.
- **Persistent library.** Steam's data (client bootstrap, login, installed games,
  config) lives in `/config/steam`, so it survives container recreation. Games
  can be large — make sure the `/config` volume has room, or bind-mount a bigger
  disk there.
- **Shared library folder (`HERMES_GAMES_DIR`).** Point this variable at a
  container path that the host bind-mounts for you (e.g. `/games` with
  `-v /your/games:/games`) and the launcher registers it as a Steam library
  folder *before* Steam starts — games already present under
  `/games/steamapps`, and future downloads there, show up in Big Picture with
  zero manual setup. The registration is idempotent (repeated starts never
  duplicate the entry) and non-fatal (any failure only warns in
  `/var/log/steam.log`; Steam starts and the folder stays manually addable via
  Settings → Storage). See [Runtime environment
  variables](#runtime-environment-variables).
- **Controllers.** Gamepad input arrives through the virtual `/dev/uinput` device
  (already mapped in the compose file) exactly like the streaming input path.
- **Clean exit & session lifecycle teardown.** When you exit Steam or choose power off
  from the Big Picture UI, the session terminates cleanly instead of restarting in an
  infinite loop. `hermes-steam-session` exits immediately with Steam's return code,
  prompting Hermes to unplug `Virtual-1` and disconnect the client stream. An
  `EXIT INT TERM` trap automatically sweeps residual game processes under the `steam`
  user (`pkill -9 -u steam`) and terminates lingering clipboard daemons, immediately
  reclaiming GPU memory, VRAM, and audio resources for subsequent connections.
- **Multi-GPU & DRI Prime offload (`RENDER_NODE` & `DRI_PRIME`).** On systems with
  multiple GPUs or hybrid APU + dGPU configurations, you can set `RENDER_NODE` (e.g.
  `/dev/dri/renderD128` or `128`) to designate which GPU drives Wayland compositing
  and video encoding. The launcher automatically forwards `DRI_PRIME=1` to the Steam
  environment, guaranteeing that Mesa/RADV offloads 3D rendering directly to the
  discrete GPU.

> **Host prerequisite: user namespaces.** Steam's container runtime
> (`pressure-vessel` / `bubblewrap`) creates a nested user + mount namespace and
> recursively remounts `/` (`mount --make-rslave /`) inside it. Two host
> conditions must hold:
>
> 1. **User namespaces enabled** — check with
>    `cat /proc/sys/user/max_user_namespaces` (must be non-zero; it is on modern
>    kernels). On Ubuntu 24.04+ also ensure
>    `sysctl kernel.apparmor_restrict_unprivileged_userns=0`.
> 2. **The recursive remount must be allowed** — a default container locks its
>    masked/read-only system paths (`/proc/kcore`, `/sys/firmware`, …) so the
>    recursive `--make-rslave` fails on them even with `SYS_ADMIN`. The compose
>    file therefore sets `security_opt: systempaths=unconfined` (drops those
>    locked mounts) and `apparmor:unconfined` (Docker's default AppArmor profile
>    denies the same mounts on hosts where AppArmor is loaded).
>
> Without these, Steam exits immediately (`rc=71`) logging `Steam now requires
user namespaces to be enabled` and `bwrap: Failed to make / slave: Permission
denied`.

> **AMD-only graphics stack.** The bundled 32-bit drivers are `vulkan-radeon` /
> `lib32-mesa` (AMD/Intel VAAPI + RADV). NVIDIA users need the NVIDIA Container
> Toolkit and the matching 32-bit NVIDIA libraries, which are not baked in.

## Runtime environment variables

| Variable                       | Default                 | Description                                                                                                                                                                     |
| ------------------------------ | ----------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `TZ`                           | _(host)_                | Timezone. Unset by default: the container follows the bind-mounted host `/etc/localtime`. Set e.g. `Asia/Shanghai` to override.                                                 |
| `HERMES_KMS`                   | `auto`                  | Virtual display source: `auto`/`on`/`off` (host Hermes-KMS card vs. headless fallback).                                                                                         |
| `HERMES_KMS_CARD`              | `auto`                  | Dedicated Hermes-KMS card node (e.g. `/dev/dri/card1` or `card2`). Essential for multi-session / multi-seat setups.                                                             |
| `RENDER_NODE`                  | `auto`                  | Dedicated GPU render/encode node (e.g. `/dev/dri/renderD128` or `128`). Automatically updates Hermes `adapter_name` and sets `WLR_RENDER_DRM_DEVICE`. Ideal for multi-GPU setups. |
| `SUNSHINE_NAME`                | _(hostname)_            | Server name advertised in Moonlight / Artemis / Hestia. Defaults to container hostname.                                                                                        |
| `PORT`                         | `47989`                 | Base port (default 47989, web UI at `PORT+1` = 47990). Automatically shifts streaming and control ports.                                                                       |
| `ADDRESS_FAMILY`               | `both`                  | Network IP stack binding: `both`, `ipv4`, or `ipv6`. Use `ipv4` if host encounters IPv6 or dual-stack port binding conflicts.                                                 |
| `IGNORE_ENCODER_PROBE_FAILURE` | `enabled`               | Default `enabled`: Hermes 0.7.0 probes capture with a dummy SDR config, which fails against an HDR output and aborts the stream (503) unless bypassed. Set `disabled` only if you want the probe enforced. |
| `ENABLE_HDR`                   | `auto`                  | HDR10 on the virtual display: `auto` (enable when `hermes_kms` advertises `hdr_enable=Y`, with dynamic SDR fallback), `true`/`on`, or `false`/`off`. |
| `DRI_PRIME`                    | `1` (if multi-GPU)      | Controls DRI PRIME GPU offloading injected into the Steam Big Picture session.                                                                                                 |
| `DISPLAY_WIDTH`                | `1920`                  | Virtual output width.                                                                                                                                                           |
| `DISPLAY_HEIGHT`               | `1080`                  | Virtual output height.                                                                                                                                                          |
| `DISPLAY_REFRESH`              | `60`                    | Virtual output refresh rate (Hz).                                                                                                                                               |
| `START_COMPOSITOR`             | `true`                  | Start the Wayland session (sway).                                                                                                                                               |
| `START_PIPEWIRE`               | `true`                  | Start PipeWire (+ WirePlumber + pipewire-pulse) for audio capture. Hermes creates and captures its own loopback sink.                                                           |
| `START_AVAHI`                  | `true`                  | Start avahi-daemon for Moonlight auto-discovery.                                                                                                                                |
| `ENABLE_XWAYLAND`              | `true`                  | Run XWayland for X11-only applications.                                                                                                                                         |
| `AUTOSTART_STEAM`              | `true`                  | Register Steam Big Picture as a per-session app (launched at the client's resolution when streamed). Set `false` to leave it unregistered (the shipped list then contains no apps at all). |
| `STEAM_GAMESCOPE`              | `true`                  | Run Steam nested inside gamescope (`true`, the default: steadier compositing + HDR passthrough) or directly on the sway session (`false`, the compatible fallback). See [Steam Big Picture](#steam-big-picture).                       |
| `HERMES_GAMES_DIR`             | _(unset)_               | Container path of a host bind-mounted shared games directory (e.g. `/games`). When set, the Steam launcher auto-registers it as a library folder before launch (idempotent, non-fatal). See [Steam Big Picture](#steam-big-picture). |
| `WLR_RENDERER`                 | auto                    | wlroots renderer (`gles2` with GPU, else `pixman`).                                                                                                                             |
| `HERMES_CONFIG`                | `/config/hermes.conf`   | Config file path (state is stored beside it).                                                                                                                                   |

The virtual output resolution is set at runtime from `DISPLAY_WIDTH`/`HEIGHT`/
`REFRESH`. Drop extra sway snippets into `./config/sway.d/*.conf` on the host to
customise the session (they are `include`d by the generated config).

On a fresh `/config` volume the entrypoint seeds `hermes.conf` with sensible
defaults (`address_family = both`, `upnp = enabled`,
`virtual_display_backend = hermes_kms`) before starting Hermes. Volumes created
by older image versions are migrated in place (`/config/sunshine.conf` →
`/config/hermes.conf`, legacy `apps.json` copied into
`/config/.config/hermes/`). The entrypoint only seeds when a key is absent, so
edits you make in the web UI (which Hermes writes back to the same file) are
never overwritten.

### Control-plane contract

A control plane that owns the container can drive a few switches without
editing the user's config. Every variable is optional; when it is unset the
image behaves exactly as documented above.

| Variable                          | Values         | Effect                                                                                                                                              |
| --------------------------------- | -------------- | --------------------------------------------------------------------------------------------------------------------------------------------------- |
| `HERMES_COMPONENT_HDR`            | `1` / `0`      | Forces `ENABLE_HDR=true` / `false`. Unset keeps `auto` (module capability decides).                                                                 |
| `HERMES_COMPONENT_STEAM_GAMESCOPE` | `1` / `0`     | Forces `STEAM_GAMESCOPE=true` / `false`. Unset keeps the `STEAM_GAMESCOPE` default (`true`).                                                        |
| `HERMES_MAX_BITRATE_KBPS`         | 1000–1000000   | Writes `max_bitrate` into `hermes.conf`. Out-of-range values are clamped with a warning, never fatal.                                                |
| `HERMES_MAX_FPS`                  | ≥ 1            | Adds `fps_limit` to every app's `MANGOHUD_CONFIG` (merging with the options already there) plus `DXVK_FRAME_RATE` / `VKD3D_FRAME_RATE`.              |
| `HERMES_FEC_PERCENTAGE`           | 1–50           | Writes `fec_percentage` into `hermes.conf`, overriding the adaptive controller for this container.                                                  |

The image publishes the switch list in `/usr/local/share/hermes/components.json`
(`states`, `default`, and the environment variable each switch reads), so a
control plane can render the toggles without hard-coding component names.
Unknown component names are ignored on purpose: a newer control plane must not
be able to break an older image.

Limits are folded in once at boot, before Hermes starts. Unsetting a variable
stops future writes but does **not** remove a value already written — clear it
in the web UI (or set the limit explicitly) if you need to undo it.

## Ports

| Port(s)         | Proto | Purpose                               |
| --------------- | ----- | ------------------------------------- |
| `47984`–`47990` | TCP   | HTTPS/RTSP/control + web UI (`47990`) |
| `48010`         | TCP   | RTSP                                  |
| `47998`–`48000` | UDP   | Video / audio / control               |

Host networking (`network_mode: host`) is the most reliable option for client
auto-discovery; the explicit port mappings in the compose file are the fallback
when host networking is unavailable.

## Devices, capabilities & data

- `--device /dev/dri` — exposes both the host **Hermes-KMS virtual card** (which
  sway drives) and the **real GPU render node** (rendering + VAAPI/NVENC encode).
- `--device /dev/uinput` — virtual gamepad/keyboard/mouse injection.
- `--device /dev/uhid` — virtual gamepad creation (e.g. DualSense emulation via HID). Load on the host with `sudo modprobe uhid` (or `/etc/modules-load.d/uhid.conf`).
- `--cap-add SYS_ADMIN` — required for KMS/DRM capture, `uinput` and `uhid`.
- `-v ./config:/config` — persists the config, paired clients, and app list.

## Encoding backends

- **AMD / Intel (VAAPI):** map `/dev/dri`; the image ships `mesa` (which bundles
  the Gallium VAAPI driver for AMD/radeonsi). Run `docker exec hermes vainfo` to
  confirm the encoder is visible. For Intel iHD, also install `intel-media-driver`.
  In the web UI, VAAPI is auto-selected. Hermes-KMS is validated with VAAPI /
  `XRGB8888` today.
- **NVIDIA (NVENC):** install the NVIDIA Container Toolkit and enable the
  `nvidia` runtime block in `docker-compose.yml`. NVENC availability depends on
  whether the prebuilt Hermes package was compiled with CUDA support upstream;
  Hermes-KMS's NVENC/AMF path is not yet validated upstream.
- **Multi-GPU & Render node selection:** When both an integrated GPU (APU/iGPU) and
  a discrete GPU are present (e.g. `/dev/dri/renderD128` and `/dev/dri/renderD129`),
  the container logs all available DRM render drivers on boot. Set
  `RENDER_NODE=/dev/dri/renderD128` (or `RENDER_NODE=128`) in `docker-compose.yml` to
  explicitly pin the high-performance GPU for sway composition and Hermes hardware
  encoding.

## Multi-session / Concurrent streaming

While a single container instance serves one client session at a time (running one Sway compositor and one Steam Big Picture instance), you can run **multiple concurrent streaming sessions** on the same host using a multi-container architecture.

This provides full isolation:
- **Zero process interference:** Each player gets an independent Sway Wayland compositor, isolated PipeWire audio stack, separate Steam user session, and independent virtual input devices (`uinput`/`uhid`).
- **Shared hardware acceleration:** All instances share the physical GPU render node (`/dev/dri/renderD128`) for 3D rendering and hardware encoding (VAAPI/NVENC), each capturing its own virtual display scanout via zero-copy DMA-BUF.
- **No Docker socket exposure:** Unlike architectures that require mounting `/var/run/docker.sock`, containers remain self-contained and isolated.

### 1. Host kernel module: create multiple DRM cards

The `hermes_kms` kernel module supports a `devices` parameter to spawn multiple independent DRM virtual cards.

Load the module with the desired number of devices (e.g. 2 seats):
```bash
# Using the build script:
DEVICES=2 sudo ./host-module/build-hermes-kms.sh

# Or directly via modprobe:
sudo modprobe hermes_kms initial_enabled=0 devices=2
```

To make this persistent across host reboots:
```bash
echo "options hermes_kms initial_enabled=0 devices=2" | sudo tee /etc/modprobe.d/hermes-kms.conf
```

Verify that the cards are available:
```bash
ls -l /dev/dri/card*
# e.g.:
# /dev/dri/card0 -> Real GPU
# /dev/dri/card1 -> Hermes-KMS Virtual Display 1 (Seat 1)
# /dev/dri/card2 -> Hermes-KMS Virtual Display 2 (Seat 2)
```

### 2. Launch with `docker-compose.multi-session.yml`

A ready-to-run template is provided in `docker-compose.multi-session.yml`:

```bash
docker compose -f docker-compose.multi-session.yml up -d
```

#### Networking options:

- **Mode A: Macvlan (Recommended)**
  Each container gets its own IP on your LAN (`192.168.1.201` and `192.168.1.202`).
  - Standard ports (`47989`, `47990`, `47998-48000`) on both containers.
  - Moonlight mDNS autodiscovery works out of the box for both seats.
  - Set `parent: eth0` to your host's network interface.

- **Mode B: Bridge network with port offsets**
  If Macvlan is not available (e.g. single-IP VPS or certain WiFi interfaces):
  - Seat 1 uses base port `PORT: 47989` (Web UI at `47990`, UDP stream at `47998-48000`).
  - Seat 2 uses base port `PORT: 48989` (Web UI at `48990`, UDP stream at `48998-49000`).
  - Clients add Seat 2 manually in Moonlight by specifying `<host-ip>:48989`.

### 3. Client configuration & pairing

1. Pair Seat 1: Open `https://<ip-or-host>:47990`, enter the PIN from Moonlight client 1.
2. Pair Seat 2: Open `https://<ip-or-host>:48990`, enter the PIN from Moonlight client 2.
3. Both clients can stream simultaneously at their respective native resolutions and framerates.

## Notes & limitations

- **Virtual display = host kernel module.** The low-latency path relies on the
  [Hermes-KMS](https://github.com/Open-Pantheon/Hermes-KMS) DRM/KMS module, which is
  out-of-tree and must be built + loaded on the **host** (`modprobe hermes_kms
initial_enabled=0`); it cannot be loaded from inside a container. sway (in the
  container) drives its `Virtual-1` output and Hermes captures the scanout
  zero-copy from the `hermes_kms` render node. See
  [Virtual display](#virtual-display--hermes-kms).
- **Headless fallback.** If no `hermes_kms` card is present, `HERMES_KMS=off`, or
  the KMS DRM session still fails to come up, the entrypoint starts sway with the
  wlroots **headless** backend so the web UI and pairing still work. This
  software path is fine for testing but is not the intended low-latency path.
- **Real GPU still needed.** Hermes-KMS is not a render GPU — rendering and
  encoding run on a real GPU that imports the exported DMA-BUFs, so `/dev/dri`
  must be passed through.
- **Clipboard sync & UDP 47999 isolation:** Clipboard sync works out of the box
  (`wl-clipboard` + `xclip` are preinstalled). To prevent background clipboard
  daemons from locking ENet UDP 47999 (which triggers RTSP 500 on reconnects),
  the image enforces FD isolation and automatic session cleanup. On running
  containers, `sudo ./scripts/patch-clipboard-leak.sh` can be used to apply a
  live hotfix.
- **EVDI warning is harmless.** EVDI is a _separate_ virtual-display backend
  (DisplayLink-derived) that Hermes probes at startup. This image uses the
  Hermes-KMS path instead, so the "EVDI userspace library is missing" notice in
  the UI is expected and can be ignored. The `evdi` package is AUR-only and its
  kernel module would have to be loaded on the host in place of `hermes_kms`, so
  it is intentionally not bundled.
- **Root & SYS_ADMIN.** The container runs as root and requests `SYS_ADMIN` so it
  can capture the display and inject input. Treat it like any privileged
  streaming host and keep it on a trusted network / behind a firewall.
- **Image footprint & optimization:** The image is tuned for compact deployment
  on CachyOS with minimal layer overhead, optimized font packages (`wqy-zenhei`
  and `noto-fonts`), and aggressive cache cleanup while retaining full Steam Big
  Picture and 32-bit gaming runtimes.
- **Config files** written under `/config` are owned by root (the container's
  user); `chown` them on the host if you need non-root ownership there.
