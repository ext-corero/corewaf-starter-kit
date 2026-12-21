#!/usr/bin/env bash
# CoreWAF Starter Kit v3 — installer.
#
# Prepares the host and starts the kit:
#   1. a TPM — the kit's identity is TPM-bound. The host's TPM at /dev/tpmrm0
#      (hardware, or a VM's vTPM such as AWS NitroTPM: compose.tpm-device.yml)
#      or, where there is none and it is allowed, a software TPM (swtpm) in a
#      container of the kit, reached over TCP (compose.tpm-soft.yml): no kernel
#      module or host service, so any distribution and init system will do;
#   2. kit-local state in /etc/corewaf-kit (never in the repo checkout):
#      config.ini (the enrollment token), tunnel.env (PKCS#11 PIN + store),
#      operator-ca.crt (optional), compose.env (what docker compose reads,
#      linked as .env);
#   3. init -> tunnel (enroll / reconnect) -> the attested bridge stack.
#
# Which kit: the site's reference kit, which the site's CI/CD pins (kit version
# management) — never chosen here. The installer asks the gateway named in the
# token (GET /api/v1/tunnel/kit-release, authorized by the token) and, when
# that fails (an expired token on a re-run), takes the reference an enrolled
# kit last heard (reference_kit_* in its bootstrap). It runs both by digest:
# network-loader from the face this kit was installed from (GHCR, or the
# gitlab.com project's own registry), the bundle through the gateway's relay.
# Re-running the installer is how a kit moves to a new reference: kits never
# upgrade by themselves.
#
# Usage: ./scripts/install.sh [--no-up]
# Env:
#   TOKEN                   provisioning token (alias COREWAF_TOKEN); prompted
#                           for when missing and stdin is a TTY. Kept from an
#                           earlier install when not given.
#   INSTANCE_COMMENT        free-form label (alias COREWAF_INSTANCE_COMMENT)
#   KIT_BUNDLE, NETWORK_LOADER_IMAGE
#                           development override, both together: the bundle
#                           (<name>[:<tag>]@sha256:<digest>) and the
#                           network-loader image, instead of the reference kit
#   KIT_BUNDLE_REF          development override: a full OCI reference used as
#                           is instead of <relay>/<KIT_BUNDLE>
#   COREWAF_OPERATOR_CA     path of an operator CA bundle to install (optional)
#   COREWAF_KIT_SOFT_TPM    allow (default) | deny: whether the kit may run a
#                           software TPM when the host has no TPM
#   COREWAF_KIT_DIR         kit-local directory (default /etc/corewaf-kit)
#   COREWAF_TPM_DEVICE      the TPM device to look for (default /dev/tpmrm0)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
KIT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
KIT_DIR="${COREWAF_KIT_DIR:-/etc/corewaf-kit}"
TPM_DEVICE="${COREWAF_TPM_DEVICE:-/dev/tpmrm0}"
SOFT_TPM="${COREWAF_KIT_SOFT_TPM:-allow}"
# The kit's one public image, network-loader (Alpine), lives in the face this
# kit was installed from: a clone from GitHub pulls it from GHCR, a clone from
# gitlab.com from that project's own registry (its CI copies network-loader
# there). The version (digest) is the reference kit's, resolved below.
kit_origin() { git -C "${KIT_ROOT}" remote get-url origin 2>/dev/null || true; }
case "$(kit_origin)" in
    *gitlab.com[:/]*)
        GL_PATH="$(kit_origin | sed -E 's#^.*gitlab\.com[:/]+##; s#\.git$##' | tr 'A-Z' 'a-z')"
        NL_REPO="registry.gitlab.com/${GL_PATH}/network-loader" ;;
    *)  NL_REPO="ghcr.io/ext-corero/waf/network-loader" ;;
esac
DO_UP=1
for arg in "$@"; do
    case "$arg" in
        --no-up) DO_UP=0 ;;
        -h|--help) sed -n '2,41p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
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
# Docker Engine 28+: the WAF sits on two networks and its default route must
# be the data network (compose gw_priority, honored from Engine 28).
DOCKER_SERVER_VERSION=$(docker version --format '{{.Server.Version}}' 2>/dev/null || true)
case "${DOCKER_SERVER_VERSION%%.*}" in
    ''|*[!0-9]*) fail "cannot read the Docker Engine version (is the daemon running and reachable?)" ;;
