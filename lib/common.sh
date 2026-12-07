#!/usr/bin/env bash
# shellcheck shell=bash

log() { printf '%s\n' "$*"; }
die() { printf 'Ошибка: %s\n' "$*" >&2; exit 1; }
confirm() {
    local reply
    reply=$(ask_flag "$1" 0) && [[ $reply == 1 ]]
}
default_yes() {
    local reply
    reply=$(ask_flag "$1" 1) && [[ $reply == 1 ]]
}
ask() {
    local reply
    read -r -p "$1 [$2]: " reply || return 1
    printf '%s\n' "${reply:-$2}"
}
secret() {
    local reply
    read -rs -p "$1: " reply || return 1
    printf '\n' >&2
    printf '%s' "$reply"
}
valid_port() { [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && (( $1 <= 65535 )); }
valid_tag() { [[ $1 =~ ^[0-9]+\.[0-9]+\.[0-9]+([._-][A-Za-z0-9_.-]+)?$ ]]; }
valid_node_tag() { [[ $1 == latest ]] || valid_tag "$1"; }
ask_flag() {
    local answer default=n
    if [[ $2 == 1 ]]; then default=y; fi
    while answer=$(ask "$1 (y/n)" "$default"); do
        case "${answer,,}" in
            y|yes|1) printf '1\n'; return 0 ;;
            n|no|0) printf '0\n'; return 0 ;;
            *) printf 'Введите y или n.\n' >&2 ;;
        esac
    done
    return 1
}
valid_secret() { [[ $1 =~ ^[A-Za-z0-9_./+=:@-]+$ ]]; }
listening() { [[ -n $(ss -H -ltn "sport = :$1") ]]; }
running() { [[ $(docker_local inspect -f '{{.State.Running}}' "$1" 2>/dev/null) == true ]]; }
docker_environment_local() {
    [[ -z ${DOCKER_CONTEXT:-} || ${DOCKER_CONTEXT:-} == default ]] || return 1
    [[ -z ${DOCKER_HOST:-} || ${DOCKER_HOST:-} == unix:///var/run/docker.sock || ${DOCKER_HOST:-} == unix:///run/docker.sock ]]
}
docker_selected_context_local() {
    local endpoint
    endpoint=$(env -u DOCKER_CONTEXT -u DOCKER_HOST docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null) || return 1
    [[ $endpoint == unix:///var/run/docker.sock || $endpoint == unix:///run/docker.sock ]]
}
docker_endpoint() {
    local socket=/run/docker.sock
    docker_environment_local && [[ -S $socket && $(stat -Lc '%u' "$socket") == 0 ]] && docker_selected_context_local
}
docker_local() {
    docker_endpoint || { log 'Docker: требуется стандартный локальный сокет rootful Docker' >&2; return 1; }
    env -u DOCKER_CONTEXT -u DOCKER_HOST -u DOCKER_TLS_VERIFY -u DOCKER_CERT_PATH \
        docker --host unix:///run/docker.sock "$@"
}
owned_listener() {
    local port=$1 owner=$2 pid
    [[ $owner =~ ^[1-9][0-9]*$ && -r /proc/$owner/status ]] || return 1
    while IFS= read -r pid; do
        while [[ $pid =~ ^[0-9]+$ && $pid -gt 1 && -r /proc/$pid/status ]]; do
            if [[ $pid == "$owner" ]]; then return 0; fi
            pid=$(awk '/^PPid:/{print $2}' "/proc/$pid/status" 2>/dev/null || :)
        done
    done < <(ss -H -ltnp "sport = :$port" | grep -oE 'pid=[0-9]+' | cut -d= -f2)
    return 1
}
require_host() {
    [[ $EUID == 0 ]] || die 'Требуются права root'
    [[ -r /etc/os-release && -d /run/systemd/system ]] || die 'Требуется Ubuntu с systemd'
    # shellcheck disable=SC1091
    source /etc/os-release
    [[ $ID == ubuntu && ( $VERSION_ID == 22.04 || $VERSION_ID == 24.04 ) ]] ||
        die 'Поддерживаются Ubuntu 22.04 и 24.04'
    ARCH=$(dpkg --print-architecture)
    [[ $ARCH == amd64 || $ARCH == arm64 ]] || die 'Поддерживаются amd64 и arm64'
}
compose() {
    local directory=$1
    shift
    local -a options=(--project-directory "$directory" -f "$directory/compose.yaml")
    if [[ -f $directory/node.env ]]; then options+=(--env-file "$directory/node.env"); fi
    local COMPOSE_PROJECT_NAME COMPOSE_ENV_FILES NODE_VERSION NODE_PORT NODE_IMAGE SECRET_KEY
    unset COMPOSE_PROJECT_NAME COMPOSE_ENV_FILES NODE_VERSION NODE_PORT NODE_IMAGE SECRET_KEY
    docker_local compose "${options[@]}" "$@"
}

start_transaction() {
    install -d -m 0700 "$STATE/backups"
    TX=$(mktemp -d "$STATE/backups/change.XXXXXXXX")
    declare -gA BACKED=()
    declare -gA NETWORK_BACKED=()
    ROLLBACK=()
    AFTER_RESTORE=()
    CLEANUP=()
    trap 'finish_transaction "$?"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM HUP
}
backup() {
    local path=$1
    [[ ! -v NETWORK_BACKED["$path"] ]] || return 0
    [[ ! -v BACKED["$path"] ]] || return 0
    [[ ! -L $path && ( ! -e $path || -f $path ) ]] ||
        die "Ожидался обычный файл: $path"
    if [[ -e $path ]]; then
        mkdir -p "$TX${path%/*}" || return 1
        copy_verified "$path" "$TX$path" || return 1
        BACKED["$path"]=present
    else
        BACKED["$path"]=absent
    fi
}
copy_verified() {
    local source=$1 target=$2 temporary
    temporary=$(mktemp "${target%/*}/.snapshot.XXXXXXXX") || return 1
    if ! cp -a -- "$source" "$temporary" || ! cmp -s -- "$source" "$temporary" ||
        ! mv -fT -- "$temporary" "$target"; then
        rm -f -- "$temporary"
        return 1
    fi
}
write_file() {
    local path=$1 mode=$2 temp
    if [[ ! -d ${path%/*} ]]; then mkdir -p "${path%/*}"; fi
    [[ ! -L $path && ( ! -e $path || -f $path ) ]] ||
        die "Ожидался обычный файл: $path"
    temp=$(mktemp "${path%/*}/.standalone.XXXXXXXX")
    if ! cat > "$temp" || ! chmod "$mode" "$temp"; then
        rm -f -- "$temp"
        return 1
    fi
    if [[ -f $path && $(stat -c '%a:%u' "$path") == "${mode#0}:0" ]] && cmp -s "$temp" "$path"; then
        rm -- "$temp"
        return 0
    fi
    if ! backup "$path"; then
        rm -f -- "$temp"
        log "Не создана резервная копия $path" >&2
        return 1
    fi
    if ! mv -fT -- "$temp" "$path"; then
        rm -f -- "$temp"
        return 1
    fi
}
finish_transaction() {
    local status=$1 path index
    trap - EXIT INT TERM HUP
    rm -f -- "${CLEANUP[@]}"
    (( status != 0 )) || return 0
    set +e
    log "Сбой. Восстановление конфигурации из $TX" >&2
    for ((index=${#ROLLBACK[@]}-1; index>=0; index--)); do
        "${ROLLBACK[index]}" || log "Нужна ручная проверка: ${ROLLBACK[index]}" >&2
    done
    for path in "${!BACKED[@]}"; do
        if [[ ${BACKED[$path]} == present ]]; then
            copy_verified "$TX$path" "$path" || log "Не восстановлен файл $path" >&2
        else
            rm -f -- "$path" || log "Не удалён файл $path" >&2
        fi
    done
    for ((index=${#AFTER_RESTORE[@]}-1; index>=0; index--)); do
        "${AFTER_RESTORE[index]}" || log "Нужна ручная проверка: ${AFTER_RESTORE[index]}" >&2
    done
    exit "$status"
}
commit_transaction() {
    rm -f -- "${CLEANUP[@]}"
    trap - EXIT INT TERM HUP
    log "Готово. Резервные копии: $TX"
}

ensure_packages() {
    local package
    local -a missing=()
    for package in "$@"; do
        if ! dpkg-query -W -f='${Status}\n' "$package" 2>/dev/null | grep -Fxq 'install ok installed'; then
            missing+=("$package")
        fi
    done
    if (("${#missing[@]}")); then
        apt-get update
        DEBIAN_FRONTEND=noninteractive apt-get install -y -- "${missing[@]}"
    fi
}
ensure_docker() {
    if docker_local compose version >/dev/null 2>&1 && docker_local info >/dev/null 2>&1; then return; fi
    if command -v docker >/dev/null || command -v dockerd >/dev/null; then
        die 'Обнаружен неработающий Docker или отсутствует Compose. Восстановите существующую установку.'
    fi
    ensure_packages ca-certificates curl
    local codename
    case "$VERSION_ID" in 22.04) codename=jammy ;; 24.04) codename=noble ;; esac
    curl -fsS --proto '=https' --max-time 60 https://download.docker.com/linux/ubuntu/gpg -o "$TX/docker.asc"
    write_file /etc/apt/keyrings/remnanode-standalone-docker.asc 0644 < "$TX/docker.asc"
    write_file /etc/apt/sources.list.d/remnanode-standalone-docker.list 0644 <<EOF
deb [arch=$ARCH signed-by=/etc/apt/keyrings/remnanode-standalone-docker.asc] https://download.docker.com/linux/ubuntu $codename stable
EOF
    ensure_packages docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
    systemctl enable --now docker
    docker_local compose version >/dev/null && docker_local info >/dev/null || die 'Docker или Compose не готов'
}
diagnostics() {
    local name
    if [[ -f $SNI/pending ]]; then log 'Переключение SNI прервано. Откройте меню SNI для восстановления.'; fi
    for name in remnanode remnanode-sni remnanode-speedtest; do
        if running "$name"; then log "$name: работает"; else log "$name: не запущен или не установлен"; fi
    done
    command -v ss >/dev/null && ss -ltn || :
    if (( EUID != 0 )); then log 'UFW, nftables и Docker: для полной проверки нужен root'; fi
    if (( EUID == 0 )); then
        command -v ufw >/dev/null && ufw status verbose || :
        command -v nft >/dev/null && nft list table inet remnanode_standalone || :
    fi
    local load active
    for name in remnanode-smtp-guard remnanode-node-exporter fail2ban; do
        load=$(systemctl show -p LoadState --value "$name" 2>/dev/null || :)
        active=$(systemctl show -p ActiveState --value "$name" 2>/dev/null || :)
        case "$load" in
            not-found) log "$name: не установлен" ;;
            '') log "$name: состояние systemd недоступно" ;;
            *) log "$name: ${active:-неизвестно}" ;;
        esac
    done
}
