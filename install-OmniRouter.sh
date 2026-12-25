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
fq_unit=/etc/systemd/system/omniroute-fq.service
swap_unit=/etc/systemd/system/omniswap.swap
swap_sys=/etc/sysctl.d/99-omniroute-swap.conf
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

select_version() {
    local requested
    read -r -p 'Версия OmniRoute (например, 3.8.54): ' requested
    requested=${requested#v}
    [[ $requested =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail 'Версия должна иметь формат X.Y.Z.'
    version=$requested
    echo "Выбрана версия OmniRoute: $version"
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

wan_device() {
    ip -o route show default | awk '{for (field=1; field<NF; field++) if ($field=="dev") {print $(field+1); exit}}'
}

root_queue() {
    tc qdisc show dev "$1" | awk '$4=="root" {print $2; exit}'
}

owned_file() {
    [[ ! -L $1 ]] && { [[ ! -e $1 ]] || grep -qx '# OmniRoute Manager' "$1"; }
}

fq_ready() {
    local device
    device=$(wan_device) || return 1
    [[ -n $device && $(root_queue "$device") == fq && $(sysctl -n net.ipv4.tcp_congestion_control) == bbr &&
        $(sysctl -n net.core.default_qdisc) == fq ]] && systemctl is-enabled --quiet omniroute-fq.service
}

tune() {
    modprobe tcp_bbr 2>/dev/null || true
    modprobe sch_fq 2>/dev/null || true
    if ! grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control; then
        echo 'BBR недоступен. Настройки ядра оставлены без изменений.'
        return
    fi
    local device queue
    device=$(wan_device)
    if [[ ! $device =~ ^[a-zA-Z0-9_.-]+$ || ! -d /sys/class/net/$device ]]; then
        echo 'Не определён основной интерфейс. Настройки не изменены.'
        return
    fi
    queue=$(root_queue "$device")
    case $queue in
        fq|fq_codel|pfifo_fast) ;;
        *) echo "На $device очередь $queue — не заменяю нестандартную конфигурацию."; return ;;
    esac
    if ! owned_file "$sysfile" || ! owned_file "$fq_unit"; then fail 'Найдены чужие настройки FQ.'; fi
    cat > "$tmp/omniroute-fq.service" <<EOF
# OmniRoute Manager
[Unit]
Description=OmniRoute FQ on $device
Wants=network-online.target
After=network-online.target
ConditionPathExists=/sys/class/net/$device
[Service]
Type=oneshot
ExecStart=$(command -v tc) qdisc replace dev $device root fq
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
EOF
    systemd-analyze verify "$tmp/omniroute-fq.service"
    printf '%s\n' '# OmniRoute Manager' 'net.core.default_qdisc = fq' 'net.ipv4.tcp_congestion_control = bbr' > "$tmp/sysctl"
    sysctl -p "$tmp/sysctl"
    install -m 644 "$tmp/sysctl" "$sysfile"
    install -m 644 "$tmp/omniroute-fq.service" "$fq_unit"
    systemctl daemon-reload
    systemctl enable omniroute-fq.service
    if [[ $queue != fq ]] || ! systemctl is-active --quiet omniroute-fq.service; then
        systemctl restart omniroute-fq.service
    fi
    fq_ready || fail "Не подтверждён FQ на $device."
    tc qdisc show dev "$device"
    sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc
}

swap_ready() {
    [[ -f /omniswap && ! -L /omniswap && $(stat -c '%u:%a:%s' /omniswap) == 0:600:2147483648 &&
        $(sysctl -n vm.swappiness) == 10 ]] && grep -q '^/omniswap ' /proc/swaps &&
        systemctl is-enabled --quiet omniswap.swap
}

setup_swap() {
    if swap_ready; then echo 'Swap уже настроен.'; return 0; fi
    if [[ -n $(swapon --noheadings --show=NAME) ]] || grep -Eq '^[^#[:space:]]+[[:space:]]+[^[:space:]]+[[:space:]]+swap[[:space:]]' /etc/fstab; then
        echo 'Найден существующий swap. Оставляю его без изменений.'
        return 0
    fi
    if [[ ! $(findmnt -no FSTYPE -T /) =~ ^(ext4|xfs)$ ]] || (( $(df -Pk / | awk 'END{print $4}') < 4194304 )); then
        echo 'Для swap нужна ext4 или XFS и не менее 4 ГиБ свободного места.'
        return 0
    fi
    if [[ -e /omniswap || -L /omniswap ]] || ! owned_file "$swap_unit" || ! owned_file "$swap_sys"; then fail 'Пути для swap заняты.'; fi
    cat > "$tmp/omniswap.swap" <<'EOF'
# OmniRoute Manager
[Unit]
Description=OmniRoute 2 GiB swap
[Swap]
What=/omniswap
[Install]
WantedBy=swap.target
EOF
    systemd-analyze verify "$tmp/omniswap.swap"
    printf '%s\n' '# OmniRoute Manager' 'vm.swappiness = 10' > "$tmp/swappiness"
    if ! dd if=/dev/zero of=/omniswap bs=1M count=2048 conv=excl status=none; then
        fail 'Не удалось создать /omniswap. Проверьте свободное место.'
    fi
    chmod 600 /omniswap
    if ! mkswap /omniswap || ! install -m 644 "$tmp/omniswap.swap" "$swap_unit" ||
        ! systemctl daemon-reload || ! systemctl enable --now omniswap.swap; then
        if ! grep -q '^/omniswap ' /proc/swaps; then
            systemctl disable omniswap.swap || true
            rm -f /omniswap "$swap_unit"
            systemctl daemon-reload
        fi
        fail 'Ошибка включения swap.'
    fi
    install -m 644 "$tmp/swappiness" "$swap_sys"
    sysctl -p "$swap_sys"
    swap_ready || fail 'Swap не прошёл проверку.'
    swapon --show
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

image_rules() {
    cat <<'JSON'
{
  "default": [
    {
      "models": [
        {
          "name": "gpt-6.3-astra",
          "protocol": "codex"
        }
      ],
      "when": [
        {
          "path": "input",
          "op": "exists"
        },
        {
          "path": "tool_choice",
          "op": "neq",
          "value": "none"
        }
      ],
      "params": {
        "tools": [
          {
            "type": "image_generation",
            "quality": "high",
            "output_format": "png"
          }
        ]
      }
    }
  ]
}
JSON
}

image_route_ready() {
    local dir=$root/image-route
    [[ -s $dir/checksums ]] &&
        image_rules | cmp -s - "$dir/payloadRules.json" &&
        timeout 5 docker exec -i omniroute sha256sum -c - < "$dir/checksums" >/dev/null
}

prepare_image_route() {
    local dir=$stage/new/image-route target file encoded chunks=/app/.build/next/server/chunks
    mkdir "$dir"
    image_rules > "$dir/payloadRules.json"
    if [[ $version == 3.8.56 ]]; then
        # The 3.8.56 SSE watcher overlooks image-only results and splits large frames at 64 KiB.
        docker run --rm -i --network none --read-only --entrypoint node "$repo:$version" --input-type=commonjs - > "$tmp/watchers" <<'NODE'
const fs = require('node:fs');
const {createHash} = require('node:crypto');
const {Script} = require('node:vm');
const builds = {
  27528:'e3f5f82d6244634949bee7b655c6479f24e9dcfbf78071369725c2590e34862a',
  59897:'9369ddfe948375fe6b4b9437d5c274caf6f889e73fb475346e05eee2f7d751ec',
  8162:'fce69701d5280191a4305485bb7e78300688682b3da68b49202831b89553420e'
};
function imageResult(frame) {
  if (!frame.includes('response.output_item.done')) return false;
  const line = frame.split('\n', 3).find(s => s.startsWith('data:'));
  if (!line) return false;
  const data = line.slice(5);
  const marker = /"result"\s*:\s*"[A-Za-z0-9+/]{32}/.exec(data);
  if (!marker) return false;
  try {
    const prefix = data.slice(0, marker.index);
    const event = JSON.parse(prefix + '"result":true}}');
    return event.type === 'response.output_item.done' && event.item?.type === 'image_generation_call'
      && event.item.result === true && !['failed','incomplete'].includes(event.item.status);
  } catch { return false; }
}
const sample = {type:'response.output_item.done',item:{type:'image_generation_call',status:'completed',result:'A'.repeat(80000)}};
const frame = 'event: response.output_item.done\ndata: '+JSON.stringify(sample);
if (!imageResult(frame.slice(0,65536)) || imageResult(frame.replace('completed','failed')) ||
    imageResult(frame.replace('image_generation_call','message')) || imageResult('data: {}')) throw Error('SSE test');
for (const [id,hash] of Object.entries(builds)) {
  const src = fs.readFileSync('/app/.build/next/server/chunks/'+id+'.js','utf8');
  const needle = 'return{note(a){if(a){for(d+=a;;)';
  if (createHash('sha256').update(src).digest('hex') !== hash || src.split(needle).length !== 2)
    throw Error('Неизвестная сборка OmniRoute. Операция отменена.');
  const patched = src.replace(needle, () => imageResult.toString()+';const checkFrame=l;l=frame=>{if(!e&&imageResult(frame))e=true;checkFrame(frame)};'+needle);
  new Script(patched);
  console.log(id, Buffer.from(patched).toString('base64'));
}
NODE
        while read -r file encoded; do
            [[ $file =~ ^[0-9]+$ ]] || fail 'Неверный номер модуля.'
            printf %s "$encoded" | base64 -d > "$dir/$file.js"
        done < "$tmp/watchers"
    else
        echo 'Другая версия OmniRoute. Использую штатный обработчик SSE. Проверьте генерацию после обновления.'
    fi
    for file in "$dir"/*.js "$dir/payloadRules.json"; do
        [[ -f $file ]] || continue
        chmod 644 "$file"
        target="$chunks/$(basename "$file")"
        if [[ $file == *.json ]]; then target=/app/config/payloadRules.json; fi
        printf '%s  %s\n' "$(sha256sum "$file" | cut -d' ' -f1)" "$target" >> "$dir/checksums"
        sed -i "/^      - \.\/data:/a\\      - './image-route/$(basename "$file"):$target:ro'" "$stage/new/compose.yaml"
    done
}

manifest() {
    local file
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
    if [[ $1 == images_on || $1 == images_off ]]; then
        sed '/^      - .*\.\/image-route\//d' "$root/compose.yaml" > "$stage/new/compose.yaml"
        for file in endpoint.js endpoint.path; do
            if [[ -f $root/$file ]]; then cp -p "$root/$file" "$stage/new/"; fi
        done
    else
        prepare_endpoint "$1"
    fi
    if [[ $1 == images_on || ( $1 != images_off && $1 != endpoint && -f $root/image-route/checksums ) ]]; then
        prepare_image_route
    fi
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

stream_proxy() {
    cat <<'EOF'
    @public path /v1 /v1/* /v1beta /v1beta/*
    handle @public {
        reverse_proxy 127.0.0.1:32128 {
            flush_interval -1
            header_up X-Real-IP {remote_host}
            transport http {
                dial_timeout 5s
                keepalive 60s
            }
        }
    }
EOF
}

make_proxy() {
    local file=$tmp/Caddyfile
    [[ $email =~ ^[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+$ ]] || fail 'Проверьте email в manager.info.'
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
        echo '    reverse_proxy 127.0.0.1:32128' >> "$file"
    else
        stream_proxy >> "$file"
        printf '%s\n' '    handle {' '        reverse_proxy 127.0.0.1:32128' '    }' >> "$file"
    fi
    echo '}' >> "$file"
    if [[ $api != "$panel" ]]; then
        {
            echo "$api {"
            stream_proxy
            cat <<EOF
    handle {
        respond 404
    }
}
EOF
        } >> "$file"
    fi
    caddy fmt --overwrite "$file"
    caddy validate --config "$file" --adapter caddyfile
}

stream_ready() {
    grep -Eq '^[[:space:]]*flush_interval -1$' "$config" &&
        curl --noproxy '*' -fsS --max-time 2 http://127.0.0.1:2019/config/apps/http/servers/ |
        jq -e 'any(.. | objects; .handler=="reverse_proxy" and .flush_interval == -1 and any(.upstreams[]?; .dial=="127.0.0.1:32128"))' >/dev/null
}

apply_stream() {
    managed
    make_proxy
    if cmp -s "$tmp/Caddyfile" "$config" && stream_ready; then echo 'Caddy уже настроен.'; return 0; fi
    confirm 'Заменить конфигурацию сайта менеджера и перечитать Caddy без перезапуска Docker?'
    publish
    stream_ready || fail 'Активная конфигурация Caddy не подтверждена.'
    verify
    proxy_changed=0
    echo 'Caddy: flush_interval -1 активен для API.'
}

native_images() {
    timeout 10 docker exec -i --user 1000:1000 omniroute node --input-type=commonjs - "$1" <<'NODE'
const fs = require('node:fs');
const Database = require('better-sqlite3');
const enable = process.argv[2] === 'enable';
const route = '/app/.build/next/server/app/api/v1/images/generations/route.js';
if (enable && (!fs.existsSync(route) || !fs.readFileSync(route,'utf8').includes('codexNativeImages'))) {
    process.exit(2);
}
const database = new Database('/app/data/storage.sqlite', {fileMustExist:true, readonly:!enable, timeout:3000});
const value = database.prepare("SELECT value FROM key_value WHERE namespace='settings' AND key='codexNativeImages'");
if (enable && value.get()?.value !== 'true') {
    database.prepare("INSERT INTO key_value(namespace,key,value) VALUES ('settings','codexNativeImages','true') ON CONFLICT(namespace,key) DO UPDATE SET value=excluded.value").run();
}
const active = value.get()?.value === 'true';
database.close();
process.exitCode = active ? 0 : 1;
NODE
}

enable_images() {
    if native_images enable && native_images status; then
        echo 'Codex Native Images: включено. Доступ конкретной модели зависит от подписки.'
    else
        echo 'Настройка изображений не подтверждена. Проверьте совместимость сборки.' >&2
        return 1
    fi
}

diagnostics() {
    managed
    local device
    device=$(wan_device)
    uptime
    free -h
    swapon --show
    sysctl vm.swappiness net.ipv4.tcp_congestion_control net.core.default_qdisc
    if [[ -n $device ]]; then tc qdisc show dev "$device"; fi
    docker stats --no-stream --format '{{.Name}} CPU {{.CPUPerc}} RAM {{.MemUsage}}' omniroute
    docker inspect -f 'OOM={{.State.OOMKilled}} restarts={{.RestartCount}}' omniroute
    docker logs --since 6h --tail 5000 omniroute 2>&1 | awk '
        /ECONNRESET/{resets++}
        /event-loop lag [0-9]+ms/{count++; sub(/.*event-loop lag /,""); if ($1+0>peak) peak=$1+0}
        END{printf "6h / 5000 lines: ECONNRESET=%d event-loop lag=%d max=%d ms\n",resets,count,peak}'
    curl --noproxy '*' -fsS --max-time 5 http://127.0.0.1:32128/healthz || echo 'Проверка healthz не прошла.'
    echo
    curl --noproxy '*' -sS --max-time 8 -o /dev/null -w 'Docker: HTTP %{http_code}, TTFB %{time_starttransfer}s\n' http://127.0.0.1:32128/v1/models || echo 'Docker не ответил.'
    https "$api" /v1/models --max-time 8 -o /dev/null -w 'Caddy: HTTP %{http_code}, TTFB %{time_starttransfer}s\n' || echo 'Caddy не ответил.'
    echo 'Проверка с VDS без ключа: 401/403 ожидаемы. Это не время генерации модели.'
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
            echo 'Только выделенный VPS: заменю Caddyfile, настрою UFW, BBR/FQ, Codex Native Images и при отсутствии swap создам 2 ГиБ.'
            if [[ -f $config ]]; then
                echo 'Обнаружен существующий Caddyfile. Убедитесь, что на сервере нет других сайтов.'
            fi
            confirm 'Начать установку OmniRoute?'
            dependencies
            if docker inspect --type container omniroute >/dev/null 2>&1 || [[ -n $(ss -H -ltn 'sport = :32128') ]]; then fail 'Контейнер или порт 32128 занят.'; fi
            if [[ $mode == install ]] && docker inspect --type container 9router >/dev/null 2>&1; then fail 'Найден 9Router.'; fi
            if ss -H -lntup '( sport = :80 or sport = :443 )' | grep -v '"caddy"' | grep . >/dev/null; then fail '80 или 443 занят другой службой.'; fi
            ;;
        update|version|reinstall|domain|endpoint|images_on|images_off)
            managed
            check_tree "$root"
            existing=1
            current=$version
            if [[ $mode == images_on || $mode == images_off ]]; then
                if [[ $mode == images_on ]]; then
                    if image_route_ready; then echo 'Уже включено.'; return 0; fi
                    docker exec omniroute cat /app/config/payloadRules.json | jq -e 'all(.[]; . == [])' >/dev/null || fail 'Есть свои правила payloadRules. Сначала проверьте их.'
                    confirm 'Добавить инструмент изображений для Astra и перезапустить контейнер?'
                else
                    [[ -f $root/image-route/checksums ]] || fail 'Уже отключено.'
                    confirm 'Убрать правило Astra и исправление SSE, перезапустить контейнер?'
                fi
            elif [[ $mode == endpoint ]]; then
                if [[ $panel == "$api" ]]; then echo 'Домен общий, исправление не требуется.'; return 0; fi
                if endpoint_matches 3; then echo "Уже исправлено: https://$api/v1. Обновите страницу через Ctrl+F5."; return 0; fi
                echo "Панель: https://$panel | API: https://$api/v1. Контейнер будет кратковременно остановлен."
                confirm 'Исправить адрес API?'
            elif [[ $mode == reinstall ]]; then
                echo 'Чистая переустановка: все данные, пароли, провайдеры и ключи OmniRoute будут удалены после проверки новой версии.'
                confirm 'Переустановить OmniRoute с удалением данных?'
            elif [[ $mode == version ]]; then
                echo "Текущая версия OmniRoute: $current"
                select_version
                [[ $version != "$current" ]] || fail 'Указана уже установленная версия.'
                echo 'Данные, пароль панели, API-ключи и настройки будут сохранены. При ошибке менеджер восстановит предыдущую версию.'
                confirm "Установить OmniRoute $version?"
            elif [[ $mode == domain ]]; then
                domains
                confirm 'Применить новые домены?'
            fi
            ;;
    esac
    if [[ $mode != domain && $mode != endpoint && $mode != version && $mode != images_* ]]; then latest; fi
    if [[ $mode == update ]]; then
        if [[ $version == "$current" ]]; then echo 'Установлена последняя стабильная версия.'; return 0; fi
        [[ $(printf '%s\n' "$current" "$version" | sort -V | head -1) == "$current" ]] || fail 'Понижение версии запрещено.'
    fi
    if [[ $mode != endpoint && $mode != images_* ]]; then
        make_proxy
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
        setup_swap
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
    if (( ! existing )) || [[ $mode == reinstall ]]; then
        bootstrap
        enable_images || echo 'Для повторной настройки используйте пункт 15.'
    fi
    if [[ $mode != endpoint && $mode != images_* ]]; then publish; fi
    if [[ -f $root/image-route/checksums ]]; then
        image_route_ready || fail 'Не удалось проверить правила изображений.'
    fi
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
    echo 'Удалить OmniRoute, базу, ключи, конфигурацию сайта и менеджер? Docker, Caddy, UFW и системный swap останутся.'
    confirm 'Удалить OmniRoute и все его данные?'
    printf ':80 {\n    respond 404\n}\n' > "$tmp/Caddyfile"
    publish
    compose "$root" down
    proxy_changed=0
    rm -rf --one-file-system -- /opt/omniroute
    rm -f /usr/local/sbin/omniroute-manager
    if [[ -f $fq_unit ]] && owned_file "$fq_unit"; then
        systemctl disable --now omniroute-fq.service
        rm -- "$fq_unit"
        systemctl daemon-reload
    fi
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
    local panel api installed running names
    if [[ -f $sysfile && $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null) == bbr && $(sysctl -n net.core.default_qdisc 2>/dev/null) == fq ]]; then marks[8]=$tick; fi
    if [[ -f $swap_sys && -f /omniswap && $(sysctl -n vm.swappiness 2>/dev/null) == 10 ]]; then marks[14]=$tick; fi
    if [[ -f /etc/omniroute-firewall.applied ]]; then marks[9]=$tick; fi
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
        if grep -Eq '^[[:space:]]*flush_interval -1$' "$config"; then marks[13]=$tick; fi
        if [[ -f $root/.native-images-enabled ]]; then marks[15]=$tick; fi
        if [[ -f $root/image-route/checksums ]]; then marks[17]=$tick; fi
    fi
    # Меню не должно ждать GitHub и HTTPS. Сетевые проверки выполняются отдельным пунктом диагностики.
    if [[ -n ${marks[1]:-} ]]; then
        marks[6]=$tick
        if [[ -s $root/endpoint.js && -s $root/endpoint.path ]]; then marks[12]=$tick; fi
        marks[7]=$tick
    fi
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
 13  Оптимизировать потоковую передачу Caddy
 14  Настроить Swap 2 ГиБ
 15  Включить Codex Native Images
 16  Диагностика сети и производительности
 17  Включить генерацию изображений в Astra (Responses API)
 18  Отключить правило изображений Astra и исправление SSE
  19  Установить выбранную версию или откатить OmniRoute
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
        8) confirm 'Применить BBR и FQ на основном интерфейсе?'; tune ;;
        9) managed; firewall ;;
        10) managed; docker logs --tail 100 omniroute ;;
        11) uninstall ;;
        12) deploy endpoint ;;
        13) apply_stream ;;
        14) confirm 'Создать постоянный swap 2 ГиБ и установить swappiness 10?'; setup_swap ;;
        15) managed; confirm 'Включить Codex для поддерживаемых моделей изображений без префикса?'; enable_images ;;
        16) diagnostics ;;
        17) deploy images_on ;;
        18) deploy images_off ;;
        19) deploy version ;;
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
