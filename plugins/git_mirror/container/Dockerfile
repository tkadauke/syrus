# syntax=docker/dockerfile:1

# The git mirror service behind the git_mirror plugin. It needs a real git
# binary, so unlike the runtime manager it cannot be distroless; it is kept to
# Alpine plus git, and runs as an unprivileged user.

# The Go build runs on the build host and cross-compiles, so a multi-arch
# build never compiles under QEMU emulation.
FROM --platform=$BUILDPLATFORM docker.io/library/golang:1.26.5-alpine AS build
ARG TARGETOS TARGETARCH
WORKDIR /src
COPY go.mod ./
COPY . .
RUN CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH go build -trimpath -ldflags="-s -w" -o /git-mirror .

FROM docker.io/library/alpine:3.22
# Links the GHCR package to the repository, so the release workflow's
# GITHUB_TOKEN may push it even when the package was first pushed by hand.
LABEL org.opencontainers.image.source="https://github.com/tkadauke/syrus"
RUN apk add --no-cache git ca-certificates \
 && adduser -D -u 1000 mirror \
 && mkdir -p /data \
 && chown mirror:mirror /data
COPY --from=build /git-mirror /usr/local/bin/git-mirror
USER mirror
# A new named volume takes this directory's ownership on first mount, so the
# unprivileged user can write to it.
VOLUME ["/data"]
EXPOSE 8080
HEALTHCHECK --interval=10s --timeout=5s --start-period=5s --retries=3 CMD ["/usr/local/bin/git-mirror", "healthcheck"]
ENTRYPOINT ["/usr/local/bin/git-mirror"]
