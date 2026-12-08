#!/usr/bin/env bash
# shellcheck shell=bash

GUARD=/etc/remnanode-standalone/guard.nft
GUARD_UNIT=remnanode-smtp-guard.service
GUARD_TABLE=remnanode_standalone
PROFILE=/etc/remnanode-installer/config.env
LEGACY_PROFILE=/etc/remnanode-standalone/firewall.env
HISTORICAL_NETS='178.162.203.0/24, 45.159.79.0/24, 85.17.155.0/24, 185.221.222.0/24, 89.150.57.0/24, 46.165.199.0/24, 178.162.202.0/24, 85.17.70.0/24, 64.62.203.0/24'
GUARD_CHECKSUM=/etc/remnanode-standalone/guard.sha256
UFW_CHECKSUM=/etc/remnanode-standalone/ufw.sha256

ssh_listener() {
    local port=$1 sockets state listen
    sockets=$(ss -H -ltnp "sport = :$port") || return 1
    if [[ $sockets == *'("sshd"'* || $sockets == *'("sshd-session"'* ]]; then return 0; fi
    [[ $sockets == *'("systemd",pid=1,'* ]] || return 1
    state=$(systemctl show -p ActiveState --value ssh.socket)
    listen=$(systemctl show -p Listen --value ssh.socket)
    [[ $state == active && $listen =~ :$port[[:space:]]+\(Stream\) ]]
}
firewall_lock() {
    install -d -m 0700 "$STATE"
    exec 8>"$STATE/firewall.lock"
    flock -x 8
}
firewall_unlock() { exec 8>&-; }
guard_checksum() {
    nft -s list table inet "$GUARD_TABLE" | sha256sum | cut -d' ' -f1
}
verify_live_guard() {
    [[ -s $GUARD_CHECKSUM ]] && [[ $(guard_checksum) == "$(cat "$GUARD_CHECKSUM")" ]]
}
ufw_checksum() {
    { ufw status numbered && sha256sum /etc/ufw/before.rules /etc/ufw/before6.rules /etc/default/ufw; } |
        sha256sum | cut -d' ' -f1
}
verify_live_ufw() {
    [[ -s $UFW_CHECKSUM ]] && [[ $(ufw_checksum) == "$(cat "$UFW_CHECKSUM")" ]]
}

