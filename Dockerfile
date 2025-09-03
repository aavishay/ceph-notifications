# -----------------------------------------------------------------------------
# Dockerfile for ceph-notifications receiver
#
# Build:
#   docker build -t ceph-notifications:local .
#
# (If using Minikube)
#   eval $(minikube docker-env)
#   docker build -t ceph-notifications:local .
#
# Run:
#   docker run --rm -p 8080:8080 ceph-notifications:local
#
# Environment (override as needed):
#   PORT=8080
#   LOG_JSON=true|false
#   LOG_HEADERS=Authorization,X-Request-Id
#   REQUIRE_AUTH_TOKEN=secret
# -----------------------------------------------------------------------------

############################
# Stage 1: Build
############################
FROM golang:1.25-bookworm AS builder

WORKDIR /src

# Enable Go modules & better caching: pull go.mod & go.sum first (if sum existed).
COPY go.mod ./
# If you add a go.sum later, uncomment the next line:
# COPY go.sum ./

RUN go mod download

# Copy the rest of the source
COPY . .

# Build metadata
ARG VERSION=dev
ARG COMMIT=unknown
ARG BUILD_DATE
# Provide default BUILD_DATE if not passed
RUN test -n "$BUILD_DATE" || BUILD_DATE=$(date -u +"%Y-%m-%dT%H:%M:%SZ")

# Build binary (static) - CGO disabled for portability
ENV CGO_ENABLED=0
RUN --mount=type=cache,target=/root/.cache/go-build \
  --mount=type=cache,target=/go/pkg \
  go build -trimpath -ldflags "-s -w \
  -X main.buildVersion=${VERSION} \
  -X main.buildCommit=${COMMIT} \
  -X main.buildDate=${BUILD_DATE}" \
  -o /out/receiver ./cmd/receiver

############################
# Stage 2: Runtime
############################
# Distroless base (includes CA certs & non-root user capability).
FROM gcr.io/distroless/base-debian12:nonroot-amd64

# Copy binary
COPY --from=builder /out/receiver /receiver

# Expose default port (can override with PORT env)
EXPOSE 8080

# Environment defaults (can be overridden at run-time)
ENV PORT=8080 \
  LOG_JSON=false \
  HEALTH_PATH=/healthz \
  NOTIFY_PATH=/notify \
  METRICS_PATH=/metrics \
  MAX_BODY_BYTES=1048576 \
  SHUTDOWN_TIMEOUT=10s \
  LOG_REMOTE_ADDR=true \
  GOMEMLIMIT=256MiB \
  GOGC=100

# If you want to enforce a shared auth token from RGW -> receiver,
# uncomment and set: REQUIRE_AUTH_TOKEN="your-custom-value-here"

# Labels
LABEL org.opencontainers.image.title="ceph-notifications-receiver" \
  org.opencontainers.image.description="Ceph RGW bucket notification receiver (HTTP)" \
  org.opencontainers.image.source="https://github.com/example/ceph-notifications" \
  org.opencontainers.image.licenses="Apache-2.0" \
  org.opencontainers.image.base.name="gcr.io/distroless/base-debian12:nonroot-amd64" \
  org.opencontainers.image.vendor="ceph-notifications"

# Run as nonroot (distroless provides user nobody / uid 65532)
USER nonroot:nonroot

# (Optional) Add a basic healthcheck using wget/curl if you switch to a fuller base image.
# HEALTHCHECK CMD [ "CMD-SHELL", "wget -q -O - http://127.0.0.1:8080/healthz || exit 1" ]

ENTRYPOINT ["/receiver"]
