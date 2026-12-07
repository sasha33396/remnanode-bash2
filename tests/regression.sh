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
    ask() { printf '%s\n' "$2"; }
    confirm() { [[ $1 == 'Применить план '* ]]; }
    default_yes() { return 1; }
    secret() { printf 'test-key-with-$-and-#' ; }
    collect_firewall() { :; }
    verify_live_guard() { return 0; }
    verify_live_ufw() { return 0; }
    profile_value() { if [[ $1 == API_PORT ]]; then printf 2222; fi; }
    ufw() { printf 'Status: active\n'; }
    apply_firewall() { :; }
    ensure_docker() { :; }
    prepare_node_log_directory() { :; }
    configure_node_logrotate() { :; }
    listening() { return 1; }
    running() { [[ $1 == remnanode && -f $scratch/noderunning ]]; }
    wait_node() { [[ $1 == 2222 && $2 == sha256:* && -f $scratch/noderunning ]]; }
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
    [[ $(saved_node_key) == 'test-key-with-$-and-#' ]] || fail 'saved SECRET_KEY decoded incorrectly'
    secret() { fail 'installer requested an existing secret again'; }
    configure_node install
    [[ $(wc -l < "$scratch/starts") -eq 1 ]] || fail 'unchanged install restarted Remnanode'
    touch "$scratch/publish"
    configure_node update
    [[ $(cat "$scratch/noderunning") == "$new" && $(saved_node_key) == 'test-key-with-$-and-#' ]] ||
        fail 'install-to-update lost the image or secret'
    touch "$scratch/invalid"
    configure_node update
)
result=$?
set -e
[[ $result == 1 ]] || fail 'installer error result'
[[ $(wc -l < "$scratch/starts") -eq 2 ]] || fail 'installer started node after invalid Compose'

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
    firewall_lock() { :; }
    firewall_unlock() { :; }
    tx="$STATE/backups/change.AbCd1234"
    mkdir -p "$tx"
    printf '192.0.2.1 50000 192.0.2.2 2222\n' > "$tx/ssh.identity"
    set_firewall_state "$tx" waiting
    ssh_identity() { cat "$tx/ssh.identity"; }
    if (ssh_confirm AbCd1234); then fail 'original connection confirmed itself'; fi
    ssh_identity() { printf '192.0.2.1 50001 192.0.2.2 2222\n'; }
    ssh_confirm AbCd1234
    mark_firewall_approved "$tx" 1
    if begin_firewall_rollback "$tx" timer; then fail 'timer rolled back approved firewall'; else [[ $? == 2 ]]; fi
    set_firewall_state "$tx" verified
    begin_firewall_rollback "$tx" timer
    if mark_firewall_approved "$tx" 1; then fail 'commit won after rollback acquired ownership'; fi
)

if command -v flock >/dev/null; then
    (
        firewall_lock
        tx="$STATE/backups/change.AbCd1234"
        set_firewall_state "$tx" verified
        (
            firewall_unlock
            touch "$scratch/timer.ready"
            firewall_lock
            if begin_firewall_rollback "$tx" timer; then fail 'timer bypassed installer lock'; else [[ $? == 2 ]]; fi
        ) &
        timer=$!
        while [[ ! -f $scratch/timer.ready ]]; do sleep 0.02; done
        mark_firewall_approved "$tx" 1
        firewall_unlock
        wait "$timer"
    )
else
    echo 'NOT TESTED: concurrent file locking (flock unavailable)'
fi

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
printf 'PASS: backup failure, install → update, idempotence, local Docker, SSH confirmation, firewall states, SNI recovery and DNS zone handling\n'
