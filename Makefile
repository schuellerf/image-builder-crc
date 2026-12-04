PACKAGE_NAME = image-builder

.PHONY: help
help:
	@echo "make [TARGETS...]"
	@echo
	@echo "This is the maintenance makefile of image-builder-crc. The following"
	@echo "targets are available:"
	@echo
	@echo "    help:               Print this usage information."
	@echo "    build:              Build the project from source code"
	@echo "    run:                Run the project on localhost"
	@echo "    unit-tests:         Run unit tests (calls dev-prerequisites)"
	@echo "    db-tests:           Run database tests (starting postgres as container)"
	@echo "    test:               Run all tests (unit-tests, db-tests, …)"
	@echo "    dev-prerequisites:  Install necessary development prerequisites on your system"
	@echo "    push-check:         Replicates the github workflow checks as close as possible"
	@echo "                        (do this before pushing!)"
	@echo "	   coverage-report:    Run unit tests and generate an HTML coverage report."
	@echo "    coverage-dump:      Run unit tests and display function-level coverage information."
	@echo "    schutzbot-smoke:    Local GitLab test stage without AWS (needs COMPOSER_CLIENT_ID and COMPOSER_CLIENT_SECRET)"
	@echo "    schutzbot-local-test:     Alias of schutzbot-smoke"
	@echo "    schutzbot-local-full:     Local GitLab test stage with AWS compose tests (composer env plus AWS_*)"

.PHONY: image-builder
image-builder:
	go build -o image-builder ./cmd/image-builder/

.PHONY: gen-oscap
gen-oscap:
	go build -o gen-oscap ./cmd/oscap

.PHONY: image-builder-migrate-db-tern
image-builder-migrate-db-tern:
	go build -o image-builder-migrate-db-tern ./cmd/image-builder-migrate-db-tern/

.PHONY: image-builder-maintenance
image-builder-maintenance:
	go build -o image-builder-maintenance ./cmd/image-builder-maintenance/

.PHONY: build
build: image-builder gen-oscap image-builder-migrate-db-tern image-builder-maintenance

.PHONY: run
run:
	go run ./cmd/image-builder/

# pip3 install openapi-spec-validator
.PHONY: check-api-spec
check-api-spec:
	 openapi-spec-validator internal/v1/api.yaml

.PHONY: ubi-container
ubi-container:
	if [ -f .git ]; then echo "You seem to be in a git worktree - build will fail here"; exit 1; fi
	# backwards compatibility with old podman used in github
	podman build --pull=always -t osbuild/image-builder -f distribution/Dockerfile-ubi . || \
	podman build -t osbuild/image-builder -f distribution/Dockerfile-ubi .

.PHONY: ubi-maintenance-container-test
ubi-maintenance-container-test: ubi-container
	# just check if the container would start
	# functional tests are in the target "db-tests"
	podman run --rm --tty --entrypoint /app/image-builder-maintenance osbuild/image-builder 2>&1 | tee ubi-maintenance-container-test.log | grep "dry run, no state will be changed"

.PHONY: generate-openscap-blueprints
generate-openscap-blueprints:
	go run ./cmd/oscap/ ./distributions

.PHONY: dev-prerequisites
dev-prerequisites:
	go install github.com/jackc/tern@latest

.PHONY: unit-tests
unit-tests: dev-prerequisites
	go test -v -race -covermode=atomic -coverprofile=coverage.txt -coverpkg=./... ./...

.PHONY: coverage-dump
coverage-dump: unit-tests
	go tool cover -func=coverage.txt

.PHONY: coverage-report
coverage-report: unit-tests
	go tool cover -o coverage.html -html coverage.txt

.PHONY: generate
generate:
	go generate ./...

.PHONY: push-check
push-check: generate build unit-tests ubi-maintenance-container-test
	./tools/prepare-source.sh
	@if [ 0 -ne $$(git status --porcelain --untracked-files|wc -l) ]; then \
	    echo "There should be no changed or untracked files"; \
	    git status --porcelain --untracked-files; \
	    exit 1; \
	fi
	@echo "All looks good - congratulations"

CONTAINER_EXECUTABLE ?= podman

.PHONY: db-tests-prune
db-tests-prune:
	-$(CONTAINER_EXECUTABLE) stop image-builder-test-db
	-$(CONTAINER_EXECUTABLE) rm image-builder-test-db

CHECK_DB_PORT_READY=$(CONTAINER_EXECUTABLE) exec image-builder-test-db pg_isready -d imagebuilder
CHECK_DB_UP=$(CONTAINER_EXECUTABLE) exec image-builder-test-db psql -U postgres -d imagebuilder -c "SELECT 1"