profile_value() {
    local file=$PROFILE
    [[ -f $file ]] || file=$LEGACY_PROFILE
    [[ ! -f $file ]] || sed -n "s/^$1=//p" "$file"
}
valid_ip() {
    python3 -c 'import ipaddress,sys; ipaddress.ip_address(sys.argv[1]); assert "%" not in sys.argv[1]' "$1" 2>/dev/null
}
collect_firewall() {
    local wanted_port=${1:-} mode=${2:-interactive} previous ssh_connection_port='' default_ssh
    previous=$(profile_value API_PORT)
    if [[ -n ${SSH_CONNECTION:-} ]]; then
        read -r _ _ _ ssh_connection_port <<< "$SSH_CONNECTION"
        valid_port "$ssh_connection_port" || die 'Не удалось определить порт из SSH_CONNECTION'
    fi
    default_ssh=${ssh_connection_port:-$(profile_value SSH_PORT)}
    if [[ -z $default_ssh ]]; then
        default_ssh=$(ss -H -ltnp | awk '/\("(sshd|sshd-session)"/ {sub(/^.*:/, "", $4); print $4}' | sort -u)
        if ! valid_port "$default_ssh"; then default_ssh=22; fi
    fi
    SSH_PORT=$default_ssh
    if [[ $mode == interactive ]]; then SSH_PORT=$(ask 'Фактический порт SSH' "$default_ssh"); fi
    if [[ -z $wanted_port ]] && running remnanode; then
        wanted_port=$(docker_local inspect -f '{{range .Config.Env}}{{println .}}{{end}}' remnanode | sed -n 's/^NODE_PORT=//p')
        valid_port "$wanted_port" || die 'Не удалось определить порт запущенного Remnanode'
        log "Firewall будет использовать TCP/$wanted_port запущенной ноды"
    elif [[ -z $wanted_port && -f $NODE/node.env ]]; then
        wanted_port=$(node_value NODE_PORT)
        valid_port "$wanted_port" || die 'Не удалось прочитать порт установленной ноды'
    fi
    API_PORT=${wanted_port:-$(ask 'Порт API Remnanode' "${previous:-2222}")}
    PANEL4=$(profile_value PANEL4)
    UDP=$(profile_value UDP)
    if [[ $mode == interactive ]]; then
        PANEL4=$(ask 'IPv4 панели Remnawave' "${PANEL4:--}")
        UDP=$(ask_flag 'Открыть UDP 443 для Hysteria2?' "${UDP:-0}")
    fi
    PANEL6=- METRICS6=- HTTP=1 DENYLIST=0 SMTP=1
    UDP=${UDP:-0}
    valid_port "$SSH_PORT" && valid_port "$API_PORT" || die 'Некорректный порт SSH или API'
    [[ $API_PORT != "$SSH_PORT" && ! $API_PORT =~ ^(80|443|9100|9200|9443)$ ]] ||
        die 'Порт API совпадает со служебным портом'
    [[ ! $SSH_PORT =~ ^(80|443|9100|9200|9443)$ ]] || die 'Порт SSH совпадает со служебным портом'
    if [[ -n $ssh_connection_port ]]; then
        [[ $SSH_PORT == "$ssh_connection_port" ]] || die 'SSH-порт должен совпасть с текущим подключением'
    fi
    ssh_listener "$SSH_PORT" || die 'Нет подтверждённого слушателя SSH на указанном порту'
    [[ $PANEL4 != *:* ]] && valid_ip "$PANEL4" || die 'Требуется IPv4 панели'
    [[ $UDP =~ ^[01]$ ]] || die 'Некорректная настройка UDP 443'
    log "Firewall: SSH $SSH_PORT от любых IPv4/IPv6; API $API_PORT от $PANEL4; TCP 80/443 публичны; UDP 443=$UDP"
    log "Метрики: IPv4=${METRICS4:--} (— означает локально); Node Exporter=${MONITOR_NODE:-0}; Speedtest=${MONITOR_SPEED:-0}"
    log 'TCP/9443 только на loopback, SMTP Guard включён, исторический denylist отключён.'
}

