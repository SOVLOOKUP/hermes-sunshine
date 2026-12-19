#!/usr/bin/env bash
# Entrypoint for the Hermes (Sunshine-compatible) streaming host.
# Brings up a headless Wayland session (sway) + audio, then launches hermes.
set -euo pipefail

log()  { printf '\033[0;36m[hermes]\033[0m %s\n' "$*" >&2; }
warn() { printf '\033[0;33m[hermes][warn]\033[0m %s\n' "$*" >&2; }

# Hermes 0.5.0+ owns its config dir (~/.config/hermes). HOME is /config here,
# so hermes reads /config/.config/hermes/{hermes.conf,apps.json,...}; the flat
# paths below keep the config file directly in the volume and are handed to
# hermes explicitly.
HERMES_CONFIG="${HERMES_CONFIG:-/config/hermes.conf}"
APPS_JSON="${APPS_JSON:-/config/.config/hermes/apps.json}"
LEGACY_HERMES_CONFIG="/config/sunshine.conf"
LEGACY_SUNSHINE_APPS="/config/.config/sunshine/apps.json"
STEAM_SESSION_CMD="/usr/local/bin/hermes-steam-session"
SWAY_TEMPLATE="/etc/sway/config"
SWAY_CONFIG="/run/hermes/sway.config"
PIDS=()

cleanup() {
    log "shutting down..."
    for pid in "${PIDS[@]:-}"; do
        if [ -n "${pid}" ]; then
            kill "${pid}" 2>/dev/null || true
        fi
    done
}
trap cleanup EXIT INT TERM

# --- timezone ---------------------------------------------------------------
# Precedence: an explicit TZ wins; otherwise inherit whatever /etc/localtime the
# host bind-mounted (it reflects the user's location). glibc reads the TZ env
# var directly, so exporting it is what actually matters; rewriting the files is
# best-effort since they may be read-only bind mounts.
if [ -n "${TZ:-}" ] && [ -f "/usr/share/zoneinfo/${TZ}" ]; then
    export TZ
    ln -sf "/usr/share/zoneinfo/${TZ}" /etc/localtime 2>/dev/null || true
    echo "${TZ}" > /etc/timezone 2>/dev/null || true
    log "timezone: ${TZ} (explicit)"
elif [ -n "${TZ:-}" ]; then
    warn "TZ='${TZ}' is not a known zone (missing /usr/share/zoneinfo/${TZ}); ignoring"
elif [ -e /etc/localtime ]; then
    log "timezone: inherited from host /etc/localtime"
else
    log "timezone: UTC (default; set TZ or mount /etc/localtime to change)"
fi

# --- base directories -------------------------------------------------------
mkdir -p /config /config/sway.d /run/hermes "${XDG_RUNTIME_DIR}"
chmod 700 "${XDG_RUNTIME_DIR}"

# --- system dbus (needed by avahi) -----------------------------------------
start_dbus() {
    dbus-uuidgen --ensure=/etc/machine-id 2>/dev/null || true
    mkdir -p /run/dbus
    if [ ! -S /run/dbus/system_bus_socket ]; then
        if dbus-daemon --system --fork 2>/dev/null; then
            log "dbus system bus started"
        else
            warn "dbus failed to start"
        fi
    fi
}

# --- mDNS discovery (Moonlight auto-discovery) ------------------------------
# Do not throw stderr away: a bare "failed to start" is undiagnosable (a host
# avahi conflict, a dbus problem and a broken interface all look identical from
# here), while avahi's one real error line points straight at the cause. Capture
# stderr and append the first informative line to the warning on failure.
start_avahi() {
    local err=""
    if err="$(avahi-daemon --no-chroot -D 2>&1 >/dev/null)"; then
        log "avahi-daemon started"
    else
        err="$(printf '%s\n' "${err}" | sed -n '/[^[:space:]]/p' | head -n 1)"
        warn "avahi-daemon failed to start (discovery via manual IP still works)${err:+: ${err}}"
    fi
}

# --- component center switches (set by the control plane) -------------------
# The control plane only knows component names; this mapping is the image's side
# of that contract. Unknown names are ignored on purpose: a newer control plane
# must not be able to break an older image.
apply_component_env() {
    # gamescope now hosts Steam by default: steadier CEF compositing (no
    # "failed to create drawable" freeze) plus HDR passthrough. An operator or
    # the control plane can still set it off explicitly (HERMES_COMPONENT_...=0).
    STEAM_GAMESCOPE="${STEAM_GAMESCOPE:-true}"
    # Canonical values only: start_compositor() switches on true/false/auto and
    # anything else falls through to "auto" — so writing "on"/"off" here would
    # silently turn "off" into "prefer HDR whenever the module supports it".
    case "${HERMES_COMPONENT_HDR:-}" in
        1 | true | TRUE | on | On | ON) ENABLE_HDR="true" ;;
        0 | false | FALSE | off | Off | OFF) ENABLE_HDR="false" ;;
    esac
    case "${HERMES_COMPONENT_STEAM_GAMESCOPE:-}" in
        1 | true | TRUE) STEAM_GAMESCOPE="true" ;;
        0 | false | FALSE) STEAM_GAMESCOPE="false" ;;
    esac
    # Hermes launches the Steam app as a child process, so the switch only takes
    # effect if it is in the environment — a plain shell assignment is invisible
    # to hermes-steam-session. Export it unconditionally (also keeps a value the
    # user exported via compose).
    export STEAM_GAMESCOPE
}
apply_component_env

# --- device detection: Hermes-KMS virtual display + real render GPU ---------
HERMES_KMS_CARD="${HERMES_KMS_CARD:-}" # DRM card node backed by the host hermes_kms.ko module (override via env)
RENDER_NODE="${RENDER_NODE:-}"         # real GPU render node used for rendering + encoding (override via env)
KMS_ZEROCOPY="false" # true once sway is actually up on the Hermes-KMS DRM card

drm_driver() {
    # Print the kernel driver name for a /dev/dri/<node> (card* or renderD*).
    # Prefer the bound-driver symlink, then fall back to the uevent DRIVER=
    # line — virtual DRM devices don't always expose the driver symlink.
    local base sys drv
    base="$(basename "$1")"
    sys="/sys/class/drm/${base}/device"
    drv="$(readlink -f "${sys}/driver" 2>/dev/null || true)"
    drv="${drv##*/}"
    if [ -z "${drv}" ]; then
        drv="$(sed -n 's/^DRIVER=//p' "${sys}/uevent" 2>/dev/null | head -n1 || true)"
    fi
    printf '%s' "${drv}"
}

is_hermes_kms() {
    # The DRM driver reports "hermes-kms" (hyphen) while the platform driver may
    # use "hermes_kms" (underscore); match either, case-insensitively.
    case "$(printf '%s' "${1:-}" | tr 'A-Z-' 'a-z_')" in
        *hermes_kms*) return 0 ;;
        *)            return 1 ;;
    esac
}

detect_devices() {
    local node drv

    # Virtual display card backed by host hermes_kms:
    # 1. Respect user override from environment (e.g. HERMES_KMS_CARD=/dev/dri/card2 or card2 or 2)
    if [ -n "${HERMES_KMS_CARD:-}" ]; then
        case "${HERMES_KMS_CARD}" in
            /dev/dri/card*) ;;
            card*) HERMES_KMS_CARD="/dev/dri/${HERMES_KMS_CARD}" ;;
            [0-9]*) HERMES_KMS_CARD="/dev/dri/card${HERMES_KMS_CARD}" ;;
        esac
        if [ -e "${HERMES_KMS_CARD}" ]; then
            log "using user-specified Hermes-KMS card: ${HERMES_KMS_CARD}"
        else
            warn "specified Hermes-KMS card ${HERMES_KMS_CARD} does not exist, falling back to auto-detection"
            HERMES_KMS_CARD=""
        fi
    fi

    # 2. Auto-detect: first card* whose driver is hermes_kms
    for node in /dev/dri/card[0-9]*; do
        [ -e "${node}" ] || continue
        drv="$(drm_driver "${node}")"
        log "DRM ${node}: driver=${drv:-unknown}"
        if [ -z "${HERMES_KMS_CARD}" ] && is_hermes_kms "${drv}"; then
            HERMES_KMS_CARD="${node}"
        fi
    done

    # Log all render nodes and their drivers
    for node in /dev/dri/renderD*; do
        [ -e "${node}" ] || continue
        drv="$(drm_driver "${node}")"
        log "DRM render ${node}: driver=${drv:-unknown}"
    done

    # Real render node for GPU rendering + hardware encoding:
    # 1. Respect user override from environment (e.g. RENDER_NODE=/dev/dri/renderD129 or RENDER_NODE=129)
    if [ -n "${RENDER_NODE:-}" ]; then
        case "${RENDER_NODE}" in
            /dev/dri/renderD*) ;;
            renderD*) RENDER_NODE="/dev/dri/${RENDER_NODE}" ;;
            [0-9]*)   RENDER_NODE="/dev/dri/renderD${RENDER_NODE}" ;;
        esac
        if [ -e "${RENDER_NODE}" ]; then
            log "using user-specified render/encode GPU node: ${RENDER_NODE}"
        else
            warn "specified render node ${RENDER_NODE} does not exist, falling back to auto-detection"
            RENDER_NODE=""
        fi
    fi

    # 2. Auto-detect: first renderD* that is NOT provided by hermes_kms
    if [ -z "${RENDER_NODE:-}" ]; then
        for node in /dev/dri/renderD*; do
            [ -e "${node}" ] || continue
            is_hermes_kms "$(drm_driver "${node}")" && continue
            RENDER_NODE="${node}"
            break
        done
    fi

    if [ -n "${HERMES_KMS_CARD}" ]; then
        log "Hermes-KMS virtual display: ${HERMES_KMS_CARD}"
    else
        warn "no hermes_kms DRM card found — is the host module loaded and /dev/dri passed in?"
    fi
    if [ -n "${RENDER_NODE}" ]; then
        log "render/encode GPU node: ${RENDER_NODE}"
    else
        warn "no real render node — GPU rendering/encoding will not work."
    fi
}

