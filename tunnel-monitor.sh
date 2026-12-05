#!/bin/bash
#
# tunnel-monitor.sh — сквозная проверка xray-выходов и восстановление их маршрутов.
# Читает EXITS из config.sh и параметры из tunnel-monitor.conf (рядом).
#

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_SH="${SCRIPT_DIR}/config.sh"
MON_CONF="${SCRIPT_DIR}/tunnel-monitor.conf"
LOG="${SCRIPT_DIR}/tunnel-monitor.log"

# --- defaults (переопределяются в tunnel-monitor.conf) ---
TG_BOT_TOKEN=""
TG_CHAT_ID=""
PRIMARY_SOCKS=""
ALERT_MODE="always"
ALERT_DOWN_DELAY=600
RESTART_WAIT=10
CHECK_ROUNDS=3    # выход упал, только если не ответил столько проверок подряд
ROUND_PAUSE=5     # пауза между этими проверками, с
CHECK_URLS="https://ifconfig.me/ip https://api.ipify.org"
# Первый адрес доступен для сквозной проверки без локального DNS.
ROUTED_CHECK_URLS=(https://1.1.1.1/cdn-cgi/trace https://example.com/)
REPAIR_HOOK_DIR=/etc/xray-multiwan/repair.d
UPSTREAM_RETRY_INTERVAL=1200
SOCKS_PORT=10808

[ -f "$CONFIG_SH" ] || { echo "no config.sh"; exit 1; }
[ -f "$MON_CONF" ]  || { echo "no tunnel-monitor.conf"; exit 1; }
. "$CONFIG_SH"
. "$MON_CONF"

if [[ "$ALERT_MODE" = global || "$ALERT_MODE" = persistent ]] &&
    ! [[ "$ALERT_DOWN_DELAY" =~ ^(0|[1-9][0-9]*)$ ]]; then
    echo "ALERT_DOWN_DELAY must be a non-negative number of seconds" >&2
    exit 2
fi

MONITOR_NAME="${MONITOR_NAME:-}"
HOSTNAME_S="${MONITOR_NAME:-$(hostname -s 2>/dev/null || hostname)}"
case "${1:-}" in
    ''|--check) ;;
    *) echo 'Usage: tunnel-monitor.sh [--check]' >&2; exit 2 ;;
esac
[ "$#" -le 1 ] || exit 2
if [ "${1:-}" != --check ]; then
    exec 9>/run/xwan-tunnel-monitor.lock
    flock -n 9 || exit 0
fi

log() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$LOG"
}

# Проверка одного выхода через socks5. Возвращает 0 + печатает IP, или 1.
check_exit() {
    local socks="$1" out u
    for u in $CHECK_URLS; do
        out=$(curl --fail --silent --socks5-hostname "$socks" --max-time 8 "$u" 2>/dev/null) || continue
        if printf '%s' "$out" | python3 -c '
import ipaddress, sys
try:
    print(ipaddress.ip_address(sys.stdin.read().strip().strip(chr(34))))
except ValueError:
    sys.exit(1)
'; then
            return 0
        fi
    done
    return 1
}

# Проверка с повторами. Одиночный сбой — ещё не падение: дорога до отдельного
# выхода бывает теряет часть новых соединений, и рестарт такой сбой не чинит —
# следующее соединение проходит и без него. Выход считаем упавшим, только если
# он не ответил CHECK_ROUNDS проверок подряд. Результат — в CHK_IP и CHK_TRIES.
check_exit_retry() {
    local socks="$1"
    CHK_IP=""
    CHK_TRIES=0
    while [ "$CHK_TRIES" -lt "$CHECK_ROUNDS" ]; do
        CHK_TRIES=$((CHK_TRIES + 1))
        CHK_IP=$(check_exit "$socks") && return 0
        CHK_IP=""
        [ "$CHK_TRIES" -lt "$CHECK_ROUNDS" ] && sleep "$ROUND_PAUSE"
    done
    return 1
}

