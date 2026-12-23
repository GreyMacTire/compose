#!/bin/bash
# Проверки по номерам из network.md. Запускать после сборки.
set -u

usage() {
    printf 'Запуск: %s [--trace] [--podman] [--oci-auth] [путь-к-docker-compose]\n' "$0"
    printf '%s\n' '  --trace   Проверять сетевые вызовы через strace, включая телеметрию (№ 8).' \
                  '  --oci-auth  Проверить исходники OCI через go test с локальным реестром.' \
                  '  --podman  Проверить API rootless Podman и автоматическую загрузку образов.'
}

trace=()
podman=0
oci_auth=0
while (( $# )); do
    case $1 in
        --trace) trace=(strace -f -qq -e signal=none -e trace=connect,sendto,sendmsg,sendmmsg) ;;
        --podman) podman=1 ;;
        --oci-auth) oci_auth=1 ;;
        -h|--help) usage; exit 0 ;;
        -*) usage >&2; exit 2 ;;
        *) break ;;
    esac
    shift
done
if (( $# > 1 )); then usage >&2; exit 2; fi
if (( ${#trace[@]} )) && ! command -v strace >/dev/null; then
    printf 'Для --trace нужен strace.\n' >&2
    exit 2
fi

if (( oci_auth )) && ! command -v go >/dev/null; then
    printf 'Для --oci-auth нужен Go в PATH.\n' >&2
    exit 2
fi

script_dir=${BASH_SOURCE[0]%/*}
[[ $script_dir != "${BASH_SOURCE[0]}" ]] || script_dir=.
binary=${1:-"$script_dir/bin/build/docker-compose"}
if [[ ! -f $binary || ! -x $binary ]]; then
    printf 'Нет исполняемого файла %s\n' "$binary" >&2
    exit 2
fi

# Исключаем настройки проекта, внешние прокси, удалённый движок и телеметрию.
unset "${!COMPOSE_@}" "${!OTEL_@}" "${!DOCKER_@}"
unset HTTP_PROXY HTTPS_PROXY ALL_PROXY http_proxy https_proxy all_proxy
socket=${XDG_RUNTIME_DIR:-/run/user/$UID}/podman/podman.sock
export DOCKER_HOST="unix://$socket" DOCKER_CONFIG=/dev
compose=("$binary" --env-file /dev/null -p "compose-network-test-$$")
printf 'Бинарник: %s\n' "$binary"
"$binary" version || exit 2
passed=0
failed=0

pass_case() {
    printf 'OK    %s\n' "$1"
    ((passed+=1))
}
fail_case() {
    printf 'FAIL  %s (код %s)\n%s\n' "$1" "$2" "$3" >&2
    ((failed+=1))
}

# Одной ошибки недостаточно: недоступный реестр не означает, что запрет работает.
expect_block() {
    expect_result 1 "$@"
}

expect_result() {
    local expected_rc=$1 name=$2 message=$3 input=$4 output rc
    shift 4
    output=$("${trace[@]}" "${compose[@]}" "$@" <<< "$input" 2>&1)
    rc=$?
    # strace иногда дописывает при завершении потока строку без имени системного вызова.
    local detached='^\[pid +[0-9]+\] +[?]{3}\( <detached [.]{3}>$'
    while (( ${#trace[@]} )) && [[ $output == *$'\n'* && ${output##*$'\n'} =~ $detached ]]; do
        output=${output%$'\n'*}
    done
    if (( rc == expected_rc )) && [[ $output == "$message" ]]; then
        pass_case "$name"
    else
        fail_case "$name" "$rc" "$output"
    fi
}

control_checks() {
    local yaml='services: {demo: {image: localhost/demo:1, pull_policy: never}}' output rc
    output=$("${compose[@]}" -f - config --services <<< "$yaml" 2>&1)
    rc=$?
    if (( rc == 0 )) && [[ $output == demo ]]; then
        pass_case 'Локальная конфигурация'
    else
        fail_case 'Локальная конфигурация' "$rc" "$output"
    fi
    if (( podman )); then
        output=$("${compose[@]}" -f - ps --quiet <<< "$yaml" 2>&1)
        rc=$?
        if (( rc == 0 )); then
            pass_case "Podman API ($socket)"
        else
            fail_case 'Podman API' "$rc" "$output"
        fi
    fi
}

test_oci_config() {
    # Даже исходная сборка получит только адрес обратной петли.
    local repo='oci://127.0.0.1:1/test' ref digest
    local error='loading Compose configuration from OCI is disabled'
    ref="$repo:3.2.1"
    printf -v digest '%064d' 1
    expect_block '01.01  -f по тегу' "$error" '' -f "$ref" config
    expect_block '01.02  --file по digest' "$error" '' --file "$repo@sha256:$digest" config
    expect_block '01.03  config --no-interpolate' "$error" '' -f "$ref" config --no-interpolate
    expect_block '01.04  Второй файл -f' "$error" 'services: {}' -f - -f "$ref" config
    expect_block '01.05  include' "$error" "include: [\"$ref\"]" -f - config
    expect_block '01.06  extends.file' "$error" \
        "services: {demo: {extends: {file: \"$ref\", service: base}}}" -f - config
    COMPOSE_FILE="$ref" COMPOSE_PATH_SEPARATOR=';' \
        expect_block '01.07  COMPOSE_FILE' "$error" '' config
    COMPOSE_EXPERIMENTAL_OCI_REMOTE=true \
        expect_block '01.08  Попытка включения через окружение' "$error" '' -f "$ref" config
    OCI_TEST_REF="$ref" \
        expect_block '01.09  Подстановка адреса в include' "$error" 'include: ["${OCI_TEST_REF}"]' -f - config
    expect_block '01.10  Загрузка проекта для pull' "$error" '' -f "$ref" pull
}

test_git_config() {
    local repo='http://127.0.0.1:1/demo.git' ref sha
    local error='loading Compose configuration from Git is disabled'
    ref="$repo#main:deploy/compose.yaml"
    printf -v sha '%040d' 1
    expect_block '02.01  -f по HTTP' "$error" '' -f "$repo" config
    expect_block '02.02  HTTPS с веткой и путём' "$error" '' --file "https://127.0.0.1:1/demo.git#main:deploy/compose.yaml" config
    expect_block '02.03  Протокол git://' "$error" '' -f 'git://127.0.0.1:1/demo.git' config
    GIT_SSH_COMMAND='ssh -F /dev/null -o BatchMode=yes -p 1' \
        expect_block '02.04  Git по SSH' "$error" '' -f 'git@127.0.0.1:demo.git' config
    expect_block '02.05  Полный SHA коммита' "$error" '' -f "$repo#$sha" config
    expect_block '02.06  Второй файл -f' "$error" 'services: {}' -f - -f "$ref" config
    expect_block '02.07  include' "$error" "include: ['$ref']" -f - config
    expect_block '02.08  extends.file' "$error" \
        "services: {demo: {extends: {file: '$ref', service: base}}}" -f - config
    COMPOSE_FILE="$ref" COMPOSE_PATH_SEPARATOR=';' \
        expect_block '02.09  COMPOSE_FILE' "$error" '' config
    COMPOSE_EXPERIMENTAL_GIT_REMOTE=true \
        expect_block '02.10  Попытка включения через окружение' "$error" '' -f "$ref" config
    GIT_TEST_REF="$ref" \
        expect_block '02.11  Подстановка адреса в include' "$error" 'include: ["${GIT_TEST_REF}"]' -f - config
    expect_block '02.12  Загрузка проекта для pull' "$error" '' -f "$ref" pull
}

test_publish() {
    # publish повторно открывает YAML по имени. Все адреса указывают на этот хост.
    local file="$script_dir/internal/publish/testdata/network-test.yaml"
    local repo='127.0.0.1:1/project:1'
    local error='publishing Compose configuration is disabled'
    if [[ ! -r $file ]]; then
        printf 'Нет тестовой конфигурации %s\n' "$file" >&2
        exit 2
    fi
    local -a cmd=(-f "$file" publish)
    expect_block '03.01  publish' "$error" '' "${cmd[@]}" "$repo"
    expect_block '03.02  publish --yes' "$error" '' "${cmd[@]}" --yes "$repo"
    expect_block '03.03  publish --with-env' "$error" '' "${cmd[@]}" --with-env "$repo"
    expect_block '03.04  publish --resolve-image-digests' "$error" '' "${cmd[@]}" --resolve-image-digests "$repo"
    expect_block '03.05  publish --oci-version 1.0' "$error" '' "${cmd[@]}" --oci-version 1.0 "$repo"
    expect_block '03.06  publish --insecure-registry' "$error" '' "${cmd[@]}" --insecure-registry "$repo"
    expect_block '03.07  publish --dry-run' "$error" '' "${cmd[@]}" --dry-run "$repo"
    expect_block '04.01  publish --app' "$error" '' "${cmd[@]}" --app "$repo"
}

# CLI отклоняет команды до обращения к реестру. Проверяем сам клиент из исходников.
test_oci_auth() {
    if (( ! oci_auth )); then
        printf 'SKIP  05  Авторизация OCI (для проверки добавьте --oci-auth)\n'
        return
    fi
    local test=TestNewResolver_NoRegistryAuth output rc mode
    output=$(cd -- "$script_dir" && GOPROXY=off GOTOOLCHAIN=local go test -count=1 -v -run "^$test$" ./internal/oci 2>&1)
    rc=$?
    if (( rc != 0 )); then
        fail_case '05  Авторизация OCI (исходники)' "$rc" "$output"
        return
    fi
    for mode in Basic Bearer AnonymousBearer; do
        if [[ $output == *"--- PASS: $test/$mode "* ]]; then
            pass_case "05  OCI $mode без авторизации (исходники)"
        else
            fail_case "05  Не выполнен тест $mode" "$rc" "$output"
        fi
    done
}

# Для № 6 и 7 проверяем классический сборщик. BuildKit учитывается отдельно в № 12.
expect_build_block() {
    DOCKER_BUILDKIT=0 expect_block "$1" "$2" "services: {demo: {build: {context: '$3'}}}" --progress quiet -f - build
}

test_http_context() {
    local error='building from remote HTTP(S) context is disabled'
    expect_build_block '06.01  Архив по HTTP' "$error" 'http://127.0.0.1:1/context.tar.gz'
    expect_build_block '06.02  Архив по HTTPS' "$error" 'https://127.0.0.1:1/context.tar.gz'
    expect_build_block '06.03  Dockerfile по HTTPS' "$error" 'https://127.0.0.1:1/Dockerfile'
}

test_git_context() {
    local error='building from Git context is disabled'
    expect_build_block '07.01  Git по HTTP' "$error" 'http://127.0.0.1:1/demo.git'
    expect_build_block '07.02  Git по HTTPS с веткой и каталогом' "$error" 'https://127.0.0.1:1/demo.git#main:app'
    expect_build_block '07.03  Протокол git://' "$error" 'git://127.0.0.1:1/demo.git'
    GIT_SSH_COMMAND='ssh -F /dev/null -o BatchMode=yes -p 1' \
        expect_build_block '07.04  Git по SSH' "$error" 'git@127.0.0.1:demo.git'
}

test_telemetry() {
    if (( ! ${#trace[@]} )); then
        printf 'SKIP  08  Телеметрия OpenTelemetry (для проверки добавьте --trace)\n'
        return
    fi
    local url='http://127.0.0.1:1' yaml='services: {demo: {image: localhost/demo:1}}'
    OTEL_EXPORTER_OTLP_ENDPOINT="$url" \
        expect_result 0 '08.01  Общий адрес OTLP' demo "$yaml" -f - config --services
    OTEL_EXPORTER_OTLP_TRACES_ENDPOINT="$url" \
        expect_result 0 '08.02  Адрес трассировок' demo "$yaml" -f - config --services
    OTEL_EXPORTER_OTLP_ENDPOINT="$url" OTEL_EXPORTER_OTLP_TRACES_ENDPOINT='http://127.0.0.1:2' \
        expect_result 0 '08.03  Оба адреса OTLP' demo "$yaml" -f - config --services
    OTEL_EXPORTER_OTLP_ENDPOINT="$url" \
        expect_result 1 '08.04  Ошибка в конфигурации' 'services must be a mapping' 'services: []' -f - config
    OTEL_EXPORTER_OTLP_ENDPOINT="$url" \
        expect_result 0 '08.05  Локальный проект' '127.0.0.1:1/demo:1' '' \
            -f "$script_dir/internal/publish/testdata/network-test.yaml" config --images
}

test_pull() {
    local yaml='services: {demo: {image: "127.0.0.1:1/demo:latest", network_mode: none}}'
    local build='services: {demo: {build: .}}'
    local error='pulling service images is disabled' build_error='pulling build images is disabled'
    expect_block '09.01  pull --policy missing' "$error" "$yaml" -f - pull --policy missing
    expect_block '09.02  pull --policy always' "$error" "$yaml" -f - pull --policy always --ignore-pull-failures
    DOCKER_BUILDKIT=0 expect_block '09.03  build --pull' "$build_error" "$build" -f - build --pull
    DOCKER_BUILDKIT=1 expect_block '09.04  build.pull' "$build_error" \
        'services: {demo: {build: {context: ., pull: true}}}' -f - build
    if (( podman )); then
        # Движок нужен для проверки локальных образов. Разрешаем его Unix-сокет.
        local -a trace=()
        expect_block '09.05  --dry-run pull' "$error" "$yaml" --dry-run -f - pull
        expect_block '09.06  create без образа' "$error" "$yaml" --progress quiet -f - create --no-build
        expect_block '09.07  up --pull always' "$error" "$yaml" --progress quiet -f - up --no-build --pull always -d
        expect_block '09.08  run --pull always' "$error" "$yaml" --progress quiet -f - run --rm --no-deps --pull always demo true
    fi
}

test_push() {
    local yaml='services: {demo: {image: "127.0.0.1:1/demo:1", build: .}}'
    local error='pushing service images is disabled'
    expect_block '10.01  push' "$error" "$yaml" -f - push demo
    expect_block '10.02  push --ignore-missing' "$error" "$yaml" -f - push -q --ignore-missing
    DOCKER_BUILDKIT=0 expect_block '10.03  build --push (classic)' "$error" "$yaml" -f - build --push
    DOCKER_BUILDKIT=1 expect_block '10.04  build --push (BuildKit)' "$error" "$yaml" -f - build --push
}

control_checks
test_oci_config
test_git_config
test_publish
test_oci_auth
test_http_context
test_git_context
test_telemetry
test_pull
test_push
printf 'Пройдено: %d, ошибок: %d\n' "$passed" "$failed"
(( failed == 0 ))