# --- seat management (needed by the DRM backend to open the GPU/KMS) --------
start_seat() {
    # wlroots' DRM backend needs a libseat session. This libseat build has no
    # "builtin" backend, so run seatd (works as root, no logind needed) and let
    # libseat talk to it over /run/seatd.sock.
    #
    # SEATD_VTBOUND=0 makes seatd create a seat that is NOT tied to a virtual
    # terminal. A container has no VT (/dev/tty0), so the default VT-bound seat
    # can never be activated — seatd logs "Could not open tty0" and the session
    # stays inactive, making wlroots time out ("waiting session to become
    # active"). A VT-free seat is activated immediately, so the DRM/KMS path can
    # actually come up inside the container.
    # A leftover /run/seatd.sock from a previous container run (whose seatd died
    # on restart) makes libseat's client get ECONNREFUSED, so wlroots' DRM backend
    # aborts within milliseconds and sway never brings up a Wayland socket. Only
    # reuse the socket when a live seatd actually owns it; otherwise drop the stale
    # socket and respawn.
    if pgrep -x seatd >/dev/null 2>&1 && [ -S /run/seatd.sock ]; then
        return 0
    fi
    rm -f /run/seatd.sock
    SEATD_VTBOUND=0 seatd > /var/log/seatd.log 2>&1 &
    PIDS+=("$!")
    local _
    for _ in $(seq 1 40); do
        [ -S /run/seatd.sock ] && break
        sleep 0.1
    done
    if [ -S /run/seatd.sock ]; then
        log "seatd started"
    else
        warn "seatd did not create /run/seatd.sock; see /var/log/seatd.log"
    fi
}

# --- udev (so wlroots sees the Hermes-KMS virtual-connector hotplug) --------
# The Hermes-KMS virtual output is a DRM connector ("Virtual-1") that is hotplugged
# onto card1 only when a stream starts. wlroots' DRM backend learns about hotplugs
# through a libudev monitor on the "udev" netlink group, which is populated by
# udevd. With no udevd running, sway never adopts the connector, exposes zero
# outputs, and Hermes reports "The compositor did not activate the Hermes-KMS
# output". Run udevd so the monitor is live before the first stream. (network_mode:
# host puts us in the host net namespace, so the host kernel's uevents reach us.)
start_udev() {
    if pgrep -x systemd-udevd >/dev/null 2>&1 || pgrep -x udevd >/dev/null 2>&1; then
        return 0
    fi
    local udevd="" cand
    for cand in /usr/lib/systemd/systemd-udevd /usr/lib/udev/udevd /sbin/udevd /usr/bin/udevd; do
        [ -x "${cand}" ] && { udevd="${cand}"; break; }
    done
    if [ -z "${udevd}" ]; then
        warn "udevd not found; wlroots may not see the Hermes-KMS hotplug (install systemd/udev)"
        return 1
    fi
    if "${udevd}" --daemon 2>/var/log/udevd.log; then
        log "udevd started (${udevd})"
    else
        warn "udevd failed to start (see /var/log/udevd.log)"
        return 1
    fi
    # Prime the DRM subsystem so any already-present connector is tagged, then wait
    # for the queue to drain before sway enumerates outputs.
    udevadm trigger --subsystem-match=drm --action=add >/dev/null 2>&1 || true
    udevadm settle --timeout=5 >/dev/null 2>&1 || true
}

# X11 sockets are created by wlroots with the launching process' umask, so sway
# running as root produces 0755 sockets: the owner may connect, everyone else may
# only read. Connecting to a UNIX socket requires write permission, which is why
# the non-root "steam" user got "Unable to open a connection to X" while root
# worked. Make every X socket world-connectable (and keep the directory sticky,
# as X expects). Xwayland creates the socket asynchronously, so retry briefly.
open_x11_sockets() {
    local i=0
    while [ "${i}" -lt 20 ]; do
        chmod 1777 /tmp/.X11-unix 2>/dev/null || true
        if ls /tmp/.X11-unix/X* >/dev/null 2>&1; then
            chmod 0666 /tmp/.X11-unix/X* 2>/dev/null || true
            return 0
        fi
        sleep 0.15
        i=$((i + 1))
    done
    return 0
}

# Xwayland runs as root without -auth, and an X server without an auth file only
# accepts connections from its own uid: root can talk to it, the non-root steam
# user gets "Authorization required, but no authorization protocol specified"
# and Steam exits with "Unable to open a connection to X". Grant exactly that one
# local user (not "+", which would let any other container on the host network
# namespace reach our X server).
allow_steam_x11() {
    local d="${DISPLAY:-:0}" i=0
    # X11_STEAM_GRANTED is a status flag consumed by the sway watchdog below:
    # "" = keep retrying, 1 = granted, "unsupported" = xhost missing or no steam
    # user, where retrying can never succeed.
    X11_STEAM_GRANTED=""
    if ! command -v xhost >/dev/null 2>&1; then
        warn "xhost missing; steam cannot reach Xwayland"
        X11_STEAM_GRANTED=unsupported
        return 0
    fi
    if ! id steam >/dev/null 2>&1; then
        X11_STEAM_GRANTED=unsupported
        return 0
    fi
    # The first connect attempt is what makes sway start Xwayland (lazy "xwayland
    # enable"), and that takes a few seconds, hence the wide retry budget: this
    # doubles as the pre-warm that keeps Steam from racing the X server.
    while [ "${i}" -lt 60 ]; do
        if DISPLAY="${d}" xhost +SI:localuser:steam >/dev/null 2>&1; then
            log "X11: allowed local user steam to connect to ${d}"
            X11_STEAM_GRANTED=1
            chmod 1777 /tmp/.X11-unix 2>/dev/null || true
            chmod 0666 /tmp/.X11-unix/X* 2>/dev/null || true
            return 0
        fi
        sleep 0.15
        i=$((i + 1))
    done
    warn "could not grant steam access to X display ${d} (is Xwayland up?; the sway watchdog keeps retrying)"
}

# --- Hermes-KMS module parameters (diagnostics) ------------------------------
# The HDR path is gated by module parameters that live on the *host*; inside the
# container they are only reachable through sysfs, and a mismatch (for example
# hdr_enable=1 while the client asked for SDR) stays invisible until capture
# fails with "did not commit the requested SDR scanout before capture". Log them
# once at startup so the log alone says which mode the driver is in.
log_kms_params() {
    local p="/sys/module/hermes_kms/parameters" f vals=""
    [ -d "${p}" ] || return 0
    for f in hdr_enable color_depth; do
        [ -r "${p}/${f}" ] && vals+="${f}=$(cat "${p}/${f}" 2>/dev/null) "
    done
    [ -n "${vals}" ] && log "hermes_kms parameters: ${vals}"
    [ -r "${p}/hdr_enable" ] \
        || warn "hermes_kms exposes no hdr_enable (module older than 0.4.0): HDR is unavailable"
}

# --- Wayland compositor (sway): KMS output with headless fallback -----------