# Отправка в Telegram. Сначала PRIMARY_SOCKS, потом перебор живых выходов.
send_telegram() {
    local text="$1"
    local api="https://api.telegram.org/bot${TG_BOT_TOKEN}/sendMessage"
    [ -z "$TG_BOT_TOKEN" ] && { log "TG: no token, skip"; return 1; }

    # список socks-кандидатов: сначала PRIMARY, потом все локальные выходы
    local candidates=()
    [ -n "$PRIMARY_SOCKS" ] && candidates+=("$PRIMARY_SOCKS")
    local item ip
    for item in "${EXITS[@]}"; do
        ip=$(echo "$item" | cut -d: -f2)
        candidates+=("${ip}:${SOCKS_PORT}")
    done

    local c
    for c in "${candidates[@]}"; do
        if curl --socks5-hostname "$c" -s -m 15 "$api" \
            --data-urlencode "chat_id=${TG_CHAT_ID}" \
            --data-urlencode "text=${text}" \
            --data-urlencode "parse_mode=HTML" 2>/dev/null | grep -q '"ok":true'; then
            log "TG: sent via $c"
            return 0
        fi
    done
    log "TG: FAILED to send via all channels"
    return 1
}


# --- честное состояние выхода для мониторинга в OPNsense ---
# Зачем: OPNsense мониторит сам адрес выхода он-линк пингом, а раньше мерил
# анкасты через туннель — и мёртвый выход оставался "зелёным", failover не срабатывал
# (поймано 19.08.2026). Мёртвый выход теперь: маршрут в blackhole + адрес молчит
# на ICMP. Живой: маршрут через tun<код> + ICMP отвечает.
STATE_DIR=/run/tunnel-monitor
[ "${1:-}" = --check ] || mkdir -p "$STATE_DIR"

vip_iface() { echo "xray-$1"; }

vip_present() {
    local code="$1" ip="$2"
    ip addr show dev "$(vip_iface "$code")" 2>/dev/null | grep -q "inet ${ip}/"
}

# Общее для обоих переходов: адрес выхода должен быть на месте ВСЕГДА.
# Без него OPNsense не может разрешить ARP, dpinger перестаёт слать пробы и
# замирает на последних значениях — шлюз остаётся «Online» с нулевыми потерями
# (проверено 19.08.2026). Гасим не адрес, а ответ на ICMP.
# Длину префикса берём с интерфейса, на котором маршрут по умолчанию:
# на одной площадке сеть /28, на другой /24 — хардкод сюда не годится.
vip_prefix() {
    local dev pfx
    dev=$(ip -4 route show default table main 2>/dev/null | awk '{print $5; exit}')
    pfx=$(ip -4 -o addr show dev "$dev" 2>/dev/null | awk '{split($4,a,"/"); print a[2]; exit}')
    echo "${pfx:-24}"
}

vip_ensure_addr() {
    local code="$1" ip="$2"
    if ! vip_present "$code" "$ip"; then
        ip addr add "${ip}/$(vip_prefix)" dev "$(vip_iface "$code")" 2>/dev/null \
            && log "VIP  $code: адрес $ip возвращён"
    fi
}

repair_link() {
    local code="$1" ip="$2" mac="$3" dev
    dev=$(vip_iface "$code")
    if ! ip link show dev "$dev" >/dev/null 2>&1; then
        local args=(link "$PARENT_IF" name "$dev")
        [ -z "$mac" ] || args+=(address "$mac")
        ip link add "${args[@]}" type macvlan mode bridge || return 1
        log "FIX  $code: интерфейс $dev восстановлен"
    fi
    if ! ip -o link show dev "$dev" | grep -Eq '[<,]UP[,>]'; then
        ip link set dev "$dev" up || return 1
    fi
    vip_ensure_addr "$code" "$ip"
    vip_present "$code" "$ip"
}

route_ok() {
    local code="$1" mark="$2"
    ip -4 route get 1.1.1.1 mark "$mark" 2>/dev/null |
        awk -v dev="tun$code" '{for(i=1;i<NF;i++) if($i=="dev" && $(i+1)==dev) found=1} END{exit !found}'
}

