# Some necessary variables
TESTS=$$(go list ./... | grep -v /vendor/ | grep -v /tests | sort)
SRC=$(shell find . -type f -name '*.go' -not -path "./vendor/*")

# Application main and final binary locations
APP=cmd/gonsul.go
APP_BINARY=bin/gonsul

# These are the values we want to pass for VERSION
VERSION=$(shell git describe --abbrev=0 --always --tags)
BUILD_DATE=$(shell date -u +%Y%m%d.%H%M%S)

TAG ?= $(shell git describe --abbrev=0 --tags --match 'v[0-9]*' HEAD 2>/dev/null)
REDOS_VERSION=$(patsubst v%,%,$(strip $(TAG)))
REDOS_IMAGE=images.digitalms.ru/inovus/gonsul:v$(REDOS_VERSION)
REDOS_PLATFORM ?= linux/amd64

# Setup the -ldflags option for go build here, interpolate the variable values
LDFLAGS_APP=-ldflags "-X github.com/grizzlybite/gonsul/app.Version=${VERSION} -X github.com/grizzlybite/gonsul/app.BuildDate=${BUILD_DATE}"

# Builds the application
build:
	@echo "=== Building SRV ==="
	go build ${LDFLAGS_APP} -a -installsuffix cgo -o ${APP_BINARY} ${APP}
	@echo "=== Done ==="

.PHONY: build-redos8 publish-redos8
build-redos8:
	@test -n "$(REDOS_VERSION)" || { echo "Set TAG, for example TAG=1.0.8"; exit 1; }
	docker build --file Dockerfile.redos8 --platform "$(REDOS_PLATFORM)" \
		--build-arg "VERSION=$(REDOS_VERSION)" --build-arg "BUILD_DATE=$(BUILD_DATE)" \
		--tag "$(REDOS_IMAGE)" .

publish-redos8: build-redos8
	docker push "$(REDOS_IMAGE)"

# Generates the needed mocks
GOPATH?=${HOME}/go
mocks:
	@echo "=== Generating mocks ==="
	rm -rf ./tests/mocks/*.go
	go install github.com/vektra/mockery/v2/.../
	CGO_ENABLED=0 $(GOPATH)/bin/mockery --all --output ./tests/mocks --dir ./app/
	CGO_ENABLED=0 $(GOPATH)/bin/mockery --all --output ./tests/mocks --dir ./internal/
	@echo "=== Done ==="

# Formats the code
fmt:
	@echo "=== Formatting code ==="
	gofmt -w ${SRC}
	@echo "=== Done ==="

# Validates the correct format of the code
fmt-check:
	@echo "=== Validating code compliance ==="
	@test -z "$$(gofmt -l -e ${SRC})"
	@echo "=== Done ==="

# Runs our unit tests
test: fmt-check
	@echo "=== Running tests ==="
	go test ${TESTS}
	@echo "=== Done ==="

deps-audit:
	@echo "=== Checking dependency updates ==="
	go list -m -u all
	@echo "=== Running vulnerability scan ==="
	$(MAKE) vulncheck
	@echo "=== Done ==="

vulncheck:
	@echo "=== Running vulnerability scan ==="
	GOTOOLCHAIN=go1.26.12 go run golang.org/x/vuln/cmd/govulncheck@latest ./...
	@echo "=== Done ==="

# Launches our environment
env:
	@echo "=== Running Environment ==="
	docker compose up

env-down:
	@echo "=== Stopping Environment ==="
	docker compose down

# Lint our root folder Markdown files
MARKDOWNLINT := $(shell command -v markdownlint 2> /dev/null)
markdownlint:
ifdef MARKDOWNLINT
	@for FILE in CONTRIBUTING.md LICENCE.md README.md ; do \
		if test -f $$FILE ; then \
			$(MARKDOWNLINT) -c markdownlint.config $$FILE ; \
		fi \
	done
else
	@echo "Not executing Markdown linting: 'markdownlint' (https://github.com/DavidAnson/markdownlint) not available"
endif
.PHONY: markdownlint