# Start sway in the background with the currently exported WLR_* environment and
# wait for it to publish a Wayland socket. On success records the PID, exports
# WAYLAND_DISPLAY and returns 0; otherwise kills the failed instance and returns
# 1. wlroots gives up within ~10s when it cannot bring up a backend (e.g. the
# DRM session never becomes active in a container with no foreground VT), so we
# watch the process while polling — no point waiting once it has exited.
launch_sway() {
    sway -c "${SWAY_CONFIG}" > /var/log/sway.log 2>&1 &
    local pid=$! sock="" _
    for _ in $(seq 1 60); do
        kill -0 "${pid}" 2>/dev/null || break
        sock="$(find "${XDG_RUNTIME_DIR}" -maxdepth 1 -name 'wayland-*' ! -name '*.lock' 2>/dev/null | head -n1 || true)"
        [ -n "${sock}" ] && break
        sleep 0.25
    done
    if [ -n "${sock}" ] && kill -0 "${pid}" 2>/dev/null; then
        PIDS+=("${pid}")
        WAYLAND_DISPLAY="$(basename "${sock}")"
        export WAYLAND_DISPLAY
        # swaymsg locates sway's IPC socket via SWAYSOCK; sway only exports it to
        # its own children, so publish it here (it appears alongside the Wayland
        # socket) — without it swaymsg cannot query/set outputs.
        for _ in $(seq 1 20); do
            SWAYSOCK="$(find "${XDG_RUNTIME_DIR}" -maxdepth 1 -name 'sway-ipc.*.sock' 2>/dev/null | head -n1 || true)"
            [ -n "${SWAYSOCK}" ] && break
            sleep 0.1
        done
        if [ -n "${SWAYSOCK}" ]; then
            export SWAYSOCK
            mkdir -p /run/hermes
            ln -sf "${SWAYSOCK}" /run/hermes/sway.sock
            chmod 777 "${SWAYSOCK}" /run/hermes/sway.sock 2>/dev/null || true
        fi
        return 0
    fi
    kill "${pid}" 2>/dev/null || true
    return 1
}

# Environment for the DRM (KMS) backend: drive the Hermes-KMS card, render on the
# real GPU, and open the device through a seatd session.
#
# We run a "drm,headless" multi-backend on purpose. The DRM backend on the
# Hermes-KMS card adopts the per-session "Virtual-1" connector that Hermes
# hotplugs, while a single headless output stays present so the compositor never
# exposes an empty output layout. That placeholder is load-bearing: Hermes'
# wl::configure_virtual_output() returns immediately when the layout is empty and
# only enters its hotplug-wait retry loop once at least one head exists. With zero
# idle outputs it queried wlr-output-management in the same millisecond it created
# the connector — before wlroots had processed the DRM hotplug — and always lost
# the race ("output-management returned no complete output layout"). The
# placeholder lives on the headless backend, not on card1, so it never drives the
# DRM_IOCTL_MODE_CREATE_DUMB path; Hermes selects "Virtual-1" by name for capture
# and reads it zero-copy, ignoring the placeholder.
setup_kms_env() {
    start_seat
    export LIBSEAT_BACKEND=seatd
    # drm = the Hermes-KMS scanout, headless = the idle placeholder output (see
    # above), libinput = the input backend. libinput is NOT autodetected once
    # WLR_BACKENDS is set explicitly, so it must be listed or sway reads zero
    # input devices (get_inputs == []) and the stream has video but no keyboard/
    # mouse/gamepad — the uinput devices Hermes injects never reach the seat.
    # WLR_LIBINPUT_NO_DEVICES=1 lets it start before any device exists (they are
    # hotplugged when a client connects); it needs the same seatd session as DRM.
    export WLR_BACKENDS=drm,headless,libinput
    export WLR_HEADLESS_OUTPUTS=1
    export WLR_DRM_DEVICES="${HERMES_KMS_CARD}"
    # sway enables HDR only when the renderer supports output colour transforms.
    # gles2 does not ("Cannot enable HDR on output Virtual-1: renderer doesn't
    # support output color transforms"); the Vulkan renderer does, so prefer it
    # whenever the module is in HDR mode. An explicit WLR_RENDERER still wins.
    local default_renderer="gles2"
    if [ "$(cat /sys/module/hermes_kms/parameters/hdr_enable 2>/dev/null || true)" = "Y" ]; then
        default_renderer="vulkan"
    fi
    export WLR_RENDERER="${WLR_RENDERER:-${default_renderer}}"
    [ -n "${RENDER_NODE}" ] && \
        export WLR_RENDER_DRM_DEVICE="${WLR_RENDER_DRM_DEVICE:-${RENDER_NODE}}"
    export WLR_LIBINPUT_NO_DEVICES=1
}

# Environment for the headless backend: a software/GPU-rendered virtual output
# used when no Hermes-KMS card is available. NOTE: the backend selector is
# WLR_BACKENDS (plural); the singular form is silently ignored, which makes
# wlroots autodetect DRM and fail for lack of a seat.
#
# The headless backend must STILL deliver input. Hermes injects the keyboard/
# mouse/gamepad through uinput, and sway only ever sees those as evdev nodes via
# libinput. wlroots does NOT autodetect libinput once WLR_BACKENDS is set
# explicitly, so it has to be listed here too (exactly as setup_kms_env does) —
# omit it and get_inputs == [] and the fallback stream has video but no input at
# all. libinput opens /dev/input devices through a libseat session, so start
# seatd and point libseat at it, like the KMS path. WLR_LIBINPUT_NO_DEVICES=1
# lets sway come up before Hermes has created any device (they are hotplugged per
# session). If seatd cannot start, libinput simply finds no devices — the same
# behaviour as before this change, so it never makes the fallback fail closed.
setup_headless_env() {
    unset WLR_DRM_DEVICES
    start_seat
    export LIBSEAT_BACKEND=seatd
    export WLR_BACKENDS=headless,libinput
    export WLR_HEADLESS_OUTPUTS=1
    export WLR_LIBINPUT_NO_DEVICES=1
    if [ -n "${RENDER_NODE}" ]; then
        export WLR_RENDERER=gles2
        export WLR_RENDER_DRM_DEVICE="${WLR_RENDER_DRM_DEVICE:-${RENDER_NODE}}"
    else
        export WLR_RENDERER=pixman
    fi
}

# Render the sway config from the template. HDR is only meaningful when the
# module advertises it AND the renderer can do output colour transforms, so the
# directive is injected conditionally rather than always present.
write_sway_config() {
    local hdr_on="$1" xw="xwayland disable" hdr=""
    # Keep the lazy "enable" behaviour: "force" starts Xwayland during compositor
    # init, before the Vulkan renderer has a usable DRM fd and before "Virtual-1"
    # is hotplugged, and on this setup it then never comes up at all (Steam gets
    # "Unable to open a connection to X" forever). The startup race that "force"
    # was meant to fix is handled instead by allow_steam_x11, which connects once
    # as root right after the compositor is up and thereby triggers the lazy start.
    [ "${ENABLE_XWAYLAND}" = "true" ] && xw="xwayland enable"
    if [ "${hdr_on}" = "true" ]; then
        hdr='output "Virtual-1" hdr on'
    else
        hdr='output "Virtual-1" hdr off'
    fi
    # New windows must land on the output Hermes captures. With the
    # drm,headless multi-backend the idle placeholder output still exists, and a
    # native game launched by Steam mapped there: the game ran (Big Picture
    # showed "Continue") while Hermes captured Virtual-1, so the client only ever
    # saw Steam. X11 clients have no app_id, hence the empty-value rule; Wayland
    # toplevels are covered by the class rule. Only meaningful on the KMS path,
    # where "Virtual-1" exists.
    local rules=""
    # Gate on the detected KMS device, not KMS_ZEROCOPY: that flag only becomes
    # true after sway has started (below), so gating the config on it silently
    # emitted no rules at all.
    if [ -n "${HERMES_KMS_CARD:-}" ]; then
        rules="$(printf '%s\n' \
            'for_window [app_id=""] move container to output Virtual-1, fullscreen enable, focus, border none' \
            'for_window [class=".*"] move container to output Virtual-1, fullscreen enable, focus, border none')"
    fi
    sed -e "s/__XWAYLAND__/${xw}/g" -e "s|__HDR__|${hdr}|g" \
        "${SWAY_TEMPLATE}" > "${SWAY_CONFIG}"
    if [ -n "${rules}" ]; then
        local tmp_cfg
        tmp_cfg="$(mktemp)"
        awk -v r="${rules}" 'index($0, "__WINDOW_RULES__") { print r; next } 1' "${SWAY_CONFIG}" > "${tmp_cfg}" \
            && mv -f "${tmp_cfg}" "${SWAY_CONFIG}"
    else
        sed -i '/__WINDOW_RULES__/d' "${SWAY_CONFIG}"
    fi
}

# Ask sway which display its Xwayland ended up on. The number is not fixed: it
# depends on which display slots were already reserved (see
# reserve_foreign_x_displays), so a hardcoded DISPLAY can point at nothing.
sway_x_display() {
    [ -n "${SWAYSOCK:-}" ] && command -v swaymsg >/dev/null 2>&1 || return 1
    local out="/tmp/.hermes-xdisplay.$$" _
    rm -f "${out}"
    swaymsg -q exec "printf %s \"\$DISPLAY\" > ${out}" >/dev/null 2>&1 || return 1
    for _ in $(seq 1 20); do
        if [ -s "${out}" ]; then
            sed -n '1p' "${out}"
            break
        fi
        sleep 0.05
    done
    rm -f "${out}"
}