repair_route() {
    local code="$1" mark="$2" tbl="via_$1" dev="tun$1" iface="xray-$1"
    if ! ip -4 route show table "$tbl" >/dev/null 2>&1; then
        # A registered but empty table can also report ENOENT.
        if ! awk -v m="$mark" -v t="$tbl" '$1==m && $2==t {found=1} END{exit !found}' /etc/iproute2/rt_tables; then
            if awk -v m="$mark" -v t="$tbl" '$1==m || $2==t {found=1} END{exit !found}' /etc/iproute2/rt_tables; then
                log "WARN $code: конфликт имени или номера таблицы $tbl"
                return 1
            fi
            printf '%s %s\n' "$mark" "$tbl" >> /etc/iproute2/rt_tables || return 1
        fi
    fi
    if [ -z "$(ip -4 rule show fwmark "$mark" table "$tbl")" ]; then
        ip -4 rule add fwmark "$mark" table "$tbl" || return 1
        log "FIX  $code: правило fwmark $mark восстановлено"
    fi
    if ! iptables -w 3 -t mangle -C PREROUTING -i "$iface" -j MARK --set-mark "$mark" 2>/dev/null; then
        iptables -w 3 -t mangle -A PREROUTING -i "$iface" -j MARK --set-mark "$mark" || return 1
        log "FIX  $code: маркировка входящего трафика восстановлена"
    fi
    if ! iptables -w 3 -t nat -C POSTROUTING -o "$dev" -j MASQUERADE 2>/dev/null; then
        iptables -w 3 -t nat -A POSTROUTING -o "$dev" -j MASQUERADE || return 1
        log "FIX  $code: MASQUERADE восстановлен"
    fi
    local interface
    for interface in "$PARENT_IF" "$iface" "$dev"; do
        if [ "$(cat "/proc/sys/net/ipv4/conf/$interface/rp_filter" 2>/dev/null)" != 0 ]; then
            sysctl -q -w "net.ipv4.conf.$interface.rp_filter=0" || return 1
        fi
    done
    if ! route_ok "$code" "$mark"; then
        ip -4 route replace default dev "$dev" table "$tbl" || return 1
        log "GW   $code: маршрут через $dev восстановлен"
    fi
    route_ok "$code" "$mark"
}

path_rules_ok() {
    local code="$1" mark="$2"
    [ "$(cat /proc/sys/net/ipv4/ip_forward)" = 1 ] &&
        [ -n "$(ip -4 rule show fwmark "$mark" table "via_$code")" ] &&
        iptables -w 3 -t mangle -C PREROUTING -i "xray-$code" -j MARK --set-mark "$mark" 2>/dev/null &&
        iptables -w 3 -t nat -C POSTROUTING -o "tun$code" -j MASQUERADE 2>/dev/null
}

probe_route() {
    local code="$1" mark="$2"
    path_rules_ok "$code" "$mark" && route_ok "$code" "$mark" &&
        "$SCRIPT_DIR/xwan-probe-route.py" "$mark" "${ROUTED_CHECK_URLS[@]}"
}

