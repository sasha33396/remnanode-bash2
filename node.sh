#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
set +x
set -Eeuo pipefail
umask 077
export LC_ALL=C
BASE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
STATE=/var/lib/remnanode-standalone
NODE=/opt/remnanode
SNI=/opt/remnanode-sni
# shellcheck source=lib/common.sh
source "$BASE/lib/common.sh"
# shellcheck source=lib/firewall.sh
source "$BASE/lib/firewall.sh"
# shellcheck source=lib/services.sh
source "$BASE/lib/services.sh"
# shellcheck source=lib/sni.sh
source "$BASE/lib/sni.sh"

menu() {
    cat <<'MENU'
Remnanode Standalone Installer 2.0
1. Установить ноду
2. Обновить ноду
3. Настроить SNI и сертификаты
4. Настроить Firewall
5. Диагностика
6. Настроить мониторинг
0. Выход
MENU
}

main() {
    local action=${1:-install} choice
    if [[ $action == menu ]]; then
        menu
        read -r -p 'Выбор: ' choice || return 0
        case "$choice" in
            1) action=install ;; 2) action=update ;; 3) action=sni ;;
            4) action=firewall ;; 5) action=diagnostics ;; 0) return 0 ;;
            6) action=monitoring ;;
            *) die 'Неизвестный пункт меню' ;;
        esac
    fi
    case "$action" in
        --help|-h) menu; echo 'bash node.sh [install|menu|update|sni|firewall|monitoring|diagnostics]'; return ;;
        diagnostics) diagnostics; return ;;
        install|update|sni|firewall|monitoring) ;;
        *) die 'Неизвестная команда' ;;
    esac
    require_host
    docker_environment_local || die 'Переменные Docker указывают на другой daemon или context'
    if command -v docker >/dev/null; then docker_selected_context_local || die 'Выбран нестандартный Docker context'; fi
    exec 9>/run/lock/remnanode-standalone.lock
    flock -n 9 || die 'Установщик уже запущен'
    case "$action" in
        install)
            if [[ -f $NODE/compose.yaml || -f $NODE/docker-compose.yml || -f $NODE/node.env ]] ||
                docker_local inspect remnanode >/dev/null 2>&1; then
                log 'Remnanode уже установлен. Открываю только настройку SNI.'
                configure_sni
            else
                configure_node install full
            fi
            ;;
        update) configure_node update ;;
        sni) configure_sni ;;
        monitoring) configure_monitoring ;;
        firewall)
            INSTALLER_VERSION=$(installer_version)
            collect_monitoring saved
            collect_firewall
            confirm 'Применить показанный план Firewall?' || return 0
            start_transaction
            apply_firewall 1
            commit_transaction
            ;;
    esac
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