# X11 clients try the abstract socket ("@/tmp/.X11-unix/X<n>") before the
# filesystem one. With network_mode: host that abstract namespace is shared with
# every other container on the host, so if anything else runs an X server on :0,
# clients here connect to *that* server and are refused for lack of its cookie
# ("unable to open a connection to X"). wlroots only binds the filesystem socket,
# which is private to this container, so it happily picks the same display number
# and every X client then talks to the wrong server. Reserve the filesystem slot
# for each display that already answers on a foreign abstract socket; Xwayland
# then lands on a number that only this container answers on.
reserve_foreign_x_displays() {
    local dir="/tmp/.X11-unix" n
    mkdir -p "${dir}"
    # Stale sockets from a previous run in the same container would look like our
    # own listeners; the display numbers below are recomputed from scratch.
    rm -f "${dir}"/X[0-9]* 2>/dev/null || true
    grep -aoE '@/tmp/\.X11-unix/X[0-9]+' /proc/net/unix 2>/dev/null \
        | sed 's/.*X//' | sort -un | while read -r n; do
        [ -n "${n}" ] || continue
        : > "${dir}/X${n}" 2>/dev/null || true
        log "X: :${n} is answered by another container on the shared network namespace; reserved it"
    done
}

# Everything that has to happen once a compositor is up: adopt the Hermes-KMS
# output, publish the X11 display. Kept separate from start_compositor so the
# watchdog can re-run it after restarting sway.
post_start_compositor() {
if [ "${ENABLE_XWAYLAND}" = "true" ]; then
    open_x11_sockets
fi
if [ "${KMS_ZEROCOPY:-false}" = "true" ]; then
    # sway is on a drm,headless multi-backend: the DRM backend adopts the
    # per-session "Virtual-1" connector Hermes hotplugs on this card (enabled
    # by headless_mode in sunshine.conf) and Hermes reads that connector
    # zero-copy; the headless backend contributes one idle placeholder output.
    # The placeholder is what lets Hermes' virtual-output activation succeed:
    # it bails instantly on an empty output layout and only waits for the
    # hotplug once a head exists (see setup_kms_env). We must NOT force a mode
    # onto card1 here — Hermes owns "Virtual-1" per session, and capture picks
    # the output by connector name, so the placeholder is harmless.
    # Some wlroots builds bring the headless backend up with zero outputs, which
    # would defeat the placeholder, so create one explicitly if the layout is
    # still empty.
    local heads
    heads="$(swaymsg -t get_outputs 2>/dev/null | grep -c '"name"' || true)"
    if [ "${heads:-0}" -eq 0 ]; then
        swaymsg create_output >/dev/null 2>&1 || true
        sleep 0.3
    fi
    log "sway idling on ${HERMES_KMS_CARD} with a headless placeholder; Hermes will hotplug Virtual-1 per session"
else
    # Headless fallback: Hermes captures sway's own output directly, so ensure
    # one exists and carries the requested mode.
    local out=""
    # Enumerating outputs right after sway starts races the headless backend
    # coming up: on some boots swaymsg returns an empty list even though sway is
    # already serving the socket. A single retry is not enough — a boot that
    # loses the race leaves `out` empty, the mode is never applied, and the
    # stream stays at the sway template's small baseline resolution (blurry when
    # a 4K client upscales it). Retry until the output appears (up to ~5s).
    headless_first_output() {
        if command -v jq >/dev/null 2>&1; then
            swaymsg -t get_outputs 2>/dev/null | jq -r '.[0].name // empty'
        else
            swaymsg -t get_outputs 2>/dev/null \
                | grep -oE '"name"[[:space:]]*:[[:space:]]*"[^"]+"' | head -n1 \
                | sed -E 's/.*"([^"]+)"$/\1/'
        fi
    }
    local i
    for i in $(seq 1 50); do
        out="$(headless_first_output || true)"
        [ -n "${out}" ] && break
        # Some wlroots builds start the headless backend with zero outputs;
        # nudge it once to create one, then keep polling.
        if [ "${i}" -eq 1 ]; then
            swaymsg create_output >/dev/null 2>&1 || true
        fi
        sleep 0.1
    done
    if [ -z "${out}" ]; then
        # Last resort: with WLR_HEADLESS_OUTPUTS=1 the headless backend names its
        # only output HEADLESS-1. Apply the mode by that name even though
        # enumeration raced, so a slow start still yields a sharp stream instead
        # of the template baseline.
        out="HEADLESS-1"
        warn "output enumeration timed out; assuming headless output name is ${out}"
    fi
    if swaymsg output "${out}" mode "${DISPLAY_WIDTH}x${DISPLAY_HEIGHT}@${DISPLAY_REFRESH}Hz" >/dev/null 2>&1 \
        || swaymsg output "${out}" resolution "${DISPLAY_WIDTH}x${DISPLAY_HEIGHT}@${DISPLAY_REFRESH}Hz" >/dev/null 2>&1; then
        log "compositor output: ${out} -> ${DISPLAY_WIDTH}x${DISPLAY_HEIGHT}@${DISPLAY_REFRESH}Hz"
    else
        warn "could not set mode ${DISPLAY_WIDTH}x${DISPLAY_HEIGHT}@${DISPLAY_REFRESH}Hz on ${out} (see /var/log/sway.log)"
    fi
fi

# Surface the XWayland DISPLAY for X11-only apps launched by the host,
# taking it from sway rather than assuming :0 (see sway_x_display).
if [ "${ENABLE_XWAYLAND}" = "true" ]; then
    local xdisp
    xdisp="$(sway_x_display 2>/dev/null || true)"
    export DISPLAY="${xdisp:-${DISPLAY:-:0}}"
    log "XWayland enabled (DISPLAY=${DISPLAY}) for X11 application compatibility"
    allow_steam_x11
fi
}

start_compositor() {
    # Build the effective sway config from the template (resolution is applied
    # afterwards via swaymsg, since the output name depends on the backend).
    # Prefer the Hermes-KMS DRM output; fall back to the wlroots headless backend.
    local use_kms="false"
    case "${HERMES_KMS:-auto}" in
        on)  use_kms="true" ;;
        off) use_kms="false" ;;
        *)   [ -n "${HERMES_KMS_CARD}" ] && use_kms="true" ;;
    esac

    # HDR only exists end to end when the module advertises it: the connector
    # colour properties and 10-bit scanout come from hdr_enable=1 color_depth=10,
    # and sway >= 1.12 sets BT2020/PQ on top of that. Keep the directive out of
    # the config otherwise, so an SDR module is never asked for HDR.
    local hdr_on="false"
    case "${ENABLE_HDR:-auto}" in
        true|1|yes|prefer|on)
            if [ "${use_kms}" = "true" ] && [ "$(cat /sys/module/hermes_kms/parameters/hdr_enable 2>/dev/null || true)" = "Y" ]; then
                hdr_on="true"
                log "HDR: enabled on Virtual-1 in sway (ENABLE_HDR=${ENABLE_HDR})"
            else
                warn "ENABLE_HDR requested, but hermes_kms kernel module is not loaded with hdr_enable=Y"
            fi
            ;;
        false|0|no|off)
            hdr_on="false"
            log "HDR: disabled (ENABLE_HDR=${ENABLE_HDR})"
            ;;
        auto|*)
            if [ "${use_kms}" = "true" ] && [ "$(cat /sys/module/hermes_kms/parameters/hdr_enable 2>/dev/null || true)" = "Y" ]; then
                hdr_on="true"
                log "HDR: auto-enabled on Virtual-1 in sway (module supports HDR; hermes-hdr-match provides dynamic SDR fallback)"
            fi
            ;;
    esac
    write_sway_config "${hdr_on}"

    reserve_foreign_x_displays

    export XDG_SESSION_TYPE=wayland
    export XDG_CURRENT_DESKTOP=sway

    # Older compose files selected the session with COMPOSITOR=kwin. That
    # compositor is gone (it could not do hardware compositing on the virtual
    # card), so an inherited value must not look like it still has an effect.
    if [ -n "${COMPOSITOR:-}" ]; then
        warn "COMPOSITOR=${COMPOSITOR} is ignored: this image always runs sway (KWin was removed)"
        unset COMPOSITOR
    fi

    local started="false"

    if [ "${use_kms}" = "true" ] && [ -n "${HERMES_KMS_CARD}" ]; then
        log "starting sway on the Hermes-KMS DRM output (${HERMES_KMS_CARD})"
        setup_kms_env
        if launch_sway; then
            started="true"
            KMS_ZEROCOPY="true"
            log "Wayland session up on the Hermes-KMS output (WAYLAND_DISPLAY=${WAYLAND_DISPLAY})"
        elif [ "${WLR_RENDERER}" = "vulkan" ]; then
            # The Vulkan renderer is newer than gles2 and can fail to initialise
            # on some setups (missing Vulkan device, driver quirks). Falling back
            # keeps streaming usable; only HDR is lost.
            warn "sway did not start with the Vulkan renderer (needed for HDR); retrying with gles2"
            export WLR_RENDERER=gles2
            # Drop the HDR directive too: gles2 would only log "renderer doesn't
            # support output color transforms" on every connect.
            write_sway_config "false"
            if launch_sway; then
                started="true"
                KMS_ZEROCOPY="true"
                log "Wayland session up on the Hermes-KMS output (WAYLAND_DISPLAY=${WAYLAND_DISPLAY}, HDR off)"
            fi
        fi
        if [ "${started}" != "true" ]; then
            warn "sway could not start on the Hermes-KMS DRM output; see /var/log/sway.log"
            tail -n 20 /var/log/sway.log >&2 || true
            warn "the container has no active DRM session (a seat cannot be activated"
            warn "without a foreground VT); falling back to the wlroots headless backend."
        fi
    fi

    if [ "${started}" != "true" ]; then
        if [ "${use_kms}" != "true" ]; then
            warn "using the wlroots HEADLESS backend (software virtual display)."
            warn "For the low-latency KMS path, load hermes_kms.ko on the host and pass /dev/dri."
        fi
        setup_headless_env
        # The headless backend is software/pixman territory; HDR cannot work
        # there, so do not leave the directive in the config.
        write_sway_config "false"
        if launch_sway; then
            started="true"
            log "Wayland session up on a headless output (WAYLAND_DISPLAY=${WAYLAND_DISPLAY})"
        fi
    fi

    if [ "${started}" != "true" ]; then
        warn "sway did not create a Wayland socket; see /var/log/sway.log"
        tail -n 40 /var/log/sway.log >&2 || true
        return 1
    fi

    post_start_compositor

    # Nothing supervises sway: if it dies the container keeps running, but every
    # stream then fails with "Couldn't connect to Wayland display" against a
    # stale socket. That is not theoretical -- the Vulkan renderer exits the
    # whole process when an amdgpu buffer allocation fails
    # ("radv/amdgpu: Failed to allocate a buffer"). Restart it and redo the
    # startup steps so a dead compositor never takes the stream down with it.
    # The renderer is NOT downgraded: losing HDR is not an acceptable trade, the
    # allocation failure itself has to be fixed.
    (
        restarts=0
        while :; do
            sleep 5
            if [ "${ENABLE_XWAYLAND}" = "true" ]; then
                chmod 0666 /tmp/.X11-unix/X* 2>/dev/null || true
            fi
            # allow_steam_x11 can lose the lazy Xwayland startup race on a busy
            # boot (it only waits ~9s). Retry the grant once per tick so a
            # stream-time "Unable to open a connection to X" never comes from a
            # lost startup race. post_start_compositor (initial boot and after
            # every sway restart) re-runs allow_steam_x11, which re-derives the
            # flag for the new X server.
            if [ "${ENABLE_XWAYLAND}" = "true" ] && [ -z "${X11_STEAM_GRANTED:-}" ] \
                && DISPLAY="${DISPLAY:-:0}" xhost +SI:localuser:steam >/dev/null 2>&1; then
                X11_STEAM_GRANTED=1
                chmod 1777 /tmp/.X11-unix 2>/dev/null || true
                chmod 0666 /tmp/.X11-unix/X* 2>/dev/null || true
                log "X11: allowed local user steam to connect to ${DISPLAY:-:0} (late grant)"
            fi
            if ! pgrep -x sway >/dev/null 2>&1; then
                restarts=$((restarts + 1))
                warn "sway exited (restart #${restarts}); bringing the session compositor back"
                if launch_sway; then
                    post_start_compositor
                else
                    warn "could not restart sway; retrying in 5s"
                fi
            fi
        done
    ) &
    PIDS+=("$!")
}

