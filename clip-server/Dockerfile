# Build context: clip-server/. Both base images are pinned to multi-arch indexes.
FROM golang:1.26-bookworm@sha256:d82c8c8dab5c865232fec0667bc1d1e7796800739ec1cac0c9ba88dd744adeb0 AS build
WORKDIR /src
COPY go.mod main.go service.go subtitles.go ./
RUN CGO_ENABLED=0 go build -trimpath -buildvcs=false -o /out/siphon-clips .

FROM debian:trixie-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979 AS media
RUN apt-get update \
    && apt-get install -y --no-install-recommends ffmpeg \
    && rm -rf /var/lib/apt/lists/* \
    && mkdir /downloads

FROM media AS test
COPY --from=build /usr/local/go /usr/local/go
WORKDIR /src
COPY go.mod *.go ./
USER 65532:65532
ENV CGO_ENABLED=0 GOCACHE=/tmp/go-build GOTOOLCHAIN=local
RUN /usr/local/go/bin/go test -v ./...

FROM media AS runtime
COPY --from=build /out/siphon-clips /usr/local/bin/siphon-clips
USER 65532:65532
EXPOSE 8080
ENTRYPOINT ["/usr/local/bin/siphon-clips"]
