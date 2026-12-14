# Builds pmd-app (DPDK-like poll-mode app) and trafficgen into one image.
# Build context: poc/hpa-dpdk/app
FROM golang:1.22-alpine AS build
WORKDIR /src
COPY . .
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /out/ ./cmd/...

FROM alpine:3.20
COPY --from=build /out/pmd-app /out/trafficgen /usr/local/bin/
USER 65534:65534
ENTRYPOINT ["/usr/local/bin/pmd-app"]
