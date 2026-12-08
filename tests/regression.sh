#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR/..
set -Eeuo pipefail
# shellcheck source=node.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../node.sh"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
scratch=$(mktemp -d "$(realpath "${TMPDIR:-/tmp}")/remnanode-regression.XXXXXXXX")
[[ $(realpath "$scratch") == "$(realpath "${TMPDIR:-/tmp}")"/remnanode-regression.* ]] || exit 1
trap 'rm -rf -- "$scratch"' EXIT
STATE="$scratch/state"
NODE="$scratch/node"
SNI="$scratch/sni"
mkdir -p "$STATE"

if [[ $OSTYPE == msys* ]]; then
    install() { mkdir -p "${@: -1}"; }
fi

(
    trap - EXIT
    start_transaction
    original="$scratch/original"
    printf 'original\n' > "$original"
    cp() {
        printf 'partial data' > "${@: -1}"
        printf 'No space left on device\n' >&2
        return 1
    }
    if write_file "$original" 0600 <<< 'new'; then fail 'partial backup succeeded'; fi
    [[ $(cat "$original") == original && ! -v BACKED["$original"] ]] || fail 'backup damaged source'
    unset -f cp
    write_file "$original" 0600 <<< candidate
    finish_transaction 19
) || [[ $? == 19 ]] || fail 'backup rollback exit'
[[ $(cat "$scratch/original") == original ]] || fail 'atomic restoration after staging'

(
    docker() { touch "$scratch/docker.called"; }
    export DOCKER_HOST=tcp://192.0.2.1:2376
    if docker_local info; then fail 'remote Docker host accepted'; fi
    unset DOCKER_HOST
    export DOCKER_CONTEXT=production
    if docker_local info; then fail 'non-default Docker context accepted'; fi
    [[ ! -e $scratch/docker.called ]] || fail 'Docker called after endpoint rejection'
)

set +e
(
    set -e
    ask() {
        if [[ $1 == 'Порт API Remnanode' && -f $scratch/change-port ]]; then printf '2225\n'
        else printf '%s\n' "$2"; fi
    }
    confirm() { [[ $1 == 'Применить план '* ]]; }
    default_yes() { return 1; }
    secret() { printf 'test-key-with-$-and-#' ; }
    collect_firewall() { API_PORT=$1; }
    verify_live_guard() { return 0; }
    verify_live_ufw() { return 0; }
    profile_value() { if [[ $1 == API_PORT ]]; then printf 2222; fi; }
    ufw() { printf 'Status: active\n'; }
    apply_firewall() {
        [[ $1 == 1 ]] || fail 'Fail2Ban was not selected'
        printf '%s → %s\n' "$PREVIOUS_API_PORT" "$API_PORT" >> "$scratch/api-ports"
    }
    finalize_api_firewall() { printf '%s\n' "$API_PORT" > "$scratch/closed-old-port"; }
    ensure_docker() { :; }
    prepare_node_log_directory() { :; }
    configure_node_logrotate() { :; }
    enable_bbr() { :; }
    swap_plan() { printf 'пропустить\n'; }
    collect_monitoring() { MONITOR_NODE=0 MONITOR_SPEED=0 METRICS4=-; }
    apply_monitoring() { :; }
    write_firewall_profile() { :; }
    listening() { return 1; }
    running() { [[ $1 == remnanode && -f $scratch/noderunning ]]; }
    wait_node() { [[ $1 == "$(node_value NODE_PORT)" && $2 == sha256:* && -f $scratch/noderunning ]]; }
    stat() {
        case "${@: -1}" in
            */compose.yaml) echo '644:0' ;;
            *) echo '600:0' ;;
        esac
    }
    old="sha256:$(printf '%064d' 1)"
    new="sha256:$(printf '%064d' 2)"
    image_id() { cat "$scratch/repository-image"; }
    docker_local() {
        if [[ $1 == image && $2 == inspect ]]; then
            if [[ ${@: -1} == remnanode-standalone/node:* ]]; then
                printf 'sha256:%s\n' "${*: -1}" | sed 's@sha256:remnanode-standalone/node:@sha256:@'
            elif [[ -f $scratch/repository-image ]]; then image_id; else return 1; fi
        elif [[ $1 == pull ]]; then
            [[ $2 == remnawave/node:latest ]] || fail 'default image is not latest'
            if [[ -f $scratch/publish ]]; then printf '%s\n' "$new" > "$scratch/repository-image"
            else printf '%s\n' "$old" > "$scratch/repository-image"; fi
        elif [[ $1 == inspect ]]; then
            if [[ -f $scratch/noderunning ]]; then cat "$scratch/noderunning"; else return 1; fi
        else
            fail "unexpected Docker call: $*"
        fi
    }
    compose() {
        case "$2" in
            config) [[ ! -e $scratch/invalid ]] ;;
            up)
                printf '%s\n' "$(node_value NODE_IMAGE)" >> "$scratch/starts"
                printf 'sha256:%s\n' "$(node_value NODE_IMAGE | cut -d: -f2)" > "$scratch/noderunning"
                ;;
            *) fail "unexpected Compose call: $*" ;;
        esac
    }
    configure_node install
    [[ $(node_value NODE_VERSION) == latest ]] || fail 'latest was not persisted'
    [[ $(saved_node_key) == 'test-key-with-$-and-#' ]] || fail 'saved SECRET_KEY decoded incorrectly'
    secret() { fail 'installer requested an existing secret again'; }
    configure_node install
    [[ $(wc -l < "$scratch/starts") -eq 1 ]] || fail 'unchanged install restarted Remnanode'
    touch "$scratch/publish"
    configure_node update
    [[ $(cat "$scratch/noderunning") == "$new" && $(saved_node_key) == 'test-key-with-$-and-#' ]] ||
        fail 'install-to-update lost the image or secret'
    touch "$scratch/change-port"
    configure_node update
    grep -Fxq '2222 → 2225' "$scratch/api-ports" || fail 'API transition did not stage both ports'
    [[ $(cat "$scratch/closed-old-port") == 2225 ]] || fail 'API transition was not finalized'
    touch "$scratch/invalid"
    configure_node update
)
result=$?
set -e
[[ $result == 1 ]] || fail 'installer error result'
[[ $(wc -l < "$scratch/starts") -eq 3 ]] || fail 'installer started node after invalid Compose'

