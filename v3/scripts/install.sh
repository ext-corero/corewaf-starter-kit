#!/usr/bin/env bash
# CoreWAF Starter Kit v3 — installer.
#
# Prepares the host and starts the kit:
#   1. a TPM at /dev/tpmrm0 — the kit's identity is TPM-bound. Hardware, a VM's
#      vTPM (e.g. AWS NitroTPM) or, where neither exists and it is allowed, a
#      software TPM run by the HOST (swtpm + the kernel's vTPM proxy, a service
#      ordered before Docker: systemd, OpenRC or SysV init), so the kit always
#      sees a "hardware" TPM;
#   2. kit-local state in /etc/corewaf-kit (never in the repo checkout):
#      config.ini (the enrollment token), tunnel.env (PKCS#11 PIN + store),
#      operator-ca.crt (optional), compose.env (what docker compose reads,
#      linked as .env);
#   3. init -> tunnel (enroll / reconnect) -> the attested bridge stack.
#
# Usage: ./scripts/install.sh [--no-up]
# Env:
#   TOKEN                   provisioning token (alias COREWAF_TOKEN); prompted
#                           for when missing and stdin is a TTY. Kept from an
#                           earlier install when not given.
#   INSTANCE_COMMENT        free-form label (alias COREWAF_INSTANCE_COMMENT)
#   KIT_BUNDLE              the kit bundle the orchestrator runs, as approved
#                           for this kit: <name>[:<tag>]@sha256:<digest> (e.g.
#                           kit-bundle:0.1.0@sha256:...). It is pulled through
#                           the gateway's registry relay, like every image: the
#                           kit holds no registry credential.
#   KIT_BUNDLE_REF          development override: a full OCI reference used as
#                           is instead of <relay>/<KIT_BUNDLE>
#   COREWAF_OPERATOR_CA     path of an operator CA bundle to install (optional)
#   COREWAF_KIT_SOFT_TPM    allow (default) | deny: whether a software TPM may
#                           be installed when the host has no TPM
#   COREWAF_KIT_DIR         kit-local directory (default /etc/corewaf-kit)
#   COREWAF_TPM_DEVICE      the TPM device to look for (default /dev/tpmrm0)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
KIT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
KIT_DIR="${COREWAF_KIT_DIR:-/etc/corewaf-kit}"
TPM_DEVICE="${COREWAF_TPM_DEVICE:-/dev/tpmrm0}"
SOFT_TPM="${COREWAF_KIT_SOFT_TPM:-allow}"
# The kit's one public image, network-loader (Alpine), at the version the
# compose file runs: the installer's helper containers use it, so a fresh kit
# pulls no other image. swtpm is its Alpine package, installed by that image's
# apk into an empty root (swtpm + its libraries only) and extracted as a
# self-contained tree the host runs chrooted (systemd: RootDirectory; OpenRC /
# SysV: /opt/corewaf-swtpm.sh) — no distro packages needed.
#
# Which registry: the face this kit was installed from. A clone from GitHub
# pulls it from GHCR; a clone from gitlab.com from that project's own registry
# (its CI copies network-loader there). NETWORK_LOADER_IMAGE overrides.
NL_TAG="$(grep -m1 -oE 'waf/network-loader:[0-9][^[:space:]"}]*' "${KIT_ROOT}/compose.yml" | sed 's/.*://')"
[ -n "${NL_TAG}" ] || { echo "ERROR: no network-loader version in ${KIT_ROOT}/compose.yml" >&2; exit 1; }
kit_origin() { git -C "${KIT_ROOT}" remote get-url origin 2>/dev/null || true; }
if [ -z "${NETWORK_LOADER_IMAGE:-}" ]; then
    case "$(kit_origin)" in
        *gitlab.com[:/]*)
            GL_PATH="$(kit_origin | sed -E 's#^.*gitlab\.com[:/]+##; s#\.git$##' | tr 'A-Z' 'a-z')"
            NETWORK_LOADER_IMAGE="registry.gitlab.com/${GL_PATH}/network-loader:${NL_TAG}" ;;
        *)  NETWORK_LOADER_IMAGE="ghcr.io/ext-corero/waf/network-loader:${NL_TAG}" ;;
    esac