# --- audio (PipeWire) -------------------------------------------------------
# Run the whole PipeWire stack (pipewire + wireplumber + pipewire-pulse) as root
# under one shared, world-usable runtime dir so Hermes (root) and the non-root
# steam user reach the same server. PipeWire warns under root but works; it has
# no PulseAudio-style "system mode", so a single fixed-path server is the
# container equivalent. Hermes creates its own loopback sinks (sink-sunshine-*)
# at stream time and captures them, so we define no sink here — the watchdog only
# relaunches daemons and reopens the socket.
PIPEWIRE_RUNTIME_DIR=/run/pipewire
PULSE_SOCKET="${PIPEWIRE_RUNTIME_DIR}/pulse/native"

pw_alive() {
    # Lightweight check: socket exists and pipewire-pulse process is running.
    # Avoids the heavy `pactl info` process spawn on every watchdog iteration.
    [ -S "${PULSE_SOCKET}" ] && pgrep -x pipewire-pulse >/dev/null 2>&1
}

pw_ready() {
    # Runs once the pulse socket answers. The non-root steam user connects to the
    # root-owned socket, so open it up. We do NOT pin a default sink: Hermes
    # creates its own loopback sinks (sink-sunshine-stereo / -surround51 /
    # -surround71) at stream start and sets the one matching the negotiated
    # channel layout as the default itself, then captures that same sink.
    chmod 0666 "${PULSE_SOCKET}" 2>/dev/null || true
}

_pw_spawn() {
    pipewire       >>/var/log/pipewire.log       2>&1 & PIDS+=("$!")
    wireplumber    >>/var/log/wireplumber.log    2>&1 & PIDS+=("$!")
    pipewire-pulse >>/var/log/pipewire-pulse.log 2>&1 & PIDS+=("$!")
}

start_pipewire() {
    log "starting PipeWire (pipewire + wireplumber + pipewire-pulse)"
    mkdir -p "${PIPEWIRE_RUNTIME_DIR}/pulse"
    chmod 0777 "${PIPEWIRE_RUNTIME_DIR}" "${PIPEWIRE_RUNTIME_DIR}/pulse"
    export PIPEWIRE_RUNTIME_DIR PULSE_RUNTIME_PATH="${PIPEWIRE_RUNTIME_DIR}/pulse"
    _pw_spawn
    # Hermes reaches PipeWire through the pulse-compat socket.
    export PULSE_SERVER="unix:${PULSE_SOCKET}"
    local _
    for _ in $(seq 1 40); do pw_alive && break; sleep 0.3; done
    if pw_alive; then
        pw_ready
        log "PipeWire up (pulse socket ${PULSE_SOCKET}); Hermes manages its own loopback sink"
    else
        warn "PipeWire pulse socket not reachable (see /var/log/pipewire*.log)"
        return 1
    fi
}

# PipeWire has no supervisor here and the entrypoint execs into hermes, so watch
# it in the background: when the control socket stops answering, relaunch the
# trio and reopen the socket. Hermes recreates its own loopback sink on the next
# stream, so there is no default to re-pin here.
start_pipewire_watchdog() {
    (
        set +e
        while :; do
            sleep 5
            pw_alive && continue
            warn "PipeWire is unreachable; restarting it"
            pkill -x pipewire-pulse 2>/dev/null
            pkill -x wireplumber    2>/dev/null
            pkill -x pipewire       2>/dev/null
            sleep 1
            _pw_spawn
            for _ in $(seq 1 40); do pw_alive && break; sleep 0.3; done
            if pw_alive; then
                pw_ready
                log "PipeWire restarted"
            else
                warn "PipeWire restart failed (see /var/log/pipewire*.log)"
            fi
        done
    ) &
    PIDS+=("$!")
    log "pipewire watchdog started"
}

# --- GPU access for the non-root steam user ---------------------------------
# The passed-through /dev/dri nodes keep the HOST's group IDs (e.g. render=105,
# card/video=44), which almost never match the container's own render/video
# groups. root owns the nodes so Hermes is unaffected, but the steam user then
# can't open renderD128 — gamescope's Vulkan device enumeration fails ("failed
# to find physical device"), it aborts, and the streamed Virtual-1 stays black.
# Grant access by making steam a member of a group whose GID equals each node's
# actual owner GID (creating that group when the host GID is unknown in the
# container). Must run before we spawn gamescope; the build-time `usermod -aG
# render` can't cover a GID that only exists at runtime.
grant_gpu_access() {
    local user="$1" node gid gname drv
    id "${user}" >/dev/null 2>&1 || return 0
    # Clean up a dangerous legacy grant: older versions added the user to the
    # root group for root:root DRM nodes (see the gid-0 skip below). Group
    # membership persists in the container filesystem across container restarts,
    # so actively remove it — as a root-group member the user evaluates group
    # bits instead of others bits everywhere, which breaks the others-based
    # Wayland socket sharing in the steam launcher (gamescope then dies with
    # "Failed to connect to wayland socket").
    if id -nG "${user}" 2>/dev/null | tr ' ' '\n' | grep -qx root; then
        gpasswd -d "${user}" root >/dev/null 2>&1 \
            && log "removed ${user} from the root group (legacy GPU-access grant)"
    fi
    # Cache user's current groups to avoid repeated id -G calls
    local user_groups
    user_groups="$(id -G "${user}" 2>/dev/null)" || user_groups=""
    for node in /dev/dri/card[0-9]* /dev/dri/renderD[0-9]*; do
        [ -e "${node}" ] || continue
        drv="$(drm_driver "${node}")"
        # Hermes-KMS render node must remain READ-ONLY (0644) so Chromium/CEF (Steam UI)
        # probes it with O_RDWR, sees EACCES, and skips it instead of attempting 3D
        # GPU acceleration on the virtual capture card (Hermes PR #64 & Hermes-KMS PR #14).
        if is_hermes_kms "${drv}"; then
            chmod 0644 "${node}" 2>/dev/null || true
        else
            chmod 0666 "${node}" 2>/dev/null || true
        fi
        # Use bash parameter expansion to extract GID (avoid stat fork)
        gid="$(stat -c '%g' "${node}" 2>/dev/null)" || continue
        [ -n "${gid}" ] || continue
        # NEVER grant gid 0. A root:root node is either mislabelled (an orphaned
        # node from a reloaded module — udev will re-own it once the driver is
        # really loaded) or already usable by root only; putting a user in the
        # root group does not help either way and is actively harmful: group bits
        # then take precedence over the others bits the Wayland socket sharing
        # below relies on (steam in group root loses traverse on /tmp/runtime
        # because its group bits are ---), silently killing gamescope's
        # "Failed to connect to wayland socket".
        if [ "${gid}" = "0" ]; then
            warn "skipping ${node}: owned root:root (gid 0) — not granting the root group to ${user}"
            continue
        fi
        # Check if user already has this group using bash string matching
        case " ${user_groups} " in
            *" ${gid} "*) continue ;;
        esac
        # Use bash parameter expansion instead of cut
        gname="$(getent group "${gid}" 2>/dev/null)"
        gname="${gname%%:*}"
        if [ -z "${gname}" ]; then
            gname="gpu-${gid}"
            groupadd -g "${gid}" "${gname}" 2>/dev/null || true
        fi
        [ -n "${gname}" ] && usermod -aG "${gname}" "${user}" 2>/dev/null \
            && log "granted ${user} access to ${node} (gid ${gid} via group ${gname})" \
            && user_groups="${user_groups} ${gid}"
    done
}

