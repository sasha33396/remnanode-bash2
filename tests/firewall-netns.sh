#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR/..
set -Eeuo pipefail
# shellcheck source=node.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../node.sh"
[[ $EUID == 0 && $(readlink /proc/self/ns/net) != "$(readlink /proc/1/ns/net)" ]] ||
    die 'Запустите тест только через sudo unshare --net на тестовом runner'
work=$(mktemp -d)
[[ $(realpath "$work") == "$(realpath "${TMPDIR:-/tmp}")"/tmp.* ]] || exit 1
jobs=()
cleanup() {
    local pid
    for pid in "${jobs[@]}"; do kill "$pid" 2>/dev/null || :; done
    wait || :
    rm -rf -- "$work"
}
trap cleanup EXIT

unshare --net sleep 120 & a=$! jobs+=("$!")
unshare --net sleep 120 & b=$! jobs+=("$!")
for pid in "$a" "$b"; do
    for ((attempt=0; attempt<30; attempt++)); do
        if [[ $(readlink "/proc/$pid/ns/net") != "$(readlink /proc/self/ns/net)" ]]; then break; fi
        sleep 0.1
    done
    [[ -e /proc/$pid/ns/net && $(readlink "/proc/$pid/ns/net") != "$(readlink /proc/self/ns/net)" ]]
done

link() {
    local peer=$1 index=$2
    ip link add "local$index" type veth peer name "peer$index"
    ip link set "peer$index" netns "$peer"
    ip addr add "10.71.$index.1/24" dev "local$index"
    ip -6 addr add "fd71:$index::1/64" dev "local$index" nodad
    ip link set "local$index" up
    nsenter -t "$peer" -n ip addr add "10.71.$index.2/24" dev "peer$index"
    nsenter -t "$peer" -n ip -6 addr add "fd71:$index::2/64" dev "peer$index" nodad
    nsenter -t "$peer" -n ip link set "peer$index" up
    nsenter -t "$peer" -n ip route add default via "10.71.$index.1"
    nsenter -t "$peer" -n ip -6 route add default via "fd71:$index::1"
}
link "$a" 1
link "$b" 2
ip link set lo up
sysctl -qw net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1

cat > "$work/listen.py" <<'PY'
import selectors
import socket
import sys
selector = selectors.DefaultSelector()
for port in map(int, sys.argv[1:]):
    for family, address in [(socket.AF_INET, "0.0.0.0"), (socket.AF_INET6, "::")]:
        server = socket.socket(family)
        if family == socket.AF_INET6:
            server.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
        server.bind((address, port))
        server.listen()
        selector.register(server, selectors.EVENT_READ)
print("ready", flush=True)
while True:
    for key, _ in selector.select():
        key.fileobj.accept()[0].close()
PY
python3 "$work/listen.py" 2222 2225 9100 9200 9443 443 >"$work/host.ready" & jobs+=("$!")
nsenter -t "$b" -n python3 "$work/listen.py" 25 53 443 465 587 >"$work/bridge.ready" & jobs+=("$!")
for ready in "$work/host.ready" "$work/bridge.ready"; do
    for ((attempt=0; attempt<30; attempt++)); do
        if [[ -s $ready ]]; then break; fi
        sleep 0.1
    done
    [[ -s $ready ]]
done
cat > "$work/connect.py" <<'PY'
import socket
import sys
address, port, expected = sys.argv[1:]
try:
    with socket.create_connection((address, int(port)), timeout=0.4):
        result = "allow"
except OSError:
    result = "drop"
if result != expected:
    raise SystemExit(f"{address}:{port}: expected {expected}, received {result}")
PY
probe() {
    local peer=$1 address=$2 port=$3 expected=$4
    local -a prefix=()
    if [[ $peer != host ]]; then prefix=(nsenter -t "$peer" -n); fi
    "${prefix[@]}" python3 "$work/connect.py" "$address" "$port" "$expected"
}

PANEL4=10.71.1.2 PANEL6=fd71:1::2 METRICS4=10.71.1.2 METRICS6=fd71:1::2
API_PORT=2225 PREVIOUS_API_PORT=2222 PREVIOUS_PANEL4=10.71.2.2 PREVIOUS_PANEL6=fd71:2::2
SMTP=1 SPEED_REMOTE=0 DENYLIST=0
nft add table inet foreign_test
render_guard > "$work/guard.nft"
nft -c -f "$work/guard.nft"
nft -f "$work/guard.nft"
for address in 10.71.1.1 fd71:1::1; do
    probe "$a" "$address" 2225 allow
    probe "$a" "$address" 2222 drop
    probe "$a" "$address" 9100 allow
    probe "$a" "$address" 9200 drop
    probe "$a" "$address" 9443 drop
    probe "$a" "$address" 443 allow
done
for address in 10.71.2.1 fd71:2::1; do
    probe "$b" "$address" 2222 allow
    probe "$b" "$address" 2225 drop
    probe "$b" "$address" 9100 drop
    probe "$b" "$address" 9200 drop
done
for address in 10.71.2.2 fd71:2::2; do
    for peer in host "$a"; do
        probe "$peer" "$address" 25 drop
        for port in 53 443 465 587; do probe "$peer" "$address" "$port" allow; done
    done
done
SPEED_REMOTE=1 PREVIOUS_API_PORT=2225 render_guard > "$work/guard.nft"
nft -f "$work/guard.nft"
probe "$a" 10.71.1.1 9200 allow
probe "$a" fd71:1::1 9200 allow
probe "$b" 10.71.2.1 9200 drop
probe "$b" fd71:2::1 9200 drop
nft list table inet foreign_test >/dev/null
printf 'PASS: nftables INPUT, OUTPUT and FORWARD in isolated Linux namespaces, IPv4/IPv6\n'
