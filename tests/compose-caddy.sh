#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR/..
set -Eeuo pipefail
# shellcheck source=node.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../node.sh"
image=${1:-remnanode-standalone/caddy:ci}
scratch=$(mktemp -d "$(realpath "${TMPDIR:-/tmp}")/remnanode-ci.XXXXXXXX")
[[ $(realpath "$scratch") == "$(realpath "${TMPDIR:-/tmp}")"/remnanode-ci.* ]] || exit 1
trap 'rm -rf -- "$scratch"' EXIT
[[ ! -e /opt/remnanode-sni ]] && ! listening 9443 || die 'Используйте изолированный Docker-хост'
mkdir "$scratch/node" "$scratch/sni"
cp "$BASE/templates/node.yaml" "$scratch/node/compose.yaml"
cat > "$scratch/node/node.env" <<'EOF'
NODE_VERSION=3.0.0
NODE_IMAGE=remnawave/node:3.0.0
NODE_PORT=2222
SECRET_KEY='test-fixture-only'
EOF
compose "$scratch/node" config --quiet
docker_local run --rm "$image" caddy version | grep '^v2\.11\.9'
docker_local run --rm "$image" caddy list-modules > "$scratch/modules"
grep -Fxq dns.providers.cloudflare "$scratch/modules"
grep -Fxq dns.providers.timeweb "$scratch/modules"
dir="$scratch/sni"
awk '/respond @health/ {print "    respond /proxy-test {http.request.remote.host} 200"} {print}' \
    "$BASE/sni/Caddyfile" > "$dir/Caddyfile"
: > "$dir/http.caddy"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=node.example.com \
    -addext subjectAltName=DNS:node.example.com -keyout "$dir/privkey.pem" -out "$dir/fullchain.pem" 2>/dev/null
render_sni_compose "$image" "$dir" |
    sed 's/remnanode-standalone-sni$/remnanode-standalone-sni-ci/; s/container_name: remnanode-sni$/container_name: remnanode-sni-ci/' \
    > "$dir/compose.yaml"
trap 'compose "$dir" down --volumes >/dev/null 2>&1 || :; rm -rf -- "$scratch"' EXIT
for mode in cloudflare timeweb pem; do
    cp "$BASE/sni/$mode.caddy" "$dir/tls.caddy"
    printf 'SNI_DOMAIN=node.example.com\n' > "$dir/caddy.env"
    case "$mode" in
        cloudflare) printf 'CF_API_TOKEN=%050d\n' 0 >> "$dir/caddy.env" ;;
        timeweb) printf 'TIMEWEB_API_TOKEN=test-fixture-only\n' >> "$dir/caddy.env" ;;
    esac
    compose "$dir" config --quiet
    compose "$dir" run --rm --no-deps --entrypoint caddy caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
done
compose "$dir" up -d --pull never
probe() {
    local code
    code=$(curl -q -fsS --noproxy '*' --cacert "$dir/fullchain.pem" --retry 5 --retry-connrefused --max-time 5 \
        -o /dev/null -w '%{http_code}' --resolve node.example.com:9443:127.0.0.1 https://node.example.com:9443/health)
    [[ $code == 200 ]]
}
probe
python3 - "$dir/fullchain.pem" <<'PY'
import socket
import ssl
import sys
context = ssl.create_default_context(cafile=sys.argv[1])
with socket.create_connection(('127.0.0.1', 9443), timeout=5) as raw:
    raw.sendall(b'PROXY TCP4 192.0.2.52 127.0.0.1 54321 9443\r\n')
    with context.wrap_socket(raw, server_hostname='node.example.com') as conn:
        conn.sendall(b'GET /proxy-test HTTP/1.1\r\nHost: node.example.com\r\nConnection: close\r\n\r\n')
        response = conn.makefile('rb').read()
        assert response.startswith(b'HTTP/1.1 200 ') and response.endswith(b'192.0.2.52'), response
PY
compose "$dir" exec -T caddy sh -ec 'printf fixture >/data/standalone-test'
compose "$dir" up -d --pull never --force-recreate
compose "$dir" exec -T caddy sh -ec 'test "$(cat /data/standalone-test)" = fixture'
probe
printf 'PASS: Compose, provider modules, Caddy validation, TLS, observed PROXY address and volume persistence\n'
