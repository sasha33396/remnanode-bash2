#!/usr/bin/env bash
# shellcheck shell=bash

valid_domain() {
    local re='^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?$'
    [[ ${#1} -le 253 && $1 =~ $re ]]
}
validate_pem() {
    local chain=$1 key=$2 domain=$3 work=$4 trust=${5:-/etc/ssl/certs/ca-certificates.crt} cert_public key_public
    openssl x509 -in "$chain" -out "$work/leaf.pem" 2>/dev/null || die 'Не удалось прочитать сертификат'
    openssl x509 -in "$work/leaf.pem" -noout -ext subjectAltName | grep -q 'DNS:' || die 'Нет DNS SAN'
    awk '/-----BEGIN CERTIFICATE-----/{count++} count>1 {print}' "$chain" > "$work/intermediates.pem"
    local -a verify=(openssl verify -purpose sslserver -verify_hostname "$domain" -CAfile "$trust")
    if [[ -s $work/intermediates.pem ]]; then verify+=(-untrusted "$work/intermediates.pem"); fi
    "${verify[@]}" "$work/leaf.pem" >/dev/null 2>&1 || die 'Цепочка, срок или имя сертификата не прошли проверку'
    cert_public=$(openssl x509 -in "$work/leaf.pem" -noout -pubkey) || die 'Не удалось прочитать публичный ключ'
    key_public=$(openssl pkey -in "$key" -passin pass: -pubout 2>/dev/null) || die 'Нужен читаемый приватный ключ без пароля'
    [[ $key_public == "$cert_public" ]] || die 'Ключ и сертификат не совпадают'
}
dns_answers() {
    local answer
    answer=$(dig -r +time=3 +tries=2 +noall +comments +answer "$1." "$2") || return 1
    [[ $answer == *'status: NOERROR,'* || $answer == *'status: NXDOMAIN,'* ]] || return 1
    printf '%s\n' "$answer"
}
discover_acme_zone() {
    local domain=$1 challenge answer candidate
    challenge="_acme-challenge.$domain"
    answer=$(dns_answers "$challenge" SOA) || return 1
    if awk '$4=="CNAME" || $4=="DNAME" || $4=="SOA" {found=1} END{exit !found}' <<< "$answer"; then
        log 'DNS-01 с CNAME или отдельной делегированной зоной challenge не поддерживается' >&2
        return 1
    fi
    answer=$(dns_answers "$challenge" CNAME) || return 1
    if awk '$4=="CNAME" || $4=="DNAME" {found=1} END{exit !found}' <<< "$answer"; then
        log 'DNS-01 с CNAME или DNAME challenge не поддерживается' >&2
        return 1
    fi
    candidate=$domain
    while [[ $candidate == *.* ]]; do
        answer=$(dns_answers "$candidate" SOA) || return 1
        if awk -v zone="$candidate." 'tolower($1)==zone && $4=="SOA" {found=1} END{exit !found}' <<< "$answer"; then
            printf '%s\n' "$candidate"
            return 0
        fi
        candidate=${candidate#*.}
    done
    return 1
}
release_health() {
    local directory=$1 domain fingerprint=''
    domain=$(sed -n 's/^SNI_DOMAIN=//p' "$directory/caddy.env")
    valid_domain "$domain" || return 1
    if [[ -f $directory/fullchain.pem ]]; then
        fingerprint=$(openssl x509 -in "$directory/fullchain.pem" -noout -fingerprint -sha256) || return 1
    fi
    wait_sni "$domain" "$fingerprint" "${2:-45}"
}
recover_pending_sni() {
    [[ -e $SNI/pending ]] || return 0
    [[ ! -L $SNI/pending ]] || die 'Неожиданная ссылка SNI pending'
    local previous next phase active=''
    read -r previous next phase < "$SNI/pending" || die 'Повреждён журнал SNI'
    [[ $next =~ ^[0-9a-f]{64}$ && ( $previous == - || $previous =~ ^[0-9a-f]{64}$ ) ]] ||
        die 'Повреждён журнал SNI'
    if [[ -f $SNI/active ]]; then read -r active < "$SNI/active"; fi
    if [[ $phase == dns-wait ]] && running remnanode-sni &&
        [[ $(docker_local inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' remnanode-sni) == "$SNI/releases/$next" ]]; then
        if release_health "$SNI/releases/$next" 0; then
            printf '%s\n' "$next" > "$SNI/.active.recovery"
            mv -fT -- "$SNI/.active.recovery" "$SNI/active"
            rm -- "$SNI/pending"
        else
            SNI_IN_FLIGHT="$SNI/releases/$next"
        fi
    elif [[ $active == "$next" ]] && release_health "$SNI/releases/$next"; then
        rm -- "$SNI/pending"
    elif [[ $previous != - ]]; then
        compose "$SNI/releases/$previous" up -d --pull never &&
            release_health "$SNI/releases/$previous" || die 'Не удалось восстановить TLS предыдущего релиза'
        printf '%s\n' "$previous" > "$SNI/.active.recovery"
        mv -fT -- "$SNI/.active.recovery" "$SNI/active"
        rm -- "$SNI/pending"
    else
        compose "$SNI/releases/$next" down || die 'Не удалось остановить незавершённый SNI'
        if [[ $active == "$next" ]]; then rm -- "$SNI/active"; fi
        rm -- "$SNI/pending"
    fi
}
collect_sni() {
    local choice mode domain token='' token_var='' chain='' key=''
    domain=$(ask 'SNI-домен (ASCII, - чтобы пропустить SNI)' '') || die 'Не указан SNI-домен'
    SNI_INPUT=()
    if [[ $domain == - ]]; then return 0; fi
    valid_domain "$domain" || die 'Некорректный SNI-домен'
    log '1. Cloudflare DNS-01   2. Timeweb Cloud DNS-01   3. Импорт PEM   4. Пропустить'
    read -r -p 'Режим: ' choice
    case "$choice" in
        1) mode=cloudflare; token_var=CF_API_TOKEN ;;
        2) mode=timeweb; token_var=TIMEWEB_API_TOKEN ;;
        3) mode=pem ;;
        4) return 0 ;;
        *) die 'Неизвестный режим' ;;
    esac
    if [[ $mode == pem ]]; then
        chain=$(ask 'Локальный путь к fullchain.pem' '')
        key=$(ask 'Локальный путь к privkey.pem' '')
        [[ -f $chain && -f $key ]] || die 'Укажите два локальных PEM-файла'
        log 'Импортированная PEM-пара требует внешнего продления.'
    else
        token=$(secret "$token_var")
        valid_secret "$token" || die 'Некорректный токен'
        if [[ $mode == cloudflare && ! $token =~ ^([A-Za-z0-9_-]{35,50}|cf(ut|at)_[A-Za-z0-9_-]{32,256})$ ]]; then
            die 'Неподдерживаемый формат токена Cloudflare'
        fi
    fi
    log "План SNI: $domain, режим $mode, 127.0.0.1:9443."
    SNI_INPUT=("$mode" "$domain" "$token" "$token_var" "$chain" "$key")
}
configure_sni() {
    local prepared=${1:-} zone='' http=0 fingerprint='' candidate_id output deadline=180 previous_id=-
    local SNI_IN_FLIGHT='' SNI_HEALTH_ERROR=''
    [[ ! -L $SNI && ! -L $SNI/active ]] || die 'Обнаружена символическая ссылка в конфигурации SNI'
    if [[ $prepared != prepared ]]; then
        collect_sni
        if (( ${#SNI_INPUT[@]} )); then confirm 'Применить конфигурацию SNI?' || return 0; fi
    fi
    if (( ! ${#SNI_INPUT[@]} )); then log 'SNI пропущен.'; return 0; fi
    local mode=${SNI_INPUT[0]} domain=${SNI_INPUT[1]} token=${SNI_INPUT[2]} token_var=${SNI_INPUT[3]}
    local chain=${SNI_INPUT[4]} key=${SNI_INPUT[5]}
    unset SNI_INPUT
    recover_pending_sni
    SNI_PREVIOUS=''
    [[ ! -L $SNI && ! -L $SNI/active ]] || die 'Обнаружена символическая ссылка в конфигурации SNI'
    if [[ -f $SNI/active ]]; then
        read -r candidate_id < "$SNI/active"
        [[ $candidate_id =~ ^[0-9a-f]{64}$ && -f $SNI/releases/$candidate_id/compose.yaml ]] ||
            die 'Активная конфигурация SNI повреждена'
        SNI_PREVIOUS="$SNI/releases/$candidate_id"
        previous_id=$candidate_id
    elif [[ -z $SNI_IN_FLIGHT ]] && docker_local inspect remnanode-sni >/dev/null 2>&1; then
        die 'Обнаружен чужой контейнер remnanode-sni'
    fi
    if listening 9443; then
        [[ -n $SNI_PREVIOUS || -n $SNI_IN_FLIGHT ]] &&
            owned_listener 9443 "$(docker_local inspect -f '{{.State.Pid}}' remnanode-sni 2>/dev/null || :)" ||
            die 'TCP/9443 занят другим процессом'
    fi
    if [[ $(profile_value HTTP) == 1 ]] && ufw status | grep -Fx 'Status: active' >/dev/null; then
        if ! listening 80 || { [[ -n $SNI_PREVIOUS || -n $SNI_IN_FLIGHT ]] &&
            owned_listener 80 "$(docker_local inspect -f '{{.State.Pid}}' remnanode-sni 2>/dev/null || :)"; }; then
            http=1
        else
            log 'TCP/80 уже обслуживается другим процессом. Настройка SNI продолжится без замены HTTP-службы.'
        fi
    fi
    start_transaction
    ensure_docker
    ensure_packages openssl curl ca-certificates
    if [[ -n $token_var ]]; then
        if [[ $mode == timeweb ]]; then deadline=660; fi
        ensure_packages dnsutils
        zone=$(discover_acme_zone "$domain") || die 'Не удалось определить поддерживаемую DNS-зону ACME'
        log "Обнаружена DNS-зона $zone"
    fi
    if [[ $mode == pem ]]; then
        mkdir "$TX/pem"
        CLEANUP+=("$TX/pem/privkey.pem")
        install -m 0644 "$chain" "$TX/pem/fullchain.pem"
        install -m 0600 "$key" "$TX/pem/privkey.pem"
        validate_pem "$TX/pem/fullchain.pem" "$TX/pem/privkey.pem" "$domain" "$TX/pem"
        fingerprint=$(openssl x509 -in "$TX/pem/fullchain.pem" -noout -fingerprint -sha256)
    fi
    candidate_id=$({ printf '%s\n' "$domain" "$mode" "$http" "$token"; sha256sum "$BASE/sni/"{Dockerfile,Caddyfile,"$mode.caddy",dnscheck/go.mod,dnscheck/go.sum,dnscheck/main.go} | cut -d' ' -f1
        if [[ $mode == pem ]]; then sha256sum "$TX/pem/"{fullchain,privkey}.pem | cut -d' ' -f1; fi
    } | sha256sum | cut -d' ' -f1)
    SNI_NEW="$SNI/releases/$candidate_id"
    install -d -m 0700 "$SNI" "$SNI/releases" "$SNI_NEW"
    write_file "$SNI_NEW/Caddyfile" 0644 < "$BASE/sni/Caddyfile"
    write_file "$SNI_NEW/tls.caddy" 0644 < "$BASE/sni/$mode.caddy"
    if (( http )); then
        write_file "$SNI_NEW/http.caddy" 0644 <<EOF
http://$domain {
    bind 0.0.0.0
    redir https://$domain{uri} permanent
}
EOF
    else
        write_file "$SNI_NEW/http.caddy" 0644 </dev/null
    fi
    CLEANUP+=("$TX/caddy.env")
    {
        printf 'SNI_DOMAIN=%s\n' "$domain"
        if [[ -n $token_var ]]; then printf '%s=%s\n' "$token_var" "$token"; fi
    } > "$TX/caddy.env"
    write_file "$SNI_NEW/caddy.env" 0600 < "$TX/caddy.env"
    rm -f -- "$TX/caddy.env"
    unset token
    if [[ $mode == pem ]]; then
        write_file "$SNI_NEW/fullchain.pem" 0644 < "$TX/pem/fullchain.pem"
        write_file "$SNI_NEW/privkey.pem" 0600 < "$TX/pem/privkey.pem"
        rm -f -- "$TX/pem/privkey.pem"
    fi
    local build_hash
    build_hash=$(sha256sum "$BASE/sni/"{Dockerfile,dnscheck/go.mod,dnscheck/go.sum,dnscheck/main.go} | cut -d' ' -f1 | sha256sum | cut -c1-16)
    local image="remnanode-standalone/caddy:$build_hash"
    if ! docker_local image inspect "$image" >/dev/null 2>&1; then
        docker_local build --tag "$image" "$BASE/sni"
    fi
    write_file "$SNI_NEW/compose.yaml" 0644 < <(render_sni_compose "$image" "$SNI_NEW")
    compose "$SNI_NEW" config --quiet >/dev/null 2>&1 || die 'Некорректный Compose Caddy'
    if [[ $mode != pem ]]; then
        docker_local run --rm --entrypoint caddy "$image" list-modules | grep -Fx "dns.providers.$mode" >/dev/null ||
            die 'Модуль выбранного провайдера отсутствует в Caddy'
        compose "$SNI_NEW" run --rm --no-deps --entrypoint dnscheck caddy "$mode" "$zone" ||
            die 'Проверка передачи токена или прав зоны не пройдена'
    fi
    if ! output=$(compose "$SNI_NEW" run --rm --no-deps --entrypoint caddy caddy validate \
        --config /etc/caddy/Caddyfile --adapter caddyfile 2>&1); then
        redact_sni_log "$SNI_NEW/caddy.env" <<< "$output" >&2
        die 'Caddyfile не прошёл валидацию'
    fi
    if [[ $SNI_PREVIOUS != "$SNI_NEW" ]] || ! running remnanode-sni; then
        printf '%s %s\n' "$previous_id" "$candidate_id" > "$SNI/.pending.new"
        mv -fT -- "$SNI/.pending.new" "$SNI/pending"
        ROLLBACK+=(remove_new_sni)
        AFTER_RESTORE+=(restore_sni)
        if ! compose "$SNI_NEW" up -d --pull never; then
            show_sni_failure
            die 'Не удалось запустить Caddy'
        fi
    fi
    log "Проверка HTTPS на 127.0.0.1:9443 для $domain. При DNS-01 Caddy выпускает сертификат в фоне."
    if ! wait_sni "$domain" "$fingerprint" "$deadline"; then
        show_sni_failure
        if [[ $mode == timeweb && ${SNI_WAITING_FOR_TLS:-0} == 1 ]]; then
            printf '%s %s dns-wait\n' "$previous_id" "$candidate_id" > "$SNI/.pending.new"
            mv -fT -- "$SNI/.pending.new" "$SNI/pending"
            commit_transaction
            log 'TLS ещё не подтверждён. Caddy оставлен запущенным для фоновых попыток DNS-01.'
            return 1
        fi
        die 'Caddy не прошёл проверку HTTPS'
    fi
    write_file "$SNI/active" 0600 <<< "$candidate_id"
    rm -f -- "$SNI/pending"
    if [[ $mode != pem ]]; then
        log 'TLS и права записи DNS подтверждены. Сертификат мог быть получен из существующего тома.'
    fi
    commit_transaction
}
render_sni_compose() {
    local image=$1 dir=$2
    cat <<EOF
name: remnanode-standalone-sni
services:
  caddy:
    image: $image
    container_name: remnanode-sni
    network_mode: host
    command: ["caddy", "run", "--config", "/etc/caddy/Caddyfile", "--adapter", "caddyfile"]
    restart: unless-stopped
    env_file: caddy.env
    volumes:
      - $dir/Caddyfile:/etc/caddy/Caddyfile:ro
      - $dir/tls.caddy:/etc/remnanode-sni/tls.caddy:ro
      - $dir/http.caddy:/etc/remnanode-sni/http.caddy:ro
EOF
    if [[ -f $dir/privkey.pem ]]; then
        printf '      - %s/fullchain.pem:/etc/remnanode-sni/fullchain.pem:ro\n' "$dir"
        printf '      - %s/privkey.pem:/etc/remnanode-sni/privkey.pem:ro\n' "$dir"
    fi
    cat <<'EOF'
      - caddy-data:/data
      - caddy-config:/config
    logging:
      driver: local
      options:
        max-size: "20m"
        max-file: "5"
volumes:
  caddy-data:
  caddy-config:
EOF
}
wait_sni() {
    local domain=$1 expected=$2 seconds=${3:-45} start=$SECONDS result actual
    SNI_HEALTH_ERROR='Контейнер Caddy не запущен'
    SNI_WAITING_FOR_TLS=0
    while :; do
        if running remnanode-sni; then
            if result=$(curl -q -sS --noproxy '*' --max-time 5 --resolve "$domain:9443:127.0.0.1" \
                -o /dev/null -w '%{http_code}' "https://$domain:9443/health" 2>&1); then
                if [[ $result != 200 ]]; then
                    SNI_HEALTH_ERROR="/health вернул HTTP $result при успешном TLS"
                    return 1
                fi
                [[ -n $expected ]] || return 0
                actual=$(timeout 5 openssl s_client -connect 127.0.0.1:9443 -servername "$domain" </dev/null 2>/dev/null |
                    openssl x509 -noout -fingerprint -sha256) || actual=''
                if [[ $actual == "$expected" ]]; then return 0; fi
                SNI_HEALTH_ERROR='TLS передал сертификат, отличный от импортированного PEM'
                return 1
            fi
            SNI_HEALTH_ERROR=$result
        elif (( SECONDS - start >= 10 )); then
            SNI_HEALTH_ERROR='Контейнер Caddy остановился или перезапускается'
            return 1
        fi
        if (( SECONDS - start >= seconds )); then break; fi
        sleep 5
    done
    if running remnanode-sni && listening 9443; then SNI_WAITING_FOR_TLS=1; fi
    return 1
}
redact_sni_log() {
    python3 -c '
import re, sys
secrets = []
for path in sys.argv[1:]:
    with open(path) as env:
        secrets.extend(line.strip().split("=", 1)[1] for line in env
                       if line.startswith(("CF_API_TOKEN=", "TIMEWEB_API_TOKEN=")))
for line in sys.stdin:
    for secret in secrets:
        if secret:
            line = line.replace(secret, "[REDACTED]")
    line = re.sub(r"(?i)(Bearer\s+)[A-Za-z0-9._~+/-]+=*", r"\1[REDACTED]", line)
    print(line, end="")
' "$@"
}
show_sni_failure() {
    local -a env_files=("$SNI_NEW/caddy.env")
    if [[ -f ${SNI_PREVIOUS:-}/caddy.env && -n ${SNI_PREVIOUS:-} ]]; then env_files+=("$SNI_PREVIOUS/caddy.env"); fi
    if [[ -f ${SNI_IN_FLIGHT:-}/caddy.env && -n ${SNI_IN_FLIGHT:-} ]]; then env_files+=("$SNI_IN_FLIGHT/caddy.env"); fi
    log "HTTPS/Caddy: ${SNI_HEALTH_ERROR:-контейнер не удалось запустить}" >&2
    docker_local logs --tail 30 remnanode-sni 2>&1 | redact_sni_log "${env_files[@]}" >&2 || :
}
remove_new_sni() {
    if [[ -z $SNI_PREVIOUS ]]; then compose "$SNI_NEW" down && rm -f -- "$SNI/pending"; fi
}
restore_sni() {
    if [[ -n $SNI_PREVIOUS ]]; then
        compose "$SNI_PREVIOUS" up -d --pull never &&
            release_health "$SNI_PREVIOUS" && rm -f -- "$SNI/pending"
    fi
}
