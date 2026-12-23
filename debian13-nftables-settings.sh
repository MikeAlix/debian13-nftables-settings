#!/usr/bin/env bash
# =============================================================================
#  debian13-nftables-settings.sh
#  Самостоятельный менеджер nftables для Debian 13: открытие/закрытие портов,
#  DNAT-проброс портов во внутреннюю сеть Incus и правила безопасности.
#
#  Скрипт сам создаёт и обслуживает таблицу inet debian13_settings и
#  /etc/nftables.conf. Таблица Incus inet incus не изменяется.
# =============================================================================

set -Eeuo pipefail
umask 077

SCRIPT_VERSION="2.5.0"

STATE_DIR="/etc/debian13-nftables-settings"
PORTS_FILE="${STATE_DIR}/ports.conf"
FORWARDS_FILE="${STATE_DIR}/forwards.conf"
NFT_CONFIG="/etc/nftables.conf"
INIT_MARKER="${STATE_DIR}/initialized"
LOCK_FILE="/run/debian13-nftables-settings.lock"
FORCE_SSH=0

if [[ -t 1 ]]; then
  C_RED=$'\e[31m'; C_GREEN=$'\e[32m'; C_YELLOW=$'\e[33m'
  C_BLUE=$'\e[34m'; C_BOLD=$'\e[1m'; C_RESET=$'\e[0m'
else
  C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""; C_BOLD=""; C_RESET=""
fi

