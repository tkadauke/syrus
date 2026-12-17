# syntax=docker/dockerfile:1

# The container execution broker: the one process beside a worker that holds
# a Docker daemon. Small and static on purpose -- the less there is in it, the
# less there is to trust.
FROM --platform=$BUILDPLATFORM docker.io/library/golang:1.26.5-alpine AS build
ARG TARGETOS TARGETARCH
WORKDIR /src
COPY go.mod ./
COPY . .
RUN CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH go build -trimpath -ldflags="-s -w" -o /exec-broker .

# Runs as root to open the daemon's socket. It needs no capabilities beyond
# the default and holds nothing else.
FROM gcr.io/distroless/static-debian12
LABEL org.opencontainers.image.source="https://github.com/tkadauke/syrus"
COPY --from=build /exec-broker /exec-broker
HEALTHCHECK --interval=10s --timeout=5s --start-period=10s --retries=3 CMD ["/exec-broker", "healthcheck"]
ENTRYPOINT ["/exec-broker"]