# --- Steam Big Picture -------------------------------------------------------
# Steam is NOT autostarted. It is registered as a per-session Hermes app: when a
# client streams "Steam Big Picture", Hermes runs ${STEAM_SESSION_CMD} at the
# client's negotiated resolution (native, no upscaling) as the non-root "steam"
# user (Steam refuses to run as root). gamescope is a nested Wayland client of
# the root-owned sway session, so its fullscreen window is scanned out to the
# captured Virtual-1 output. When the client disconnects Hermes tears the app
# down, so Steam is relaunched fresh per connection (its data persists under
# /config/steam, so only the very first bootstrap is slow).
#
# This one-time boot step does the root-side setup the per-session launcher
# relies on: grant the steam user GPU access, create its runtime dir, and hand
# it traverse+rw on the root-owned sway Wayland socket (mode 700 dir) by absolute
# path, plus install the sway rule that fullscreens the gamescope window.
prepare_steam() {
    command -v steam >/dev/null 2>&1 || return 0
    [ "${AUTOSTART_STEAM:-true}" = "true" ] || { log "AUTOSTART_STEAM=false; skipping Steam prep (streamed app shows the desktop)"; return 0; }
    if [ "${STEAM_GAMESCOPE:-false}" = "true" ] && ! command -v gamescope >/dev/null 2>&1; then
        warn "STEAM_GAMESCOPE=true requested but gamescope not found; Steam may fail"
    fi
    id steam >/dev/null 2>&1 || { warn "no 'steam' user; Steam app disabled"; return 0; }
    [ -n "${WAYLAND_DISPLAY:-}" ] || { warn "no Wayland session up; Steam app will not work"; return 0; }

    # Ensure the steam user can actually open the GPU render node.
    grant_gpu_access steam

    # Grant access to /dev/uhid and /dev/uinput for virtual gamepad creation
    if [ -c /dev/uhid ]; then
        chgrp input /dev/uhid 2>/dev/null || true
        chmod 660 /dev/uhid 2>/dev/null || true
    fi
    if [ -c /dev/uinput ]; then
        chgrp input /dev/uinput 2>/dev/null || true
        chmod 660 /dev/uinput 2>/dev/null || true
    fi
    # Grant access to /dev/hidraw* for advanced controller features (libvirtualhid DualSense / gyro / rumble)
    for dev in /dev/hidraw*; do
        [ -c "${dev}" ] || continue
        chgrp input "${dev}" 2>/dev/null || true
        chmod 660 "${dev}" 2>/dev/null || true
    done

    # Grant access to input devices whose GID doesn't match container's input group.
    # Cache user groups and check the container's dynamic input GID to avoid repeated usermod calls.
    local user_groups input_gid dev gid gname
    user_groups="$(id -G steam 2>/dev/null || true)"
    input_gid="$(getent group input 2>/dev/null | cut -d: -f3 || true)"
    for dev in /dev/input/event* /dev/input/js*; do
        [ -c "${dev}" ] || continue
        gid="$(stat -c '%g' "${dev}" 2>/dev/null)" || continue
        [ -n "${input_gid}" ] && [ "${gid}" = "${input_gid}" ] && continue
        case " ${user_groups} " in
            *" ${gid} "*) continue ;;
        esac
        gname="$(getent group "${gid}" | cut -d: -f1 2>/dev/null || true)"
        if [ -z "${gname}" ]; then
            gname="input-${gid}"
            groupadd -g "${gid}" "${gname}" 2>/dev/null || true
        fi
        if usermod -aG "${gname}" steam 2>/dev/null; then
            user_groups="${user_groups} ${gid}"
            log "granted steam access to ${dev} (gid ${gid} via group ${gname})"
        fi
    done

    local uid runtime sockpath
    uid="$(id -u steam)"
    runtime="/run/user/${uid}"
    install -d -o steam -g steam -m 700 "${runtime}"
    # Steam data (client bootstrap, library, config) persists in the /config
    # volume via HOME so it survives container recreation.
    install -d -o steam -g steam /config/steam

    sockpath="${XDG_RUNTIME_DIR}/${WAYLAND_DISPLAY}"
    chmod o+x "${XDG_RUNTIME_DIR}" 2>/dev/null || true
    chmod o+rw "${sockpath}" 2>/dev/null || true
    ln -sf "${sockpath}" "${runtime}/${WAYLAND_DISPLAY##*/}" 2>/dev/null || true
    ln -sf "${sockpath}" "${runtime}/wayland-0" 2>/dev/null || true
    chown -h steam:steam "${runtime}"/wayland-* 2>/dev/null || true

    # Pin the gamescope window to the output Hermes actually captures and
    # fullscreen it there. On the KMS path sway runs a drm,headless multi-backend
    # (see setup_kms_env): Hermes captures the per-session "Virtual-1" connector,
    # but sway keeps focus on the idle "HEADLESS-1" placeholder, so a bare
    # "fullscreen enable" fullscreens gamescope on the WRONG output and the
    # captured one stays black. Route it to Virtual-1 by name (the rule fires
    # when the window maps, after Hermes has hotplugged the connector) and focus
    # it so input lands there too. On the headless fallback there is only one
    # output, so no move is needed.
    if command -v swaymsg >/dev/null 2>&1 && [ -n "${SWAYSOCK:-}" ]; then
        if [ "${KMS_ZEROCOPY}" = "true" ]; then
            swaymsg 'for_window [app_id="gamescope"] move container to output Virtual-1, fullscreen enable, focus, border none' >/dev/null 2>&1 || true
        else
            swaymsg 'for_window [app_id="gamescope"] fullscreen enable, focus, border none' >/dev/null 2>&1 || true
        fi
    fi

    log "Steam Big Picture ready as a per-session app (launches at the client's resolution when streamed)"
}

# --- seed the required config keys ------------------------------------------
# Hermes rewrites this file itself whenever you change settings in the web UI,
# so merge idempotently: add each required key only when it is absent, and never
# overwrite a value the user (or Hermes) has already written. These keys enable
# the Hermes-KMS virtual display backend, dual-stack networking and UPnP.
ensure_conf_key() {
    local key="$1" val="$2"
    if ! grep -Eq "^[[:space:]]*${key}[[:space:]]*=" "${HERMES_CONFIG}" 2>/dev/null; then
        printf '%s = %s\n' "${key}" "${val}" >> "${HERMES_CONFIG}"
        log "config: added ${key} = ${val}"
    fi
}

set_conf_key() {
    local key="$1" val="$2" current
    current="$(sed -n -E "s/^[[:space:]]*${key}[[:space:]]*=[[:space:]]*(.*)/\1/p" "${HERMES_CONFIG}" 2>/dev/null | head -n1)"
    current="$(printf '%s' "${current}" | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    if [ -n "${current}" ]; then
        if [ "${current}" != "${val}" ]; then
            sed -i -E "s/^[[:space:]]*${key}[[:space:]]*=.*/${key} = ${val}/" "${HERMES_CONFIG}"
            log "config: updated ${key} = ${val}"
        fi
    else
        printf '%s = %s\n' "${key}" "${val}" >> "${HERMES_CONFIG}"
        log "config: added ${key} = ${val}"
    fi
}