(
    profile_value() { :; }
    systemctl() { return 1; }
    running() { return 1; }
    valid_ip() { [[ $1 == 198.51.100.12 || $1 == 192.0.2.3 ]]; }
    ask() {
        local answer
        printf '%s\n' "$1" >> "$scratch/prompts"
        read -r answer || fail 'unexpected extra question'
        printf '%s\n' "${answer:-$2}"
    }
    collect_monitoring install <<< $'n\nn'
    [[ $MONITOR_NODE == 0 && $MONITOR_SPEED == 0 && $METRICS4 == - ]] || fail 'monitoring defaults'
    [[ $(wc -l < "$scratch/prompts") -eq 2 ]] || fail 'unexpected monitoring IPv4 prompt'
    collect_monitoring monitoring <<< $'y\nn\n198.51.100.12'
    [[ $MONITOR_NODE == 1 && $MONITOR_SPEED == 0 && $METRICS4 == 198.51.100.12 ]] || fail 'monitoring selection'
    [[ $(wc -l < "$scratch/prompts") -eq 5 ]] || fail 'monitoring IPv4 was asked more than once'
    collect_monitoring monitoring <<< $'n\nY\n'
    [[ $MONITOR_NODE == 0 && $MONITOR_SPEED == 1 && $METRICS4 == - && $SPEED_REMOTE == 0 ]] ||
        fail 'blank IPv4 exposed Speedtest'
    disable_node_exporter() { : > "$scratch/node-disabled"; }
    install_speedtest() { [[ $1 == "$SPEED_IMAGE" ]] && : > "$scratch/speed-enabled"; }
    SPEED_IMAGE="sha256:$(printf '%064d' 3)"
    apply_monitoring
    [[ -e $scratch/node-disabled && -e $scratch/speed-enabled ]] || fail 'monitoring enable/disable dispatch'
    SSH_CONNECTION='192.0.2.1 50000 192.0.2.2 22022'
    ssh_listener() { [[ $1 == 22022 ]]; }
    valid_ip() { [[ $1 == 192.0.2.3 ]]; }
    : > "$scratch/prompts"
    collect_firewall 2225 <<< $'\n192.0.2.3\ny'
    [[ $(wc -l < "$scratch/prompts") -eq 3 && $SSH_PORT == 22022 && $API_PORT == 2225 && $UDP == 1 &&
        $PANEL6 == - && $METRICS6 == - && $HTTP == 1 && $SMTP == 1 && $DENYLIST == 0 ]] ||
        fail 'simplified firewall prompts or defaults'
    render_fail2ban > "$scratch/jail"
    for line in 'port = 22022' 'enabled = true' 'backend = systemd' 'maxretry = 5' 'findtime = 10m' \
        'bantime = 1h' 'bantime.increment = true' 'bantime.maxtime = 24h'; do
        grep -Fxq "$line" "$scratch/jail" || fail "missing jail setting: $line"
    done
)

