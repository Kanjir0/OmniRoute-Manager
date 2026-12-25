#!/usr/bin/env bash
set -Eeuo pipefail
set +x
umask 077
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C.UTF-8
unset DOCKER_HOST DOCKER_CONTEXT COMPOSE_FILE COMPOSE_PROJECT_NAME
root=/opt/omniroute
legacy=/opt/9router
config=/etc/caddy/Caddyfile
sysfile=/etc/sysctl.d/99-omniroute.conf
repo=cheaperinference/omniroute
base=http://localhost:32128
stage='' tmp='' switched=0 proxy_changed=0 stopped=0

fail() { printf 'Ошибка: %s\n' "$*" >&2; exit 1; }
confirm() {
    local answer
    while read -r -p "$1 [y/N]: " answer; do
        case ${answer,,} in
            y|yes) return 0 ;;
            n|no|'') break ;;
            *) echo 'Введите y (да) или n (нет).' ;;
        esac
    done
    echo 'Операция отменена.'
    exit 0
}

compose() {
    local dir=$1
    shift
    docker compose -p omniroute -f "$dir/compose.yaml" "$@"
}

reload_proxy() {
    caddy validate --config "$config" --adapter caddyfile
    systemctl enable --now caddy
    systemctl reload caddy
}

cleanup() {
    local result=$?
    trap - EXIT INT TERM
    set +e
    if (( result != 0 )); then
        echo 'Операция не завершена. Проверяю необходимость отката.' >&2
        if (( switched )); then
            compose "$root" down || echo 'Проверьте контейнер OmniRoute.' >&2
            if mv -T "$root" "$stage/failed"; then
                echo 'Неудачная установка отключена.' >&2
            fi
        fi
        if [[ -n $stage && -d $stage/previous && ! -e $root ]]; then
            mv -T "$stage/previous" "$root" || echo "Предыдущие данные: $stage/previous" >&2
        fi
        if (( stopped )) && [[ -f $root/compose.yaml ]]; then
            compose "$root" up -d || echo 'Не удалось запустить прежнюю версию!' >&2
        fi
        if (( proxy_changed )); then
            cp -p "$tmp/before" "$config" && reload_proxy || echo 'Проверьте конфигурацию Caddy!' >&2
        fi
    fi
    if [[ -n $stage && -d $stage ]]; then
        if [[ -e $stage/previous ]]; then
            echo "Сохранены данные для восстановления: $stage" >&2
        else
            rm -rf --one-file-system -- "$stage"
        fi
    fi
    [[ -z $tmp ]] || rm -rf -- "$tmp"
    exit "$result"
}

preflight() {
    (( EUID == 0 )) || fail 'Запустите через sudo bash.'
    [[ -t 0 && -t 1 ]] || fail 'Нужен интерактивный терминал.'
    local ID VERSION_ID
    ID=$(awk -F= '$1=="ID"{gsub(/"/,"",$2);print $2}' /etc/os-release)
    VERSION_ID=$(awk -F= '$1=="VERSION_ID"{gsub(/"/,"",$2);print $2}' /etc/os-release)
    VERSION_CODENAME=$(awk -F= '$1=="VERSION_CODENAME"{print $2}' /etc/os-release)
    [[ $ID == ubuntu && $VERSION_ID =~ ^(22|24|26)\.04$ ]] || fail 'Нужна Ubuntu 22.04, 24.04 или 26.04.'
    [[ $(dpkg --print-architecture) =~ ^(amd64|arm64)$ && -d /run/systemd/system ]] || fail 'Нужен systemd и amd64/arm64.'
    [[ ! -L $root && ! -L $legacy && ! -L $config && ! -L $sysfile ]] || fail 'Обнаружена символическая ссылка вместо служебного пути.'
    exec 9>/run/omniroute-manager.lock
    flock -n 9 || fail 'Менеджер уже запущен.'
    printf 'Ubuntu %s | %s | RAM %s MiB | свободно /opt: %s\n' "$VERSION_ID" "$(uname -m)" "$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo)" "$(df -h /opt | awk 'END{print $4}')"
}

begin_action() {
    tmp=$(mktemp -d /run/omniroute.XXXXXXXX)
    trap cleanup EXIT
    trap 'exit 130' INT TERM
    trap 'printf "Сбой в строке %s.\n" "$LINENO" >&2' ERR
}

