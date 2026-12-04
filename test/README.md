# Running locally

Image Builder needs a database running, the easiest way is to run a container like so:

```
sudo podman run -p 5432:5432 --name image-builder-db --health-cmd "pg_isready -u postgres -d imagebuilder" --health-interval 10s --health-timeout 5s --health-retries 5 -e POSTGRES_USER=postgres -e POSTGRES_PASSWORD=foobar -e POSTGRES_DB=imagebuilder postgres
```

Open `image-builder-migrate-db-tern.go` file (under `image-builder/cmd` folder) and update 2 variables:
1) TernExecutable with path to tern executable location.
   If you don't have tern tool you can install it with -
   `go install github.com/jackc/tern/v2@latest`
2) TernMigrationsDir with path to migration dir -
   `$HOME/image-builder/internal/db/migrations-tern`


Run `make build` and migrate the db (this only needs to be done once) to the latest version:

```
PGHOST=localhost PGPORT=5432 PGUSER=postgres PGPASSWORD=foobar PGDATABASE=imagebuilder MIGRATIONS_DIR=$HOME/image-builder/internal/db/migrations-tern ./image-builder-migrate-db-tern
```

To compose images locally, and if you have Composer running locally, add these to the environment:

```
OSBUILD_URL="https://localhost:8085" OSBUILD_CA_PATH="/etc/osbuild-composer/ca-crt.pem"
OSBUILD_CERT_PATH="/etc/osbuild-composer/client-crt.pem" OSBUILD_KEY_PATH="/etc/osbuild-composer/client-key.pem"
```

Otherwise set some other values and Start Image Builder:
```
PGHOST=localhost PGPORT=5432 PGUSER=postgres PGPASSWORD=foobar PGDATABASE=imagebuilder DISTRIBUTIONS_DIR="$HOME/image-builder/distributions" COMPOSER_TOKEN_URL=test COMPOSER_CLIENT_ID=test COMPOSER_CLIENT_SECRET=test ./image-builder
```

# Testing

This directory contains automated integration tests for Image Builder. Infrastructure related files
can be found under schutzbot.

## Unit tests

Run the following from **the root directory** of the repository:

```
go clean -testcache
go test ./...
```

Some tests do require database and start a postgres container using podman or docker.


## Unit integration tests

You can run tests which are executed on CI under name "DB tests" locally, just keep in mind this drops public schema completely.

```
TERN_MIGRATIONS_DIR=../../internal/db/migrations-tern/ go test -tags integration ./...
```

## End-to-end integration tests

GitLab Schutzbot runs `schutzbot/deploy.sh` and then `test/cases/api.sh` (see `.gitlab-ci.yml`).
`deploy.sh` builds `distribution/Dockerfile-ubi`, starts Postgres, migrates the database,
starts a content-sources mock on port 10000, and runs the CRC container on host port 8086.
It does not install osbuild-composer on the host.

Prefer a VM for the full AWS compose tests. They create cloud resources and the scripts
change containers on the machine. API smoke does not need AWS credentials.

### Local smoke (dev machine)

Smoke uses the same real stage composer and Red Hat SSO as GitLab Schutzbot
(`/ready` calls osbuild-composer). Content-sources is still a local mock.
Export the same client credentials the GitLab image-builder CI project injects
(do not commit them):

- `COMPOSER_CLIENT_ID`
- `COMPOSER_CLIENT_SECRET`

`make schutzbot-smoke` exits immediately if either is unset.

```
export COMPOSER_CLIENT_ID=... COMPOSER_CLIENT_SECRET=...
make schutzbot-smoke
```

`schutzbot-local-test` is an alias. Before the image build, a local run checks
for `curl`, `jq`, `python3`, and a working `podman`, and warns if ports 5432,
8086, or 10000 are already in use. Postgres is pulled by `deploy.sh`.

Rootless podman is used when `podman info` works. Otherwise the scripts keep the CI
default `sudo podman`. Override with `SCHUTZBOT_PODMAN` (for example `SCHUTZBOT_PODMAN="sudo podman"`).

Smoke mode (`IB_API_TEST_MODE=smoke`) waits for `/ready` and checks version and OpenAPI.
It does not call `checkEnvAWS` or compose images.

### Local full run (AWS, same as CI)

Requires the composer variables from the smoke section, plus:

- `AWS_REGION`
- `AWS_BUCKET`
- `V2_AWS_ACCESS_KEY_ID`
- `V2_AWS_SECRET_ACCESS_KEY`
- `AWS_API_TEST_SHARE_ACCOUNT`

```
export AWS_REGION=... AWS_BUCKET=... V2_AWS_ACCESS_KEY_ID=... V2_AWS_SECRET_ACCESS_KEY=... AWS_API_TEST_SHARE_ACCOUNT=...
make schutzbot-local-full
```

Unset dev variables match CI: `sudo podman` and `IB_API_TEST_MODE=full`.

| Variable | CI default | Local smoke |
|----------|------------|-------------|
| `SCHUTZBOT_LOCAL` | unset | `1` (`make schutzbot-smoke` / `schutzbot-local-full`) |
| `SCHUTZBOT_PODMAN` | `sudo podman` | `podman` when rootless works |
| `IB_API_TEST_MODE` | `full` | `smoke` |
| `IB_CRC_REPLACE_CONTAINERS` | unset | `1` when `SCHUTZBOT_LOCAL=1` (removes leftover containers) |
| `IB_CRC_QUAY_EXPIRES` | `1` | `0` when `SCHUTZBOT_LOCAL=1` (no quay expiry label) |

If `/ready` never succeeds, the scripts print `podman logs` for `image-builder` and `image-builder-migrate`.

## Code coverage

Coverage report is available from
[CodeCov](https://codecov.io/github/osbuild/image-builder-crc/).

## Load Testing

The load testing runs on the CI machine at a fixed schedule.

### Installation

To execute it manually, you need to install locust:

```
# install locust
sudo dnf install -y python3 python3-pip gcc python3-devel make
sudo pip3 install locust
```

### Run the tests

And then you can run the test you'll need:

* to have a user and a password to access console.stage.redhat.com
* to be on the redhat VPN.
* to have the corp proxy setup

If you don't have a user on ethel, you can create one here:
http://account-manager-stage.app.eng.rdu2.redhat.com/#create
Note that your account name should not be the same as you kerberos password.

The proxy to use is this one: http://hdn.corp.redhat.com/proxy.pac

#### Headless run:

```
locust -f test/cases/load_test.py -H https://$USER:$PASSWORD@console.stage.redhat.com/api/image-builder/v1  --users 20 --spawn-rate 1 --run-time 30s --headless
```

#### Headed run:

```
locust -f test/cases/load_test.py -H https://$USER:$PASSWORD@console.stage.redhat.com/api/image-builder/v1
```

This mode will give you a local webpage to visit where you can configure the
number of users you want and also will compute you nice graphs.