root_owned_path() {
    local owner mode
    [ ! -L "$1" ] || return 1
    read -r owner mode < <(stat -c '%u %a' -- "$1" 2>/dev/null) || return 1
    [ "$owner" = 0 ] && (( (8#$mode & 0022) == 0 ))
}

repair_upstream() {
    local code="$1" hook="$REPAIR_HOOK_DIR/$1" stamp now last=0
    [ -f "$hook" ] && [ -x "$hook" ] || return 1
    if ! root_owned_path "$REPAIR_HOOK_DIR" || ! root_owned_path "$hook"; then
        log "WARN $code: upstream repair hook is not protected"
        return 1
    fi
    stamp="$STATE_DIR/$code.upstream-attempt"
    now=$(date +%s)
    [ ! -s "$stamp" ] || read -r last < "$stamp"
    [ "$((now-last))" -ge "$UPSTREAM_RETRY_INTERVAL" ] || return 1
    printf '%s\n' "$now" > "$stamp" || return 1
    log "CHECK $code: calling configured upstream repair hook"
    timeout 70 "$hook" >> "$LOG" 2>&1
}

run_check() {
    local code ip mark mac ip_out rc=0 item
    for item in "${EXITS[@]}"; do
        IFS=: read -r code ip mark mac <<< "$item"
        if ip_out=$(check_exit "$ip:$SOCKS_PORT") && probe_route "$code" "$mark"; then
            printf '%s OK %s\n' "$code" "$ip_out"
        else
            printf '%s FAIL SOCKS or routed HTTPS\n' "$code"
            rc=1
        fi
    done
    return "$rc"
}

vip_down() {
    local code="$1" ip="$2"
    vip_ensure_addr "$code" "$ip"
    # Трафику некуда идти: чёрная дыра вместо маршрута по умолчанию в таблице выхода.
    if ip route replace blackhole default table "via_${code}" 2>/dev/null; then
        log "GW   $code: таблица via_${code} переведена в blackhole — шлюз в OPNsense погашен"
    fi
    # OPNsense мониторит сам адрес выхода (он-линк пинг). Пока адрес отвечает,
    # шлюз считается живым, поэтому перестаём отвечать на ICMP: dpinger видит
    # 100 % потерь и failover срабатывает честно.
    if ! iptables -C INPUT -d "$ip" -p icmp --icmp-type echo-request -j DROP 2>/dev/null; then
        iptables -I INPUT -d "$ip" -p icmp --icmp-type echo-request -j DROP 2>/dev/null \
            && log "GW   $code: ICMP на $ip заблокирован — шлюз в OPNsense погаснет"
    fi
    # tun2socks НЕ останавливаем: устройство tun<код> нужно, чтобы при
    # восстановлении было куда вернуть маршрут (иначе выход «оживает» по SOCKS,
    # ICMP разблокируется, а трафик продолжает уходить в blackhole).
}

vip_up() {
    local code="$1" ip="$2" mark="$3" i
    if ! ip link show "tun${code}" >/dev/null 2>&1; then
        systemctl restart "tun2socks@${code}.service" || return 1
        for i in $(seq 1 10); do
            ip link show "tun${code}" >/dev/null 2>&1 && break
            sleep 1
        done
    fi
    repair_route "$code" "$mark" && probe_route "$code" "$mark" || return 1
    while iptables -w 3 -C INPUT -d "$ip" -p icmp --icmp-type echo-request -j DROP 2>/dev/null; do
        iptables -w 3 -D INPUT -d "$ip" -p icmp --icmp-type echo-request -j DROP || return 1
        log "GW   $code: ICMP на $ip разблокирован"
    done
}


# состояние выхода между запусками: чтобы слать в Telegram только смену состояния
state_get() { cat "$STATE_DIR/$1.state" 2>/dev/null || echo up; }
state_set() { echo "$2" > "$STATE_DIR/$1.state"; }

# Храним время начала сбоя и факт доставки отдельно для каждой цели.
delayed_alert_state() {
    local target="$1" healthy="$2" uptime now since
    local since_file="$STATE_DIR/$target.down-since" notified="$STATE_DIR/$target.notified"

    if [ "$healthy" -gt 0 ]; then
        [ ! -s "$since_file" ] || : > "$since_file"
        if [ -s "$notified" ]; then printf 'up\n'; fi
        return 0
    fi

    [ ! -s "$notified" ] || return 0
    read -r uptime _ < /proc/uptime || return 1
    now="${uptime%%.*}"
    since=
    [ ! -s "$since_file" ] || read -r since < "$since_file"
    if ! [[ "$since" =~ ^[0-9]+$ ]] || (( since > now )); then
        since="$now"
        printf '%s\n' "$since" > "$since_file" || return 1
    fi
    if (( now-since >= ALERT_DOWN_DELAY )); then printf 'down\n'; fi
    return 0
}

mark_alert_delivered() {
    local notified="$STATE_DIR/$1.notified"
    case "$2" in
        down) printf 'sent\n' > "$notified" ;;
        up) : > "$notified" ;;
    esac
}

notify_global() {
    local healthy="$1" total="$2" event
    local header="<b>[${HOSTNAME_S}] tunnel-monitor</b>"$'\n'
    [ "$total" -gt 0 ] || return 0
    event=$(delayed_alert_state global "$healthy") || return 1
    case "$event" in
        down)
            send_telegram "${header}🔴 Все $total выходов недоступны не менее $ALERT_DOWN_DELAY с" &&
                mark_alert_delivered global down
            ;;
        up)
            send_telegram "${header}✅ Связность восстановлена: работает $healthy из $total выходов" &&
                mark_alert_delivered global up
            ;;
    esac
    return 0
}

