#!/usr/bin/env bash
# shellcheck shell=bash

node_value() {
    [[ ! -f $NODE/node.env ]] || sed -n "s/^$1=//p" "$NODE/node.env"
}
saved_node_key() {
    local value
    value=$(node_value SECRET_KEY) || return 1
    if [[ $value == \'*\' ]]; then value=${value:1:-1}; fi
    printf '%s' "$value"
}
inspect_node_configuration() {
    local actual expected=''
    [[ -f $NODE/compose.yaml ]] || return 0
    actual=$(sha256sum "$NODE/compose.yaml" | cut -d' ' -f1)
    if [[ -f $NODE/.standalone-compose.sha256 ]]; then read -r expected < "$NODE/.standalone-compose.sha256"; fi
    [[ $actual == "$expected" ]] || cmp -s "$NODE/compose.yaml" "$BASE/templates/node.yaml" ||
        log 'Compose содержит ручные изменения. Подтверждение плана разрешит сохранить копию и заменить файл.'
}
pin_node_image() {
    local id=$1 tag
    [[ $id =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
    tag="remnanode-standalone/node:${id#sha256:}"
    if [[ $(docker_local image inspect -f '{{.Id}}' "$tag" 2>/dev/null || :) != "$id" ]]; then
        docker_local image tag "$id" "$tag" || return 1
    fi
    printf '%s' "$tag"
}
installer_version() {
    local saved
    saved=$(profile_value NODE_VERSION)
    if [[ -z $saved ]]; then saved=$(node_value NODE_VERSION); fi
    printf '%s\n' "${saved:-latest}"
}
collect_monitoring() {
    local mode=$1
    MONITOR_NODE=$(profile_value NODE_EXPORTER)
    MONITOR_SPEED=$(profile_value SPEEDTEST_EXPORTER)
    SPEED_IMAGE=$(profile_value SPEEDTEST_DIGEST)
    METRICS4=$(profile_value METRICS4)
    if [[ -z $MONITOR_NODE ]]; then
        if systemctl is-active --quiet remnanode-node-exporter; then MONITOR_NODE=1; else MONITOR_NODE=0; fi
    fi
    if [[ -z $MONITOR_SPEED ]]; then
        if running remnanode-speedtest; then MONITOR_SPEED=1; else MONITOR_SPEED=0; fi
    fi
    [[ $MONITOR_NODE =~ ^[01]$ && $MONITOR_SPEED =~ ^[01]$ ]] || die 'Повреждён профиль мониторинга'
    if [[ $mode == install || $mode == monitoring ]]; then
        MONITOR_NODE=$(ask_flag 'Установить Node Exporter?' "$MONITOR_NODE")
        MONITOR_SPEED=$(ask_flag 'Установить Speedtest Exporter?' "$MONITOR_SPEED")
        if (( MONITOR_NODE || MONITOR_SPEED )); then
            METRICS4=$(ask 'IPv4 мониторинга (пусто или -: только локально)' "${METRICS4:--}")
        fi
    fi
    if (( ! MONITOR_NODE && ! MONITOR_SPEED )); then METRICS4=-; fi
    METRICS4=${METRICS4:--}
    [[ $METRICS4 == - ]] || { [[ $METRICS4 != *:* ]] && valid_ip "$METRICS4"; } || die 'Некорректный IPv4 мониторинга'
    [[ -z $SPEED_IMAGE || $SPEED_IMAGE =~ ^sha256:[0-9a-f]{64}$ ]] || die 'Повреждён digest Speedtest'
    SPEED_REMOTE=0
    if (( MONITOR_SPEED )) && [[ $METRICS4 != - ]]; then SPEED_REMOTE=1; fi
}
apply_monitoring() {
    local dir=/opt/remnanode-speedtest image
    if (( MONITOR_NODE )); then
        install_node_exporter 1.8.2
    else
        disable_node_exporter
    fi
    if (( MONITOR_SPEED )); then
        if [[ -z $SPEED_IMAGE ]] && running remnanode-speedtest; then
            image=$(docker_local inspect -f '{{.Config.Image}}' remnanode-speedtest)
            if [[ $image =~ ^kutovoys/speedtest-exporter@(sha256:[0-9a-f]{64})$ ]]; then SPEED_IMAGE=${BASH_REMATCH[1]}; fi
        fi
        if [[ -z $SPEED_IMAGE ]]; then
            docker_local pull kutovoys/speedtest-exporter:latest
            SPEED_IMAGE=$(docker_local image inspect -f '{{range .RepoDigests}}{{println .}}{{end}}' kutovoys/speedtest-exporter:latest |
                sed -nE 's#^(docker.io/)?kutovoys/speedtest-exporter@(sha256:[a-f0-9]{64})$#\2#p')
            [[ $SPEED_IMAGE =~ ^sha256:[0-9a-f]{64}$ ]] || die 'Не удалось закрепить digest Speedtest'
        fi
        install_speedtest "$SPEED_IMAGE" 32983 60
    else
        disable_speedtest "$dir"
    fi
}
disable_node_exporter() {
    if [[ -f /etc/systemd/system/remnanode-node-exporter.service ]]; then
        capture_node_exporter
        systemctl disable --now remnanode-node-exporter
    fi
}
disable_speedtest() {
    local dir=$1
    if [[ -f $dir/compose.yaml ]] && running remnanode-speedtest; then
        grep -Fxq 'name: remnanode-standalone-speedtest' "$dir/compose.yaml" || die 'Обнаружен чужой Compose Speedtest'
        SPEED_WAS_RUNNING=1
        AFTER_RESTORE+=(restore_speedtest)
        compose "$dir" stop
    fi
}
configure_monitoring() {
    [[ -f $PROFILE || -f $LEGACY_PROFILE ]] || die 'Сначала установите ноду и настройте Firewall'
    INSTALLER_VERSION=$(installer_version)
    collect_monitoring monitoring
    collect_firewall '' saved
    confirm 'Применить план мониторинга?' || return 0
    start_transaction
    PREVIOUS_API_PORT=$API_PORT
    apply_firewall 1
    if (( MONITOR_SPEED )); then ensure_docker; fi
    verify_live_guard || die 'Эффективные правила guard не подтверждены'
    apply_monitoring
    write_firewall_profile
    commit_transaction
}
configure_node() {
    local action=$1 scope=${2:-node} version old_port port key old_version before_owner pinned candidate image_id running_pid
    old_port=$(node_value NODE_PORT)
    old_version=$(node_value NODE_VERSION)
    [[ ! -L $NODE && ! -L $NODE/node.env && ! -L $NODE/compose.yaml ]] || die 'Обнаружена символическая ссылка в конфигурации ноды'
    LEGACY_NODE=0
    if [[ -z $old_version && -f $NODE/docker-compose.yml ]]; then
        [[ $(docker_local inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' remnanode 2>/dev/null || :) == "$NODE" ]] ||
            die 'Старая установка обнаружена. Для безопасного импорта запустите её штатным Compose.'
        [[ $(docker_local inspect -f '{{index .Config.Labels "com.docker.compose.project"}}/{{index .Config.Labels "com.docker.compose.service"}}' remnanode) == remnanode/remnanode ]] ||
            die 'У старой ноды нестандартный Compose-проект. Требуется ручная миграция.'
        LEGACY_NODE=1
        old_version=$(docker_local inspect -f '{{.Config.Image}}' remnanode)
        old_version=${old_version#remnawave/node:}
        old_port=$(docker_local inspect -f '{{range .Config.Env}}{{println .}}{{end}}' remnanode | sed -n 's/^NODE_PORT=//p')
        log 'Обнаружена установка 1.x. Исходный Compose будет сохранён, его восстановление предусмотрено.'
    elif [[ -z $old_version ]] && { [[ -e $NODE/compose.yaml || -e $NODE/docker-compose.yml || -e $NODE/node.env ]] ||
        docker_local inspect remnanode >/dev/null 2>&1; }; then
        die 'Обнаружена чужая конфигурация Remnanode'
    fi
    if [[ $action == update && -z $old_version ]]; then die 'Обновлять нечего. Используйте установку.'; fi
    [[ -z $old_port ]] || valid_port "$old_port" || die 'Сохранённый порт API некорректен'
    version=$(ask 'Версия образа Remnanode' "${old_version:-$(installer_version)}")
    port=$(ask 'Порт API Remnanode' "${old_port:-2222}")
    valid_node_tag "$version" && valid_port "$port" || die 'Некорректная версия образа или порт'
    [[ ! $port =~ ^(22|80|443|9100|9200|9443)$ ]] || die 'Порт API совпадает со служебным портом'
    before_owner=$(docker_local inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' remnanode 2>/dev/null || :)
    if listening "$port"; then
        running_pid=$(docker_local inspect -f '{{.State.Pid}}' remnanode 2>/dev/null || :)
        [[ $before_owner == "$NODE" && $port == "$old_port" ]] && owned_listener "$port" "$running_pid" ||
            die "TCP/$port занят другим процессом или владелец не подтверждён"
    fi
    key=$(saved_node_key)
    if (( LEGACY_NODE )); then
        key=$(docker_local inspect -f '{{range .Config.Env}}{{println .}}{{end}}' remnanode | sed -n 's/^SECRET_KEY=//p')
    fi
    if [[ -z $key ]]; then key=$(secret SECRET_KEY); fi
    [[ -n $key && $key != *[[:cntrl:]]* && $key != *"'"* && $key != *'\'* ]] ||
        die 'SECRET_KEY должен быть непустым и содержать только однострочные данные без кавычки и обратной косой черты'
    if [[ $scope == full ]]; then collect_sni; fi
    INSTALLER_VERSION=$version
    if [[ -n $old_version && -f $PROFILE ]]; then
        collect_firewall "$port" saved
        collect_monitoring saved
    else
        collect_firewall "$port"
        collect_monitoring "$action"
    fi
    log "Метрики: IPv4=$METRICS4 (— только локально); Node Exporter=$MONITOR_NODE; Speedtest=$MONITOR_SPEED"
    log "План: Remnanode $version; BBR/FQ — автоматически при поддержке; swap — $(swap_plan); Fail2Ban для SSH — включён"
    inspect_node_configuration
    confirm 'Применить план установки или обновления?' || return 0
    start_transaction
    PREVIOUS_API_PORT=${old_port:-$port}
    PREVIOUS_PANEL4=$(profile_value PANEL4)
    PREVIOUS_PANEL6=-
    [[ -z $PREVIOUS_PANEL4 || $PREVIOUS_PANEL4 == - ]] || valid_ip "$PREVIOUS_PANEL4" || die 'Повреждён исходный профиль IPv4'
    if running remnanode-speedtest &&
        [[ $(docker_local inspect -f '{{.HostConfig.NetworkMode}}' remnanode-speedtest) != host ]]; then
        die 'Остановите старую bridge-версию Speedtest перед обновлением firewall'
    fi
    apply_firewall 1
    ensure_docker
    verify_live_guard || die 'После запуска Docker эффективные правила guard не подтверждены'
    NODE_RESTORE=none
    if (( LEGACY_NODE )); then NODE_RESTORE=legacy
    elif [[ -f $NODE/compose.yaml ]]; then NODE_RESTORE=managed; fi
    NODE_OLD_IMAGE=$(docker_local inspect -f '{{.Image}}' remnanode 2>/dev/null || :)
    NODE_WAS_RUNNING=0
    if running remnanode; then NODE_WAS_RUNNING=1; fi
    NODE_OLD_PORT=$old_port
    NODE_SWITCHED=0
    candidate="remnawave/node:$version"
    if [[ -n $NODE_OLD_IMAGE ]]; then NODE_OLD_IMAGE=$(pin_node_image "$NODE_OLD_IMAGE"); fi
    pinned=$(node_value NODE_IMAGE)
    if [[ $action == update || $version != "$old_version" || -z $pinned ]]; then
        if [[ $action == update ]] || ! docker_local image inspect "$candidate" >/dev/null 2>&1; then
            docker_local pull "$candidate"
        fi
        image_id=$(docker_local image inspect -f '{{.Id}}' "$candidate")
        pinned=$(pin_node_image "$image_id")
    else
        image_id=$(docker_local image inspect -f '{{.Id}}' "$pinned")
        [[ $pinned == "remnanode-standalone/node:${image_id#sha256:}" ]] || die 'Локальная метка образа не соответствует закреплённому ID'
    fi
    ROLLBACK+=(remove_new_node)
    AFTER_RESTORE+=(restore_node)
    write_file "$NODE/node.env" 0600 <<EOF
NODE_VERSION=$version
NODE_PORT=$port
NODE_IMAGE=$pinned
SECRET_KEY='$key'
EOF
    unset key
    write_file "$NODE/compose.yaml" 0644 < "$BASE/templates/node.yaml"
    write_file "$NODE/.standalone-compose.sha256" 0600 <<< "$(sha256sum "$NODE/compose.yaml" | cut -d' ' -f1)"
    prepare_node_log_directory
    compose "$NODE" config --quiet >/dev/null 2>&1 || die 'Некорректный Compose Remnanode'
    if [[ -v BACKED["$NODE/node.env"] || -v BACKED["$NODE/compose.yaml"] ]] || ! running remnanode; then
        NODE_SWITCHED=1
        compose "$NODE" up -d --pull never
    fi
    wait_node "$port" "$image_id" || die 'Контейнер Remnanode или слушатель API не готов'
    if [[ $PREVIOUS_API_PORT != "$port" ]]; then finalize_api_firewall; fi
    configure_node_logrotate
    enable_bbr
    if [[ $(swap_plan) == 'создать 2 ГиБ' ]]; then enable_swap; fi
    apply_monitoring
    write_firewall_profile
    commit_transaction
    if [[ $scope == full ]]; then
        log "Remnanode запущен, локальный API слушает TCP/$port."
        configure_sni prepared
    fi
}
prepare_node_log_directory() { install -d -m 0750 /var/log/remnanode; }
configure_node_logrotate() {
    ensure_packages logrotate
    local rotation=/etc/logrotate.d/remnanode-standalone
    if [[ -f /etc/logrotate.d/remnanode ]]; then
        if [[ -f $rotation ]]; then
            cmp -s <(render_node_logrotate) "$rotation" ||
                die 'Найдены два файла logrotate и нестандартное правило. Устраните пересечение вручную.'
            backup "$rotation"
            rm -- "$rotation"
        fi
    elif [[ ! -f $rotation ]]; then
        write_file "$rotation" 0644 < <(render_node_logrotate)
    fi
    logrotate --debug /etc/logrotate.conf >/dev/null 2>&1 || die 'Проверка всего logrotate.conf не пройдена (проверьте дубликаты)'
}
render_node_logrotate() {
    cat <<'EOF'
/var/log/remnanode/*.log {
    size 50M
    rotate 5
    compress
    missingok
    notifempty
    copytruncate
}
EOF
}
wait_node() {
    local port=$1 expected=$2 attempt pid
    for ((attempt=0; attempt<30; attempt++)); do
        pid=$(docker_local inspect -f '{{.State.Pid}}' remnanode 2>/dev/null || :)
        if running remnanode && [[ $(docker_local inspect -f '{{.Image}}' remnanode) == "$expected" ]] &&
            owned_listener "$port" "$pid"; then
            return 0
        fi
        sleep 1
    done
    return 1
}
remove_new_node() {
    if (( NODE_SWITCHED )) && [[ $NODE_RESTORE == none && -f $NODE/compose.yaml ]]; then compose "$NODE" down; fi
}
restore_node() {
    local restore_file="$NODE/compose.yaml" id
    if (( ! NODE_SWITCHED )) || [[ $NODE_RESTORE == none ]]; then return 0; fi
    if [[ $NODE_RESTORE == legacy ]]; then restore_file="$NODE/docker-compose.yml"; fi
    if [[ -n $NODE_OLD_IMAGE ]]; then
        printf 'services:\n  remnanode:\n    image: %s\n' "$NODE_OLD_IMAGE" > "$TX/rollback-image.yaml" || return 1
        local -a arguments=(--project-directory "$NODE" -f "$restore_file" -f "$TX/rollback-image.yaml")
        if [[ $NODE_RESTORE == managed ]]; then arguments+=(--env-file "$NODE/node.env"); fi
        if (( ! NODE_WAS_RUNNING )); then
            docker_local compose "${arguments[@]}" create --pull never --force-recreate
            return
        fi
        docker_local compose "${arguments[@]}" up -d --pull never || return 1
        id=$(docker_local image inspect -f '{{.Id}}' "$NODE_OLD_IMAGE") || return 1
        wait_node "$NODE_OLD_PORT" "$id"
        return
    fi
    case "$NODE_RESTORE" in
        managed) compose "$NODE" up -d ;;
        legacy) docker_local compose --project-directory "$NODE" -f "$NODE/docker-compose.yml" up -d ;;
    esac
}

enable_bbr() {
    local path
    for path in /usr/local/lib/sysctl.d/*.conf /run/sysctl.d/*.conf /etc/sysctl.d/*.conf /etc/sysctl.conf; do
        [[ -f $path && $path != /etc/sysctl.d/90-remnanode-standalone.conf ]] || continue
        if grep -Eq '^[[:space:]]*-?(net[./]core[./]default_qdisc|net[./]ipv4[./]tcp_congestion_control)[[:space:]]*=' "$path"; then
            log "BBR/FQ: настройка сохранена без изменений, конфликт в $path"
            return 0
        fi
    done
    if ! modprobe tcp_bbr 2>/dev/null && ! sysctl -n net.ipv4.tcp_available_congestion_control | grep -qw bbr; then
        log 'Предупреждение: BBR недоступен на этом ядре'; return 0
    fi
    if ! modprobe sch_fq 2>/dev/null && ! grep -q '^CONFIG_NET_SCH_FQ=y$' "/boot/config-$(uname -r)" 2>/dev/null; then
        log 'Предупреждение: FQ не подтверждён на этом ядре'; return 0
    fi
    OLD_QDISC=$(sysctl -n net.core.default_qdisc)
    OLD_CC=$(sysctl -n net.ipv4.tcp_congestion_control)
    AFTER_RESTORE+=(restore_bbr)
    write_file /etc/sysctl.d/90-remnanode-standalone.conf 0644 <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
    if ! sysctl -p /etc/sysctl.d/90-remnanode-standalone.conf; then
        log 'Предупреждение: ядро не приняло профиль BBR/FQ'
        return 0
    fi
    if [[ $(sysctl -n net.core.default_qdisc) == fq && $(sysctl -n net.ipv4.tcp_congestion_control) == bbr ]]; then
        log 'BBR/FQ: эффективные настройки подтверждены'
    else
        log 'Предупреждение: эффективные настройки BBR/FQ не подтверждены'
    fi
}
restore_bbr() {
    sysctl -w "net.core.default_qdisc=$OLD_QDISC" "net.ipv4.tcp_congestion_control=$OLD_CC"
}
memory_kib() { awk '/^MemTotal:/ {print $2}' /proc/meminfo; }
free_root_kib() { df -Pk / | awk 'END {print $4}'; }
swap_configured() {
    [[ -n $(swapon --noheadings --show=NAME) ]] ||
        grep -Eq '^[[:space:]]*[^#[:space:]]+[[:space:]]+[^[:space:]]+[[:space:]]+swap([[:space:]]|$)' /etc/fstab ||
        [[ -n $(systemctl list-unit-files --type=swap --no-legend 2>/dev/null || :) ]]
}
swap_plan() {
    local memory free
    memory=$(memory_kib)
    free=$(free_root_kib)
    if [[ ! $memory =~ ^[0-9]+$ || ! $free =~ ^[0-9]+$ ]]; then
        printf 'пропустить (RAM или диск не определены)\n'
    elif (( memory >= 2097152 )); then
        printf 'пропустить (RAM не меньше 2 ГиБ)\n'
    elif swap_configured || [[ -e /swap-remnanode-standalone || -L /swap-remnanode-standalone ]]; then
        printf 'пропустить (swap существует или настроен)\n'
    elif (( free < 2621440 )); then
        printf 'пропустить (недостаточно места с резервом 512 МиБ)\n'
    else
        printf 'создать 2 ГиБ\n'
    fi
}
enable_swap() {
    local file=/swap-remnanode-standalone
    [[ $(swap_plan) == 'создать 2 ГиБ' ]] || return 0
    ROLLBACK+=(undo_swap)
    if ! { install -m 0600 /dev/null "$file" &&
        dd if=/dev/zero of="$file" bs=1M count=2048 status=none &&
        mkswap "$file" >/dev/null && swapon "$file"; }; then
        undo_swap
        log 'Предупреждение: swap не удалось создать на этом VPS. Установка продолжится.'
        return 0
    fi
    { cat /etc/fstab; printf '\n%s none swap sw 0 0\n' "$file"; } > "$TX/fstab.new"
    write_file /etc/fstab 0644 < "$TX/fstab.new"
}
undo_swap() {
    local file=/swap-remnanode-standalone
    if swapon --noheadings --show=NAME | grep -Fx "$file" >/dev/null; then swapoff "$file" || return 1; fi
    rm -f -- "$file"
}
render_fail2ban() {
    cat <<EOF
# Managed by Remnanode Standalone Installer
[sshd]
enabled = true
backend = systemd
maxretry = 5
findtime = 10m
bantime = 1h
bantime.increment = true
bantime.maxtime = 24h
port = $SSH_PORT
EOF
}
fail2ban_ready() {
    cmp -s <(render_fail2ban) /etc/fail2ban/jail.d/remnanode-sshd.local &&
        systemctl is-enabled --quiet fail2ban && fail2ban-client status sshd >/dev/null 2>&1
}
enable_fail2ban() {
    local jail=/etc/fail2ban/jail.d/remnanode-sshd.local old=/etc/fail2ban/jail.d/remnanode-standalone.local
    if [[ -e $jail ]] && ! grep -Fxq '# Managed by Remnanode Standalone Installer' "$jail"; then
        die 'Существует пользовательский remnanode-sshd.local. Файл сохранён без изменений.'
    fi
    if [[ -f $old ]] && [[ $(wc -l < "$old") -eq 4 ]] &&
        grep -Fxq '[sshd]' "$old" && grep -Fxq 'enabled = true' "$old" &&
        grep -Fxq 'backend = systemd' "$old" && grep -Eq '^port = [0-9]+$' "$old"; then
        backup "$old"
        rm -- "$old"
    fi
    write_file "$jail" 0644 < <(render_fail2ban)
    fail2ban-client -t
    systemctl enable --now fail2ban
    fail2ban-client reload
    fail2ban-client status sshd >/dev/null
}
capture_node_exporter() {
    EXPORTER_PREVIOUS=0 EXPORTER_ENABLED=0
    if systemctl is-active --quiet remnanode-node-exporter; then EXPORTER_PREVIOUS=1; fi
    if systemctl is-enabled --quiet remnanode-node-exporter; then EXPORTER_ENABLED=1; fi
    AFTER_RESTORE+=(restore_node_exporter)
}
install_node_exporter() {
    local version=$1 archive checksum
    ensure_packages curl ca-certificates
    archive="node_exporter-${version}.linux-${ARCH}"
    local url="https://github.com/prometheus/node_exporter/releases/download/v$version"
    curl -fsSL --max-time 120 "$url/$archive.tar.gz" -o "$TX/$archive.tar.gz"
    curl -fsSL --max-time 60 "$url/sha256sums.txt" -o "$TX/exporter.sha256"
    checksum=$(awk -v path="$archive.tar.gz" '$2 == path {print $1}' "$TX/exporter.sha256")
    [[ $checksum =~ ^[a-fA-F0-9]{64}$ ]] || die 'Нет SHA-256 для архива Node Exporter'
    (cd "$TX"; printf '%s  %s.tar.gz\n' "$checksum" "$archive" | sha256sum --check --status)
    tar -xOzf "$TX/$archive.tar.gz" "$archive/node_exporter" > "$TX/node_exporter"
    rm -f -- "$TX/$archive.tar.gz"
    if ! id remnanode-exporter >/dev/null 2>&1; then useradd --system --no-create-home --shell /usr/sbin/nologin remnanode-exporter; fi
    capture_node_exporter
    write_file /usr/local/lib/remnanode-standalone/node_exporter 0755 < "$TX/node_exporter"
    local bind=127.0.0.1
    if [[ ${METRICS4:--} != - || ${METRICS6:--} != - ]]; then bind=''; fi
    write_file /etc/systemd/system/remnanode-node-exporter.service 0644 <<EOF
[Unit]
Description=Remnanode Standalone Node Exporter
After=network.target
[Service]
User=remnanode-exporter
ExecStart=/usr/local/lib/remnanode-standalone/node_exporter --web.listen-address=${bind}:9100
Restart=on-failure
NoNewPrivileges=yes
[Install]
WantedBy=multi-user.target
EOF
    if [[ -v BACKED[/etc/systemd/system/remnanode-node-exporter.service] ||
        -v BACKED[/usr/local/lib/remnanode-standalone/node_exporter] ]] || (( ! EXPORTER_PREVIOUS )); then
        systemctl daemon-reload
        systemctl enable remnanode-node-exporter >/dev/null
        systemctl restart remnanode-node-exporter
    fi
    systemctl is-active --quiet remnanode-node-exporter
    curl -fsS --retry 5 --retry-connrefused --max-time 5 http://127.0.0.1:9100/metrics -o /dev/null
}
restore_node_exporter() {
    systemctl daemon-reload
    if (( EXPORTER_ENABLED )); then systemctl enable remnanode-node-exporter; else systemctl disable remnanode-node-exporter 2>/dev/null || :; fi
    if (( EXPORTER_PREVIOUS )); then systemctl restart remnanode-node-exporter; else
        systemctl stop remnanode-node-exporter 2>/dev/null || :
        rm -f -- /etc/systemd/system/multi-user.target.wants/remnanode-node-exporter.service
    fi
}
install_speedtest() {
    local image=$1 ids=$2 interval=$3
    local dir=/opt/remnanode-speedtest
    [[ ! -L $dir ]] || die 'Обнаружена ссылка на каталог Speedtest'
    if [[ -e $dir/compose.yaml ]]; then
        grep -Fxq 'name: remnanode-standalone-speedtest' "$dir/compose.yaml" || die 'Обнаружен чужой Compose Speedtest'
    fi
    if [[ ! -f $dir/compose.yaml ]] && docker_local inspect remnanode-speedtest >/dev/null 2>&1; then die 'Обнаружен чужой контейнер Speedtest'; fi
    SPEED_WAS_RUNNING=0
    if running remnanode-speedtest; then SPEED_WAS_RUNNING=1; fi
    ROLLBACK+=(remove_new_speedtest)
    AFTER_RESTORE+=(restore_speedtest)
    write_file "$dir/compose.yaml" 0644 <<EOF
name: remnanode-standalone-speedtest
services:
  speedtest:
    container_name: remnanode-speedtest
    image: kutovoys/speedtest-exporter@$image
    restart: unless-stopped
    network_mode: host
    environment:
      METRICS_PORT: "9200"
      SERVER_IDS: "$ids"
      UPDATE_INTERVAL: "$interval"
      METRICS_PROTECTED: "false"
    logging:
      driver: local
      options:
        max-size: "20m"
        max-file: "5"
EOF
    compose "$dir" config --quiet
    if ! docker_local image inspect "kutovoys/speedtest-exporter@$image" >/dev/null 2>&1; then compose "$dir" pull; fi
    compose "$dir" up -d
    running remnanode-speedtest
    owned_listener 9200 "$(docker_local inspect -f '{{.State.Pid}}' remnanode-speedtest)"
    curl -q --noproxy '*' -fsS --retry 5 --retry-connrefused --max-time 15 http://127.0.0.1:9200/metrics -o /dev/null
}
remove_new_speedtest() {
    if [[ -v BACKED[/opt/remnanode-speedtest/compose.yaml] && ! -f $TX/opt/remnanode-speedtest/compose.yaml ]]; then
        compose /opt/remnanode-speedtest down
    fi
}
restore_speedtest() {
    if [[ -f /opt/remnanode-speedtest/compose.yaml ]]; then
        if (( SPEED_WAS_RUNNING )); then compose /opt/remnanode-speedtest up -d; else compose /opt/remnanode-speedtest stop; fi
    fi
}