(
    memory_kib() { printf '%s\n' "$fixture_memory"; }
    free_root_kib() { printf '%s\n' "$fixture_free"; }
    swap_configured() { [[ $existing == 1 ]]; }
    fixture_memory=2097151 fixture_free=2621440 existing=0
    [[ $(swap_plan) == 'создать 2 ГиБ' ]] || fail 'low memory did not select swap'
    existing=1
    [[ $(swap_plan) != 'создать 2 ГиБ' ]] || fail 'existing swap was ignored'
    existing=0 fixture_free=2621439
    [[ $(swap_plan) != 'создать 2 ГиБ' ]] || fail 'insufficient disk was ignored'
    fixture_free=2621440 fixture_memory=2097152
    [[ $(swap_plan) != 'создать 2 ГиБ' ]] || fail '2 GiB threshold is inclusive'
)

(
    TX="$scratch"
    NODE_SWITCHED=1 NODE_WAS_RUNNING=1 NODE_RESTORE=managed NODE_OLD_PORT=2222
    NODE_OLD_IMAGE="remnanode-standalone/node:$(printf '%064d' 1)"
    docker_local() {
        case "$1 $2" in
            'compose --project-directory') [[ "$*" == *'up -d --pull never' ]] || return 1; touch "$scratch/restored-node" ;;
            'image inspect') printf 'sha256:%s\n' "${NODE_OLD_IMAGE##*:}" ;;
            *) fail "unexpected rollback call: $*" ;;
        esac
    }
    wait_node() { [[ -f $scratch/restored-node && $1 == 2222 && $2 == "sha256:${NODE_OLD_IMAGE##*:}" ]]; }
    restore_node
    wait_node() { return 1; }
    if restore_node; then fail 'rollback reported success for an unhealthy predecessor'; fi
)

(
    previous=$(printf '%064d' 1)
    next=$(printf '%064d' 2)
    mkdir -p "$SNI/releases/$previous" "$SNI/releases/$next"
    printf '%s %s\n' "$previous" "$next" > "$SNI/pending"
    printf '%s\n' "$next" > "$SNI/active"
    compose() { printf '%s\n' "$1" > "$scratch/restored"; }
    release_health() { [[ $1 == "$SNI/releases/$previous" ]]; }
    recover_pending_sni
    [[ ! -e $SNI/pending && $(cat "$SNI/active") == "$previous" && $(cat "$scratch/restored") == "$SNI/releases/$previous" ]] ||
        fail 'failed TLS did not restore previous release'
)
(
    dns_answers() {
        case "$1/$2" in
            example.com/SOA) printf 'example.com. 60 IN SOA fixture. fixture. 1 1 1 1 1\n' ;;
        esac
        return 0
    }
    [[ $(discover_acme_zone node.example.com) == example.com ]] || fail 'wrong ACME zone'
    dns_answers() {
        if [[ $1 == _acme-challenge.node.example.com ]]; then
            printf '%s. 60 IN CNAME another.example.\n' "$1"
        fi
    }
    if discover_acme_zone node.example.com; then fail 'delegated CNAME was accepted'; fi
)
printf 'PASS: backup failure, install → update, idempotence, local Docker, SNI recovery and DNS zone handling\n'