dependencies() {
    export DEBIAN_FRONTEND=noninteractive
    umask 022
    apt-get update
    apt-get install -y ca-certificates curl jq openssl ufw iproute2 kmod procps gnupg
    if ! command -v docker >/dev/null; then
        install -d -m 755 /etc/apt/keyrings
        curl -fsSL --max-time 45 https://download.docker.com/linux/ubuntu/gpg -o "$tmp/docker.asc"
        install -m 644 "$tmp/docker.asc" /etc/apt/keyrings/docker.asc
        printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu %s stable\n' "$(dpkg --print-architecture)" "$VERSION_CODENAME" > /etc/apt/sources.list.d/omniroute-docker.list
        chmod 644 /etc/apt/sources.list.d/omniroute-docker.list
        apt-get update
        apt-get install -y docker-ce docker-ce-cli containerd.io docker-compose-plugin
    elif ! docker compose version >/dev/null 2>&1; then
        apt-get install -y docker-compose-plugin || apt-get install -y docker-compose-v2
    fi
    systemctl enable --now docker
    docker compose version
    docker info >/dev/null
    if ! command -v caddy >/dev/null; then
        curl -fsSL --max-time 45 https://dl.cloudsmith.io/public/caddy/stable/gpg.key | gpg --dearmor > "$tmp/caddy.gpg"
        install -m 644 "$tmp/caddy.gpg" /usr/share/keyrings/caddy-stable-archive-keyring.gpg
        curl -fsSL --max-time 45 https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt -o "$tmp/caddy.list"
        install -m 644 "$tmp/caddy.list" /etc/apt/sources.list.d/caddy-stable.list
        apt-get update
        apt-get install -y caddy
    fi
    [[ -f $config ]] || fail 'Не найден стандартный Caddyfile.'
    umask 077
}

release_version() {
    curl -fsSL "$@" https://api.github.com/repos/cheaper-inference/OmniRoute/releases/latest | jq -er 'select(.draft==false and .prerelease==false) | .tag_name | ltrimstr("v")'
}