seed_config() {
    mkdir -p "$(dirname "${HERMES_CONFIG}")"
    # Volumes created before Hermes stopped sharing ~/.config/sunshine with
    # Apollo and Sunshine carry the config as /config/sunshine.conf. Hermes
    # migrates its own directory (/config/.config/sunshine -> .../hermes) on
    # start, but this flat path is ours, so rename it here or the container
    # would come up on an empty config and lose the user's settings.
    if [ -f "${LEGACY_HERMES_CONFIG}" ] && [ ! -f "${HERMES_CONFIG}" ]; then
        if mv "${LEGACY_HERMES_CONFIG}" "${HERMES_CONFIG}"; then
            log "migrated ${LEGACY_HERMES_CONFIG} -> ${HERMES_CONFIG}"
        else
            warn "could not migrate ${LEGACY_HERMES_CONFIG}"
        fi
    fi
    # Same story for the app list: hermes migrates the structured dir on its
    # own first start, but our sanitize/steam-registration below runs before
    # that, so copy the legacy file into place when there is nothing to patch.
    if [ -f "${LEGACY_SUNSHINE_APPS}" ] && [ ! -f "${APPS_JSON}" ]; then
        mkdir -p "$(dirname "${APPS_JSON}")"
        cp "${LEGACY_SUNSHINE_APPS}" "${APPS_JSON}" \
            && log "migrated ${LEGACY_SUNSHINE_APPS} -> ${APPS_JSON}"
    fi
    touch "${HERMES_CONFIG}"
    if [ -n "${ADDRESS_FAMILY:-}" ]; then
        set_conf_key address_family "${ADDRESS_FAMILY}"
    else
        ensure_conf_key address_family both
    fi
    ensure_conf_key upnp enabled
    ensure_conf_key system_tray disabled
    if [ "${KMS_ZEROCOPY}" = "true" ]; then
        set_conf_key virtual_display_backend hermes_kms
        set_conf_key headless_mode enabled
        # Auto display enumeration is Wayland-first. Pin both initial capture and
        # REINIT to KMS so a Hermes-KMS session cannot silently lose its direct
        # scanout path and the associated SDR/HDR output handling.
        set_conf_key capture kms
        log "capture-selection: backend=kms KMS_ZEROCOPY=true card=${HERMES_KMS_CARD:-unknown} node=${HERMES_KMS_DEVICE_NODE:-unknown} renderer=${WLR_RENDERER:-unset}"
    else
        set_conf_key virtual_display_backend none
        set_conf_key headless_mode disabled
        set_conf_key capture wlr
        log "capture-selection: backend=wlr KMS_ZEROCOPY=false renderer=${WLR_RENDERER:-unset}"
    fi
    if [ -n "${RENDER_NODE:-}" ]; then
        set_conf_key adapter_name "${RENDER_NODE}"
    fi
    # Hermes 0.7.0 PR #93 added check_capture_path() before session start, which probes
    # capture using a dummy H.264 SDR config (dynamicRange=0). When Hermes-KMS HDR is
    # active, this dummy SDR probe fails against the HDR display ("Hermes-KMS output is
    # HDR but the client requested SDR") and aborts the stream with 503 unless
    # ignore_encoder_probe_failure is enabled. We enable it by default so HDR clients can stream.
    local probe_fail_policy="${IGNORE_ENCODER_PROBE_FAILURE:-enabled}"
    case "${probe_fail_policy}" in
        enabled|true|1|yes)
            set_conf_key ignore_encoder_probe_failure enabled
            log "encoder probe / capture readiness fallback enabled (bypasses Hermes 0.7.0 PR #93 SDR dummy check)"
            ;;
        disabled|false|0|no)
            set_conf_key ignore_encoder_probe_failure disabled
            ;;
    esac
    if [ -n "${SUNSHINE_NAME:-${SERVER_NAME:-}}" ]; then
        set_conf_key sunshine_name "${SUNSHINE_NAME:-${SERVER_NAME}}"
    fi
    if [ -n "${PORT:-}" ]; then
        set_conf_key port "${PORT}"
    fi
    if [ -n "${OUTPUT_NAME:-}" ]; then
        set_conf_key output_name "${OUTPUT_NAME}"
    fi
    # Audio: let Hermes fully own its loopback sinks. It creates
    # sink-sunshine-stereo / -surround51 / -surround71, sets the one matching the
    # stream's channel layout as the PipeWire default (so Steam/games play into
    # it), and captures that same sink — capture and playback stay aligned.
    # Do NOT pin audio_sink: an earlier build pinned it to a custom "hermes" null
    # sink, but Hermes still made sink-sunshine-stereo the default, so games
    # played into sink-sunshine-stereo while Hermes recorded the silent
    # hermes.monitor. Strip that stale pin from existing configs so sound returns.
    if [ "${START_PIPEWIRE}" = "true" ]; then
        sed -i -E '/^[[:space:]]*audio_sink[[:space:]]*=[[:space:]]*hermes[[:space:]]*$/d' "${HERMES_CONFIG}" 2>/dev/null || true
    fi
}