docker_backend() {
    local value binary
    if ! docker_local info >/dev/null 2>&1; then
        log 'Docker не запущен. Защитные nft hooks не зависят от backend Docker'
        return
    fi
    value=$(docker_local info --format '{{json .FirewallBackend}}' 2>/dev/null || :)
    if [[ $value == '"nftables"' ]] || nft list table ip docker-bridges >/dev/null 2>&1 ||
        nft list table ip6 docker-bridges >/dev/null 2>&1; then
        log 'Docker firewall: nftables'
    else
        for binary in iptables ip6tables iptables-legacy ip6tables-legacy iptables-nft ip6tables-nft; do
            if "$binary" -w 2 -S DOCKER-USER >/dev/null 2>&1; then
                log "Docker firewall: $("$binary" --version)"
                return
            fi
        done
        if [[ $value == '"iptables"' ]]; then
            log 'Docker firewall: iptables, активные bridge-цепочки не обнаружены'
        else
            log 'Docker firewall: активные bridge-цепочки не обнаружены'
        fi
    fi
}
render_guard() {
    local family ip panel metrics old_panel
    cat <<EOF
add table inet $GUARD_TABLE
delete table inet $GUARD_TABLE
table inet $GUARD_TABLE {
  chain input {
    type filter hook input priority -10; policy accept;
    iifname "lo" accept
EOF
    if (( DENYLIST )); then
        printf '    ip saddr { %s } counter drop\n' "$HISTORICAL_NETS"
    fi
    printf '    tcp dport 9443 counter drop\n'
    for family in 4 6; do
        if [[ $family == 4 ]]; then ip=ip; panel=$PANEL4; metrics=$METRICS4; old_panel=${PREVIOUS_PANEL4:-$PANEL4}
        else ip=ip6; panel=$PANEL6; metrics=$METRICS6; old_panel=${PREVIOUS_PANEL6:-$PANEL6}; fi
        printf '    meta nfproto ipv%s tcp dport %s ' "$family" "$API_PORT"
        [[ $panel == - ]] || printf '%s saddr != %s ' "$ip" "$panel"
        printf 'counter drop\n'
        if [[ ${PREVIOUS_API_PORT:-$API_PORT} != "$API_PORT" ]]; then
            printf '    meta nfproto ipv%s tcp dport %s ' "$family" "$PREVIOUS_API_PORT"
            [[ $old_panel == - ]] || printf '%s saddr != %s ' "$ip" "$old_panel"
            printf 'counter drop\n'
        fi
        printf '    meta nfproto ipv%s tcp dport 9100 ' "$family"
        if [[ ${MONITOR_NODE:-1} == 1 && $metrics != - ]]; then printf '%s saddr != %s ' "$ip" "$metrics"; fi
        printf 'counter drop\n'
        printf '    meta nfproto ipv%s tcp dport 9200 ' "$family"
        if [[ ${SPEED_REMOTE:-0} == 1 && $metrics != - ]]; then printf '%s saddr != %s ' "$ip" "$metrics"; fi
        printf 'counter drop\n'
    done
    cat <<'EOF'
  }
  chain output {
    type filter hook output priority -10; policy accept;
EOF
    if (( SMTP )); then printf '    tcp dport 25 counter drop\n'; fi
    if (( DENYLIST )); then printf '    ip daddr { %s } counter drop\n' "$HISTORICAL_NETS"; fi
    cat <<'EOF'
  }
  chain forward {
    type filter hook forward priority -10; policy accept;
EOF
    if (( SMTP )); then printf '    tcp dport 25 counter drop\n'; fi
    if (( DENYLIST )); then printf '    ip saddr { %s } counter drop\n    ip daddr { %s } counter drop\n' "$HISTORICAL_NETS" "$HISTORICAL_NETS"; fi
    printf '  }\n}\n'
}
foreign_firewall_rules() {
    ufw show added | awk '/^ufw (allow|deny|reject|limit|route|insert|prepend)/ && !/comment .?rns-v2-/'
}
apply_firewall() {
    local ban=${1:-0} active=0 preset=0 foreign checksum
    ensure_packages ufw nftables
    if (( ban )); then ensure_packages fail2ban python3-systemd; fi
    docker_backend
    firewall_lock
    foreign=$(foreign_firewall_rules | sort)
    FOREIGN_UFW=$foreign
    if [[ -n $foreign ]]; then
        printf 'Проверьте сторонние правила UFW:\n%s\n' "$foreign"
        verify_foreign_ufw "$foreign" || die 'Сторонние правила могут перекрыть управляемые порты. Согласуйте их через консоль.'
    fi
    if ufw status | grep -Fx 'Status: active' >/dev/null; then active=1; fi
    if (( ! active )) && [[ -z $foreign && ! -f $PROFILE ]]; then preset=1; fi
    if nft list table inet "$GUARD_TABLE" >/dev/null 2>&1 && [[ ! -f $GUARD ]]; then
        die 'Одноимённая nftables-таблица уже существует'
    fi
    case "$(sed -n 's/^IPV6=//p' /etc/default/ufw)" in
        yes) ;;
        *) die 'Включите поддержку IPv6 в UFW через консоль перед применением схемы' ;;
    esac
    render_guard > "$TX/candidate.nft"
    if (( active )) && { (( ! ban )) || fail2ban_ready; } && cmp -s "$TX/candidate.nft" "$GUARD" &&
        cmp -s <(render_firewall_profile) "$PROFILE" && verify_live_guard && verify_live_ufw; then
        firewall_unlock
        log 'Firewall уже соответствует проверенной конфигурации'
        return 0
    fi
    nft -c -f "$TX/candidate.nft"
    snapshot_firewall "$active" "$foreign"
    AFTER_RESTORE+=(restore_firewall)
    write_file "$GUARD" 0600 < "$TX/candidate.nft"
    write_file "/etc/systemd/system/$GUARD_UNIT" 0644 <<EOF
[Unit]
Description=Remnanode Standalone managed network guard
After=local-fs.target nftables.service ufw.service
Before=docker.service remnanode-node-exporter.service
PartOf=nftables.service
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f $GUARD
ExecReload=/usr/sbin/nft -f $GUARD
[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable "$GUARD_UNIT" >/dev/null
    systemctl reload-or-restart "$GUARD_UNIT"
    checksum=$(guard_checksum)
    write_file "$GUARD_CHECKSUM" 0600 <<< "$checksum"
    verify_live_guard || die 'Фактические правила nftables не подтверждены'
    if (( preset )); then
        ufw default deny incoming
        ufw default allow outgoing
    fi
    apply_ufw_rules
    [[ $(foreign_firewall_rules | sort) == "$foreign" ]] ||
        die 'При применении изменилось существующее правило UFW'
    checksum=$(ufw_checksum)
    write_file "$UFW_CHECKSUM" 0600 <<< "$checksum"
    write_firewall_profile
    if (( ban )); then enable_fail2ban; fi
    firewall_unlock
}

verify_foreign_ufw() {
    local line port source scoped='^ufw (allow|deny|reject|limit) ([0-9]+)(/(tcp|udp))?$'
    while IFS= read -r line; do
        [[ -n $line ]] || continue
        line=${line%% comment *}
        case "$line" in
            "ufw allow $SSH_PORT"|"ufw allow $SSH_PORT/tcp"|"ufw allow 80"|"ufw allow 80/tcp"|"ufw allow 443/tcp") continue ;;
            'ufw allow OpenSSH') if [[ $SSH_PORT == 22 ]]; then continue; fi ;;
            'ufw allow 443'|'ufw allow 443/udp')
                if (( UDP )); then continue; fi
                log 'UFW уже разрешает UDP/443. Если Hysteria2 не нужен, сохраните TCP/443 и удалите только общее разрешение 443 или 443/udp.'
                return 1 ;;
        esac
        # Reuse an existing exact panel rule, never relabel it as managed.
        for source in "$PANEL4" "$PANEL6"; do
            [[ $source != - ]] || continue
            if [[ $line == "ufw allow from $source to any port $API_PORT proto tcp" ]]; then continue 2; fi
        done
        [[ $line =~ $scoped ]] || return 1
        port=${BASH_REMATCH[2]}
        case "$port" in
            "$SSH_PORT"|"$API_PORT"|"${PREVIOUS_API_PORT:-$API_PORT}"|80|443|9100|9200|9443) return 1 ;;
        esac
    done <<< "$1"
}
foreign_allows() {
    local line
    while IFS= read -r line; do
        if [[ ${line%% comment *} == "ufw allow $1" ]]; then return 0; fi
    done <<< "${FOREIGN_UFW:-}"
    return 1
}