info() { printf '%s[*]%s %s\n' "$C_BLUE" "$C_RESET" "$*"; }
ok()   { printf '%s[+]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '%s[!]%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
die()  { printf '%s[x]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
debian13-nftables-settings.sh — управление nftables для Debian 13

Использование:
  sudo bash debian13-nftables-settings.sh                 # интерактивное меню
  sudo bash debian13-nftables-settings.sh <команда> ...   # CLI для автоматизации
  sudo bash debian13-nftables-settings.sh --force-ssh <команда> ... # обойти SSH-защиту

Интерактивный режим:
  menu, interactive                   Открыть меню (также без аргументов)

Порты:
  open <ports>[/tcp|udp] [tcp|udp]   Открыть входящие порты (список через запятую и диапазоны)
  close <ports>[/tcp|udp] [tcp|udp]  Закрыть входящие порты (список через запятую и диапазоны)
  ports                              Показать все разрешённые входящие порты

Проброс портов (DNAT, IPv4):
  forward add <tcp|udp> <внешний_порт> <ip_назначения>:<порт> [--iface IFACE] [--comment "Текст"]
  forward del <tcp|udp> <внешний_порт> [--iface IFACE]
  forward list
  --force-ssh, --force            Отключить SSH-защиту (аварийный режим)

Настройки и безопасность:
  apply       Применить сохранённые порты, пробросы и правила безопасности
  security    Применить правила безопасности (входят также в apply)
  status      Показать состояние таблиц, портов и пробросов

Примеры:
  sudo bash debian13-nftables-settings.sh              # меню с подсказками
  sudo bash debian13-nftables-settings.sh open 8080
  sudo bash debian13-nftables-settings.sh open 443/tcp
  sudo bash debian13-nftables-settings.sh open 51820/udp
  sudo bash debian13-nftables-settings.sh open 80,443,8444-8452
  sudo bash debian13-nftables-settings.sh open '80,443,8444-8452' tcp
  sudo bash debian13-nftables-settings.sh open '80/tcp,443/tcp,51820/udp'
  sudo bash debian13-nftables-settings.sh close 8080
  sudo bash debian13-nftables-settings.sh forward add tcp 8080 10.10.0.25:80
  sudo bash debian13-nftables-settings.sh forward add tcp 2324 10.69.26.227:2325 --iface ens3 --comment "Веб-сервис контейнера"
  sudo bash debian13-nftables-settings.sh forward add udp 51820 10.10.0.30:51820 --iface eth0
  sudo bash debian13-nftables-settings.sh forward del tcp 8080
  sudo bash debian13-nftables-settings.sh forward list
  sudo bash debian13-nftables-settings.sh status

Важно:
  - Скрипт самостоятельный: сам создаёт таблицу inet debian13_settings и
    управляет /etc/nftables.conf (прежний конфиг сохраняется в резервную копию).
  - При первом запуске в список разрешённых портов попадают уже слушающие
    публичные TCP/UDP-порты и текущие SSH-порты. Дальше open/close управляют
    всем списком разрешённых портов.
  - Таблица Incus inet incus не изменяется. Для проброса нужен включённый
    forwarding и доступный маршрут до внутреннего IP Incus.
  - --force-ssh отключает только проверки SSH-порта (применение без SSH-порта,
    закрытие SSH-порта, DNAT на SSH-порт). Синтаксис nft -c проверяется всегда.
    Используйте только при доступе через консоль провайдера.
  - Внешний интерфейс для проброса определяется по default route; при
    нескольких маршрутах укажите его в меню или через --iface.
EOF
}

require_root() {
  [[ "${EUID:-$(id -u)}" -eq 0 ]] || die "Запустите скрипт от root (sudo bash $0 ...)."
}

require_nft() {
  command -v nft >/dev/null 2>&1 || die "Команда nft не найдена (пакет nftables)."
}

acquire_lock() {
  require_root
  command -v flock >/dev/null 2>&1 || die "Команда flock не найдена (пакет util-linux)."
  local lock_dir
  lock_dir=$(dirname "$LOCK_FILE")
  [[ -d "$lock_dir" ]] || mkdir -p "$lock_dir" || die "Не удалось создать ${lock_dir}"
  exec 9>"$LOCK_FILE" || die "Не удалось открыть lock-файл ${LOCK_FILE}"
  if ! flock -n 9; then
    exec 9>&- || true
    die "Уже выполняется другой экземпляр debian13-nftables-settings (lock ${LOCK_FILE})."
  fi
}

configure_nftables_service_override() {
  command -v systemctl >/dev/null 2>&1 || return 0
  [[ -d /run/systemd/system ]] || return 0
  local dropin_dir="/etc/systemd/system/nftables.service.d"
  local dropin="${dropin_dir}/10-debian13-nftables-settings.conf"
  local tmp
  mkdir -p "$dropin_dir" || { warn "Не удалось создать ${dropin_dir}"; return 1; }
  chmod 755 "$dropin_dir" 2>/dev/null || true
  if [[ -f "$dropin" ]]; then
    if ! grep -qF '# Managed by debian13-nftables-settings.sh' "$dropin" 2>/dev/null; then
      warn "Файл ${dropin} уже существует и не управляется скриптом — не изменяю."
      return 1
    fi
    if grep -qF 'ExecStop=-/usr/sbin/nft delete table inet debian13_settings' "$dropin" 2>/dev/null; then
      return 0
    fi
  fi
  tmp=$(mktemp "${dropin_dir}/.debian13-settings.XXXXXX") \
    || { warn "Не удалось создать временный drop-in для nftables.service"; return 1; }
  if ! cat > "$tmp" <<'EOF'
# Managed by debian13-nftables-settings.sh
[Service]
ExecStop=
ExecStop=-/usr/sbin/nft delete table inet debian13_settings
EOF
  then
    rm -f "$tmp"
    warn "Не удалось записать drop-in для nftables.service"
    return 1
  fi
  chmod 644 "$tmp" || { rm -f "$tmp"; warn "Не удалось выставить права на drop-in"; return 1; }
  mv -f "$tmp" "$dropin" || { rm -f "$tmp"; warn "Не удалось установить ${dropin}"; return 1; }
  if ! systemctl daemon-reload >/dev/null 2>&1; then
    warn "Не удалось выполнить systemctl daemon-reload после установки drop-in"
    return 1
  fi
  ok "systemd: nftables.service больше не делает flush ruleset при stop/restart"
  return 0
}

legacy_table_present() {
  nft list table inet debian13_setup >/dev/null 2>&1
}

settings_table_present() {
  nft list table inet debian13_settings >/dev/null 2>&1
}

normalize_port() {
  local value="$1"
  [[ "$value" =~ ^[0-9]{1,5}$ ]] || return 1
  value=$((10#$value))
  (( value >= 1 && value <= 65535 )) || return 1
  printf '%s' "$value"
}

validate_proto() {
  [[ "$1" == "tcp" || "$1" == "udp" ]]
}

validate_iface_format() {
  [[ "$1" =~ ^[A-Za-z0-9_.:-]{1,15}$ ]]
}

validate_iface() {
  validate_iface_format "$1" && ip link show dev "$1" >/dev/null 2>&1
}

validate_ipv4() {
  local ip="$1" a b c d octet
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  IFS=. read -r a b c d <<< "$ip"
  for octet in "$a" "$b" "$c" "$d"; do
    [[ "$octet" =~ ^(0|[1-9][0-9]{0,2})$ ]] || return 1
    (( 10#$octet <= 255 )) || return 1
  done
  # Не разрешаем unspecified, loopback и multicast/broadcast в качестве цели.
  (( 10#$a != 0 && 10#$a != 127 && 10#$a < 224 )) || return 1
  return 0
}

validate_comment() {
  local comment="$1" bytes
  [[ -z "$comment" ]] && return 0
  if [[ "$comment" == *$'\n'* || "$comment" == *$'\r'* || "$comment" == *$'\t'* || "$comment" == *'"'* || "$comment" == *\\* ]]; then
    return 1
  fi
  bytes=$(printf '%s' "$comment" | wc -c)
  (( bytes <= 100 )) || return 1
  return 0
}

trim_comment() {
  local value="$1"
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  printf '%s' "$value"
}

detect_wan_iface() {
  local iface=""
  iface=$(ip -4 route show default 2>/dev/null \
    | awk '{for (i=1; i<=NF; i++) if ($i=="dev") {print $(i+1); exit}}')
  if [[ -z "$iface" ]]; then
    iface=$(ip -6 route show default 2>/dev/null \
      | awk '{for (i=1; i<=NF; i++) if ($i=="dev") {print $(i+1); exit}}')
  fi
  [[ -n "$iface" ]] || return 1
  printf '%s' "$iface"
}

current_ssh_ports() {
  local sshd_out="" socket_listen=""
  {
    sshd_out=$(sshd -T -C user=root,host=localhost,addr=127.0.0.1 2>/dev/null || sshd -T 2>/dev/null || true)
    if [[ -n "$sshd_out" ]]; then
      printf '%s\n' "$sshd_out" | awk '$1 == "port" {print $2}' || true
    fi
    if command -v systemctl >/dev/null 2>&1; then
      socket_listen=$(systemctl show ssh.socket -p Listen --value 2>/dev/null || true)
      if [[ -n "$socket_listen" ]]; then
        printf '%s\n' "$socket_listen" | grep -oE '\]:[0-9]+' | sed 's/^.*://' || true
        printf '%s\n' "$socket_listen" | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}:[0-9]+' | sed 's/^.*://' || true
        printf '%s\n' "$socket_listen" | grep -oE '(^|[[:space:]])\*:[0-9]+' | sed 's/^.*://' || true
      fi
    fi
    if command -v ss >/dev/null 2>&1; then
      ss -ltnp 2>/dev/null | awk '$1 == "LISTEN" && /users:\(\("sshd"/ {print $4}' \
        | sed -E 's/.*:([0-9]+)$/\1/' || true
    fi
  } | awk '/^[0-9]+$/ {n=$1+0; if (n >= 1 && n <= 65535) print n}' | sort -nu
}

ssh_ports_allowed() {
  local ssh_port item found detected=0
  while IFS= read -r ssh_port; do
    [[ -n "$ssh_port" ]] || continue
    detected=1
    for item in "${FORWARDS[@]}"; do
      if [[ "$item" == "tcp ${ssh_port} "* ]]; then
        warn "SSH: сохранённый проброс перехватывает ${ssh_port}/tcp. Проверьте forward list."
        return 1
      fi
    done
    found=0
    for item in "${PORTS[@]:-}"; do
      if [[ "$item" == "tcp ${ssh_port}" ]]; then
        found=1
        break
      fi
    done
    if [[ "$found" != "1" ]]; then
      warn "SSH: текущий порт ${ssh_port}/tcp не открыт в сохраняемой конфигурации — сервер может стать недоступен."
      return 1
    fi
  done < <(current_ssh_ports)
  if [[ "$detected" != "1" ]]; then
    warn "SSH: не удалось определить текущие SSH-порты — конфигурация не применена."
    return 1
  fi
  return 0
}

add_port_entry() {
  local proto="$1" port="$2" item
  for item in "${PORTS[@]:-}"; do
    if [[ "$item" == "${proto} ${port}" ]]; then return 0; fi
  done
  PORTS+=("${proto} ${port}")
}

snapshot_public_listeners() {
  command -v ss >/dev/null 2>&1 || return 0
  local listen_output rule port proto incus_addrs="" has_incus=0
  if command -v ip >/dev/null 2>&1; then
    if ip -o link show 2>/dev/null | awk -F': ' '$2 ~ /^incusbr/ {found=1} END {exit(found ? 0 : 1)}'; then
      has_incus=1
    fi
    incus_addrs=$(ip -o addr show 2>/dev/null \
      | awk '$2 ~ /^incusbr/ {split($4,a,"/"); print a[1]}' \
      | tr '\n' ' ' | sed 's/ $//' || true)
  fi
  listen_output=$(ss -lntu 2>/dev/null) || return 0
  while IFS= read -r rule; do
    [[ -n "$rule" ]] || continue
    port="${rule%/*}"
    proto="${rule#*/}"
    [[ "$port" =~ ^[0-9]+$ ]] || continue
    [[ "$proto" == "tcp" || "$proto" == "udp" ]] || continue
    add_port_entry "$proto" "$port"
  done < <(printf '%s\n' "$listen_output" | awk -v incus_addrs="$incus_addrs" -v has_incus="$has_incus" '
    BEGIN { n_incus=split(incus_addrs, incus, " ") }
    {
      loc=$5
      if (loc !~ /:[0-9]+$/) next
      pos=0
      for (i=length(loc); i>=1; i--) {
        if (substr(loc,i,1)==":") { pos=i; break }
      }
      if (pos==0) next
      addr=substr(loc,1,pos-1)
      port=substr(loc,pos+1)
      gsub(/^\[/,"",addr); gsub(/\]$/,"",addr)
      sub(/%.*$/,"",addr)
      if (addr ~ /^127\./ || addr=="::1" || addr ~ /^::ffff:127\./) next
      if (addr ~ /^fe80:/) next
      skip=0
      for (i=1; i<=n_incus; i++) if (addr==incus[i]) { skip=1; break }
      if (skip) next
      if ($1=="udp" && (port=="68" || port=="546")) next
      if ($1=="udp" && has_incus==1 && (port=="67" || port=="547") && (addr=="0.0.0.0" || addr=="::" || addr=="*")) next
      if (port+0 < 1 || port+0 > 65535) next
      if ($1 != "tcp" && $1 != "udp") next
      print port "/" $1
    }' | sort -u)
}

initialize_ports_once() {
  [[ -f "$INIT_MARKER" ]] && return 0
  PORTS=()
  if [[ -f "$PORTS_FILE" ]]; then load_ports; fi
  if legacy_table_present; then
    local tcp_old udp_old p
    tcp_old=$(base_set_ports allowed_tcp_ports || true)
    udp_old=$(base_set_ports allowed_udp_ports || true)
    for p in $tcp_old; do add_port_entry tcp "$p"; done
    for p in $udp_old; do add_port_entry udp "$p"; done
  fi
  snapshot_public_listeners
  local ssh_ports_raw p
  ssh_ports_raw=$(current_ssh_ports || true)
  for p in $ssh_ports_raw; do add_port_entry tcp "$p"; done
  local has_tcp=0 item
  for item in "${PORTS[@]:-}"; do
    if [[ "$item" == tcp\ * ]]; then has_tcp=1; break; fi
  done
  if [[ "$has_tcp" == "0" ]]; then add_port_entry tcp 22; fi
  save_ports || die "Не удалось сохранить начальный список портов"
  : > "$INIT_MARKER" || die "Не удалось создать ${INIT_MARKER}"
  chmod 600 "$INIT_MARKER"
  info "Порты: сформирован начальный список из текущих SSH-портов и публично слушающих TCP/UDP-портов"
}

ensure_ready() {
  require_root
  require_nft
  command -v ip >/dev/null 2>&1 || die "Команда ip не найдена (пакет iproute2)."
  install -d -m 700 "$STATE_DIR" || die "Не удалось создать ${STATE_DIR}"
  [[ -f "$PORTS_FILE" ]] || : >> "$PORTS_FILE" || die "Не удалось создать ${PORTS_FILE}"
  [[ -f "$FORWARDS_FILE" ]] || : >> "$FORWARDS_FILE" || die "Не удалось создать ${FORWARDS_FILE}"
  chmod 600 "$PORTS_FILE" "$FORWARDS_FILE" || die "Не удалось выставить права на файлы состояния"
  initialize_ports_once
}

load_ports() {
  PORTS=()
  local proto port normalized entry
  [[ -f "$PORTS_FILE" ]] || return 0
  while read -r proto port || [[ -n "$proto" ]]; do
    if [[ -z "$proto" && -z "$port" ]]; then continue; fi
    if validate_proto "$proto" && normalized=$(normalize_port "$port"); then
      entry="${proto} ${normalized}"
      PORTS+=("$entry")
    fi
  done < "$PORTS_FILE"
  if (( ${#PORTS[@]} > 0 )); then
    mapfile -t PORTS < <(printf '%s\n' "${PORTS[@]}" | sort -u)
  fi
}

save_ports() {
  local tmp
  tmp=$(mktemp "${STATE_DIR}/.ports.XXXXXX") || return 1
  if (( ${#PORTS[@]} > 0 )); then
    printf '%s\n' "${PORTS[@]}" | sort -u > "$tmp" || { rm -f "$tmp"; return 1; }
  else
    : > "$tmp" || { rm -f "$tmp"; return 1; }
  fi
  chmod 600 "$tmp" || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$PORTS_FILE"
}

load_forwards() {
  FORWARDS=()
  local proto ext_port iface target_ip target_port comment ep tp
  [[ -f "$FORWARDS_FILE" ]] || return 0
  while read -r proto ext_port iface target_ip target_port comment || [[ -n "$proto" ]]; do
    if [[ -z "$proto" && -z "$ext_port" && -z "$iface" && -z "$target_ip" && -z "$target_port" ]]; then
      continue
    fi
    comment=$(trim_comment "$comment")
    if validate_proto "$proto" \
       && validate_iface_format "$iface" \
       && validate_ipv4 "$target_ip" \
       && ep=$(normalize_port "$ext_port") \
       && tp=$(normalize_port "$target_port") \
       && validate_comment "$comment"; then
      FORWARDS+=("${proto} ${ep} ${iface} ${target_ip} ${tp}${comment:+ ${comment}}")
    fi
  done < "$FORWARDS_FILE"
  if (( ${#FORWARDS[@]} > 0 )); then
    mapfile -t FORWARDS < <(printf '%s\n' "${FORWARDS[@]}" | sort -u)
  fi
}

save_forwards() {
  local tmp
  tmp=$(mktemp "${STATE_DIR}/.forwards.XXXXXX") || return 1
  if (( ${#FORWARDS[@]} > 0 )); then
    printf '%s\n' "${FORWARDS[@]}" | sort -u > "$tmp" || { rm -f "$tmp"; return 1; }
  else
    : > "$tmp" || { rm -f "$tmp"; return 1; }
  fi
  chmod 600 "$tmp" || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$FORWARDS_FILE"
}

parse_port_list() {
  # Порт(ы): 80,443,8444-8452,51820/udp; опционально общий протокол вторым аргументом.
  [[ $# -ge 1 && $# -le 2 ]] || die "Укажите порт(ы): <port>[-<port>][/tcp|udp],... [tcp|udp]."
  local spec="$1" extra="${2:-}" token p inproto proto start end n key
  local -a tokens=() result=()
  local -A seen=()
  PARSED_PORTS=()
  if [[ -n "$extra" ]]; then
    extra="${extra,,}"
    validate_proto "$extra" || die "Протокол должен быть tcp или udp: ${extra}"
  fi
  [[ -n "$spec" ]] || die "Пустой список портов."
  [[ "$spec" != *, && "$spec" != *$'\n'* && "$spec" != *$'\r'* ]] || die "Некорректный список портов."
  IFS=',' read -r -a tokens <<< "$spec"
  for token in "${tokens[@]}"; do
    [[ ! "$token" =~ [0-9][[:space:]]+[0-9] ]] || die "Разделяйте порты запятыми."
    token="${token//[[:space:]]/}"
    [[ -n "$token" ]] || die "Пустой элемент в списке портов: ${spec}"
    proto="$extra"
    p="$token"
    if [[ "$token" == */* ]]; then
      p="${token%%/*}"
      inproto="${token#*/}"
      inproto="${inproto,,}"
      validate_proto "$inproto" || die "Протокол должен быть tcp или udp: ${inproto}"
      if [[ -n "$extra" && "$extra" != "$inproto" ]]; then
        die "Протокол указан дважды и не совпадает: ${token} и ${extra}"
      fi
      proto="$inproto"
    fi
    [[ -n "$proto" ]] || proto="tcp"
    if [[ "$p" =~ ^([0-9]{1,5})-([0-9]{1,5})$ ]]; then
      start=$(normalize_port "${BASH_REMATCH[1]}") || die "Некорректный порт в диапазоне: ${p}"
      end=$(normalize_port "${BASH_REMATCH[2]}") || die "Некорректный порт в диапазоне: ${p}"
      (( start <= end )) || die "Диапазон портов задан наоборот: ${p}"
      for (( n=start; n<=end; n++ )); do
        key="${proto} ${n}"
        if [[ -z "${seen[$key]:-}" ]]; then
          seen["$key"]=1
          result+=("$key")
        fi
      done
    else
      p=$(normalize_port "$p") || die "Некорректный порт: ${p} (ожидается 1..65535)"
      key="${proto} ${p}"
      if [[ -z "${seen[$key]:-}" ]]; then
        seen["$key"]=1
        result+=("$key")
      fi
    fi
  done
  (( ${#result[@]} > 0 )) || die "Не указаны порты."
  PARSED_PORTS=("${result[@]}")
}

generate_settings_file() {
  local path="$1"
  local entry proto ext_port iface target_ip target_port port comment
  local tcp_ports="" udp_ports=""
  for entry in "${PORTS[@]:-}"; do
    [[ -n "$entry" ]] || continue
    read -r proto port <<< "$entry"
    if [[ "$proto" == "tcp" ]]; then
      tcp_ports="${tcp_ports:+${tcp_ports}, }${port}"
    elif [[ "$proto" == "udp" ]]; then
      udp_ports="${udp_ports:+${udp_ports}, }${port}"
    fi
  done

  {
    cat <<'EOF'
#!/usr/sbin/nft -f
# Managed by debian13-nftables-settings.sh
# Самостоятельная таблица; Incus inet incus не изменяется.

table inet debian13_settings
delete table inet debian13_settings

table inet debian13_settings {
    set allowed_tcp_ports {
        type inet_service
EOF
    if [[ -n "$tcp_ports" ]]; then
      printf '        elements = { %s }\n' "$tcp_ports"
    fi
    cat <<'EOF'
    }

    set allowed_udp_ports {
        type inet_service
EOF
    if [[ -n "$udp_ports" ]]; then
      printf '        elements = { %s }\n' "$udp_ports"
    fi
    cat <<'EOF'
    }

    chain prerouting {
        type nat hook prerouting priority dstnat; policy accept;
EOF
    if (( ${#FORWARDS[@]} > 0 )); then
      for entry in "${FORWARDS[@]}"; do
        read -r proto ext_port iface target_ip target_port comment <<< "$entry"
        if [[ -n "$comment" ]]; then
          printf '        iifname "%s" meta nfproto ipv4 %s dport %s dnat ip to %s:%s comment "%s"\n' \
            "$iface" "$proto" "$ext_port" "$target_ip" "$target_port" "$comment"
        else
          printf '        iifname "%s" meta nfproto ipv4 %s dport %s dnat ip to %s:%s comment "d13ns-fwd:%s:%s"\n' \
            "$iface" "$proto" "$ext_port" "$target_ip" "$target_port" "$proto" "$ext_port"
        fi
      done
    fi
    cat <<'EOF'
    }

    chain input {
        type filter hook input priority 0; policy drop;

        iifname "lo" accept
        iifname != "lo" ip saddr 127.0.0.0/8 drop
        iifname != "lo" ip6 saddr ::1 drop
        ct state invalid drop
        ct state established,related accept

        # Отбрасываем NULL, XMAS и заведомо некорректные комбинации TCP-флагов.
        tcp flags & (fin|syn|rst|psh|ack|urg) == 0 drop
        tcp flags & (fin|syn|rst|psh|ack|urg) == (fin|psh|urg) drop
        tcp flags & (fin|syn) == (fin|syn) drop
        tcp flags & (syn|rst) == (syn|rst) drop

        # Весь ICMPv6 нужен для IPv6: ошибки, NDP (RS/RA), MLD.
        # echo-request ограничиваем, остальные типы принимаем.
        icmpv6 type echo-request limit rate 5/second burst 10 packets accept
        icmpv6 type echo-request drop
        meta l4proto ipv6-icmp accept

        # IPv4: важные ICMP-ошибки и ping с ограничением.
        icmp type { destination-unreachable, time-exceeded, parameter-problem } accept
        icmp type echo-request limit rate 5/second burst 10 packets accept
        icmp type echo-request drop

        # DHCPv4/DHCPv6-клиент на этом хосте.
        udp sport 67 udp dport 68 accept
        udp sport 547 udp dport 546 accept

        # Все разрешённые входящие порты (SSH, открытые пользователем и т.д.).
        tcp dport @allowed_tcp_ports accept
        udp dport @allowed_udp_ports accept

        # Обслуживание контейнеров Incus: DHCP/DNS до хоста.
        iifname "incusbr*" udp dport { 53, 67, 547 } accept
        iifname "incusbr*" tcp dport 53 accept
    }

    chain forward {
        type filter hook forward priority 0; policy drop;

        ct state invalid drop
        ct state established,related accept
        ct status dnat accept
        iifname "incusbr*" accept
        iifname "veth*" accept
        iifname "tap*" accept
    }
}
EOF
  } > "$path"
}

apply_settings() {
  ensure_ready
  load_ports
  load_forwards
  if (( ${#FORWARDS[@]} > 0 )) && [[ -r /proc/sys/net/ipv4/ip_forward ]] \
     && [[ "$(</proc/sys/net/ipv4/ip_forward)" != "1" ]]; then
    warn "net.ipv4.ip_forward=0 — DNAT-пробросы не будут работать, пока forwarding не включён."
  fi

  if [[ "$FORCE_SSH" == "1" ]]; then
    warn "--force-ssh: проверка наличия SSH-портов в разрешённом списке отключена."
  elif ! ssh_ports_allowed; then
    warn "Конфигурация не применена: текущий SSH-порт должен оставаться открытым. Откройте SSH-порт и повторите."
    return 1
  fi

  local persistent_tmp runtime_tmp rollback_file=""
  persistent_tmp=$(mktemp "${NFT_CONFIG%/*}/.nftables.conf.XXXXXX") \
    || { warn "Не удалось создать временный файл nftables"; return 1; }
  runtime_tmp=$(mktemp "${STATE_DIR}/.runtime-rules.XXXXXX") \
    || { rm -f "$persistent_tmp"; warn "Не удалось создать временный файл применения правил"; return 1; }

  generate_settings_file "$persistent_tmp" \
    || { rm -f "$persistent_tmp" "$runtime_tmp"; warn "Не удалось сформировать правила nftables"; return 1; }
  chmod 644 "$persistent_tmp" || { rm -f "$persistent_tmp" "$runtime_tmp"; warn "Не удалось выставить права на файл настроек"; return 1; }

  if ! {
    if legacy_table_present; then
      printf 'delete table inet debian13_setup\n'
    fi
    cat "$persistent_tmp"
  } > "$runtime_tmp"; then
    rm -f "$persistent_tmp" "$runtime_tmp"
    warn "Не удалось сформировать runtime-правила nftables"
    return 1
  fi

  if ! nft -c -f "$runtime_tmp" >/dev/null; then
    rm -f "$persistent_tmp" "$runtime_tmp"
    warn "nftables: проверка конфигурации не прошла; действующие правила не изменены"
    return 1
  fi

  if [[ -f "$NFT_CONFIG" ]]; then
    rollback_file=$(mktemp "${STATE_DIR}/.rollback.XXXXXX") \
      || { rm -f "$persistent_tmp" "$runtime_tmp"; warn "Не удалось создать временную резервную копию ${NFT_CONFIG}"; return 1; }
    cp -a "$NFT_CONFIG" "$rollback_file" \
      || { rm -f "$persistent_tmp" "$runtime_tmp" "$rollback_file"; warn "Не удалось сохранить резервную копию ${NFT_CONFIG}"; return 1; }
    if ! grep -qF '# Managed by debian13-nftables-settings.sh' "$NFT_CONFIG" 2>/dev/null \
       && [[ ! -f "${STATE_DIR}/nftables.conf.backup" ]]; then
      cp -a "$NFT_CONFIG" "${STATE_DIR}/nftables.conf.backup" \
        || { rm -f "$persistent_tmp" "$runtime_tmp" "$rollback_file"; warn "Не удалось сохранить исходный ${NFT_CONFIG}"; return 1; }
    fi
  fi

  mv -f "$persistent_tmp" "$NFT_CONFIG" \
    || { rm -f "$persistent_tmp" "$runtime_tmp" "$rollback_file"; warn "Не удалось записать ${NFT_CONFIG}"; return 1; }
  if ! nft -f "$runtime_tmp"; then
    rm -f "$runtime_tmp"
    if [[ -n "$rollback_file" ]]; then
      mv -f "$rollback_file" "$NFT_CONFIG" || warn "Не удалось восстановить ${NFT_CONFIG}. Копия сохранена в ${rollback_file}"
    else
      rm -f "$NFT_CONFIG" || warn "Не удалось удалить ${NFT_CONFIG}"
    fi
    warn "nftables: не удалось применить правила"
    return 1
  fi
  rm -f "$runtime_tmp" "$rollback_file"
  if command -v systemctl >/dev/null 2>&1; then
    configure_nftables_service_override || true
    systemctl enable nftables.service >/dev/null 2>&1 || warn "Не удалось включить nftables.service в автозагрузку"
  fi
  ok "nftables применены: портов ${#PORTS[@]}, пробросов ${#FORWARDS[@]}, security rules включены"
}

cmd_open() {
  parse_port_list "$@"
  ensure_ready
  load_ports
  local entry item proto port labels="" already_labels=""
  local -A opened=()
  local -a old_ports=("${PORTS[@]}")
  local -a new_entries=() already_entries=()
  for item in "${PORTS[@]}"; do opened["$item"]=1; done
  for entry in "${PARSED_PORTS[@]}"; do
    if [[ -z "${opened[$entry]:-}" ]]; then
      PORTS+=("$entry")
      new_entries+=("$entry")
    else
      already_entries+=("$entry")
    fi
  done
  if (( ${#new_entries[@]} > 0 )); then
    save_ports || die "Не удалось сохранить список портов"
  fi
  if ! apply_settings; then
    if (( ${#new_entries[@]} > 0 )); then
      PORTS=("${old_ports[@]}")
      save_ports || warn "Не удалось восстановить список портов"
    fi
    die "Не удалось применить настройки; изменения отменены"
  fi
  for entry in "${new_entries[@]}"; do
    read -r proto port <<< "$entry"
    labels="${labels:+${labels}, }${port}/${proto}"
  done
  if (( ${#new_entries[@]} > 0 )); then
    ok "Открыты порты: ${labels}"
  fi
  for entry in "${already_entries[@]}"; do
    read -r proto port <<< "$entry"
    already_labels="${already_labels:+${already_labels}, }${port}/${proto}"
  done
  if (( ${#already_entries[@]} > 0 )); then
    ok "Уже были открыты: ${already_labels}"
  fi
}

cmd_close() {
  parse_port_list "$@"
  ensure_ready
  load_ports
  local entry item proto port labels="" absent_labels="" has_tcp=0 ssh_port
  local -A requested=()
  local -a next=() removed=() absent=()
  local -a old_ports=("${PORTS[@]}")
  for entry in "${PARSED_PORTS[@]}"; do
    requested["$entry"]=1
    if [[ "$entry" == tcp\ * ]]; then has_tcp=1; fi
  done
  if [[ "$has_tcp" == "1" ]]; then
    if [[ "$FORCE_SSH" == "1" ]]; then
      warn "--force-ssh: защита от закрытия SSH-портов отключена."
    else
      local detected=0
      while IFS= read -r ssh_port; do
        [[ -n "$ssh_port" ]] || continue
        detected=1
        for entry in "${PARSED_PORTS[@]}"; do
          proto="${entry%% *}"
          port="${entry##* }"
          if [[ "$proto" == "tcp" && "$ssh_port" == "$port" ]]; then
            die "Порт ${port}/tcp используется текущим SSH. Сначала переведите SSH на другой порт — закрытие этого порта заблокирует сервер."
          fi
        done
      done < <(current_ssh_ports)
      if [[ "$detected" != "1" ]]; then
        die "Не удалось определить текущие SSH-порты — не могу безопасно закрыть TCP-порты."
      fi
    fi
  fi
  for item in "${PORTS[@]:-}"; do
    [[ -n "$item" ]] || continue
    if [[ -n "${requested[$item]:-}" ]]; then
      requested["$item"]=removed
      removed+=("$item")
    else
      next+=("$item")
    fi
  done
  if (( ${#removed[@]} == 0 )); then
    info "Указанные порты не открыты."
    return 0
  fi
  for entry in "${PARSED_PORTS[@]}"; do
    if [[ "${requested[$entry]}" != removed ]]; then absent+=("$entry"); fi
  done
  if (( ${#next[@]} > 0 )); then PORTS=("${next[@]}"); else PORTS=(); fi
  save_ports || die "Не удалось сохранить список портов"
  if ! apply_settings; then
    PORTS=("${old_ports[@]}")
    save_ports || warn "Не удалось восстановить список портов"
    die "Не удалось применить настройки; изменения отменены"
  fi
  for entry in "${removed[@]}"; do
    read -r proto port <<< "$entry"
    labels="${labels:+${labels}, }${port}/${proto}"
  done
  ok "Закрыты порты: ${labels}"
  for entry in "${absent[@]}"; do
    read -r proto port <<< "$entry"
    absent_labels="${absent_labels:+${absent_labels}, }${port}/${proto}"
  done
  if (( ${#absent[@]} > 0 )); then
    info "Не были открыты: ${absent_labels}"
  fi
}

cmd_ports() {
  require_root
  load_ports
  local entry proto port tcp_list="" udp_list=""
  for entry in "${PORTS[@]:-}"; do
    [[ -n "$entry" ]] || continue
    read -r proto port <<< "$entry"
    if [[ "$proto" == "tcp" ]]; then tcp_list="${tcp_list:+${tcp_list} }${port}"; else udp_list="${udp_list:+${udp_list} }${port}"; fi
  done
  printf 'Разрешённые входящие порты (debian13-nftables-settings):\n'
  printf '  tcp: %s\n' "${tcp_list:-нет}"
  printf '  udp: %s\n' "${udp_list:-нет}"
}

base_set_ports() {
  local set_name="$1"
  nft -n list set inet debian13_setup "$set_name" 2>/dev/null \
    | tr '\n' ' ' \
    | sed -n 's/.*elements = {\([^}]*\)}.*/\1/p' \
    | tr ',' '\n' \
    | sed 's/[[:space:]]//g' \
    | awk '/^[0-9]+$/' \
    | sort -nu \
    | tr '\n' ' ' \
    | sed 's/ $//' || true
}

cmd_forward_add() {
  local proto="" ext_port="" target="" iface="" comment="" p="" ep="" iif="" tip="" tport="" entry=""
  local existing="" existing_tip="" existing_tport="" existing_comment=""
  local -a pos=() old_forwards=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --iface) [[ $# -ge 2 ]] || die "--iface требует имя интерфейса"; iface="$2"; shift 2 ;;
      --iface=*) iface="${1#*=}"; shift ;;
      --comment|-c) [[ $# -ge 2 ]] || die "--comment требует текст"; comment="$2"; shift 2 ;;
      --comment=*) comment="${1#*=}"; shift ;;
      --force-ssh|--force) FORCE_SSH=1; shift ;;
      -*) die "Неизвестная опция: $1" ;;
      *) pos+=("$1"); shift ;;
    esac
  done
  [[ ${#pos[@]} -eq 3 ]] || die "Использование: forward add <tcp|udp> <внешний_порт> <ip_назначения>:<порт> [--iface IFACE] [--comment \"Текст\"]"
  proto="${pos[0]}"; ext_port="${pos[1]}"; target="${pos[2]}"
  proto="${proto,,}"
  comment=$(trim_comment "$comment")
  validate_proto "$proto" || die "Протокол должен быть tcp или udp: ${proto}"
  validate_comment "$comment" || die "Некорректный комментарий: не более 100 байт, без переводов строк, табуляции, кавычек и обратной косой черты."
  ext_port=$(normalize_port "$ext_port") || die "Некорректный внешний порт: ${pos[1]}"
  [[ "$target" != *:*:* ]] || die "Цель должна быть в формате IPv4:порт (IPv6 не поддерживается): ${target}"
  [[ "$target" == *:* ]] || die "Цель должна быть в формате <ip_назначения>:<порт>, например 10.10.0.25:80"
  tip="${target%:*}"; tport="${target##*:}"
  validate_ipv4 "$tip" || die "Некорректный IPv4-адрес назначения: ${tip}"
  tport=$(normalize_port "$tport") || die "Некорректный внутренний порт: ${target##*:}"

  require_root
  require_nft
  command -v ip >/dev/null 2>&1 || die "Команда ip не найдена (пакет iproute2)."
  if [[ -z "$iface" ]]; then
    iface=$(detect_wan_iface) || die "Не удалось определить внешний интерфейс по default route. Укажите --iface явно."
  fi
  validate_iface "$iface" || die "Интерфейс не найден или имеет некорректное имя: ${iface}"

  ensure_ready
  load_forwards
  load_ports
  if [[ "$proto" == "tcp" && "$FORCE_SSH" != "1" ]]; then
    local ssh_port
    while IFS= read -r ssh_port; do
      [[ -n "$ssh_port" ]] || continue
      if [[ "$ssh_port" == "$ext_port" ]]; then
        die "Внешний порт ${ext_port}/tcp используется текущим SSH. Проброс перехватит SSH-трафик на ${iface} и заблокирует доступ к серверу."
      fi
    done < <(current_ssh_ports)
  elif [[ "$proto" == "tcp" ]]; then
    warn "--force-ssh: проверка конфликта DNAT с SSH-портом отключена."
  fi
  if [[ " ${PORTS[*]:-} " == *" ${proto} ${ext_port} "* ]]; then
    warn "Порт ${ext_port}/${proto} уже открыт на хосте: DNAT на ${iface} будет перехватывать входящий трафик до локальной службы."
  fi
  entry="${proto} ${ext_port} ${iface} ${tip} ${tport}${comment:+ ${comment}}"
  for existing in "${FORWARDS[@]:-}"; do
    [[ -n "$existing" ]] || continue
    read -r p ep iif existing_tip existing_tport existing_comment <<< "$existing"
    if [[ "$p" == "$proto" && "$ep" == "$ext_port" && "$iif" == "$iface" ]]; then
      if [[ "$existing_tip" == "$tip" && "$existing_tport" == "$tport" ]]; then
        if [[ "$existing_comment" == "$comment" ]]; then
          ok "Такой проброс уже настроен: ${iface}:${ext_port}/${proto} -> ${tip}:${tport}"
          return 0
        fi
        die "Такой проброс уже настроен, но с другим комментарием. Удалите его (forward del ${proto} ${ext_port} --iface ${iface}) и добавьте заново с нужным --comment."
      fi
      die "Проброс ${proto}/${ext_port} на ${iface} уже настроен на ${existing_tip}:${existing_tport}. Сначала удалите его."
    fi
  done

  old_forwards=("${FORWARDS[@]}")
  FORWARDS+=("$entry")
  save_forwards || die "Не удалось сохранить список пробросов"
  if ! apply_settings; then
    FORWARDS=("${old_forwards[@]}")
    save_forwards || warn "Не удалось восстановить список пробросов"
    die "Не удалось применить настройки; изменения отменены"
  fi
  ok "Проброс добавлен: ${iface}:${ext_port}/${proto} -> ${tip}:${tport}${comment:+ — комментарий: ${comment}}"
}

cmd_forward_del() {
  local proto="" ext_port="" iface="" p="" ep="" iif="" tip="" tport="" comment="" item=""
  local -a pos=() next=() old_forwards=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --iface) [[ $# -ge 2 ]] || die "--iface требует имя интерфейса"; iface="$2"; shift 2 ;;
      --iface=*) iface="${1#*=}"; shift ;;
      -*) die "Неизвестная опция: $1" ;;
      *) pos+=("$1"); shift ;;
    esac
  done
  [[ ${#pos[@]} -eq 2 ]] || die "Использование: forward del <tcp|udp> <внешний_порт> [--iface IFACE]"
  proto="${pos[0]}"; ext_port="${pos[1]}"
  proto="${proto,,}"
  validate_proto "$proto" || die "Протокол должен быть tcp или udp: ${proto}"
  ext_port=$(normalize_port "$ext_port") || die "Некорректный внешний порт: ${pos[1]}"
  if [[ -n "$iface" ]]; then validate_iface_format "$iface" || die "Некорректное имя интерфейса: ${iface}"; fi

  ensure_ready
  load_forwards
  local found=0
  for item in "${FORWARDS[@]:-}"; do
    [[ -n "$item" ]] || continue
    read -r p ep iif tip tport comment <<< "$item"
    if [[ "$p" == "$proto" && "$ep" == "$ext_port" ]] && { [[ -z "$iface" ]] || [[ "$iif" == "$iface" ]]; }; then
      found=1
    else
      next+=("$item")
    fi
  done
  if [[ "$found" == "0" ]]; then
    info "Проброс ${proto}/${ext_port} не найден."
    return 0
  fi
  old_forwards=("${FORWARDS[@]}")
  if (( ${#next[@]} > 0 )); then FORWARDS=("${next[@]}"); else FORWARDS=(); fi
  save_forwards || die "Не удалось сохранить список пробросов"
  if ! apply_settings; then
    FORWARDS=("${old_forwards[@]}")
    save_forwards || warn "Не удалось восстановить список пробросов"
    die "Не удалось применить настройки; изменения отменены"
  fi
  ok "Проброс ${proto}/${ext_port} удалён"
}

cmd_forward_list() {
  require_root
  load_forwards
  printf 'Пробросы портов (DNAT, IPv4):\n'
  if (( ${#FORWARDS[@]} == 0 )); then
    printf '  нет\n'
    return 0
  fi
  printf '  %-5s %-8s %-10s %-24s %s\n' "PROTO" "EXT" "IFACE" "TARGET" "COMMENT"
  local proto ext_port iface target_ip target_port comment item
  for item in "${FORWARDS[@]}"; do
    read -r proto ext_port iface target_ip target_port comment <<< "$item"
    printf '  %-5s %-8s %-10s %-24s %s\n' "$proto" "$ext_port" "$iface" "${target_ip}:${target_port}" "$comment"
  done
}

cmd_forward() {
  local action="${1:-}"
  [[ -n "$action" ]] || die "Использование: forward <add|del|list> ..."
  shift
  case "$action" in
    add) cmd_forward_add "$@" ;;
    del|delete|remove) cmd_forward_del "$@" ;;
    list|ls)
      [[ $# -eq 0 ]] || die "Команда forward list не принимает аргументы"
      cmd_forward_list
      ;;
    *) die "Неизвестное действие forward: ${action} (ожидается add, del или list)" ;;
  esac
}

cmd_status() {
  require_root
  require_nft
  command -v ip >/dev/null 2>&1 || die "Команда ip не найдена (пакет iproute2)."
  load_ports
  load_forwards
  local settings_state="отсутствует" item proto port ext_port iface tip tport comment
  if settings_table_present; then settings_state="активна"; fi

  printf '\n%s=== debian13-nftables-settings ===%s\n' "$C_BOLD" "$C_RESET"
  printf '  Таблица inet debian13_settings: %s\n' "$settings_state"
  if legacy_table_present; then
    printf '  Обнаружена таблица inet debian13_setup: будет удалена при apply как конфликтующая\n'
  fi
  printf '  Разрешённые входящие порты:\n'
  if (( ${#PORTS[@]} == 0 )); then
    printf '    нет\n'
  else
    for item in "${PORTS[@]}"; do
      read -r proto port <<< "$item"
      printf '    %s/%s\n' "$port" "$proto"
    done
  fi
  printf '  Пробросы DNAT:\n'
  if (( ${#FORWARDS[@]} == 0 )); then
    printf '    нет\n'
  else
    for item in "${FORWARDS[@]}"; do
      read -r proto ext_port iface tip tport comment <<< "$item"
      printf '    %s/%s (%s) -> %s:%s' "$ext_port" "$proto" "$iface" "$tip" "$tport"
      if [[ -n "$comment" ]]; then printf ' — %s' "$comment"; fi
      printf '\n'
    done
  fi
  printf '  Security rules: входят в таблицу inet debian13_settings\n'
  printf '  Состояние: %s\n' "$STATE_DIR"
  printf '  Конфигурация: %s\n' "$NFT_CONFIG"
}

prompt_value() {
  local prompt="$1" def="${2:-}" answer=""
  if [[ -n "$def" ]]; then
    read -r -p "${prompt} [${def}]: " answer || return 1
    answer="${answer:-$def}"
  else
    read -r -p "${prompt}: " answer || return 1
  fi
  printf '%s' "$answer"
}

prompt_port_interactive() {
  local prompt="$1" answer
  while true; do
    answer=$(prompt_value "$prompt") || return 1
    if [[ "$answer" =~ ^[0-9]{1,5}$ ]] && (( 10#$answer >= 1 && 10#$answer <= 65535 )); then
      printf '%s' "$((10#$answer))"
      return 0
    fi
    warn "Введите целое число от 1 до 65535."
  done
}

prompt_port_list_interactive() {
  local prompt="$1" answer
  while true; do
    answer=$(prompt_value "$prompt") || return 1
    if [[ -n "$answer" ]] && ( parse_port_list "$answer" >/dev/null 2>&1 ); then
      printf '%s' "$answer"
      return 0
    fi
    warn "Введите порт(ы) через запятую и/или диапазон: например 80,443,8444-8452 или 51820/udp."
  done
}

prompt_proto_interactive() {
  local answer
  while true; do
    answer=$(prompt_value "Протокол (tcp/udp)" "tcp") || return 1
    answer="${answer,,}"
    if validate_proto "$answer"; then
      printf '%s' "$answer"
      return 0
    fi
    warn "Протокол должен быть tcp или udp."
  done
}

prompt_target_interactive() {
  local target tip tport
  while true; do
    target=$(prompt_value "IP:порт назначения (например 10.10.0.25:80)") || return 1
    if [[ "$target" == *:*:* ]]; then
      warn "Цель должна быть в формате IPv4:порт (IPv6 не поддерживается): ${target}"
      continue
    fi
    if [[ "$target" != *:* ]]; then
      warn "Формат должен быть IP:порт, например 10.10.0.25:80."
      continue
    fi
    tip="${target%:*}"
    tport="${target##*:}"
    if ! validate_ipv4 "$tip"; then
      warn "Некорректный IPv4-адрес назначения: ${tip}"
      continue
    fi
    if ! tport=$(normalize_port "$tport"); then
      warn "Некорректный порт назначения: ${target##*:}"
      continue
    fi
    printf '%s:%s' "$tip" "$tport"
    return 0
  done
}

prompt_iface_interactive() {
  local detected answer
  detected=$(detect_wan_iface 2>/dev/null || true)
  while true; do
    answer=$(prompt_value "Внешний интерфейс" "$detected") || return 1
    if validate_iface "$answer"; then
      printf '%s' "$answer"
      return 0
    fi
    warn "Интерфейс '${answer}' не найден. Укажите существующий внешний интерфейс."
  done
}

menu_open_port() {
  local ports proto
  ports=$(prompt_port_list_interactive "Порты (через запятую; диапазон 8444-8452)") || return 1
  proto=$(prompt_proto_interactive) || return 1
  ( cmd_open "$ports" "$proto" )
}

menu_close_port() {
  local ports proto
  ( cmd_ports )
  ports=$(prompt_port_list_interactive "Какие порты закрыть (через запятую; диапазон)") || return 1
  proto=$(prompt_proto_interactive) || return 1
  ( cmd_close "$ports" "$proto" )
}

menu_add_forward() {
  local proto ext_port target iface comment
  local -a args=()
  proto=$(prompt_proto_interactive) || return 1
  ext_port=$(prompt_port_interactive "Внешний порт") || return 1
  target=$(prompt_target_interactive) || return 1
  iface=$(prompt_iface_interactive) || return 1
  while true; do
    comment=$(prompt_value "Комментарий (необязательно, Enter — без комментария)") || return 1
    comment=$(trim_comment "$comment")
    if validate_comment "$comment"; then break; fi
    warn "Комментарий: не более 100 байт, без переводов строк, табуляции, кавычек и обратной косой черты."
  done
  args=("$proto" "$ext_port" "$target" --iface "$iface")
  if [[ -n "$comment" ]]; then args+=(--comment "$comment"); fi
  ( cmd_forward_add "${args[@]}" )
}

menu_del_forward() {
  local proto ext_port iface
  local -a args=()
  ( cmd_forward_list )
  load_forwards
  if (( ${#FORWARDS[@]} == 0 )); then
    info "Пробросов нет — удалять нечего."
    return 0
  fi
  proto=$(prompt_proto_interactive) || return 1
  ext_port=$(prompt_port_interactive "Внешний порт") || return 1
  while true; do
    iface=$(prompt_value "Интерфейс (Enter — удалить для всех интерфейсов)") || return 1
    if [[ -z "$iface" ]] || validate_iface_format "$iface"; then break; fi
    warn "Некорректное имя интерфейса '${iface}'."
  done
  args=("$proto" "$ext_port")
  if [[ -n "$iface" ]]; then args+=(--iface "$iface"); fi
  ( cmd_forward_del "${args[@]}" )
}

press_enter() {
  read -r -p "Нажмите Enter для продолжения..." || true
}

interactive_menu() {
  ensure_ready
  local choice
  while true; do
    printf '\n%s=== debian13-nftables-settings: меню ===%s\n' "$C_BOLD" "$C_RESET"
    cat <<'EOF'
  1) Открыть порт
  2) Закрыть порт
  3) Показать открытые порты
  4) Добавить проброс порта (DNAT в сеть Incus)
  5) Удалить проброс порта
  6) Показать пробросы
  7) Применить настройки и security-правила
  8) Статус
  0) Выход
EOF
    read -r -p "Выберите действие [0-8]: " choice || { printf '\n'; break; }
    case "$choice" in
      1) menu_open_port || true ;;
      2) menu_close_port || true ;;
      3) ( cmd_ports ) || true ;;
      4) menu_add_forward || true ;;
      5) menu_del_forward || true ;;
      6) ( cmd_forward_list ) || true ;;
      7) ( apply_settings && ok "security: правила безопасности включены" ) || true ;;
      8) ( cmd_status ) || true ;;
      0|q|Q|exit|выход) break ;;
      *) warn "Нет такого пункта меню." ;;
    esac
    if [[ "$choice" == "0" || "$choice" == "q" || "$choice" == "Q" || "$choice" == "exit" || "$choice" == "выход" ]]; then
      break
    fi
    press_enter
  done
}

main() {
  local command=""
  while [[ $# -gt 0 ]]; do
    case "${1:-}" in
      --force-ssh|--force) FORCE_SSH=1; shift ;;
      --) shift; break ;;
      *) break ;;
    esac
  done
  command="${1:-}"
  case "$command" in
    "")
      if [[ -t 0 && -t 1 ]]; then
        acquire_lock
        interactive_menu
      else
        usage >&2
        exit 2
      fi
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --version)
      printf 'debian13-nftables-settings %s\n' "$SCRIPT_VERSION"
      exit 0
      ;;
    menu|interactive)
      shift
      [[ $# -eq 0 ]] || die "Команда ${command} не принимает аргументы"
      acquire_lock
      interactive_menu
      ;;
    open)
      shift
      acquire_lock
      cmd_open "$@"
      ;;
    close)
      shift
      local -a close_args=()
      for arg in "$@"; do
        case "$arg" in
          --force-ssh|--force) FORCE_SSH=1 ;;
          *) close_args+=("$arg") ;;
        esac
      done
      acquire_lock
      cmd_close "${close_args[@]}"
      ;;
    ports) shift; [[ $# -eq 0 ]] || die "Команда ports не принимает аргументы"; cmd_ports ;;
    forward)
      shift
      case "${1:-}" in
        add|del|delete|remove) acquire_lock ;;
      esac
      cmd_forward "$@"
      ;;
    apply|security)
      local cmd_name="$command"
      shift
      local -a app_args=()
      for arg in "$@"; do
        case "$arg" in
          --force-ssh|--force) FORCE_SSH=1 ;;
          *) app_args+=("$arg") ;;
        esac
      done
      [[ ${#app_args[@]} -eq 0 ]] || die "Команда ${cmd_name} не принимает аргументы"
      acquire_lock
      apply_settings || exit 1
      if [[ "$cmd_name" == "security" ]]; then
        ok "security: правила безопасности включены"
      fi
      ;;
    status) shift; [[ $# -eq 0 ]] || die "Команда status не принимает аргументы"; cmd_status ;;
    *) die "Неизвестная команда: ${command} (см. --help)" ;;
  esac
}

if [[ "${BASH_SOURCE[0]:-$0}" == "$0" ]]; then
  main "$@"
fi
