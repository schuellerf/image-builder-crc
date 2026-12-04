#!/bin/bash
set -euxo pipefail

SCHUTZBOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
source "${SCHUTZBOT_DIR}/lib.sh"

ib_check_local_tools

function greenprint {
    echo -e "\033[1;32m[$(date -Isecond)] ${1}\033[0m"
}

_ib_deploy_logged=0
ib_deploy_on_err() {
    local rc=$?
    if [[ "${_ib_deploy_logged}" -eq 1 ]]; then
        exit "${rc}"
    fi
    _ib_deploy_logged=1
    ib_logs_crc_on_fail || true
    exit "${rc}"
}
trap ib_deploy_on_err ERR

ib_preflight_ports

if [[ "${IB_CRC_REPLACE_CONTAINERS:-}" == "1" ]]; then
    greenprint "Removing previous Schutzbot containers"
    ib_replace_schutzbot_containers
fi

greenprint "Building test container"
build_args=()
if [[ "${IB_CRC_QUAY_EXPIRES}" == "1" ]]; then
    build_args+=(--label="quay.expires-after=1w")
fi
ib_podman build "${build_args[@]}" --security-opt "label=disable" -t image-builder-crc -f distribution/Dockerfile-ubi .

db_container="quay.io/osbuild/postgres:13-alpine"
greenprint "Pulling ${db_container}"
ib_podman pull "docker://${db_container}"

greenprint "Starting image-builder-db"
ib_podman run -p 5432:5432 --name image-builder-db \
      --health-cmd "pg_isready -h 127.0.0.1 -U postgres -d imagebuilder" --health-interval 2s \
      --health-timeout 2s --health-retries 30 \
      -e POSTGRES_USER=postgres \
      -e POSTGRES_PASSWORD=foobar \
      -e POSTGRES_DB=imagebuilder \
      -d "${db_container}"

# The entrypoint's temporary server listens on the Unix socket only
# (listen_addresses=''). TCP comes up with the real postmaster.
db_ready=0
for RETRY in {1..60}; do
    if ib_podman exec image-builder-db pg_isready -h 127.0.0.1 -U postgres -d imagebuilder >/dev/null 2>&1; then
        db_ready=1
        break
    fi
    echo "Postgres is still starting... ${RETRY}/60"
    sleep 1
done
if [[ "${db_ready}" -ne 1 ]]; then
    echo "image-builder-db did not finish initializing within 60s" >&2
    ib_podman logs image-builder-db >&2 || true
    exit 1
fi

greenprint "Migrate image-builder-db"
ib_podman run --pull=never --security-opt "label=disable" --net=host \
     -e PGHOST=127.0.0.1 -e PGPORT=5432 -e PGDATABASE=imagebuilder \
     -e PGUSER=postgres -e PGPASSWORD=foobar \
     --name image-builder-migrate \
     --entrypoint /app/image-builder-migrate-db-tern \
     image-builder-crc
ib_podman logs image-builder-migrate

# CRC reads CONTENT_SOURCES_URL at request time and may probe it during startup.
# Start the mock before the API container. api.sh reuses it if still listening.
greenprint "Starting content-sources mock on 127.0.0.1:${CS_MOCK_PORT}"
ib_start_cs_mock

greenprint "Run image-builder-crc container"
echo "{\"000000\":{\"quota\":5,\"slidingWindow\":1209600000000000},\"000001\":{\"quota\":0,\"slidingWindow\":1209600000000000}}" > /tmp/quotas
ib_podman run -d --pull=never --security-opt "label=disable" --net=host \
     -e COMPOSER_URL=https://api.stage.openshift.com: \
     -e COMPOSER_TOKEN_URL="https://sso.redhat.com/auth/realms/redhat-external/protocol/openid-connect/token" \
     -e COMPOSER_CLIENT_SECRET="${COMPOSER_CLIENT_SECRET:-}" \
     -e COMPOSER_CLIENT_ID="${COMPOSER_CLIENT_ID:-}" \
     -e OSBUILD_AWS_REGION="${AWS_REGION:-}" \
     -e OSBUILD_GCP_REGION="${GCP_REGION:-}" \
     -e OSBUILD_GCP_BUCKET="${GCP_BUCKET:-}" \
     -e CONTENT_SOURCES_URL="http://127.0.0.1:${CS_MOCK_PORT}" \
     -e PGHOST=127.0.0.1 -e PGPORT=5432 -e PGDATABASE=imagebuilder \
     -e PGUSER=postgres -e PGPASSWORD=foobar \
     -e ALLOWED_ORG_IDS="000000" \
     -e DISTRIBUTIONS_DIR="/app/distributions" \
     -e QUOTA_FILE="/app/accounts_quotas.json" \
     -v /tmp/quotas:/app/accounts_quotas.json \
     --name image-builder \
     image-builder-crc
