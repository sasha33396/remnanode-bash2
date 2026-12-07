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
protect_node_configuration() {
    local actual expected=''
    [[ -f $NODE/compose.yaml ]] || return 0
    actual=$(sha256sum "$NODE/compose.yaml" | cut -d' ' -f1)
    if [[ -f $NODE/.standalone-compose.sha256 ]]; then read -r expected < "$NODE/.standalone-compose.sha256"; fi
    [[ $actual == "$expected" ]] || cmp -s "$NODE/compose.yaml" "$BASE/templates/node.yaml" ||
        confirm 'Compose содержит ручные изменения или неизвестного владельца. Сохранить резервную копию и заменить?' ||
        die 'Существующий Compose сохранён'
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
configure_node() {
    local action=$1 version old_port port key old_version before_owner pinned candidate image_id running_pid
    local needs_firewall=1 bbr=0 swap=0 ban=0 monitor=0 speed=0 monitor_version='' speed_image='' speed_ids='' speed_interval=''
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
    version=$(ask 'Версия образа Remnanode' "${old_version:-3.0.0}")
    port=$(ask 'Порт API Remnanode' "${old_port:-2222}")
    valid_tag "$version" && valid_port "$port" || die 'Некорректная версия образа или порт'
    [[ ! $port =~ ^(22|80|443|9100|9200|9443)$ ]] || die 'Порт API совпадает со служебным портом'
    before_owner=$(docker_local inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' remnanode 2>/dev/null || :)
    if listening "$port"; then
        running_pid=$(docker_local inspect -f '{{.State.Pid}}' remnanode 2>/dev/null || :)
        [[ $before_owner == "$NODE" && $port == "$old_port" ]] && owned_listener "$port" "$running_pid" ||
            die "TCP/$port занят другим процессом или владелец не подтверждён"
    fi
    if [[ $action == update && $port == "$old_port" && $(profile_value API_PORT) == "$port" ]] &&
        verify_live_guard && verify_live_ufw &&
        ufw status | grep -Fx 'Status: active' >/dev/null; then
        needs_firewall=0
    fi
    if (( needs_firewall )); then collect_firewall "$port"; fi
    if [[ $action == install ]]; then
        if default_yes 'Включить BBR/FQ при поддержке ядром?'; then bbr=1
        elif [[ -f /etc/sysctl.d/90-remnanode-standalone.conf ]] && confirm 'Удалить собственный профиль BBR/FQ?'; then bbr=2
        fi
        if confirm 'Создать swap 2 ГБ, если его нет?'; then swap=1; fi
        if confirm 'Настроить Fail2Ban для sshd?'; then ban=1; fi
        if confirm 'Установить Node Exporter?'; then
            monitor=1
            monitor_version=$(ask 'Версия Node Exporter' '1.8.2')
            valid_tag "$monitor_version" || die 'Некорректная версия экспортера'
        fi
        if confirm 'Установить Speedtest Exporter?'; then
            speed=1
            speed_image=$(ask 'Digest образа kutovoys/speedtest-exporter (sha256:…)' '')
            [[ $speed_image =~ ^sha256:[a-f0-9]{64}$ ]] || die 'Для Speedtest нужен закреплённый digest'
            speed_ids=$(ask 'ID серверов через запятую' '32983')
            speed_interval=$(ask 'Интервал в минутах' '60')
            [[ $speed_ids =~ ^[0-9]+(,[0-9]+)*$ && $speed_interval =~ ^[1-9][0-9]{0,5}$ ]] || die 'Некорректные параметры Speedtest'
            SPEED_REMOTE=0
            if confirm 'Разрешить доверенным IP мониторинга удалённый доступ к Speedtest?'; then
                [[ ${METRICS4:--} != - || ${METRICS6:--} != - ]] ||
                    die 'Для удалённого опроса укажите доверенный IP мониторинга'
                SPEED_REMOTE=1
            fi
        fi
    fi
    log "План: Remnanode $version, API $port, Firewall=$needs_firewall BBR=$bbr swap=$swap Fail2Ban=$ban Node Exporter=$monitor Speedtest=$speed"
    confirm 'Применить план и обновить принадлежащую установщику конфигурацию?' || return 0
    protect_node_configuration
    key=$(saved_node_key)
    if (( LEGACY_NODE )); then
        key=$(docker_local inspect -f '{{range .Config.Env}}{{println .}}{{end}}' remnanode | sed -n 's/^SECRET_KEY=//p')
    fi
    if [[ -z $key ]] || confirm 'Заменить существующий SECRET_KEY?'; then key=$(secret SECRET_KEY); fi
    [[ -n $key && $key != *[[:cntrl:]]* && $key != *"'"* && $key != *'\'* ]] ||
        die 'SECRET_KEY должен быть непустым и содержать только однострочные данные без кавычки и обратной косой черты'
    start_transaction
    PREVIOUS_API_PORT=${old_port:-$port}
    PREVIOUS_PANEL4=$(profile_value PANEL4)
    PREVIOUS_PANEL6=$(profile_value PANEL6)
    [[ -z $PREVIOUS_PANEL4 || $PREVIOUS_PANEL4 == - ]] || valid_ip "$PREVIOUS_PANEL4" || die 'Повреждён исходный профиль IPv4'
    [[ -z $PREVIOUS_PANEL6 || $PREVIOUS_PANEL6 == - ]] || valid_ip "$PREVIOUS_PANEL6" || die 'Повреждён исходный профиль IPv6'
    if running remnanode-speedtest &&
        [[ $(docker_local inspect -f '{{.HostConfig.NetworkMode}}' remnanode-speedtest) != host ]]; then
        die 'Остановите старую bridge-версию Speedtest перед обновлением firewall'
    fi
    if (( needs_firewall )); then apply_firewall "$ban"; fi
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
    if (( needs_firewall )) && [[ $PREVIOUS_API_PORT != "$port" ]]; then
        log "Порты $PREVIOUS_API_PORT и $port временно ограничены адресами панели."
        confirm "Подтвердите доступ панели на TCP/$port. Закрыть старый порт?" || die 'Доступ панели не подтверждён'
        finalize_api_firewall
    fi
    configure_node_logrotate
    if (( bbr == 1 )); then enable_bbr; elif (( bbr == 2 )); then disable_bbr; fi
    if (( swap )); then enable_swap; fi
    if (( monitor )); then install_node_exporter "$monitor_version"; fi
    if (( speed )); then install_speedtest "$speed_image" "$speed_ids" "$speed_interval"; fi
    commit_transaction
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
    for path in /usr/lib/sysctl.d/*.conf /usr/local/lib/sysctl.d/*.conf /run/sysctl.d/*.conf /etc/sysctl.d/*.conf /etc/sysctl.conf; do
        [[ -f $path && $path != /etc/sysctl.d/90-remnanode-standalone.conf ]] || continue
        if grep -Eq '^[[:space:]]*-?(net[./]core[./]default_qdisc|net[./]ipv4[./]tcp_congestion_control)[[:space:]]*=' "$path"; then
            log "BBR/FQ: настройка сохранена без изменений, конфликт в $path"
            return 0
        fi
    done
    if ! modprobe tcp_bbr 2>/dev/null && ! sysctl -n net.ipv4.tcp_available_congestion_control | grep -qw bbr; then
        log 'BBR недоступен на этом ядре'; return 0
    fi
    if ! modprobe sch_fq 2>/dev/null && ! grep -q '^CONFIG_NET_SCH_FQ=y$' "/boot/config-$(uname -r)" 2>/dev/null; then
        log 'FQ не подтверждён на этом ядре'; return 0
    fi
    OLD_QDISC=$(sysctl -n net.core.default_qdisc)
    OLD_CC=$(sysctl -n net.ipv4.tcp_congestion_control)
    AFTER_RESTORE+=(restore_bbr)
    write_file /etc/sysctl.d/90-remnanode-standalone.conf 0644 <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
    sysctl -p /etc/sysctl.d/90-remnanode-standalone.conf
    [[ $(sysctl -n net.core.default_qdisc) == fq && $(sysctl -n net.ipv4.tcp_congestion_control) == bbr ]] ||
        die 'BBR/FQ не подтверждены'
}
disable_bbr() {
    local path=/etc/sysctl.d/90-remnanode-standalone.conf
    backup "$path"
    rm -- "$path"
    log 'Профиль BBR/FQ удалён. Системные параметры вернутся к системному профилю при следующей загрузке.'
}
restore_bbr() {
    sysctl -w "net.core.default_qdisc=$OLD_QDISC" "net.ipv4.tcp_congestion_control=$OLD_CC"
}
enable_swap() {
    local file=/swap-remnanode-standalone
    if [[ -n $(swapon --noheadings --show=NAME) ]] ||
        grep -Eq '^[[:space:]]*[^#[:space:]]+[[:space:]]+[^[:space:]]+[[:space:]]+swap([[:space:]]|$)' /etc/fstab; then
        log 'Swap уже существует или настроен'; return 0
    fi
    [[ ! -e $file && ! -L $file ]] || die "Уже существует $file"
    [[ $(df -Pk / | awk 'END {print $4}') -gt 2621440 ]] || die 'Недостаточно места для swap 2 ГБ'
    ROLLBACK+=(undo_swap)
    install -m 0600 /dev/null "$file"
    dd if=/dev/zero of="$file" bs=1M count=2048 status=none
    mkswap "$file" >/dev/null
    swapon "$file"
    { cat /etc/fstab; printf '\n%s none swap sw 0 0\n' "$file"; } > "$TX/fstab.new"
    write_file /etc/fstab 0644 < "$TX/fstab.new"
}
undo_swap() {
    local file=/swap-remnanode-standalone
    if swapon --noheadings --show=NAME | grep -Fx "$file" >/dev/null; then swapoff "$file" || return 1; fi
    rm -f -- "$file"
}
enable_fail2ban() {
    ensure_packages fail2ban python3-systemd
    if [[ ! -v NETWORK_BACKED[/etc/fail2ban/jail.d/remnanode-standalone.local] ]]; then AFTER_RESTORE+=(restore_fail2ban); fi
    write_file /etc/fail2ban/jail.d/remnanode-standalone.local 0644 <<EOF
[sshd]
enabled = true
backend = systemd
port = ${SSH_PORT:-$(profile_value SSH_PORT)}
EOF
    fail2ban-client -t
    systemctl enable --now fail2ban
    fail2ban-client reload
    fail2ban-client status sshd >/dev/null
    fail2ban-client set sshd addignoreip "$SSH_SOURCE" >/dev/null
}
restore_fail2ban() { fail2ban-client reload; }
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
    EXPORTER_PREVIOUS=0
    if systemctl is-active --quiet remnanode-node-exporter; then EXPORTER_PREVIOUS=1; fi
    AFTER_RESTORE+=(restore_node_exporter)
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
    if [[ -f /opt/remnanode-speedtest/compose.yaml ]]; then compose /opt/remnanode-speedtest up -d; fi
}