fi
KIT_IMAGE="${NETWORK_LOADER_IMAGE}"
DO_UP=1
for arg in "$@"; do
    case "$arg" in
        --no-up) DO_UP=0 ;;
        -h|--help) sed -n '2,31p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown argument: $arg" >&2; exit 2 ;;
    esac
done

step() { printf '\n── %s ──\n' "$*"; }
note() { printf '%s\n' "$*"; }
fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
SUDO=""; [ "$(id -u)" = 0 ] || SUDO="sudo"
as_root() { ${SUDO} "$@"; }

step "CoreWAF Starter Kit v3 — installer"
command -v docker >/dev/null 2>&1 || fail "docker is required"
docker compose version >/dev/null 2>&1 || fail "the docker compose plugin (v2) is required"
[ -z "${SUDO}" ] || command -v sudo >/dev/null 2>&1 || fail "run as root, or install sudo"

# ── 1. TPM ────────────────────────────────────────────────────────────
# The host's init system: systemd, OpenRC (Alpine) or SysV (/etc/init.d with
# update-rc.d or chkconfig). The kit installs on any of them.
init_system() {
    if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then echo systemd
    elif command -v openrc-run >/dev/null 2>&1 || [ -x /sbin/openrc-run ]; then echo openrc
    elif [ -d /etc/init.d ] && { command -v update-rc.d >/dev/null 2>&1 || command -v chkconfig >/dev/null 2>&1; }; then echo sysv
    else echo unknown; fi
}

install_soft_tpm() {
    local init; init="$(init_system)"
    [ "$init" != unknown ] || fail "no TPM, and no supported init system (systemd, OpenRC or SysV) to run a software TPM: give this host a TPM"
    note "Installing the host software TPM (swtpm, vTPM proxy; ${init}) ..."
    as_root modprobe tpm_vtpm_proxy || fail "kernel module tpm_vtpm_proxy is not available"
    if [ ! -x /opt/swtpm/usr/bin/swtpm ]; then
        local c="corewaf-swtpm-build-$$"
        # swtpm and its libraries only, into an empty root (/out) — not the
        # whole image (~21 MB instead of ~324 MB)
        as_root docker create --name "$c" --entrypoint sh "${KIT_IMAGE}" -c 'apk add --quiet --no-cache --root /out --initdb --keys-dir /etc/apk/keys --repositories-file /etc/apk/repositories swtpm' >/dev/null
        as_root docker start -a "$c" || { as_root docker rm -f "$c" >/dev/null; fail "could not build the swtpm tree"; }
        as_root mkdir -p /opt/swtpm
        as_root docker cp "$c:/out" - | as_root tar -x -C /opt/swtpm --strip-components=1 --exclude='out/dev/*'
        as_root docker rm "$c" >/dev/null
    fi
    as_root mkdir -p /var/lib/swtpm
    case "$init" in
        systemd) install_soft_tpm_systemd ;;
        openrc)  install_soft_tpm_launcher; install_soft_tpm_openrc ;;
        sysv)    install_soft_tpm_launcher; install_soft_tpm_sysv ;;
    esac
    local i=0
    until [ -c "${TPM_DEVICE}" ]; do i=$((i+1)); [ $i -ge 150 ] && fail "the software TPM started but ${TPM_DEVICE} did not appear"; sleep 0.2; done
}

# systemd: chrooted by the unit itself (RootDirectory + BindPaths).
install_soft_tpm_systemd() {
    echo tpm_vtpm_proxy | as_root tee /etc/modules-load.d/corewaf-swtpm.conf >/dev/null
    as_root tee /etc/systemd/system/corewaf-swtpm.service >/dev/null <<'EOF'
# CoreWAF software TPM — written by the starter kit v3 installer for a host
# without a TPM. Before Docker, so the kit's tunnel always finds /dev/tpmrm0
# at boot (a containerized swtpm raced Docker's restart at boot).
[Unit]
Description=CoreWAF software TPM (swtpm, vtpm-proxy)
After=systemd-modules-load.service local-fs.target
Before=docker.service
RequiresMountsFor=/opt/swtpm /var/lib/swtpm
[Service]
Type=simple
Environment=PATH=/usr/sbin:/usr/bin:/sbin:/bin
RootDirectory=/opt/swtpm
BindPaths=/dev /var/lib/swtpm:/state
ExecStart=/usr/bin/swtpm chardev --vtpm-proxy --tpm2 --tpmstate dir=/state --flags not-need-init,startup-clear
ExecStartPost=/bin/sh -c 'i=0; until [ -c /dev/tpm0 ] && [ -c /dev/tpmrm0 ]; do i=$((i+1)); [ $i -ge 150 ] && exit 1; sleep 0.2; done'
TimeoutStartSec=45
Restart=on-failure
RestartSec=2
[Install]
WantedBy=multi-user.target
EOF
    as_root systemctl daemon-reload
    as_root systemctl enable --now corewaf-swtpm.service
}

