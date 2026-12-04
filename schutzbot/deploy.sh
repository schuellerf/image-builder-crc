#!/bin/bash
set -euxo pipefail

function greenprint {
    echo -e "\033[1;32m[$(date -Isecond)] ${1}\033[0m"
}

greenprint "Building test container"
sudo podman build --label="quay.expires-after=1w" --security-opt "label=disable" -t image-builder-crc -f distribution/Dockerfile-ubi .

db_container="quay.io/osbuild/postgres:13-alpine"
greenprint "Pulling ${db_container}"
sudo podman pull "docker://${db_container}"

greenprint "Starting image-builder-db"
sudo podman run -p 5432:5432 --name image-builder-db \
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
    if sudo podman exec image-builder-db pg_isready -h 127.0.0.1 -U postgres -d imagebuilder >/dev/null 2>&1; then
        db_ready=1
        break
    fi
    echo "Postgres is still starting... ${RETRY}/60"
    sleep 1
done
if [[ "${db_ready}" -ne 1 ]]; then
    echo "image-builder-db did not finish initializing within 60s" >&2
    sudo podman logs image-builder-db >&2 || true
    exit 1
fi

greenprint "Migrate image-builder-db"
sudo podman run --pull=never --security-opt "label=disable" --net=host \
     -e PGHOST=localhost -e PGPORT=5432 -e PGDATABASE=imagebuilder \
     -e PGUSER=postgres -e PGPASSWORD=foobar \
     --name image-builder-migrate \
     --entrypoint /app/image-builder-migrate-db-tern \
     image-builder-crc
sudo podman logs image-builder-migrate

greenprint "Run image-builder-crc container"
echo "{\"000000\":{\"quota\":5,\"slidingWindow\":1209600000000000},\"000001\":{\"quota\":0,\"slidingWindow\":1209600000000000}}" > /tmp/quotas
sudo podman run -d --pull=never --security-opt "label=disable" --net=host \
     -e COMPOSER_URL=https://api.stage.openshift.com: \
     -e COMPOSER_TOKEN_URL="https://sso.redhat.com/auth/realms/redhat-external/protocol/openid-connect/token" \
     -e COMPOSER_CLIENT_SECRET="${COMPOSER_CLIENT_SECRET:-}" \
     -e COMPOSER_CLIENT_ID="${COMPOSER_CLIENT_ID:-}" \
     -e OSBUILD_AWS_REGION="${AWS_REGION:-}" \
     -e OSBUILD_GCP_REGION="${GCP_REGION:-}" \
     -e OSBUILD_GCP_BUCKET="${GCP_BUCKET:-}" \
     -e CONTENT_SOURCES_URL="http://127.0.0.1:10000" \
     -e PGHOST=localhost -e PGPORT=5432 -e PGDATABASE=imagebuilder \
     -e PGUSER=postgres -e PGPASSWORD=foobar \
     -e ALLOWED_ORG_IDS="000000" \
     -e DISTRIBUTIONS_DIR="/app/distributions" \
     -e QUOTA_FILE="/app/accounts_quotas.json" \
     -v /tmp/quotas:/app/accounts_quotas.json \
     --name image-builder \
     image-builder-crc