# --- sanitize the app list --------------------------------------------------
# Hermes ships a default app list (copied to $APPS_JSON on first run) tailored to
# a physical X11 desktop and a non-root Steam, neither of which fits this image:
#   • "Low Res Desktop" runs `xrandr --output HDMI-1 ...` to switch resolution —
#     that fails on our virtual Wayland output, and resolution is negotiated by
#     the Moonlight client anyway, so once its xrandr command is stripped it is
#     just a duplicate of "Desktop". We drop the whole entry.
#   • "Steam Big Picture" runs `setsid steam steam://...` as the Hermes process
#     user (root here); Steam refuses to run as root, so it silently no-ops.
#   • "Gamescope Steam Session" runs `hermes-gamescope-launch`, which likewise
#     starts Steam as root and cannot work here.
# We instead register our own per-session launcher as the
# "Steam Big Picture" cmd (see configure_steam_app), so streaming that app brings
# Steam up correctly at the client's resolution. Strip the broken commands, drop
# the redundant "Low Res Desktop" and gamescope-launch apps in place, idempotently,
# so existing configs get fixed too. Fresh configs get the cleaned
# /usr/share/hermes/apps.json template.
sanitize_apps() {
    [ -f "${APPS_JSON}" ] || return 0
    grep -Eq 'xrandr|steam://|hermes-gamescope-launch|Low Res Desktop' "${APPS_JSON}" 2>/dev/null || return 0
    command -v jq >/dev/null 2>&1 || { warn "jq missing; leaving apps.json unchanged"; return 0; }
    local tmp; tmp="$(mktemp)"
    # Step 1: Remove apps with hermes-gamescope-launch command or "Low Res Desktop" name
    # Step 2: Clean prep-cmd (remove xrandr commands, clean up empty entries)
    # Step 3: Clean detached (remove steam:// commands)
    if jq '
          # Remove xrandr from prep-cmd.do, remove xrandr/steam:// from prep-cmd.undo
          def clean_prep_cmd:
            if has("prep-cmd") then
              .["prep-cmd"] = [
                .["prep-cmd"][] |
                (.do //= "") | (.undo //= "") |
                select(.do | test("xrandr") | not) |
                if (.undo | test("xrandr|steam://")) then .undo = "" else . end
              ] | [.[] | select(.do != "" or .undo != "")] |
              if length == 0 then empty else . end;
            else . end;

          # Remove steam:// from detached commands
          def clean_detached:
            if has("detached") then
              .detached = [.detached[] | select(test("steam://") | not)] |
              if length == 0 then empty else . end;
            else . end;

          .apps |= [
            .[] |
            select((.cmd // "") != "hermes-gamescope-launch") |
            select(.name != "Low Res Desktop") |
            clean_prep_cmd |
            clean_detached
          ]
        ' "${APPS_JSON}" > "${tmp}" 2>/dev/null && [ -s "${tmp}" ]; then
        cat "${tmp}" > "${APPS_JSON}"   # keep the mounted file's inode/ownership
        log "sanitized apps.json (removed Low Res Desktop / xrandr / root steam:// / gamescope-launch)"
    else
        warn "could not sanitize apps.json (left unchanged)"
    fi
    rm -f "${tmp}"
}

# --- enable virtual displays on the KMS path --------------------------------
# --- configure virtual displays for apps ------------------------------------
# On hermes-kms the only real output is the per-session "Virtual-1" connector,
# which exists only while Hermes is serving a session that asked for a virtual
# display.
# In Hermes 0.7.0 (PR #58), if an app has "virtual-display": true but the backend
# is "none", Hermes fails closed with 503 instead of falling back to physical.
# Therefore:
#   * When KMS_ZEROCOPY is true: ensure virtual-display=true for all apps.
#   * When KMS_ZEROCOPY is false: ensure virtual-display=false for all apps.
configure_virtual_displays() {
    [ -f "${APPS_JSON}" ] || return 0
    command -v jq >/dev/null 2>&1 || { warn "jq missing; cannot configure virtual displays"; return 0; }
    local tmp; tmp="$(mktemp)"
    local vdisp="false"
    [ "${KMS_ZEROCOPY}" = "true" ] && vdisp="true"
    if jq --argjson vd "${vdisp}" '(.apps[]?["virtual-display"]) = $vd' "${APPS_JSON}" > "${tmp}" 2>/dev/null && [ -s "${tmp}" ]; then
        if cmp -s "${tmp}" "${APPS_JSON}"; then
            rm -f "${tmp}"
        else
            cat "${tmp}" > "${APPS_JSON}"   # keep the mounted file's inode/ownership
            rm -f "${tmp}"
            log "apps.json: set virtual-display=${vdisp} for every app"
        fi
    else
        rm -f "${tmp}"
        warn "could not configure virtual displays in apps.json"
    fi
}

# --- clean up unsupported sample apps ---------------------------------------
# Hermes ships default app templates ("Desktop", "Low Res Desktop",
# "Gamescope Steam Session") that do not fit this appliance container.
# Remove them idempotently so existing configs get cleaned up too.
cleanup_unsupported_apps() {
    [ -f "${APPS_JSON}" ] || return 0
    command -v jq >/dev/null 2>&1 || { warn "jq missing; cannot clean up sample apps"; return 0; }
    local tmp; tmp="$(mktemp)"
    if jq '(.apps // []) |= map(select(.name != "Desktop" and .name != "Low Res Desktop" and .name != "Gamescope Steam Session"))' "${APPS_JSON}" > "${tmp}" 2>/dev/null && [ -s "${tmp}" ]; then
        if ! cmp -s "${tmp}" "${APPS_JSON}"; then
            cat "${tmp}" > "${APPS_JSON}"   # keep the mounted file's inode/ownership
            log "apps.json: removed unsupported sample apps (Desktop, Low Res Desktop, Gamescope Steam Session)"
        fi
    else
        warn "could not clean up sample apps from apps.json"
    fi
    rm -f "${tmp}"
}

# --- register the per-session Steam launcher --------------------------------
# Point the "Steam Big Picture" app's cmd at our per-session launcher so Hermes
# runs it at the client's negotiated resolution when the app is streamed.
configure_steam_app() {
    command -v steam >/dev/null 2>&1 || return 0
    [ -f "${APPS_JSON}" ] || return 0
    command -v jq >/dev/null 2>&1 || { warn "jq missing; cannot register the Steam app"; return 0; }
    local cover="steam-big-picture.png"
    local vdisp="false"
    [ "${KMS_ZEROCOPY}" = "true" ] && vdisp="true"
    # Already wired to the launcher, matching vdisp, and has hdr-match prep-cmd?
    jq -e --arg cmd "${STEAM_SESSION_CMD}" --argjson vd "${vdisp}" \
        'any(.apps[]?; .name == "Steam Big Picture" and .cmd == $cmd and .["virtual-display"] == $vd and (.["prep-cmd"] // [] | any(.do == "/usr/local/bin/hermes-hdr-match" and .undo == "/usr/local/bin/hermes-hdr-match undo")))' \
        "${APPS_JSON}" >/dev/null 2>&1 && return 0
    local tmp; tmp="$(mktemp)"
    if jq --arg cmd "${STEAM_SESSION_CMD}" --arg img "${cover}" --argjson vd "${vdisp}" '
          def ensure_hdr_prep:
            .["prep-cmd"] = (
              [(.["prep-cmd"] // [])[] | select(.do | test("hermes-hdr-match") | not)] +
              [{"do": "/usr/local/bin/hermes-hdr-match", "undo": "/usr/local/bin/hermes-hdr-match undo"}]
            );
          if any(.apps[]?; .name == "Steam Big Picture")
          then .apps |= map(if .name == "Steam Big Picture" then .cmd = $cmd | .["virtual-display"] = $vd | .["image-path"] = $img | ensure_hdr_prep else . end)
          else .apps += [{
              "name": "Steam Big Picture",
              "image-path": $img,
              "virtual-display": $vd,
              "allow-client-commands": false,
              "prep-cmd": [{"do": "/usr/local/bin/hermes-hdr-match", "undo": "/usr/local/bin/hermes-hdr-match undo"}],
              "cmd": $cmd
          }]
          end
        ' "${APPS_JSON}" > "${tmp}" 2>/dev/null && [ -s "${tmp}" ]; then
        cat "${tmp}" > "${APPS_JSON}"   # keep the mounted file's inode/ownership
        log "registered Steam Big Picture as a per-session app (cmd=${STEAM_SESSION_CMD}, virtual-display=${vdisp})"
    else
        warn "could not register the Steam app in apps.json (left unchanged)"
    fi
    rm -f "${tmp}"
}

# --- bring up the session ---------------------------------------------------
start_dbus
if [ "${START_AVAHI}" = "true" ]; then
    start_avahi || true
fi
if [ "${START_COMPOSITOR}" = "true" ]; then
    detect_devices
    log_kms_params
    start_udev || warn "continuing without udev (Hermes-KMS hotplug may not be seen)"
    start_compositor || warn "continuing without a Wayland session (capture will fail)"
fi
[ "${START_PIPEWIRE}" = "true" ] && { start_pipewire || warn "continuing without audio"; start_pipewire_watchdog; }

# Steam Big Picture per-session prep. Needs the Wayland session and audio above.
# This does NOT start Steam — it just readies the steam user so the per-session
# launcher (run by Hermes when the app is streamed) works.
[ "${START_COMPOSITOR}" = "true" ] && { prepare_steam || warn "Steam prep failed (see /var/log/steam.log)"; }

# --- hardware encode diagnostics (non-fatal) --------------------------------
if [ -d /dev/dri ]; then
    log "GPU nodes: $(find /dev/dri -mindepth 1 -maxdepth 1 -printf '%f ' 2>/dev/null || true)"
    # vainfo often reports nothing useful as root even when encoding works
    # (Hermes probes h264/hevc/av1_vaapi itself when a stream starts), so this is
    # a note, not a warning: crying wolf here sent us chasing a non-issue.
    # "|| true" is load-bearing: the entrypoint runs under `set -euo pipefail`,
    # vainfo exits non-zero on many headless setups, and head closing the pipe
    # can turn that into SIGPIPE — either one used to kill the entrypoint right
    # after "GPU nodes:", which looked like a spontaneous container restart.
    va_info="$(vainfo 2>&1 | head -n 4 || true)"
    if printf '%s' "${va_info}" | grep -q 'VAProfile'; then
        log "VAAPI: $(printf '%s' "${va_info}" | grep -E 'Driver version|VAProfile' | head -n 3 | tr '\n' ' ' || true)"
    else
        log "note: vainfo reported no profiles (${va_info%%$'\n'*}); Hermes probes encoders itself at stream time"
    fi
else
    warn "/dev/dri not present — no GPU. Wayland capture/hardware encoding will not work."
fi

ensure_clipboard_wrappers() {
    local bin
    for bin in wl-copy wl-paste xclip; do
        if [ -f "/usr/bin/${bin}" ]; then
            if ! grep -q "/proc/self/fd" "/usr/bin/${bin}" 2>/dev/null; then
                mv -f "/usr/bin/${bin}" "/usr/bin/${bin}.real" 2>/dev/null || true
                if [ -f "/usr/local/bin/${bin}" ]; then
                    cp -f "/usr/local/bin/${bin}" "/usr/bin/${bin}" 2>/dev/null || true
                fi
                chmod +x "/usr/bin/${bin}" 2>/dev/null || true
                log "installed socket-closing wrapper for /usr/bin/${bin}"
            fi
        fi
    done
}

check_stream_ports() {
    # Ports 47998-48000 (0xBB7E - 0xBB80 in hex) are the video/control/audio UDP streaming ports.
    # When occupied by a lingering process or duplicate container, streaming will fail with
    # "Couldn't create an ENet host on [:::47999]; the port is most likely already in use."
    if grep -iqE '[[:space:]][0-9A-F]+:BB(7E|7F|80)[[:space:]]' /proc/net/udp /proc/net/udp6 2>/dev/null; then
        warn "UDP streaming ports (47998-48000) are currently occupied on the host network. If an existing sunshine/hermes instance or previous session is lingering, streaming will fail with ENet bind error. Run 'sudo ss -ulpn | grep -E \"4799[89]|48000\"' on the host to inspect."
        killall -9 wl-copy wl-paste xclip 2>/dev/null || true
    fi
}

seed_config
sanitize_apps
cleanup_unsupported_apps
configure_virtual_displays
configure_steam_app
ensure_clipboard_wrappers
check_stream_ports
# Per-client limits from the control plane (bitrate / fps / FEC). Applied once,
# here, because Hermes reads them when a stream starts.
if [ -x /usr/local/bin/hermes-apply-profile.sh ]; then
    /usr/local/bin/hermes-apply-profile.sh || warn "hermes-apply-profile failed; continuing with the existing config"
fi

log "launching hermes with config: ${HERMES_CONFIG}"
web_port=$(( ${PORT:-47989} + 1 ))
log "web UI will be available at https://<host>:${web_port}"
cd /config
exec /usr/bin/hermes "${HERMES_CONFIG}" "$@"