latest() {
    version=$(release_version --max-time 30 --retry 2)
    [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail 'Неизвестный формат версии.'
    echo "Стабильный релиз: $version"
}

valid_host() {
    [[ ${#1} -le 253 && $1 =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$ ]]
}

domains() {
    read -r -p 'Домен панели без https://: ' panel
    read -r -p 'Домен API (Enter — тот же домен): ' api
    read -r -p 'Email для сертификата: ' email
    panel=${panel,,}; api=${api,,}; api=${api:-$panel}
    local host
    for host in "$panel" "$api"; do
        valid_host "$host" || fail "Некорректный домен: $host"
        getent ahosts "$host" | awk '$2=="STREAM"{print $1}' | sort -u || fail "Нет DNS для $host"
    done
    [[ $email =~ ^[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+$ ]] || fail 'Некорректный email.'
    valid_host "${email#*@}" || fail 'Некорректный email.'
    echo 'Убедитесь, что все A/AAAA ведут на этот VPS и 80/443 доступны извне.'
}

firewall() {
    local sshport suggested other
    other=$(docker ps -a --format '{{.Names}}' | awk '$0!="omniroute" && $0!="9router"')
    [[ -z $other ]] || fail "Обнаружены посторонние контейнеры: $other. Нужен выделенный VPS."
    ss -lntp
    suggested=${SSH_CONNECTION##* }
    read -r -p "Локальный порт SSH [${suggested:-22}]: " sshport
    sshport=${sshport:-${suggested:-22}}
    [[ $sshport =~ ^[1-9][0-9]{0,4}$ && $sshport -le 65535 && $sshport != 32128 && $sshport != 80 && $sshport != 443 ]] || fail 'Неверный порт SSH.'
    [[ -z $suggested || $suggested == "$sshport" ]] || fail 'Порт не совпадает с текущей SSH-сессией.'
    ss -H -lntp "sport = :$sshport" | grep -E 'sshd|systemd' >/dev/null || fail 'Не найден слушающий SSH или ssh.socket.'
    grep -Eq '^IPV6=yes' /etc/default/ufw || fail 'Включите поддержку IPv6 в UFW.'
    echo "Будут заменены все правила UFW. Останутся TCP $sshport,80,443 и UDP 443. Не закрывайте SSH до проверки второго входа."
    confirm 'Заменить правила UFW?'
    ufw --force reset
    ufw allow "$sshport/tcp"
    ufw allow 80/tcp
    ufw allow 443/tcp
    ufw allow 443/udp
    ufw default deny incoming
    ufw default allow outgoing
    ufw --force enable
    ufw status verbose
}

tune() {
    modprobe tcp_bbr 2>/dev/null || true
    modprobe sch_fq 2>/dev/null || true
    if ! grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control; then
        echo 'BBR недоступен. Настройки ядра оставлены без изменений.'
        return
    fi
    [[ ! -e $sysfile ]] || grep -qx '# OmniRoute Manager' "$sysfile" || fail "Чужой файл $sysfile"
    printf '%s\n' '# OmniRoute Manager' 'net.core.default_qdisc = fq' 'net.ipv4.tcp_congestion_control = bbr' > "$tmp/sysctl"
    sysctl -p "$tmp/sysctl"
    install -m 644 "$tmp/sysctl" "$sysfile"
    sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc
}

random_password() {
    local random
    random=$(openssl rand -base64 24)
    printf 'A7z!%s' "$random"
}

new_env() {
    local secret name memory
    memory=$(awk '/MemTotal/{print int($2/2048)}' /proc/meminfo)
    (( memory >= 768 )) || fail 'Для установки требуется минимум 1.5 GiB RAM.'
    (( memory <= 16384 )) || memory=16384
    password=$(random_password)
    printf '%s\n' "INITIAL_PASSWORD=$password" "OMNIROUTE_MEMORY_MB=$memory" \
        'DATA_DIR=/app/data' 'PORT=20128' 'REQUIRE_API_KEY=true' 'AUTH_COOKIE_SECURE=true' > "$stage/new/runtime.env"
    for name in JWT_SECRET STORAGE_ENCRYPTION_KEY API_KEY_SECRET MACHINE_ID_SALT; do
        secret=$(openssl rand -hex 32)
        printf '%s=%s\n' "$name" "$secret" >> "$stage/new/runtime.env"
    done
    mkdir -m 700 "$stage/new/data"
    chown 1000:1000 "$stage/new/data"
    [[ $(stat -c '%u:%g:%a' "$stage/new/data") == 1000:1000:700 ]] || fail 'Проверьте владельца и права каталога данных OmniRoute.'
}

prepare_endpoint() {
    local mode=$1 bundle=$tmp/endpoint.bundle target
    [[ $panel != "$api" ]] || return 0
    if docker run --rm -i --network none --read-only --entrypoint node "$repo:$version" --input-type=commonjs - "https://$api" > "$bundle" <<'NODE'
const fs = require('node:fs');
const { Script } = require('node:vm');
const origin = process.argv[2];
const matches = [];
for (const build of ['/app/.build/next', '/app/.next']) {
    const directory = `${build}/static/chunks/app/(dashboard)/dashboard/endpoint`;
    if (!fs.existsSync(directory)) continue;
    for (const name of fs.readdirSync(directory)) {
        if (!/^page-[a-f0-9]+\.js$/.test(name)) continue;
        const path = `${directory}/${name}`;
        const source = fs.readFileSync(path, 'utf8');
        if (!source.includes('key:"active_public"') || !source.includes('"tierPublic"')) continue;
        const pattern = /([\w$]+)=(\(0,[\w$]+\.[\w$]+\)\(\)),([\w$]+)=`\$\{\1\}\/v1`,[\w$]+=\(0,[\w$]+\.[\w$]+\)\(\1\)\?\3:null/g;
        const found = [...source.matchAll(pattern)];
        if (found.length !== 1) continue;
        const [expression, baseName, hook] = found[0];
        if (!source.includes(`children:[${baseName},"/v1"]`) || !source.includes('baseUrl:')) continue;
        const patched = source.replace(expression, () => expression.replace(hook, `(${hook},${JSON.stringify(origin)})`));
        new Script(patched);
        matches.push({path, patched});
    }
}
if (matches.length !== 1) process.exit(2);
process.stdout.write(matches[0].path + '\n' + matches[0].patched);
NODE
    then
        read -r target < "$bundle"
        [[ $target =~ ^/app/(\.build/next|\.next)/static/chunks/app/\(dashboard\)/dashboard/endpoint/page-[a-f0-9]+\.js$ ]] || fail 'Неожиданный путь модуля панели.'
        tail -n +2 "$bundle" > "$stage/new/endpoint.js"
        chmod 644 "$stage/new/endpoint.js"
        printf '%s\n' "$target" > "$stage/new/endpoint.path"
        sed -i "/^      - \.\/data:/a\\      - './endpoint.js:$target:ro'" "$stage/new/compose.yaml"
        grep -Fxq "      - './endpoint.js:$target:ro'" "$stage/new/compose.yaml" || fail 'Не найдена стандартная секция volumes в Compose.'
        echo "Для раздела «Эндпоинт» подготовлен адрес https://$api/v1"
    else
        [[ $mode != endpoint ]] || fail 'Сборка не распознана. Панель оставлена без изменений.'
        echo 'Внимание: не удалось подтвердить формат страницы. Оставлена штатная панель. Проверьте адрес API вручную.' >&2
    fi
}

endpoint_matches() {
    local target path
    [[ -s $root/endpoint.path && -s $root/endpoint.js ]] || return 1
    read -r target < "$root/endpoint.path" || return 1
    [[ $target =~ /static/chunks/app/\(dashboard\)/dashboard/endpoint/page-[a-f0-9]+\.js$ ]] || return 1
    grep -Fq "(),\"https://$api\")" "$root/endpoint.js" || return 1
    path=${target#*/static/}
    path=${path/\(dashboard\)/%28dashboard%29}
    https "$panel" "/_next/static/$path" -f --max-time "$1" | cmp -s - "$root/endpoint.js"
}

verify_endpoint() {
    [[ -s $root/endpoint.path ]] || return 0
    endpoint_matches 10 || fail 'Панель не отдала исправленный модуль.'
    echo "Модуль проверен по HTTPS. Обновите страницу через Ctrl+F5. API: https://$api/v1"
}

manifest() {
    printf '%s\n' "$panel" "$api" "$email" "$version" > "$stage/new/manager.info"
    cat > "$stage/new/compose.yaml" <<EOF
services:
  omniroute:
    image: $repo:$version
    container_name: omniroute
    restart: unless-stopped
    stop_grace_period: 45s
    ports:
      - "127.0.0.1:32128:20128"
    volumes:
      - ./data:/app/data
    env_file: runtime.env
    environment:
      OMNIROUTE_PUBLIC_BASE_URL: https://$panel
      OMNIROUTE_PUBLIC_API_BASE_URL: https://$api
      LIVE_WS_ALLOWED_ORIGINS: https://$panel
    ulimits:
      nofile:
        soft: 65536
        hard: 65536
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"
EOF
    if [[ $1 == endpoint ]]; then
        sed "\|^      - '\./endpoint\.js:|d" "$root/compose.yaml" > "$stage/new/compose.yaml"
    fi
    prepare_endpoint "$1"
    compose "$stage/new" config -q
}

managed() {
    local info
    [[ -f $root/manager.info && -f $root/compose.yaml && -f $root/runtime.env && -d $root/data && ! -L $root/data ]] || fail 'Не найдена установка этого менеджера.'
    mapfile -t info < "$root/manager.info"
    panel=${info[0]}; api=${info[1]}; email=${info[2]}; version=${info[3]}
    valid_host "$panel" && valid_host "$api" && [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail 'Повреждён manager.info.'
    grep -qx '# OmniRoute Manager' "$config" || fail 'Caddyfile не принадлежит менеджеру.'
    [[ $(docker inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' omniroute) == "$root" ]] || fail 'Неизвестный контейнер OmniRoute.'
}

make_proxy() {
    local file=$tmp/Caddyfile
    cat > "$file" <<EOF
# OmniRoute Manager
{
    email $email
    acme_ca https://acme-v02.api.letsencrypt.org/directory
}
$panel {
EOF
    if [[ $api != "$panel" ]]; then
        printf '%s\n' '    @public path /v1 /v1/* /v1beta /v1beta/*' '    respond @public 404' >> "$file"
    fi
    echo '    reverse_proxy 127.0.0.1:32128' >> "$file"
    echo '}' >> "$file"
    if [[ $api != "$panel" ]]; then
        cat >> "$file" <<EOF
$api {
    @public path /v1 /v1/* /v1beta /v1beta/*
    handle @public {
        reverse_proxy 127.0.0.1:32128
    }
    handle {
        respond 404
    }
}
EOF
    fi
    caddy validate --config "$file" --adapter caddyfile
}

publish() {
    cp -p "$config" "$tmp/before"
    proxy_changed=1
    install -m 644 "$tmp/Caddyfile" "$config"
    reload_proxy
}

local_request() {
    curl --noproxy '*' -4 -fsS --max-time 40 -H "Host: $panel" -H "Origin: https://$panel" \
        -H 'X-Forwarded-Proto: https' -H 'Content-Type: application/json' "$@"
}

login() {
    printf '%s' "$password" | jq -Rs '{password:.}' | local_request -D "$tmp/cookies" --data-binary @- "$base/api/auth/login" | jq -e '.success==true' >/dev/null
    awk 'tolower($1)=="set-cookie:" && $2~/^auth_token=./{sub(/;.*/,"",$2);print "Cookie: " $2}' "$tmp/cookies" > "$tmp/auth"
    [[ -s $tmp/auth ]] || fail 'Не получена сессия администратора.'
    local_request -H "@$tmp/auth" "$base/api/auth/csrf" | jq -er 'select(.token|type=="string") | "x-omniroute-csrf: " + .token' > "$tmp/headers"
}

write_api() {
    local_request -H "@$tmp/auth" -H "@$tmp/headers" -X "$1" --data-binary @- "$base/api/$2"
}

bootstrap() {
    login
    local_request -H "@$tmp/auth" "$base/api/settings" | jq -e '.requireLogin != false' >/dev/null
    printf '{"name":"OmniRoute Manager"}' | write_api POST keys | jq -er '.key | select(type=="string" and length>12)' > "$root/first-key"
    sed -i '/^INITIAL_PASSWORD=/d' "$root/runtime.env"
    compose "$root" up -d --force-recreate
    wait_app
    login
    touch "$root/.password-confirmed"
}

wait_app() {
    local attempt state
    for ((attempt=1; attempt<=100; attempt++)); do
        state=$(docker inspect -f '{{.State.Status}}' omniroute)
        [[ $state != exited && $state != dead ]] || fail 'Контейнер остановлен. См. docker logs omniroute.'
        if curl --noproxy '*' -4 -fs --max-time 3 "$base/api/auth/status" | jq -e '.authenticated==false' >/dev/null; then
            return 0
        fi
        sleep 2
    done
    fail 'OmniRoute не готов. Проверьте ресурсы VPS и логи.'
}

https() {
    local host=$1 path=$2
    shift 2
    curl --noproxy '*' --resolve "$host:443:127.0.0.1" --max-time 40 -sS "$@" "https://$host$path"
}

verify() {
    local attempt code
    echo 'Ожидание доверенного HTTPS-сертификата для панели и API...'
    for ((attempt=1; attempt<=45; attempt++)); do
        if https "$panel" /api/auth/status -f --max-time 4 2>/dev/null | jq -e '.authenticated==false' >/dev/null &&
            https "$api" /v1/models -o /dev/null --max-time 5 2>/dev/null; then break; fi
        sleep 3
    done
    https "$panel" /api/auth/status -f | jq -e '.authenticated==false' >/dev/null
    code=$(https "$panel" /api/keys -o /dev/null -w '%{http_code}')
    [[ $code == 401 || $code == 403 ]] || fail "Проверьте защиту панели: HTTP $code."
    code=$(https "$api" /v1/models -o /dev/null -w '%{http_code}')
    [[ $code == 401 || $code == 403 ]] || fail "API без ключа: HTTP $code вместо 401/403."
    if [[ $api != "$panel" ]]; then
        [[ $(https "$api" /dashboard -o /dev/null -w '%{http_code}') == 404 ]] || fail 'Панель доступна на API-домене.'
    fi
    if [[ -s $root/first-key ]]; then
        sed 's/^/Authorization: Bearer /' "$root/first-key" > "$tmp/bearer"
        https "$api" /v1/models -f -H "@$tmp/bearer" | jq -e '.data|type=="array"' >/dev/null
        echo 'Первый API-ключ проверен.'
    fi
    echo 'Локальная проверка HTTPS, защиты панели и API пройдена.'
}

rotate() {
    managed
    read -rs -p 'Действующий пароль панели: ' password
    echo
    login
    local replacement
    replacement=$(random_password)
    printf '%s\n%s' "$password" "$replacement" | jq -Rs 'split("\n") | {currentPassword:.[0],newPassword:.[1]}' | write_api PATCH settings >/dev/null
    password=$replacement
    printf 'Новый пароль: %s\n' "$password"
    login
    touch "$root/.password-confirmed"
    echo 'Вход подтверждён.'
}

check_tree() {
    local dir=$1 mounts
    [[ -d $dir && ! -L $dir && $(realpath -e "$dir") == "$dir" ]] || fail "Небезопасный путь $dir"
    mounts=$(findmnt -rn -o TARGET)
    if grep -Eq "^${dir}(/|$)" <<< "$mounts"; then fail "Есть точки монтирования в $dir."; fi
}

check_legacy() {
    check_tree "$legacy"
    [[ -f $legacy/docker-compose.yml && ! -L $legacy/docker-compose.yml && ! -L $legacy/data ]] || fail 'Неизвестная структура 9Router.'
    [[ -z $(find "$legacy" -mindepth 1 -maxdepth 1 ! -name docker-compose.yml ! -name data -print -quit) ]] || fail 'В /opt/9router есть посторонние файлы.'
    docker inspect 9router | jq -e '.[0] | (.Config.Image=="decolua/9router:latest") and
        (.Config.Labels["com.docker.compose.project.working_dir"]=="/opt/9router") and
        (.Mounts|length==1 and .[0].Source=="/opt/9router/data" and .[0].Destination=="/app/data")' >/dev/null || fail 'Не удалось подтвердить установку исходного 9Router.'
}

remove_legacy() {
    check_legacy
    docker rm -fv 9router
    rm -rf --one-file-system -- /opt/9router
    if docker network inspect 9router_default >/dev/null 2>&1; then
        docker network rm 9router_default || echo 'Сеть 9Router занята, оставлена.'
    fi
    docker image rm decolua/9router:latest || echo 'Образ 9Router занят или отсутствует.'
    echo 'Контейнер и данные исходного 9Router удалены.'
}

report() {
    printf '\n===== OmniRoute %s =====\nПанель: https://%s/dashboard\nBase URL: https://%s/v1\n' "$version" "$panel" "$api"
    if [[ -n ${password:-} && -s $root/first-key ]]; then
        printf 'Пароль панели: %s\nAPI-ключ: %s\nСохраните их сейчас. Менеджер повторно их не покажет.\n' "$password" "$(<"$root/first-key")"
        rm -- "$root/first-key"
    fi
    printf 'Адреса VPS: %s\n' "$(hostname -I)"
    echo 'Каталог: /opt/omniroute | Менеджер: sudo omniroute-manager'
    echo 'Логи: sudo docker logs --tail 100 omniroute | Перезапуск: sudo docker restart omniroute'
    echo 'Сертификаты: автоматическое продление Caddy. Проверьте доступ извне и подключите провайдера в панели.'
    sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc
    ufw status
}

deploy() {
    local mode=$1 existing=0 current='' needed available
    case $mode in
        install|replace)
            [[ ! -e $root ]] || fail "Уже существует $root. Выберите обслуживание."
            if [[ $mode == install ]]; then
                [[ ! -e $legacy ]] || fail 'Выберите замену 9Router.'
            else
                check_legacy
                echo 'После проверки OmniRoute будут безвозвратно удалены контейнер 9router, /opt/9router со всеми данными, образ и штатная сеть.'
                confirm 'Заменить 9Router и удалить его данные?'
            fi
            domains
            echo 'Только выделенный VPS: менеджер заменит весь /etc/caddy/Caddyfile и настроит UFW и BBR.'
            if [[ -f $config ]]; then
                echo 'Обнаружен существующий Caddyfile. Убедитесь, что на сервере нет других сайтов.'
            fi
            confirm 'Начать установку OmniRoute?'
            dependencies
            if docker inspect --type container omniroute >/dev/null 2>&1 || [[ -n $(ss -H -ltn 'sport = :32128') ]]; then fail 'Контейнер или порт 32128 занят.'; fi
            if [[ $mode == install ]] && docker inspect --type container 9router >/dev/null 2>&1; then fail 'Найден 9Router.'; fi
            if ss -H -lntup '( sport = :80 or sport = :443 )' | grep -v '"caddy"' | grep . >/dev/null; then fail '80 или 443 занят другой службой.'; fi
            ;;
        update|reinstall|domain|endpoint)
            managed
            check_tree "$root"
            existing=1
            current=$version
            if [[ $mode == endpoint ]]; then
                if [[ $panel == "$api" ]]; then echo 'Домен общий, исправление не требуется.'; return 0; fi
                if endpoint_matches 3; then echo "Уже исправлено: https://$api/v1. Обновите страницу через Ctrl+F5."; return 0; fi
                echo "Панель: https://$panel | API: https://$api/v1. Контейнер будет кратковременно остановлен."
                confirm 'Исправить адрес API?'
            elif [[ $mode == reinstall ]]; then
                echo 'Чистая переустановка: все данные, пароли, провайдеры и ключи OmniRoute будут удалены после проверки новой версии.'
                confirm 'Переустановить OmniRoute с удалением данных?'
            elif [[ $mode == domain ]]; then
                domains
                confirm 'Применить новые домены?'
            fi
            ;;
    esac
    if [[ $mode != domain && $mode != endpoint ]]; then latest; fi
    if [[ $mode == update ]]; then
        if [[ $version == "$current" ]]; then echo 'Установлена последняя стабильная версия.'; return 0; fi
        [[ $(printf '%s\n' "$current" "$version" | sort -V | head -1) == "$current" ]] || fail 'Понижение версии запрещено.'
    fi
    if [[ $mode != endpoint ]]; then
        make_proxy
        caddy fmt --overwrite "$tmp/Caddyfile"
        docker pull "$repo:$version"
    else
        [[ $(docker inspect -f '{{.Image}}' omniroute) == "$(docker image inspect -f '{{.Id}}' "$repo:$version")" ]] || fail 'Локальный образ отличается от запущенной версии.'
    fi
    stage=$(mktemp -d /opt/.omniroute.XXXXXXXX)
    mkdir "$stage/new"
    if (( existing )) && [[ -f $root/.replaced-9router ]]; then touch "$stage/new/.replaced-9router"; fi
    if (( existing )) && [[ $mode != reinstall ]]; then
        needed=$(du -sk "$root" | cut -f1)
        available=$(df -Pk /opt | awk 'END{print $4}')
        (( available > needed+262144 )) || fail 'Недостаточно места для безопасного обновления.'
        cp -p "$root/runtime.env" "$stage/new/"
        if [[ -f $root/.password-confirmed ]]; then touch "$stage/new/.password-confirmed"; fi
    else
        new_env
    fi
    manifest "$mode"
    if (( ! existing )); then
        firewall
        tune
    fi
    if (( existing )); then
        stopped=1
        compose "$root" stop
        if [[ $mode == endpoint ]]; then
            find "$root" -mindepth 1 -maxdepth 1 ! -name compose.yaml ! -name endpoint.js ! -name endpoint.path ! -name manager.info -exec cp -a --reflink=auto -t "$stage/new" -- {} +
        elif [[ $mode != reinstall ]]; then
            cp -a --reflink=auto "$root/data" "$stage/new/data"
        fi
        mv -T "$root" "$stage/previous"
    fi
    mv -T "$stage/new" "$root"
    switched=1
    compose "$root" up -d --force-recreate
    wait_app
    if (( ! existing )) || [[ $mode == reinstall ]]; then bootstrap; fi
    if [[ $mode != endpoint ]]; then publish; fi
    verify
    verify_endpoint
    install -m 700 "${BASH_SOURCE[0]}" "$tmp/manager"
    install -m 700 "$tmp/manager" /usr/local/sbin/omniroute-manager
    switched=0 stopped=0 proxy_changed=0
    report
    if (( existing )); then rm -rf --one-file-system -- "$stage/previous"; fi
    if [[ $mode == replace ]]; then
        remove_legacy
        touch "$root/.replaced-9router"
    fi
    echo 'Операция завершена.'
}

uninstall() {
    managed
    check_tree "$root"
    echo 'Удалить OmniRoute, базу, ключи, конфигурацию сайта и менеджер? Docker, Caddy, UFW и правила SSH останутся.'
    confirm 'Удалить OmniRoute и все его данные?'
    printf ':80 {\n    respond 404\n}\n' > "$tmp/Caddyfile"
    publish
    compose "$root" down
    proxy_changed=0
    rm -rf --one-file-system -- /opt/omniroute
    rm -f /usr/local/sbin/omniroute-manager
    if [[ -f $sysfile ]] && grep -qx '# OmniRoute Manager' "$sysfile"; then rm -- "$sysfile"; fi
    docker image rm "$repo:$version" || echo 'Образ используется либо уже удалён.'
    echo 'OmniRoute удалён. Сетевые параметры ядра сохранятся до перезагрузки.'
}

firewall_ready() {
    local port=${SSH_CONNECTION##* }
    if [[ -z $port ]]; then
        port=$(ss -H -lntp | awk '/"sshd"/{sub(/^.*:/,"",$4); print $4; exit}') || return 1
    fi
    [[ $port =~ ^[0-9]+$ ]] || return 1
    LC_ALL=C ufw status verbose | awk -v ssh="$port/tcp" '
        /^Status: active$/ {active=1}
        /^Default: deny \(incoming\), allow \(outgoing\)/ {policy=1}
        / (ALLOW|LIMIT|DENY|REJECT) / {
            if ($1!=ssh && $1!="80/tcp" && $1!="443/tcp" && $1!="443/udp") bad=1
            if ($2=="(v6)") {family=6; offset=1} else {family=4; offset=0}
            if ($(2+offset)!="ALLOW" || $(3+offset)!="IN" || $(4+offset)!="Anywhere") bad=1
            if (!seen[$1,family]++) count++
        }
        END {exit !(active && policy && !bad && count==8)}'
}

menu_status() {
    local -a info=()
    local panel api installed latest_tag running names status keys models
    if [[ $(sysctl -n net.ipv4.tcp_congestion_control) == bbr && $(sysctl -n net.core.default_qdisc) == fq ]]; then
        marks[8]=$tick
    fi
    if command -v ufw >/dev/null && firewall_ready; then marks[9]=$tick; fi
    [[ -f $root/manager.info && -f $root/compose.yaml && -f $root/runtime.env && -d $root/data ]] || return 0
    mapfile -t info < "$root/manager.info" || return 0
    panel=${info[0]:-}; api=${info[1]:-}; installed=${info[3]:-}
    valid_host "$panel" && valid_host "$api" && [[ $installed =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 0
    if [[ -f $root/.password-confirmed ]]; then marks[5]=$tick; fi
    if [[ -f $root/.replaced-9router && ! -e $legacy ]] && names=$(timeout 2 docker ps -a --format '{{.Names}}') && ! grep -Fxq 9router <<< "$names"; then
        marks[4]=$tick
    fi
    if running=$(timeout 2 docker inspect -f '{{.State.Running}} {{.Config.Image}}' omniroute) && [[ $running == "true $repo:$installed" ]]; then
        marks[1]=$tick
    fi
    if latest_tag=$(release_version --max-time 3) && [[ $latest_tag =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        if [[ $installed == "$latest_tag" ]]; then
            marks[2]=$tick
        elif [[ $(printf '%s\n' "$installed" "$latest_tag" | sort -V | head -1) == "$installed" ]]; then
            marks[2]=$'\033[33m↑ Доступна версия '"$latest_tag"$'\033[0m'
        fi
    fi
    status=$(https "$panel" /api/auth/status --max-time 2) || return 0
    models=$(https "$api" /v1/models --max-time 2 -o /dev/null -w '%{http_code}') || return 0
    marks[6]=$tick
    if [[ $api != "$panel" ]] && endpoint_matches 2; then marks[12]=$tick; fi
    [[ -n ${marks[1]:-} && ( $models == 401 || $models == 403 ) ]] || return 0
    jq -e '.authenticated==false' <<< "$status" >/dev/null || return 0
    keys=$(https "$panel" /api/keys --max-time 2 -o /dev/null -w '%{http_code}') || return 0
    if [[ $keys == 401 || $keys == 403 ]]; then marks[7]=$tick; fi
}

show_menu() {
    local -a marks=()
    local tick=$'\033[32m✔️\033[0m' line number mark
    menu_status 2>/dev/null || true
    while IFS= read -r line; do
        mark=''
        if [[ $line =~ ^[[:space:]]*([0-9]+)[[:space:]] ]]; then
            number=${BASH_REMATCH[1]}
            mark=${marks[number]:-}
        fi
        printf '%s%s\n' "$line" "${mark:+  $mark}"
    done <<'MENU'

            OmniRoute Manager
  1  Установить на чистый VPS
  2  Обновить до стабильного релиза с сохранением данных
  3  Переустановить начисто с новым паролем и ключом
  4  Заменить 9Router с удалением его данных
  5  Сменить пароль панели
  6  Изменить домены и настроить HTTPS
  7  Проверить состояние и доступность
  8  Применить BBR и FQ
  9  Перенастроить UFW
 10  Показать последние 100 строк лога
 11  Удалить OmniRoute
 12  Исправить адрес API в разделе «Эндпоинт»
  0  Выход
MENU
}

run_action() {
    begin_action
    case $1 in
        1) deploy install ;;
        2) deploy update ;;
        3) deploy reinstall ;;
        4) deploy replace ;;
        5) rotate ;;
        6) deploy domain ;;
        7) managed; compose "$root" ps; report; verify ;;
        8) tune ;;
        9) managed; firewall ;;
        10) managed; docker logs --tail 100 omniroute ;;
        11) uninstall ;;
        12) deploy endpoint ;;
        *) fail 'Неизвестный пункт меню.' ;;
    esac
}

main() {
    preflight
    local choice result
    while true; do
        show_menu
        read -r -p 'Выбор: ' choice || break
        [[ $choice != 0 ]] || break
        set +e
        ( set -e; run_action "$choice" )
        result=$?
        set -e
        if (( result == 130 )) || [[ $choice == 11 && $result == 0 && ! -e $root ]]; then break; fi
    done
}

main