(
    SSH_PORT=22022 API_PORT=2222 PANEL4=192.0.2.3 PANEL6=-
    METRICS4=- METRICS6=- MONITOR_NODE=0 SPEED_REMOTE=0 UDP=0 FOREIGN_UFW=''
    reject_ipv6=0
    ufw() {
        case "$1 ${2:-}" in
            'insert 1') fail 'numbered insert is invalid on empty UFW' ;;
            'prepend allow')
                case "$*" in
                    *'from 0.0.0.0/0 to any port 22022 proto tcp comment rns-v2-ssh-22022-ipv4')
                        printf '[ 1] 22022/tcp ALLOW IN Anywhere # rns-v2-ssh-22022-ipv4\n' >> "$scratch/ufw-rules"
                        ;;
                    *'from ::/0 to any port 22022 proto tcp comment rns-v2-ssh-22022-ipv6')
                        if (( reject_ipv6 )); then return 42; fi
                        printf '[ 2] 22022/tcp (v6) ALLOW IN Anywhere (v6) # rns-v2-ssh-22022-ipv6\n' >> "$scratch/ufw-rules"
                        ;;
                    *) fail 'wrong SSH rule' ;;
                esac
                ;;
            '--force enable')
                [[ $(wc -l < "$scratch/ufw-rules") == 2 ]] || fail 'UFW enabled before both SSH rules'
                touch "$scratch/ufw-enabled"
                ;;
            'status numbered') cat "$scratch/ufw-rules" ;;
            'status ') printf 'Status: active\n' ;;
            'allow '*|'deny '*) : ;;
            *) fail "unexpected UFW call: $*" ;;
        esac
    }
    apply_ufw_rules
    [[ -e $scratch/ufw-enabled ]] || fail 'UFW was not enabled'

    rm -- "$scratch/ufw-enabled" "$scratch/ufw-rules"
    set +e
    (
        set -e
        trap - EXIT
        start_transaction
        reject_ipv6=1
        firewall_unlock() { :; }
        printf 'touch "%s"\n' "$scratch/firewall-restored" > "$TX/restore-firewall.sh"
        AFTER_RESTORE+=(restore_firewall)
        apply_ufw_rules
    )
    result=$?
    set -e
    [[ $result == 42 && -e $scratch/firewall-restored && ! -e $scratch/ufw-enabled ]] ||
        fail 'SSH rule failure did not restore the transaction before enabling UFW'
)
printf 'PASS: both SSH rules precede UFW enable; failure triggers rollback\n'

(
    SSH_PORT=22 API_PORT=2222 PANEL4=151.244.243.172 PANEL6=-
    METRICS4=- METRICS6=- MONITOR_NODE=0 SPEED_REMOTE=0 UDP=1
    FOREIGN_UFW=$(cat <<'RULES'
ufw allow 10050/tcp
ufw allow 22
ufw allow 3000
ufw allow 3010
ufw allow 443
ufw allow 443/tcp
ufw allow 50592
ufw allow 80
ufw allow 80/tcp
ufw allow 8443
ufw allow from 151.244.243.172 to any port 2222 proto tcp
RULES
)
    verify_foreign_ufw "$FOREIGN_UFW" || fail 'compatible existing UFW rules rejected'
    if verify_foreign_ufw "$FOREIGN_UFW"$'\nufw allow 2222'; then fail 'public API accepted'; fi
    if verify_foreign_ufw "$FOREIGN_UFW"$'\nufw deny 22/tcp'; then fail 'SSH deny accepted'; fi
    UDP=0
    if verify_foreign_ufw "$FOREIGN_UFW"; then fail 'public UDP 443 accepted when disabled'; fi
    FOREIGN_UFW=$(printf '%s\n' "$FOREIGN_UFW" | grep -Fxv 'ufw allow 443')
    verify_foreign_ufw "$FOREIGN_UFW" || fail 'compatible TCP-only UFW rules rejected'
    ufw() {
        case "$*" in
            '--force enable') : ;;
            'status numbered') printf '[ 1] 22 ALLOW IN Anywhere\n[ 2] 22 (v6) ALLOW IN Anywhere (v6)\n' ;;
            status) printf 'Status: active\n' ;;
            'deny 2222/tcp comment rns-v2-deny-2222'|'deny 9100/tcp comment rns-v2-deny-9100'|'deny 9200/tcp comment rns-v2-deny-9200'|'deny 9443/tcp comment rns-v2-deny-9443') : ;;
            *) fail "existing UFW rule would be changed or relabeled: $*" ;;
        esac
    }
    apply_ufw_rules
)
printf 'PASS: existing UFW rules preserved; public API and undesired UDP rejected\n'