# OpenRC and SysV: one launcher does what the systemd unit does (module,
# /dev and the state dir bound into the tree, swtpm chrooted, foreground).
install_soft_tpm_launcher() {
    as_root tee /opt/corewaf-swtpm.sh >/dev/null <<'EOF'
#!/bin/sh
# CoreWAF software TPM launcher — written by the starter kit v3 installer for a
# host without a TPM (OpenRC / SysV; systemd runs the same chroot itself).
# Runs swtpm in the foreground, chrooted in /opt/swtpm, through the kernel's
# vTPM proxy: /dev/tpm0 + /dev/tpmrm0 appear while it runs.
set -e
R=/opt/swtpm
modprobe tpm_vtpm_proxy 2>/dev/null || true
mkdir -p /var/lib/swtpm "$R/dev" "$R/state"
bound() { awk -v m="$1" '$2 == m { f = 1 } END { exit !f }' /proc/mounts; }
bound "$R/dev"   || mount --bind /dev "$R/dev"
bound "$R/state" || mount --bind /var/lib/swtpm "$R/state"
exec chroot "$R" /usr/bin/swtpm chardev --vtpm-proxy --tpm2 --tpmstate dir=/state --flags not-need-init,startup-clear
EOF
    as_root chmod 0755 /opt/corewaf-swtpm.sh
}

install_soft_tpm_openrc() {
    as_root tee /etc/init.d/corewaf-swtpm >/dev/null <<'EOF'
#!/sbin/openrc-run
# CoreWAF software TPM — written by the starter kit v3 installer for a host
# without a TPM. Before Docker, so the kit's tunnel always finds /dev/tpmrm0.
description="CoreWAF software TPM (swtpm, vtpm-proxy)"
command=/opt/corewaf-swtpm.sh
supervisor=supervise-daemon
respawn_delay=2
depend() {
    need localmount
    before docker
}
start_post() {
    i=0
    until [ -c /dev/tpm0 ] && [ -c /dev/tpmrm0 ]; do
        i=$((i+1)); [ $i -ge 150 ] && { eerror "no /dev/tpmrm0"; return 1; }; sleep 0.2
    done
}
EOF
    as_root chmod 0755 /etc/init.d/corewaf-swtpm
    as_root rc-update add corewaf-swtpm default >/dev/null
    as_root rc-service corewaf-swtpm start >/dev/null
}

install_soft_tpm_sysv() {
    as_root tee /etc/init.d/corewaf-swtpm >/dev/null <<'EOF'
#!/bin/sh
### BEGIN INIT INFO
# Provides:          corewaf-swtpm
# Required-Start:    $local_fs
# Required-Stop:     $local_fs
# X-Start-Before:    docker
# Default-Start:     2 3 4 5
# Default-Stop:      0 1 6
# Short-Description: CoreWAF software TPM (swtpm, vtpm-proxy)
### END INIT INFO
# Written by the starter kit v3 installer for a host without a TPM. Before
# Docker, so the kit's tunnel always finds /dev/tpmrm0.
PIDFILE=/run/corewaf-swtpm.pid
running() { [ -s "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; }
case "$1" in
    start)
        running && exit 0
        nohup /opt/corewaf-swtpm.sh >/var/log/corewaf-swtpm.log 2>&1 &
        echo $! > "$PIDFILE"
        i=0; until [ -c /dev/tpm0 ] && [ -c /dev/tpmrm0 ]; do i=$((i+1)); [ $i -ge 150 ] && exit 1; sleep 0.2; done ;;
    stop)
        running && kill "$(cat "$PIDFILE")"; rm -f "$PIDFILE" ;;
    restart) "$0" stop; sleep 1; "$0" start ;;
    status) running && { echo "corewaf-swtpm running"; exit 0; } || { echo "corewaf-swtpm stopped"; exit 3; } ;;
    *) echo "usage: $0 {start|stop|restart|status}"; exit 2 ;;