apply_ufw_rules() {
    local numbers number source port ssh_marker ssh6_marker status
    ssh_marker="rns-v2-ssh-$SSH_PORT-ipv4"
    ssh6_marker="rns-v2-ssh-$SSH_PORT-ipv6"
    if ! foreign_allows "$SSH_PORT" && ! foreign_allows "$SSH_PORT/tcp" &&
        ! { [[ $SSH_PORT == 22 ]] && foreign_allows OpenSSH; }; then
        ufw prepend allow from 0.0.0.0/0 to any port "$SSH_PORT" proto tcp comment "$ssh_marker"
        ufw prepend allow from ::/0 to any port "$SSH_PORT" proto tcp comment "$ssh6_marker"
    fi
    ufw --force enable
    status=$(ufw status numbered)
    if ! awk -v port="$SSH_PORT/tcp" -v bare="$SSH_PORT" -v openssh="$([[ $SSH_PORT == 22 ]] && printf OpenSSH || :)" '
        { sub(/^\[[[:space:]]*[0-9]+\][[:space:]]*/, "") }
        $1 == port || $1 == bare || (openssh != "" && $1 == openssh) {
            sub(/[[:space:]]+#.*$/, "")
            if ($0 ~ /^[^ ]+[[:space:]]+ALLOW IN[[:space:]]+Anywhere[[:space:]]*$/) ipv4=1
            if ($0 ~ /^[^ ]+[[:space:]]+\(v6\)[[:space:]]+ALLOW IN[[:space:]]+Anywhere \(v6\)[[:space:]]*$/) ipv6=1
        }
        END { exit !(ipv4 && ipv6) }' <<< "$status"; then
        die 'Разрешающие правила SSH для IPv4 и IPv6 не найдены'
    fi
    numbers=$(printf '%s\n' "$status" | awk -v keep="# $ssh_marker" -v keep6="# $ssh6_marker" '
        /# rns-v2-(api|tcp443|udp443|http|metrics-[0-9]+|deny-|ssh[- ]|ssh$)/ && index($0,keep)==0 && index($0,keep6)==0 {
            sub(/^\[[[:space:]]*/, "", $0); sub(/\].*$/, "", $0); if ($0 ~ /^[0-9]+$/) print
        }' | sort -rn)
    while IFS= read -r number; do
        [[ -z $number ]] || ufw --force delete "$number"
    done <<< "$numbers"
    foreign_allows 443 || foreign_allows 443/tcp || ufw allow 443/tcp comment rns-v2-tcp443
    if (( UDP )); then foreign_allows 443 || foreign_allows 443/udp || ufw allow 443/udp comment rns-v2-udp443; fi
    foreign_allows 80 || foreign_allows 80/tcp || ufw allow 80/tcp comment rns-v2-http
    for source in "$PANEL4" "$PANEL6"; do
        [[ $source != - ]] || continue
        foreign_allows "from $source to any port $API_PORT proto tcp" ||
            ufw allow from "$source" to any port "$API_PORT" proto tcp comment rns-v2-api
    done
    if [[ ${PREVIOUS_API_PORT:-$API_PORT} != "$API_PORT" ]]; then
        for source in "${PREVIOUS_PANEL4:-$PANEL4}" "${PREVIOUS_PANEL6:-$PANEL6}"; do
            [[ $source == - ]] || ufw allow from "$source" to any port "$PREVIOUS_API_PORT" proto tcp comment rns-v2-api
        done
    fi
    for source in "$METRICS4" "$METRICS6"; do
        [[ $source != - ]] || continue
        if (( MONITOR_NODE )); then ufw allow from "$source" to any port 9100 proto tcp comment rns-v2-metrics-9100; fi
        if (( SPEED_REMOTE )); then ufw allow from "$source" to any port 9200 proto tcp comment rns-v2-metrics-9200; fi
    done
    for port in "$API_PORT" 9100 9200 9443; do
        ufw deny "$port/tcp" comment "rns-v2-deny-$port"
    done
    if [[ ${PREVIOUS_API_PORT:-$API_PORT} != "$API_PORT" ]]; then
        ufw deny "$PREVIOUS_API_PORT/tcp" comment "rns-v2-deny-$PREVIOUS_API_PORT"
    fi
    ufw status | grep -Fx 'Status: active'
}

write_firewall_profile() {
    write_file "$PROFILE" 0600 < <(render_firewall_profile)
}
render_firewall_profile() {
    local active_port=${PREVIOUS_API_PORT:-$API_PORT} pending=''
    if [[ $active_port != "$API_PORT" ]]; then pending=$API_PORT; fi
    cat <<EOF
SSH_PORT=$SSH_PORT
SSH_IPV4=any
SSH_IPV6=any
NODE_VERSION=${INSTALLER_VERSION:-latest}
API_PORT=$active_port
PENDING_API_PORT=$pending
PANEL4=$PANEL4
PANEL6=$PANEL6
METRICS4=$METRICS4
METRICS6=$METRICS6
HTTP=$HTTP
UDP=$UDP
DENYLIST=$DENYLIST
SMTP=$SMTP
SPEED_REMOTE=$SPEED_REMOTE
NODE_EXPORTER=$MONITOR_NODE
SPEEDTEST_EXPORTER=$MONITOR_SPEED
SPEEDTEST_DIGEST=${SPEED_IMAGE:-}
EOF
}

finalize_api_firewall() {
    local number numbers checksum
    firewall_lock
    numbers=$(ufw status numbered | awk -v port="$PREVIOUS_API_PORT/tcp" '
        /# rns-v2-(api|deny-[0-9]+)[[:space:]]*$/ && index($0, "] " port " ") {
            sub(/^\[[[:space:]]*/, "", $0); sub(/\].*$/, "", $0); print
        }' | sort -rn)
    while IFS= read -r number; do
        [[ -z $number ]] || ufw --force delete "$number"
    done <<< "$numbers"
    PREVIOUS_API_PORT=$API_PORT
    render_guard > "$TX/final.nft"
    nft -c -f "$TX/final.nft"
    write_file "$GUARD" 0600 < "$TX/final.nft"
    systemctl reload "$GUARD_UNIT"
    checksum=$(guard_checksum)
    write_file "$GUARD_CHECKSUM" 0600 <<< "$checksum"
    checksum=$(ufw_checksum)
    write_file "$UFW_CHECKSUM" 0600 <<< "$checksum"
    write_firewall_profile
    verify_live_guard || die 'Не удалось закрыть старый порт API'
    firewall_unlock
}

snapshot_firewall() {
    local active=$1 foreign=$2 path enabled=0
    for path in /etc/ufw/user.rules /etc/ufw/user6.rules /etc/ufw/ufw.conf /etc/default/ufw \
        "$GUARD" "$GUARD_CHECKSUM" "$UFW_CHECKSUM" "$PROFILE" "/etc/systemd/system/$GUARD_UNIT" \
        /etc/fail2ban/jail.d/remnanode-standalone.local /etc/fail2ban/jail.d/remnanode-sshd.local; do
        [[ ! -L $path && ( ! -e $path || -f $path ) ]] || die "Небезопасный путь firewall: $path"
        if [[ -f $path ]]; then
            mkdir -p "$TX${path%/*}"
            copy_verified "$path" "$TX$path" || die "Не создан снимок $path"
        fi
        NETWORK_BACKED["$path"]=1
    done
    if nft list table inet "$GUARD_TABLE" > "$TX/old.nft" 2>/dev/null; then :; else
        : > "$TX/old.nft"
    fi
    if systemctl is-enabled --quiet "$GUARD_UNIT"; then enabled=1; fi
    local jail_enabled=0 jail_active=0
    if systemctl is-enabled --quiet fail2ban; then jail_enabled=1; fi
    if systemctl is-active --quiet fail2ban; then jail_active=1; fi
    printf '%s\n' "$foreign" > "$TX/foreign.ufw"
    cat > "$TX/restore-firewall.sh" <<EOF
#!/bin/bash
set -uo pipefail
export LC_ALL=C
umask 077
exec 8>'$STATE/firewall.lock'
flock -x 8 || exit 1
failed=0
restore_file() {
    local target=\$1 copy
    if [[ -f '$TX'"\$target" ]]; then
        copy=\$(mktemp "\${target%/*}/.rollback.XXXXXXXX") || return 1
        cp -a -- '$TX'"\$target" "\$copy" && cmp -s '$TX'"\$target" "\$copy" && mv -fT "\$copy" "\$target" || {
            rm -f -- "\$copy"
            return 1
        }
    else
        rm -f -- "\$target"
    fi
}
if foreign=\$(ufw show added | awk '/^ufw (allow|deny|reject|limit|route|insert|prepend)/ && !/comment .?rns-v2-/' | sort) &&
    [[ "\$foreign" == "\$(cat '$TX/foreign.ufw')" ]]; then
    for target in /etc/ufw/user.rules /etc/ufw/user6.rules /etc/ufw/ufw.conf /etc/default/ufw; do
        restore_file "\$target" || failed=1
    done
    if [[ '$active' == 1 ]]; then ufw --force enable && ufw reload || failed=1
    else ufw --force disable || failed=1; fi
else
    printf '%s\n' 'UFW изменён другим процессом. Снимок не перезаписан; нужен доступ через консоль.' >&2
    failed=1
fi
temp=\$(mktemp) || exit 1
trap 'rm -f -- "\$temp"' EXIT
{ printf 'add table inet %s\ndelete table inet %s\n' '$GUARD_TABLE' '$GUARD_TABLE'; cat '$TX/old.nft'; } > "\$temp"
nft -f "\$temp" || failed=1
if [[ '$enabled' == 0 ]]; then systemctl disable --now '$GUARD_UNIT' >/dev/null 2>&1 || :; fi
for target in '$GUARD' '$GUARD_CHECKSUM' '$UFW_CHECKSUM' '/etc/systemd/system/$GUARD_UNIT' '$PROFILE' /etc/fail2ban/jail.d/remnanode-standalone.local /etc/fail2ban/jail.d/remnanode-sshd.local; do
    restore_file "\$target" || failed=1
done
if [[ '$jail_active' == 1 ]]; then fail2ban-client reload >/dev/null || failed=1
elif systemctl is-active --quiet fail2ban; then systemctl stop fail2ban || failed=1; fi
if [[ '$jail_enabled' == 0 ]] && systemctl is-enabled --quiet fail2ban; then systemctl disable fail2ban || failed=1; fi
systemctl daemon-reload || failed=1
exit "\$failed"
EOF
}

restore_firewall() {
    firewall_unlock
    /bin/bash "$TX/restore-firewall.sh"
}