notify_persistent_exits() {
    local item code healthy event
    local lines="" queued=()
    for item in "$@"; do
        IFS=: read -r code healthy <<< "$item"
        event=$(delayed_alert_state "exit-$code" "$healthy") || continue
        case "$event" in
            down) lines+="🔴 <b>$code</b> недоступен не менее $ALERT_DOWN_DELAY с"$'\n' ;;
            up) lines+="✅ <b>$code</b> снова работает, сквозная проверка прошла"$'\n' ;;
            *) continue ;;
        esac
        queued+=("$code:$event")
    done
    if [ -n "$lines" ] && send_telegram "<b>[${HOSTNAME_S}] tunnel-monitor</b>"$'\n'"$lines"; then
        for item in "${queued[@]}"; do
            IFS=: read -r code event <<< "$item"
            mark_alert_delivered "exit-$code" "$event"
        done
    fi
    return 0
}

# --- основная логика ---
main() {
    echo "" >> "$LOG"
    local item code ip mark mac socks ip_out restarted alert_lines=""
    local healthy=0 total=0 exit_states=() legacy_alerts=0
    if [[ "$ALERT_MODE" = always || "$ALERT_MODE" = on_fail ]]; then legacy_alerts=1; fi
    if [ "$(cat /proc/sys/net/ipv4/ip_forward)" != 1 ]; then
        sysctl -q -w net.ipv4.ip_forward=1 || return 1
        log "FIX  IPv4 forwarding восстановлен"
    fi
    for item in "${EXITS[@]}"; do
        total=$((total + 1))
        IFS=: read -r code ip mark mac <<< "$item"
        socks="$ip:$SOCKS_PORT"
        restarted=0
        if ! repair_link "$code" "$ip" "$mac"; then
            log "WARN $code: интерфейс $ip не восстановлен"
            exit_states+=("$code:0")
            vip_down "$code" "$ip"
            continue
        fi
        if ! check_exit_retry "$socks"; then
            restarted=1
            log "FAIL $code ($socks): restarting xray and tun2socks"
            systemctl restart "xray@${code}.service" "tun2socks@${code}.service" || true
            sleep "$RESTART_WAIT"
            if ! check_exit_retry "$socks" && repair_upstream "$code"; then
                check_exit_retry "$socks" || true
            fi
        fi
        ip_out="$CHK_IP"
        if [ -n "$ip_out" ] && vip_up "$code" "$ip" "$mark"; then
            log "OK   $code ($socks) -> $ip_out; routed HTTPS OK"
            healthy=$((healthy + 1))
            exit_states+=("$code:1")
            if [ "$legacy_alerts" -eq 1 ] && [ "$(state_get "$code")" = down ]; then
                alert_lines+="✅ <b>${code}</b> снова работает (${ip_out}), маршрут и ICMP возвращены"$'\n'
            elif [ "$restarted" -eq 1 ] && [ "$ALERT_MODE" = always ]; then
                alert_lines+="⚠️ <b>${code}</b> восстановлен после перезапуска (${ip_out})"$'\n'
            fi
            state_set "$code" up
        else
            log "STILL DOWN $code ($socks): SOCKS or routed HTTPS failed"
            vip_down "$code" "$ip"
            exit_states+=("$code:0")
            if [ "$legacy_alerts" -eq 1 ] && [ "$(state_get "$code")" != down ]; then
                alert_lines+="🔴 <b>${code}</b> не восстановлен (маршрут в blackhole, ICMP заблокирован)"$'\n'
            fi
            state_set "$code" down
        fi
    done

    if [ "$ALERT_MODE" = global ]; then
        notify_global "$healthy" "$total"
    elif [ "$ALERT_MODE" = persistent ]; then
        notify_persistent_exits "${exit_states[@]}"
    elif [ -n "$alert_lines" ]; then
        send_telegram "<b>[${HOSTNAME_S}] tunnel-monitor</b>"$'\n'"${alert_lines}"
    fi
}

if [ "${1:-}" = --check ]; then
    run_check
else
    main
fi