esac
EOF
    as_root chmod 0755 /etc/init.d/corewaf-swtpm
    if command -v update-rc.d >/dev/null 2>&1; then as_root update-rc.d corewaf-swtpm defaults >/dev/null
    else as_root chkconfig --add corewaf-swtpm; fi
    as_root /etc/init.d/corewaf-swtpm start
}

step "TPM"
if [ -c "${TPM_DEVICE}" ]; then
    note "TPM found at ${TPM_DEVICE}."
else
    case "${SOFT_TPM}" in
        deny)  fail "no TPM at ${TPM_DEVICE}, and COREWAF_KIT_SOFT_TPM=deny" ;;
        allow) install_soft_tpm; note "Software TPM running (corewaf-swtpm, $(init_system)): ${TPM_DEVICE}." ;;
        *)     fail "COREWAF_KIT_SOFT_TPM must be allow or deny (is '${SOFT_TPM}')" ;;
    esac
fi

# ── 2. kit-local state ────────────────────────────────────────────────
step "Kit-local state in ${KIT_DIR}"
as_root install -d -m 0700 "${KIT_DIR}"
read_kit() { as_root sh -c "[ -f '$1' ] && grep -E '^$2=' '$1' | head -1 | cut -d= -f2-" 2>/dev/null || true; }
write_kit() {  # write_kit <file> <mode>   (content on stdin)
    local tmp; tmp="$(mktemp)"; cat > "$tmp"
    as_root install -m "$2" "$tmp" "${KIT_DIR}/$1"; rm -f "$tmp"
}

# config.ini — the enrollment token. Kept from an earlier install when TOKEN
# is not given (an enrolled kit reconnects with its identity, not the token).
PROVISIONING_TOKEN="${TOKEN:-${COREWAF_TOKEN:-$(read_kit "${KIT_DIR}/config.ini" provisioning_token)}}"
INSTANCE_COMMENT="${INSTANCE_COMMENT:-${COREWAF_INSTANCE_COMMENT:-$(read_kit "${KIT_DIR}/config.ini" instance_comment)}}"
if [ -z "${PROVISIONING_TOKEN}" ]; then
    [ -t 0 ] || fail "TOKEN is empty (curl: TOKEN=v1.eyJ... bash <(curl -fsSL <bootstrap-url>))"
    while [ -z "${PROVISIONING_TOKEN}" ]; do
        printf 'Provisioning token (v1.<payload>.<sig>): '; IFS= read -r PROVISIONING_TOKEN
    done
fi
case "${PROVISIONING_TOKEN}" in *.*.*) ;; *) fail "TOKEN doesn't look like a JWS envelope (<header>.<payload>.<sig>)" ;; esac
write_kit config.ini 0600 <<EOF
# Written by the kit v3 installer on $(date -u +%Y-%m-%dT%H:%M:%SZ).
provisioning_token=${PROVISIONING_TOKEN}
instance_comment=${INSTANCE_COMMENT}
EOF

# tunnel.env — the PKCS#11 PIN of the TPM-bound identity. Kept once set: a
# new PIN would lock the kit out of its own key. A kit moving from v2 whose
# store already exists keeps v2's PIN.
PIN="$(read_kit "${KIT_DIR}/tunnel.env" NL_PKCS11_PIN)"
if [ -z "${PIN}" ]; then
    # (inspect first: `docker run -v` would CREATE a missing volume)
    if as_root docker volume inspect tunnel_state >/dev/null 2>&1 \
       && as_root docker run --rm -v tunnel_state:/t:ro --entrypoint test "${KIT_IMAGE}" -d /t/pkcs11-store 2>/dev/null; then
        PIN="0000"; note "Existing PKCS#11 store (kit v2): keeping its PIN."
    else
        PIN="$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
    fi
fi
write_kit tunnel.env 0600 <<EOF
NL_PKCS11_PIN=${PIN}
TPM2_PKCS11_STORE=/var/lib/tunnel/pkcs11-store
EOF

