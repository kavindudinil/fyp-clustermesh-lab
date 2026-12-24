FROM golang:alpine AS builder
WORKDIR /src
COPY go.mod ./
COPY cmd ./cmd
COPY internal ./internal
RUN CGO_ENABLED=0 GOOS=linux GOARCH=amd64 \
    go build -trimpath -ldflags="-s -w" -o /out/fallback-client ./cmd/fallback-client

FROM alpine:3.21
RUN adduser -D -u 10001 fyp
COPY --from=builder /out/fallback-client /usr/local/bin/fallback-client
USER fyp
ENTRYPOINT ["/usr/local/bin/fallback-client"]