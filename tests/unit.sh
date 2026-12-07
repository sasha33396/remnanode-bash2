#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR/..
set -Eeuo pipefail
# shellcheck source=node.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../node.sh"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
scratch=$(mktemp -d "$(realpath "${TMPDIR:-/tmp}")/remnanode-unit.XXXXXXXX")
[[ $(realpath "$scratch") == "$(realpath "${TMPDIR:-/tmp}")"/remnanode-unit.* ]] || exit 1
trap 'rm -rf -- "$scratch"' EXIT
STATE="$scratch/state"

valid_port 2222 && valid_port 65535 || fail 'valid port'
if valid_port 080 || valid_port 65536 || valid_port -1; then fail 'invalid port'; fi
valid_domain node.example.com && valid_tag 3.0.0 || fail 'valid parameters'
valid_node_tag latest && valid_node_tag 3.4.6 || fail 'Remnanode tags'
if valid_domain 'example.com;quit' || valid_tag latest; then fail 'invalid parameters'; fi
[[ $(ask_flag 'Тест?' 1 <<< '') == 1 ]] || fail 'Enter did not select yes'
[[ $(ask_flag 'Тест?' 0 <<< '') == 0 ]] || fail 'Enter did not select no'
[[ $(ask_flag 'Тест?' 0 <<< $'д\n?\nY' 2>/dev/null) == 1 ]] || fail 'invalid input did not retry'
if confirm 'Тест?' <<< $'н\n' 2>/dev/null; then fail 'confirmation default was not no'; fi
default_yes 'Тест?' <<< $'д\n' 2>/dev/null || fail 'default-yes confirmation did not retry'

file="$scratch/config"
printf 'old\n' > "$file"
if bash -c '
    set -Eeuo pipefail
    source "$1"
    STATE=$2
    if [[ $OSTYPE == msys* ]]; then
        install() { mkdir -p "${@: -1}"; }
    fi
    start_transaction
    write_file "$3" 0600 <<< new
    write_file "$3.created" 0600 <<< created
    echo staged
    false
    echo continue
' bash "$BASE/lib/common.sh" "$STATE" "$file" > "$scratch/rollback.log" 2>&1; then
    fail 'failed stage succeeded'
fi
[[ $(cat "$file") == old && ! -e $file.created ]] || fail 'configuration rollback'
grep -q 'Восстановление конфигурации' "$scratch/rollback.log" || fail 'rollback did not run'
grep -Fxq staged "$scratch/rollback.log" || fail 'test writes did not complete'
if grep -Fxq continue "$scratch/rollback.log"; then fail 'continued after failure'; fi

bash -c '
    set -Eeuo pipefail
    source "$1"
    STATE=$2
    file=$3
    if [[ $OSTYPE == msys* ]]; then
        install() { mkdir -p "${@: -1}"; }
    fi
    start_transaction
    write_file "$file" 0600 <<< stable
    commit_transaction
    start_transaction
    # Git Bash on Windows does not model Linux permission bits reliably.
    if [[ $OSTYPE == msys* ]]; then
        stat() { printf "600:0\n"; }
    fi
    if [[ $(stat -c "%u" "$file") != 0 && $OSTYPE != msys* ]]; then
        stat() { printf "600:0\n"; }
    fi
    write_file "$file" 0600 <<< stable
    [[ ${#BACKED[@]} == 0 ]]
    commit_transaction
' bash "$BASE/lib/common.sh" "$STATE" "$file" >/dev/null || fail 'idempotent file replacement'
[[ $(cat "$file") == stable ]] || fail 'second run modified configuration'

printf 'PASS: input validation, fail-fast, file rollback, repeat run\n'

if command -v openssl >/dev/null; then
    mkdir "$scratch/pem"
    MSYS2_ARG_CONV_EXCL=/CN= openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=node.example.com \
        -addext subjectAltName=DNS:node.example.com -addext extendedKeyUsage=serverAuth \
        -keyout "$scratch/key.pem" -out "$scratch/cert.pem" 2>/dev/null
    openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$scratch/other.pem" 2>/dev/null
    validate_pem "$scratch/cert.pem" "$scratch/key.pem" node.example.com "$scratch/pem" "$scratch/cert.pem"
    if (validate_pem "$scratch/cert.pem" "$scratch/key.pem" other.example.com "$scratch/pem" "$scratch/cert.pem") >/dev/null 2>&1; then
        fail 'PEM accepted mismatched SAN'
    fi
    if (validate_pem "$scratch/cert.pem" "$scratch/other.pem" node.example.com "$scratch/pem" "$scratch/cert.pem") >/dev/null 2>&1; then
        fail 'PEM accepted mismatched key'
    fi
    printf 'PASS: PEM validity and rejection of mismatched SAN and private key\n'
fi