if [ -n "${COREWAF_OPERATOR_CA:-}" ]; then
    [ -f "${COREWAF_OPERATOR_CA}" ] || fail "COREWAF_OPERATOR_CA=${COREWAF_OPERATOR_CA} is not a file"
    write_kit operator-ca.crt 0644 < "${COREWAF_OPERATOR_CA}"
fi

# compose.env — what docker compose reads (linked as the kit's .env). The
# bundle reference needs the gateway relay's address (kit_registry, written by
# the tunnel into the bootstrap at enroll/reconnect), so it is completed once
# the tunnel is up; until then a placeholder keeps compose's interpolation happy.
KIT_BUNDLE="${KIT_BUNDLE:-$(read_kit "${KIT_DIR}/compose.env" KIT_BUNDLE)}"
REF_OVERRIDE="${KIT_BUNDLE_REF:-}"
[ -n "${KIT_BUNDLE}${REF_OVERRIDE}" ] || fail "KIT_BUNDLE is not set (the approved kit bundle: <name>[:<tag>]@sha256:<digest>)"
case "${KIT_BUNDLE}" in ""|*@sha256:*) ;; *) fail "KIT_BUNDLE must be pinned by digest (<name>[:<tag>]@sha256:<digest>)" ;; esac
COMPOSE_FILES="compose.yml"
as_root test -f "${KIT_DIR}/compose.override.yml" && COMPOSE_FILES="compose.yml:${KIT_DIR}/compose.override.yml"
write_compose_env() {  # write_compose_env <full bundle reference>
    printf '%s\n' \
        "# Written by the kit v3 installer; docker compose reads it as the kit's .env." \
        "COMPOSE_FILE=${COMPOSE_FILES}" \
        "MOUNT_DIR=${KIT_ROOT}" \
        "NETWORK_LOADER_IMAGE=${NETWORK_LOADER_IMAGE}" \
        "KIT_BUNDLE=${KIT_BUNDLE}" \
        "KIT_BUNDLE_REF=$1" | write_kit compose.env 0600
}
write_compose_env "${REF_OVERRIDE:-pending-the-gateway-relay-address}"
ln -sfn "${KIT_DIR}/compose.env" "${KIT_ROOT}/.env"
note "Wrote config.ini, tunnel.env, compose.env (${KIT_ROOT}/.env -> ${KIT_DIR}/compose.env)."

# ── 3. bring-up ───────────────────────────────────────────────────────
if [ "${DO_UP}" = 0 ]; then
    note "Skipping bring-up (--no-up). When ready: cd '${KIT_ROOT}' && sudo docker compose up -d"
    exit 0
fi
cd "${KIT_ROOT}"
step "init (host probe)"
as_root docker compose run --rm init
step "tunnel (enroll or reconnect)"
as_root docker compose up -d netns tunnel
deadline=$(( $(date +%s) + 120 ))
status=""
while [ "$(date +%s)" -lt "${deadline}" ]; do
    status="$(as_root docker compose ps --format '{{.Health}}' tunnel 2>/dev/null | head -1)"
    [ "${status}" = healthy ] && break
    sleep 2
done
[ "${status}" = healthy ] || { as_root docker compose logs --tail=40 tunnel >&2; fail "the tunnel did not become healthy within 120s"; }
# The relay's address, from the bootstrap the tunnel just wrote.
if [ -z "${REF_OVERRIDE}" ]; then
    RELAY="$(as_root docker run --rm -v tunnel_state:/t:ro --entrypoint sh "${KIT_IMAGE}" -c 'grep -E "^kit_registry=" /t/bootstrap | cut -d= -f2-' 2>/dev/null || true)"
    [ -n "${RELAY}" ] || fail "the gateway gave no registry relay address (kit_registry): it needs tunnel-gateway >= 0.0.36 and this kit network-loader >= 0.1.23"
    write_compose_env "${RELAY}/${KIT_BUNDLE}"
    note "Kit bundle: ${RELAY}/${KIT_BUNDLE} (through the gateway's registry relay)."
fi
step "the kit (attested bridge stack + WAF)"
# --remove-orphans: a kit moving from v2 has its WAF (corewaf-caddy) in this
# project; in v3 the WAF is part of the attested bundle, which recreates it.
as_root docker compose up -d --remove-orphans
note "Kit v3 is up. Logs: cd '${KIT_ROOT}' && sudo docker compose logs -f tunnel orchestrator"
