FROM golang:1.26.11-alpine AS builder
ENV GOTOOLCHAIN=local CGO_ENABLED=0
RUN go install github.com/caddyserver/xcaddy/cmd/xcaddy@v0.4.5
RUN xcaddy build v2.11.9 --with github.com/caddy-dns/cloudflare@v0.2.4 --with github.com/caddy-dns/timeweb@v1.0.1 --output /usr/bin/caddy
WORKDIR /src/dnscheck
COPY dnscheck/ ./
RUN go mod download all && go mod verify && go test -mod=readonly ./... \
    && go build -mod=readonly -trimpath -o /usr/bin/dnscheck .
FROM caddy:2.11.9-alpine
COPY --from=builder /usr/bin/caddy /usr/bin/caddy
COPY --from=builder /usr/bin/dnscheck /usr/bin/dnscheck