export POSTGRES_USER=postgres
export POSTGRES_PASSWORD=foobar
export POSTGRES_DB=imagebuilder

export PGPASSWORD=$(POSTGRES_PASSWORD)
export PGDATABASE=$(POSTGRES_DB)
export PGUSER=$(POSTGRES_USER)

.PHONY: db-tests
db-tests: dev-prerequisites
	-$(CONTAINER_EXECUTABLE) stop image-builder-test-db 2>/dev/null || echo "DB already stopped"
	-$(CONTAINER_EXECUTABLE) rm image-builder-test-db 2>/dev/null || echo "DB already removed"
	$(CONTAINER_EXECUTABLE) run -d \
      --name image-builder-test-db \
      --env POSTGRES_USER \
      --env POSTGRES_PASSWORD \
      --env POSTGRES_DB \
      --publish :5432 \
      postgres:12
	# essentially printing this now and at the end.
	# printing here is useful if the tests fail
	# printing at the end is just convenient for inspection
	@echo "The database is available for inspection at"
	@echo "-------------------------------------------"
	@echo "$$($(CONTAINER_EXECUTABLE) port image-builder-test-db 5432)"
	@echo "-------------------------------------------"
	echo "Waiting for DB"
	until $(CHECK_DB_PORT_READY) ; do sleep 1; done
	until $(CHECK_DB_UP) ; do sleep 1; done
	# we must not "export" PGHOST and PGPORT globally as they
	# are different for `unit-tests` and `db-tests`
	env PGHOST=localhost \
	    PGPORT=$$($(CONTAINER_EXECUTABLE) inspect -f '{{ (index .NetworkSettings.Ports "5432/tcp" 0).HostPort }}' image-builder-test-db) \
	    TERN_MIGRATIONS_DIR=internal/db/migrations-tern \
	    ./tools/dbtest-entrypoint.sh
	# we'll leave the image-builder-test-db container running
	# for easier inspection is something fails
	@echo "The database is available for inspection at"
	@echo "$$($(CONTAINER_EXECUTABLE) port image-builder-test-db 5432)"


.PHONY: test
test: unit-tests db-tests
	@echo "`make test` done"
	@echo "consider running `make schutzbot-local-full` for a local GitLab test stage"
	@echo "(not included in `make test` as it takes a while…)"

# Local mirror of the GitLab `test` stage (schutzbot/deploy.sh + test/cases/api.sh).
# Not part of `make test` or `push-check` (those match GitHub Actions, not Schutzbot).
# Schutzbot talks to real stage composer; CI injects these variables.
.PHONY: schutzbot-check-composer-env
schutzbot-check-composer-env:
	@missing=; \
	for v in COMPOSER_CLIENT_ID COMPOSER_CLIENT_SECRET; do \
	  if [ -z "$${!v}" ]; then missing="$$missing $$v"; fi; \
	done; \
	if [ -n "$$missing" ]; then \
	  echo "$(firstword $(MAKECMDGOALS)) requires:$$missing"; \
	  echo "Schutzbot uses real stage composer + SSO (see schutzbot/deploy.sh)."; \
	  echo "Export the same variables used on the GitLab image-builder CI project, then re-run."; \
	  exit 1; \
	fi

.PHONY: schutzbot-smoke
schutzbot-smoke: schutzbot-check-composer-env
	SCHUTZBOT_LOCAL=1 IB_API_TEST_MODE=smoke ./schutzbot/deploy.sh
	SCHUTZBOT_LOCAL=1 IB_API_TEST_MODE=smoke ./test/cases/api.sh

.PHONY: schutzbot-local-test
schutzbot-local-test: schutzbot-smoke

.PHONY: schutzbot-local-full
schutzbot-local-full: schutzbot-check-composer-env
	@missing=; \
	for v in AWS_REGION AWS_BUCKET V2_AWS_ACCESS_KEY_ID V2_AWS_SECRET_ACCESS_KEY AWS_API_TEST_SHARE_ACCOUNT; do \
	  if [ -z "$${!v}" ]; then missing="$$missing $$v"; fi; \
	done; \
	if [ -n "$$missing" ]; then \
	  echo "schutzbot-local-full requires:$$missing"; \
	  echo "export them, then re-run make schutzbot-local-full"; \
	  exit 1; \
	fi
	SCHUTZBOT_LOCAL=1 IB_API_TEST_MODE=full ./schutzbot/deploy.sh
	SCHUTZBOT_LOCAL=1 IB_API_TEST_MODE=full ./test/cases/api.sh