esac
[ "${DOCKER_SERVER_VERSION%%.*}" -ge 28 ] || fail "Docker Engine 28 or newer is required (found ${DOCKER_SERVER_VERSION})"
[ -z "${SUDO}" ] || command -v sudo >/dev/null 2>&1 || fail "run as root, or install sudo"

# ── 1. TPM ────────────────────────────────────────────────────────────

step "TPM"
TPM_MODE=device
if [ -c "${TPM_DEVICE}" ]; then
    note "TPM found at ${TPM_DEVICE} (compose.tpm-device.yml)."
else
    case "${SOFT_TPM}" in
        deny)  fail "no TPM at ${TPM_DEVICE}, and COREWAF_KIT_SOFT_TPM=deny" ;;
        allow) TPM_MODE=soft; note "No TPM at ${TPM_DEVICE}: the kit runs a software TPM (swtpm) in a container, reached over TCP (compose.tpm-soft.yml)." ;;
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

if [ -n "${COREWAF_OPERATOR_CA:-}" ]; then
    [ -f "${COREWAF_OPERATOR_CA}" ] || fail "COREWAF_OPERATOR_CA=${COREWAF_OPERATOR_CA} is not a file"
    write_kit operator-ca.crt 0644 < "${COREWAF_OPERATOR_CA}"
fi

