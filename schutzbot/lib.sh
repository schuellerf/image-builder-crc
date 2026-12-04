# shellcheck shell=bash
# Shared helpers for schutzbot/deploy.sh and test/cases/api.sh.
# Safe to source under `set -euo pipefail`. Does not change shell options.

# Content Sources stand-in used by the CRC container (CONTENT_SOURCES_URL).
CS_MOCK_PORT="${CS_MOCK_PORT:-10000}"
CS_MOCK_PIDFILE="${CS_MOCK_PIDFILE:-/tmp/image-builder-cs-mock.pid}"
CS_MOCK_SCRIPT="${CS_MOCK_SCRIPT:-/tmp/cs-mock.py}"
CS_MOCK_LOG="${CS_MOCK_LOG:-/tmp/cs-mock.log}"

if [[ -z "${SCHUTZBOT_PODMAN:-}" ]]; then
    if [[ "${SCHUTZBOT_LOCAL:-}" == "1" ]] && podman info >/dev/null 2>&1; then
        SCHUTZBOT_PODMAN="podman"
    elif [[ "${SCHUTZBOT_LOCAL:-}" == "1" && -n "${CONTAINER_EXECUTABLE:-}" ]] && ${CONTAINER_EXECUTABLE} info >/dev/null 2>&1; then
        SCHUTZBOT_PODMAN="${CONTAINER_EXECUTABLE}"
    else
        SCHUTZBOT_PODMAN="sudo podman"
    fi
fi

if [[ "${SCHUTZBOT_LOCAL:-}" == "1" ]]; then
    : "${IB_CRC_REPLACE_CONTAINERS:=1}"
    : "${IB_CRC_QUAY_EXPIRES:=0}"
else
    : "${IB_CRC_QUAY_EXPIRES:=1}"
fi
: "${IB_API_TEST_MODE:=full}"

# Print the container CLI selected for this environment.
ib_detect_podman() {
    printf '%s\n' "${SCHUTZBOT_PODMAN}"
}

# SCHUTZBOT_PODMAN may be "sudo podman".
ib_podman() {
    # shellcheck disable=SC2086
    ${SCHUTZBOT_PODMAN} "$@"
}

# Host commands that CI runs via sudo (kill/rm). Rootless dev skips sudo.
ib_priv() {
    if [[ "${IB_CRC_USE_SUDO:-}" == "0" ]]; then
        "$@"
        return
    fi
    case "${SCHUTZBOT_PODMAN}" in
        *sudo*)
            sudo "$@"
            ;;
        *)
            "$@"
            ;;
    esac
}

ib_cs_mock_up() {
    curl -sf -o /dev/null --max-time 1 "http://127.0.0.1:${CS_MOCK_PORT}/" >/dev/null 2>&1
}

ib_track_cs_mock_pid() {
    [[ -f "${CS_MOCK_PIDFILE}" ]] || return 0
    # Only api.sh defines KILL_PIDS; deploy.sh just leaves the process running.
    if declare -p KILL_PIDS >/dev/null 2>&1; then
        KILL_PIDS+=("$(cat "${CS_MOCK_PIDFILE}")")
    fi
}

# Idempotent. Survives the end of deploy.sh (nohup) so api.sh can reuse it.
ib_start_cs_mock() {
    if ib_cs_mock_up; then
        ib_track_cs_mock_pid
        return 0
    fi

    cat > "${CS_MOCK_SCRIPT}" <<EOF
import json
from http.server import HTTPServer, BaseHTTPRequestHandler

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps({'data': [], 'links': {}, 'meta': {}}).encode('utf-8'))

    def log_message(self, fmt, *args):
        return

httpd = HTTPServer(("localhost", ${CS_MOCK_PORT}), Handler)
httpd.serve_forever()
EOF
    nohup python3 "${CS_MOCK_SCRIPT}" >"${CS_MOCK_LOG}" 2>&1 &
    echo $! > "${CS_MOCK_PIDFILE}"
    disown "$!" 2>/dev/null || true
    ib_track_cs_mock_pid

    local attempt=0
    while [[ "${attempt}" -lt 10 ]]; do
        if ib_cs_mock_up; then
            return 0
        fi
        attempt=$((attempt + 1))
        sleep 0.2
    done
    echo "content-sources mock failed to listen on port ${CS_MOCK_PORT}" >&2
    cat "${CS_MOCK_LOG}" >&2 || true
    return 1
}

ib_warn_listening_port() {
    local port="$1"
    if ! command -v ss >/dev/null 2>&1; then
        return 0
    fi
    if ss -ltn | grep -E -q "[.:]${port}([^0-9]|$)"; then
        echo "warning: something is already listening on port ${port}" >&2
    fi
}

# Fail early on a dev machine, before the image build, with an install hint.
# No-op on Schutzbot CI (SCHUTZBOT_LOCAL unset).
ib_check_local_tools() {
    [[ "${SCHUTZBOT_LOCAL:-}" == "1" ]] || return 0

    local missing=() cmd
    for cmd in curl jq python3; do
        if ! command -v "${cmd}" >/dev/null 2>&1; then
            missing+=("${cmd}")
        fi
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        echo "Local Schutzbot run needs:${missing[*]}" >&2
        echo "Install them (for example: sudo dnf install curl jq python3) and re-run." >&2
        return 1
    fi

    if ! ib_podman info >/dev/null 2>&1; then
        echo "Local Schutzbot run: '$(ib_detect_podman) info' failed." >&2
        echo "Install podman, configure rootless podman, or set SCHUTZBOT_PODMAN (for example SCHUTZBOT_PODMAN='sudo podman')." >&2
        return 1
    fi
}

# Dev boxes often already have Postgres or a previous CRC on these ports.
ib_preflight_ports() {
    [[ "${SCHUTZBOT_LOCAL:-}" == "1" ]] || return 0
    ib_warn_listening_port 5432
    ib_warn_listening_port 8086
    ib_warn_listening_port "${CS_MOCK_PORT}"
}

ib_replace_schutzbot_containers() {
    local name
    for name in image-builder image-builder-migrate image-builder-db; do
        ib_podman rm -f "${name}" >/dev/null 2>&1 || true
    done
}

ib_logs_crc_on_fail() {
    echo "---- ${SCHUTZBOT_PODMAN} logs image-builder ----" >&2
    ib_podman logs image-builder >&2 || true
    echo "---- ${SCHUTZBOT_PODMAN} logs image-builder-migrate ----" >&2
    ib_podman logs image-builder-migrate >&2 || true
}