# ── the reference kit ─────────────────────────────────────────────────
step "Kit release (the site's reference kit)"
# json_field <name> — a string field of the one-line JSON on stdin (no jq).
json_field() { sed -n 's/.*"'"$1"'"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1; }
# token_gateway — the gateway URL the token names (its payload's "gw").
token_gateway() {
    local p; p="$(printf '%s' "${PROVISIONING_TOKEN}" | cut -d. -f2 | tr '_-' '/+')"
    while [ $(( ${#p} % 4 )) -ne 0 ]; do p="${p}="; done
    printf '%s' "$p" | base64 -d 2>/dev/null | json_field gw
}
# http_get <url> — GET with the token as bearer; the operator CA if given,
# else the system's roots (as network-loader's enroll trusts the gateway).
http_get() {
    local ca="${KIT_DIR}/operator-ca.crt" tmp="" rc=0
    if as_root test -s "$ca"; then tmp="$(mktemp)"; as_root cat "$ca" > "$tmp"; fi
    if command -v curl >/dev/null 2>&1; then
        curl -fsS --max-time 30 ${tmp:+--cacert "$tmp"} -H "Authorization: Bearer ${PROVISIONING_TOKEN}" "$1" || rc=$?
    elif command -v wget >/dev/null 2>&1; then
        wget -q -T 30 -O - ${tmp:+--ca-certificate="$tmp"} --header "Authorization: Bearer ${PROVISIONING_TOKEN}" "$1" || rc=$?
    else
        rc=127
    fi
    rm -f "$tmp"; return $rc
}
# bootstrap_key <key> — a key of an enrolled kit's bootstrap (tunnel_state).
bootstrap_key() {
    as_root docker volume inspect tunnel_state >/dev/null 2>&1 || return 0
    as_root sh -c 'f="$(docker volume inspect -f "{{.Mountpoint}}" tunnel_state)/bootstrap"; [ -f "$f" ] && grep -E "^$1=" "$f" | head -1 | cut -d= -f2-' _ "$1" 2>/dev/null || true
}
REL_VERSION=""; REL_BUNDLE=""; REL_NL=""
if [ -n "${KIT_BUNDLE:-}${NETWORK_LOADER_IMAGE:-}" ]; then
    [ -n "${KIT_BUNDLE:-}" ] && [ -n "${NETWORK_LOADER_IMAGE:-}" ] \
        || fail "the development override needs both KIT_BUNDLE and NETWORK_LOADER_IMAGE"
    note "Development override: ${KIT_BUNDLE} with ${NETWORK_LOADER_IMAGE} (not the site's reference kit)."
else
    GW="$(token_gateway)"
    [ -n "${GW}" ] || fail "the token names no gateway (gw)"
    if ANSWER="$(http_get "${GW%/}/api/v1/tunnel/kit-release" 2>/dev/null)"; then
        REL_VERSION="$(printf '%s' "${ANSWER}" | json_field version)"
        REL_BUNDLE="$(printf '%s' "${ANSWER}" | json_field bundle)"
        REL_NL="$(printf '%s' "${ANSWER}" | json_field networkLoader)"
        note "The gateway (${GW}) names the site's reference kit: ${REL_VERSION:-?}."
    else
        REL_VERSION="$(bootstrap_key reference_kit_version)"
        REL_BUNDLE="$(bootstrap_key reference_kit_bundle)"
        REL_NL="$(bootstrap_key reference_kit_network_loader)"
        [ -z "${REL_VERSION}" ] || note "The gateway did not answer (an expired token?); the reference kit this kit last heard: ${REL_VERSION}."
    fi
    [ -n "${REL_VERSION}" ] && [ -n "${REL_BUNDLE}" ] && [ -n "${REL_NL}" ] \
        || fail "no reference kit: the gateway at ${GW} did not name one (it needs tunnel-gateway >= 0.0.37 and a site whose CI/CD pins kit-bundle), and this kit has none recorded"
    case "${REL_BUNDLE}${REL_NL}" in sha256:*sha256:*) ;; *) fail "the reference kit is not pinned by digest" ;; esac
    KIT_BUNDLE="kit-bundle:${REL_VERSION}@${REL_BUNDLE}"
    NETWORK_LOADER_IMAGE="${NL_REPO}@${REL_NL}"
fi
KIT_IMAGE="${NETWORK_LOADER_IMAGE}"
note "Kit bundle ${KIT_BUNDLE}; network-loader ${NETWORK_LOADER_IMAGE}."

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

# compose.env — what docker compose reads (linked as the kit's .env). The
# bundle reference needs the gateway relay's address (kit_registry, written by
# the tunnel into the bootstrap at enroll/reconnect), so it is completed once
# the tunnel is up; until then a placeholder keeps compose's interpolation happy.
REF_OVERRIDE="${KIT_BUNDLE_REF:-}"
case "${KIT_BUNDLE}" in *@sha256:*) ;; *) fail "KIT_BUNDLE must be pinned by digest (<name>[:<tag>]@sha256:<digest>)" ;; esac
COMPOSE_FILES="compose.yml:compose.tpm-${TPM_MODE}.yml"
as_root test -f "${KIT_DIR}/compose.override.yml" && COMPOSE_FILES="${COMPOSE_FILES}:${KIT_DIR}/compose.override.yml"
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
uuid_known() { as_root docker run --rm -v tunnel_state:/t:ro --entrypoint test "${KIT_IMAGE}" -s /t/caddy-instance-uuid 2>/dev/null; }
# wait_bundle — the orchestrator runs the bundle and exits 0 once the stack is
# up. A failed run (e.g. the tunnel has not written its bootstrap yet) is
# re-run by Docker (restart: on-failure); wait through those for up to 20
# minutes (image pulls through the relay on a slow link), then fail.
wait_bundle() {
    local i=0 s n=0 shown=0
    while :; do
        s="$(as_root docker inspect -f '{{.State.Status}}:{{.State.ExitCode}}:{{.RestartCount}}' corewaf-orchestrator 2>/dev/null || true)"
        case "$s" in exited:0:*) return 0 ;; esac
        n="${s##*:}"
        if [ "${n:-0}" -gt 0 ] && [ "$shown" = 0 ]; then
            note "The bundle run is being retried (the tunnel may still be enrolling / reaching its gateway) ..."; shown=1
        fi
        i=$((i+1)); [ $i -ge 240 ] && fail "the kit bundle has not started after 20 minutes (${n:-0} retries): cd '${KIT_ROOT}' && sudo docker compose logs orchestrator"
        sleep 5
    done
}
FIRST_RUN=1; uuid_known && FIRST_RUN=0
as_root docker compose up -d --remove-orphans
wait_bundle
# First install: the platform names the kit's overlay site after the instance
# UUID the bridge learns when it registers, so the stack's first run renders
# a placeholder site. Once the UUID is there, run the bundle once more so the
# kit's internal Caddy serves (and gets a certificate for) its overlay name —
# without that the platform cannot deliver policy to the kit.
if [ "${FIRST_RUN}" = 1 ]; then
    note "First install: waiting for the bridge to register (instance UUID) ..."
    i=0; until uuid_known; do i=$((i+1)); [ $i -ge 120 ] && break; sleep 5; done
    if uuid_known; then
        as_root docker compose restart orchestrator >/dev/null
        wait_bundle
        note "Registered; the bundle ran again with the kit's overlay identity."
    else
        note "WARNING: the bridge has not registered after 10 minutes; once it has, run: cd '${KIT_ROOT}' && sudo docker compose restart orchestrator"
    fi
fi
note "Kit v3 is up. Logs: cd '${KIT_ROOT}' && sudo docker compose logs -f tunnel orchestrator"
