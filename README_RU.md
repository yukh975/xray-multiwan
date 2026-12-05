[🇬🇧 English](README.md) | **🇷🇺 Русский**

# Multi-WAN шлюз на xray + tun2socks

[![Shell](https://img.shields.io/badge/shell-bash-121011?logo=gnu-bash&logoColor=white)](#)
[![Linux](https://img.shields.io/badge/Linux-Debian%20%7C%20ALT-FCC624?logo=linux&logoColor=black)](#)
[![Proxmox](https://img.shields.io/badge/Proxmox-LXC-E57000?logo=proxmox&logoColor=white)](https://www.proxmox.com/)
[![Xray](https://img.shields.io/badge/xray--core-VLESS-blue)](https://github.com/XTLS/Xray-core)
[![tun2socks](https://img.shields.io/badge/tun2socks-xjasonlyu-green)](https://github.com/xjasonlyu/tun2socks)
[![Idempotent](https://img.shields.io/badge/install-idempotent-success)](#повторный-запуск-installsh-поверх-рабочей-системы)

Один Linux-хост с несколькими связками xray+tun2socks — по одной на WAN-выход. Клиент выбирает выход, указывая разные IP в качестве шлюза: например, `.101` → первый выход, `.102` → второй, `.103` → третий.

Хост может быть любым — LXC-контейнер Proxmox, виртуалка на любом гипервизоре, отдельный физический сервер. Схема разрабатывалась на Proxmox-контейнере (поэтому в «Предпосылках» ниже упоминается LXC и проброс TUN), но сама по себе она опирается только на сетевые примитивы Linux (macvlan, iptables, policy routing, tun). Где именно это запускать — не важно; важен принцип и схема работы.

## Содержание

- [Архитектура](#архитектура)
- [Предварительные требования](#предварительные-требования)
- [Перед первым запуском: правим `config.sh`](#перед-первым-запуском-правим-configsh)
- [Удаление](#удаление)
- [Пошаговая установка](#пошаговая-установка)
- [Диагностика](#диагностика)
- [Мониторинг туннелей (tunnel-monitor)](#мониторинг-туннелей-tunnel-monitor)
  - [Установка](#установка)
  - [Конфигурация](#конфигурация-tunnel-monitorconf)
  - [Проверка](#проверка)
- [Повторный запуск install.sh поверх рабочей системы](#повторный-запуск-installsh-поверх-рабочей-системы)
- [Добавление нового выхода](#добавление-нового-выхода)
- [Миграция на новую адресацию](#миграция-на-новую-адресацию)
- [Автор](#автор)

## Архитектура

```
Клиент (192.168.0.100)
  │
  │ gateway = 192.168.0.101 (или .102, .103)
  ↓
┌────────────────────────────────────────────────────────┐
│ Контейнер (ALT Linux / Debian)                         │
│                                                        │
│ eth0 (192.168.0.230) ─ physical veth                   │
│   ├─ xray-wan1 (192.168.0.101) ─ macvlan               │
│   │     └→ xray@wan1 socks5 :10808 ─→ tunwan1 ─→ out   │
│   ├─ xray-wan2 (192.168.0.102) ─ macvlan               │
│   │     └→ xray@wan2 socks5 :10808 ─→ tunwan2 ─→ out   │
│   └─ xray-wan3 (192.168.0.103) ─ macvlan               │
│         └→ xray@wan3 socks5 :10808 ─→ tunwan3 ─→ out   │
└────────────────────────────────────────────────────────┘
```

**Как работает различение шлюзов:**

1. На `eth0` создаются три macvlan-подинтерфейса с отдельными MAC'ами — каждому свой IP.
2. Клиент, указав шлюз `.101`, через ARP получает MAC `xray-wan1` — и кадры летят именно на этот интерфейс.
3. `iptables -t mangle` по `-i xray-wan1` ставит fwmark 100.
4. `ip rule fwmark 100` отправляет пакет в таблицу `via_wan1`.
5. В таблице — default через `tunwan1`.
6. tun2socks забирает пакет, передаёт в xray socks5, xray через VLESS выпускает его на upstream.
7. На выходе из tun — `MASQUERADE`, чтобы внешняя сторона видела source IP контейнера, а не клиента.

## Предварительные требования

1. **Контейнер Proxmox** с одним интерфейсом (`eth0`), привилегированный (нужен для macvlan и TUN).
2. **Проброс TUN** на хосте PVE — в `/etc/pve/lxc/<VMID>.conf`:
   ```
   lxc.cgroup2.devices.allow: c 10:200 rwm
   lxc.mount.entry: /dev/net/tun dev/net/tun none bind,create=file
   ```
3. **xray** установлен и оформлен как systemd-шаблон `xray@.service`, по одному инстансу на выход:
   - `xray@wan1` слушает socks5 на `192.168.0.101:10808`
   - `xray@wan2` слушает socks5 на `192.168.0.102:10808`
   - `xray@wan3` слушает socks5 на `192.168.0.103:10808`
4. **tun2socks** (xjasonlyu/tun2socks) установлен как `/usr/bin/tun2socks`, есть systemd-шаблон `/usr/lib/systemd/system/tun2socks@.service`.
5. **Конфиги tun2socks** в `/etc/tun2socks/<n>.yaml`, где `<n>` = `wan1`, `wan2`, `wan3`. Обязательные поля:
   - `device: tun://tun<n>` (tun2socks сам создаст tun-устройство с этим именем)
   - `proxy: socks5://192.168.0.<IP>:10808` — указывает на свой xray
6. **iptables-service** (обычный sysvinit-init) с файлом `/etc/sysconfig/iptables`. На ALT он ставится из коробки, на Debian может потребоваться `iptables-persistent`.

## Перед первым запуском: правим `config.sh`

В репозитории лежит шаблон [`config.sh.example`](config.sh.example); реальный `config.sh` в `.gitignore`. Скопируй шаблон и правь копию:

```bash
cp config.sh.example config.sh
```

Все настройки живут в `config.sh`, который `install.sh`, `diag.sh` и `migrate.sh` читают через `source`. Правится в одном месте:

```bash
PARENT_IF="eth0"                      # родительский интерфейс (e.g. eth0)
NETMASK_BITS="24"                       # длина маски подсети

EXITS=(
    "wan1:192.168.0.101:100"              # код:IP:fwmark
    "wan2:192.168.0.102:101"
    "wan3:192.168.0.103:102"
)
```

Каждая запись в `EXITS` — это WAN-выход: `код` совпадает с именем `/etc/tun2socks/<код>.yaml`, `xray@<код>.service`, `tun<код>` и `xray-<код>`; `IP` — адрес macvlan, который клиент ставит как шлюз по умолчанию; `fwmark` — любое уникальное число (по соглашению 100+).

> ⚠ **`wan1` / `wan2` / `wan3` — это плейсхолдеры, а не магические имена.** Каждый `<код>` должен совпадать с именами уже подготовленных ресурсов xray и tun2socks для этого выхода — т.е. `xray@<код>.service`, `/etc/xray/<код>.json` и `/etc/tun2socks/<код>.yaml`. Если твои выходы называются, скажем, `de01` и `uk01`, пиши `de01:...` / `uk01:...` в `EXITS` **и** создавай `/etc/xray/de01.json`, `/etc/tun2socks/de01.yaml`, `xray@de01.service` и т.д. под эти имена. Значения по умолчанию из `config.sh.example` сработают только если ты создашь ресурсы `wan1/wan2/wan3` именно с такими именами.

## Удаление

```bash
bash install.sh --uninstall
```

Удаляет всё, что создаёт `install.sh` — сервисы, скрипты, systemd-юниты, правила iptables, записи `ip rule`, macvlan-интерфейсы, sysctl-файлы. Пользовательские конфиги (`/etc/xray/*.json`, `/etc/tun2socks/*.yaml`) и бинари сохраняются.

## Пошаговая установка

### Шаг 1. Подготовить конфиги xray и tun2socks

До всего остального — настрой для каждого выхода инстанс xray и конфиг tun2socks и убедись, что они реально работают. Именно отсюда берутся `<код>`-имена в `EXITS` — ты не сможешь использовать `wan1/wan2/wan3`, если не создашь инстансы именно с этими именами.

Для каждого выхода `<код>` (например `wan1`):

1. Напиши xray-конфиг в `/etc/xray/<код>.json` с outbound (VLESS/VMess/Trojan/и т.д.) на upstream и SOCKS inbound, слушающим на macvlan-IP этого выхода (например `192.168.0.101:10808`). Разные выходы **обязаны** слушать на разных macvlan-IP — иначе поднимется только один инстанс.
2. Убедись, что systemd-шаблон `xray@.service` существует (ставится вместе с XTLS/Xray-install), и запусти `xray@<код>`, чтобы проверить, что SOCKS-inbound поднялся.
3. Напиши tun2socks-конфиг в `/etc/tun2socks/<код>.yaml`:
   - `device: tun://tun<код>` — tun-устройство, которое создаст tun2socks
   - `proxy: socks5://<этот-macvlan-IP>:10808` — указывает на соответствующий xray
4. Запусти `tun2socks@<код>` и проверь: `curl --interface tun<код> https://api.ipify.org` должен вернуть IP upstream-выхода.

Только когда каждая пара xray+tun2socks работает сама по себе — переходи к macvlan / policy-routing ниже. `install.sh --install` и `systemctl enable --now setup-routing.service` в следующих шагах считают, что эти сервисы уже существуют и работают.

### Шаг 2. Поднять три IP на `eth0` через macvlan

Каждый macvlan получит свой MAC — это критично, чтобы ARP-ответы клиенту различались.

```bash
# Создать macvlan-подинтерфейсы:
ip link add link eth0 name xray-wan1 type macvlan mode bridge
ip link add link eth0 name xray-wan2 type macvlan mode bridge
ip link add link eth0 name xray-wan3 type macvlan mode bridge

# Назначить IP:
ip addr add 192.168.0.101/24 dev xray-wan1
ip addr add 192.168.0.102/24 dev xray-wan2
ip addr add 192.168.0.103/24 dev xray-wan3

# Поднять линки:
ip link set xray-wan1 up
ip link set xray-wan2 up
ip link set xray-wan3 up

# Проверка:
ip -4 addr show
ip link show | grep ether
```

### Шаг 3. ARP-настройки

Без этого интерфейс ответит ARP не только за свой IP, но и за чужие — MAC'и на стороне клиента совпадут, и различить шлюзы будет невозможно.

```bash
cat > /etc/sysctl.d/99-arp.conf <<'EOF'
net.ipv4.conf.all.arp_ignore = 1
net.ipv4.conf.all.arp_announce = 2
net.ipv4.conf.default.arp_ignore = 1
net.ipv4.conf.default.arp_announce = 2
EOF
sysctl -p /etc/sysctl.d/99-arp.conf
```

### Шаг 4. Форвардинг и rp_filter

```bash
cat > /etc/sysctl.d/99-forward.conf <<'EOF'
net.ipv4.ip_forward = 1
net.ipv4.conf.all.rp_filter = 0
net.ipv4.conf.default.rp_filter = 0
EOF
sysctl -p /etc/sysctl.d/99-forward.conf
```

`rp_filter=0` нужен, потому что при асимметричном роутинге (пакет пришёл на `xray-wan1`, ответ выйдет через `tunwan1`) строгая проверка reverse path дропает пакеты.

### Шаг 5. Таблицы маршрутизации

```bash
cat >> /etc/iproute2/rt_tables <<'EOF'
100 via_wan1
101 via_wan2
102 via_wan3
EOF
```

### Шаг 6. ExecStartPost для tun2socks (поднятие tun-интерфейсов)

xjasonlyu/tun2socks создаёт tun, но не поднимает его. Добавляем drop-in:

```bash
mkdir -p /etc/systemd/system/tun2socks@.service.d
cat > /etc/systemd/system/tun2socks@.service.d/link-up.conf <<'EOF'
[Service]
ExecStartPost=/bin/sh -c 'for i in 1 2 3 4 5; do ip link show tun%i >/dev/null 2>&1 && break; sleep 1; done; ip link set tun%i up'
EOF
systemctl daemon-reload
```

### Шаг 7. Скрипт поднятия macvlan + systemd-юнит

Чтобы macvlan поднимался при каждой загрузке:

> **Примечание:** в репозитории есть config-driven [`setup-macvlan.sh`](setup-macvlan.sh) и [`setup-routing.sh`](setup-routing.sh), которые читают `EXITS` из `config.sh` в рантайме — именно их ставит `install.sh`. Inline-версии ниже — минимальная иллюстрация «собрать руками» с впечатанным списком выходов; годится для понимания, но лучше использовать `install.sh`, чтобы добавление/удаление выхода оставалось правкой только `config.sh`.

```bash
cat > /usr/local/sbin/setup-macvlan.sh <<'EOF'
#!/bin/bash
setup_iface() {
    local name="$1"
    local addr="$2"
    ip link show "$name" &>/dev/null || \
        ip link add link eth0 name "$name" type macvlan mode bridge
    if ! ip -4 -o addr show dev "$name" | awk '{print $4}' | grep -qx "${addr}/24"; then
        ip addr add "${addr}/24" dev "$name" 2>/dev/null || true
    fi
    ip link set "$name" up
}
setup_iface xray-wan1 192.168.0.101
setup_iface xray-wan2 192.168.0.102
setup_iface xray-wan3 192.168.0.103
EOF
chmod +x /usr/local/sbin/setup-macvlan.sh

cat > /etc/systemd/system/setup-macvlan.service <<'EOF'
[Unit]
Description=Setup macvlan subinterfaces on eth0
After=network.target
Before=tun2socks@wan1.service tun2socks@wan2.service tun2socks@wan3.service xray@wan1.service xray@wan2.service xray@wan3.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/setup-macvlan.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now setup-macvlan.service
```

### Шаг 8. Скрипт policy routing + systemd-юнит

```bash
cat > /usr/local/sbin/setup-routing.sh <<'EOF'
#!/bin/bash
# Ждём tun-интерфейсы (до 30 сек)
for t in tunwan1 tunwan2 tunwan3; do
    for i in $(seq 1 30); do
        ip link show "$t" &>/dev/null && break
        sleep 1
    done
done

# Default-маршруты в таблицах
ip route replace default dev tunwan1 table via_wan1
ip route replace default dev tunwan2 table via_wan2
ip route replace default dev tunwan3 table via_wan3

# ip rule: fwmark → таблица (с предварительным удалением, чтобы не плодить дубли)
for mark_table in "100:via_wan1" "101:via_wan2" "102:via_wan3"; do
    mark="${mark_table%%:*}"
    table="${mark_table##*:}"
    ip rule del fwmark "$mark" table "$table" 2>/dev/null
    ip rule add fwmark "$mark" table "$table"
done

# Маркировка по входному интерфейсу
iptables -t mangle -F PREROUTING
iptables -t mangle -A PREROUTING -i xray-wan1 -j MARK --set-mark 100
iptables -t mangle -A PREROUTING -i xray-wan2 -j MARK --set-mark 101
iptables -t mangle -A PREROUTING -i xray-wan3 -j MARK --set-mark 102

# NAT на выходе
for t in tunwan1 tunwan2 tunwan3; do
    iptables -t nat -C POSTROUTING -o "$t" -j MASQUERADE 2>/dev/null || \
        iptables -t nat -A POSTROUTING -o "$t" -j MASQUERADE
done

# rp_filter=0 для всех задействованных интерфейсов
for i in xray-wan1 xray-wan2 xray-wan3 tunwan1 tunwan2 tunwan3 eth0; do
    sysctl -w net.ipv4.conf.$i.rp_filter=0 >/dev/null 2>&1 || true
done

ip route flush cache

# Сохранить iptables для persistence (на ALT/RHEL-совместимых)
if [ -d /etc/sysconfig ]; then
    iptables-save > /etc/sysconfig/iptables
fi
EOF
chmod +x /usr/local/sbin/setup-routing.sh

cat > /etc/systemd/system/setup-routing.service <<'EOF'
[Unit]
Description=Policy routing for multi-WAN tun
After=setup-macvlan.service iptables.service tun2socks@wan1.service tun2socks@wan2.service tun2socks@wan3.service xray@wan1.service xray@wan2.service xray@wan3.service
Wants=setup-macvlan.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/setup-routing.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable setup-routing.service
```

### Шаг 9. Включить xray и tun2socks сервисы

Важен порядок: xray должен стартовать **до** tun2socks, потому что tun2socks подключается к socks5 xray при запуске. Systemd с учётом `Before=`/`After=` это обеспечит, но при ручном рестарте — сначала xray, потом tun2socks.

```bash
systemctl enable --now xray@wan1 xray@wan2 xray@wan3
systemctl enable --now tun2socks@wan1 tun2socks@wan2 tun2socks@wan3
```

### Шаг 10. Запустить роутинг

```bash
systemctl start setup-routing.service
```

### Шаг 11. Проверка

С самого контейнера (обход клиентской части):

```bash
curl --interface tunwan1 -s -m 10 https://api.ipify.org; echo
curl --interface tunwan2 -s -m 10 https://api.ipify.org; echo
curl --interface tunwan3 -s -m 10 https://api.ipify.org; echo
```

Должны вернуться три **разных** IP — upstream-выходы соответствующих WAN.

С клиента (Windows):

```cmd
route delete 0.0.0.0
route add 0.0.0.0 mask 0.0.0.0 192.168.0.101
arp -d *
```

Открой `https://api.ipify.org` в браузере — должен показать IP первого upstream'а. Меняй шлюз на `.102` / `.103` — получишь IP второго и третьего.

**Важно:** ICMP (`ping`, `tracert`) через VLESS **не работает**. Проверять исключительно по TCP (HTTP/HTTPS).

## Диагностика

### diag.sh

Самый быстрый способ проверить живую систему. `diag.sh` проходит по всем слоям схемы и печатает по строке на каждую проверку: зелёная ✓ / жёлтая ! / красная ✗, плюс итоговая сводка.

```bash
bash diag.sh          # полный отчёт
bash diag.sh --quiet  # только итоговая сводка
```

Exit code: `0` — всё зелёное, `1` — есть падения. Все скрипты читают один и тот же `config.sh`, поэтому то, что проверяется, автоматически совпадает с тем, что установлено.

Что проверяет:

- **sysctl** — `ip_forward`, `rp_filter`, `arp_ignore`, `arp_announce`, плюс наличие `/etc/sysctl.d/99-*.conf` (чтобы настройки пережили ребут).
- **Таблицы маршрутизации** — все `via_<код>` присутствуют в `/etc/iproute2/rt_tables`.
- **Скрипты** — `/usr/local/sbin/setup-macvlan.sh` и `/usr/local/sbin/setup-routing.sh` существуют и исполняемые.
- **systemd-юниты** — `setup-macvlan.service`, `setup-routing.service`, `xray@<код>`, `tun2socks@<код>` enabled и active, плюс drop-in `link-up.conf` для `tun2socks@`.
- **Интерфейсы** — родительский (`eth0`) есть; каждый `xray-<код>` — macvlan, имеет свой MAC (отличается от родителя — критично для ARP), нужный IP, `UP`, `rp_filter=0`; каждый `tun<код>` поднят, `rp_filter=0`.
- **ip rule** — правило fwmark → таблица присутствует для каждого выхода.
- **Маршруты в таблицах** — у `via_<код>` есть default через нужный `tun<код>`.
- **iptables** — правила mangle `-i xray-<код> → MARK` и NAT `-o tun<код> → MASQUERADE` на месте.
- **Реальная связность** — HTTP через SOCKS5 каждого выхода с выводом публичного IP и времени запроса.

### Ручные команды

Если `diag.sh` мало — команды, которые он за кулисами и проверяет:

```bash
# Все ли macvlan/tun подняты:
ip -4 addr show
ip link show

# Правила и таблицы:
ip rule show
ip route show table via_wan1
ip route show table via_wan2
ip route show table via_wan3

# Счётчики mangle — растут при клиентском трафике:
iptables -t mangle -L PREROUTING -v -n

# Счётчики NAT:
iptables -t nat -L POSTROUTING -v -n

# Статус сервисов:
systemctl status setup-macvlan setup-routing
systemctl status xray@wan1 xray@wan2 xray@wan3
systemctl status tun2socks@wan1 tun2socks@wan2 tun2socks@wan3

# Куда реально идут пакеты:
tcpdump -ni xray-wan1 -c 10 'host <IP-клиента> and not port 22'
tcpdump -ni tunwan1  -c 10 'host <IP-клиента> and not port 22'
```


## Мониторинг туннелей (tunnel-monitor)

### Как работает автоматическое восстановление

Таймер systemd запускает `tunnel-monitor.sh`. Блокировка защищает от
одновременных запусков по таймеру и вручную. Монитор обрабатывает каждый
выход из `EXITS` в `config.sh` отдельно.

1. **Проверка интерфейса и SOCKS.** Монитор создаёт отсутствующий macvlan,
   поднимает его и возвращает настроенный IP. Затем опрашивает адреса из
   `CHECK_URLS` через `curl --socks5-hostname`. Имя разрешается на стороне
   выхода, а ответ должен содержать корректный IP.
2. **Восстановление локального туннеля.** После `CHECK_ROUNDS` неудачных
   проверок подряд монитор перезапускает `xray@<код>` и `tun2socks@<код>`,
   ждёт `RESTART_WAIT` секунд и повторяет проверку SOCKS. Если SOCKS
   всё ещё не работает, вызывает настроенный обработчик удалённого выхода
   и проверяет его снова.
3. **Восстановление и проверка маршрута.** Когда SOCKS заработал, монитор
   проверяет TUN и восстанавливает отсутствующие правила `fwmark`,
   маркировки в iptables и MASQUERADE. При необходимости возвращает IPv4
   forwarding и нужные значения `rp_filter`. Если маршрут по умолчанию
   отсутствует или заменён на `blackhole`, в таблицу выхода возвращается
   `default dev tun<код>`. Затем `xwan-probe-route.py` делает HTTPS-запрос
   через сокет с `SO_MARK`, чтобы проверить именно этот маршрут. Первая
   сквозная проба по умолчанию обращается к `1.1.1.1` без локального
   DNS-запроса.
4. **Возврат шлюза после сквозной проверки.** Монитор снимает блокировку
   ICMP, чтобы маршрутизатор снова мог пользоваться шлюзом. Если
   восстановление не удалось, монитор ставит `blackhole default` и
   блокирует ответы на пинг адреса шлюза. Это позволяет маршрутизатору
   переключиться на резервный выход. Следующий запуск по таймеру снова
   проверяет выход. У нескольких выходов может быть общий публичный IP.

Результаты записываются в `tunnel-monitor.log`. Успешная сквозная проверка
отмечается как `routed HTTPS OK`. Уведомления о восстановлении и сбоях
отправляются в Telegram по настроенным правилам доставки. В режиме
`ALERT_MODE=persistent` отсчёт `ALERT_DOWN_DELAY` ведётся для каждого
выхода отдельно. Монитор один раз сообщает о длительном отказе, даже
если остальные выходы работают. События одного прогона объединяются в
сообщение. Уведомление о восстановлении приходит после доставленного
оповещения об отказе. Краткие сбои и рестарты остаются в журнале.
Режим `ALERT_MODE=global` применяет порог к отказу всех выходов площадки.

### Необязательные обработчики удалённых выходов

Для выхода `<код>` можно добавить исполняемый файл в
`/etc/xray-multiwan/repair.d/<код>` или каталог `REPAIR_HOOK_DIR`.
Обработчик запускается без аргументов с правами монитора. Владельцем файла
и каталога должен быть root, и только root может их менять.
На вызов отводится до 70 секунд. Между попытками для одного и того же
выхода проходит минимум `UPSTREAM_RETRY_INTERVAL` секунд
(по умолчанию 20 минут).

Обработчик подходит для конкретного проверяемого действия на сервере под
вашим управлением. Например, он может проверить привязку известного
клиента к нужному входу и вернуть именно эту привязку, если она исчезла.
Перед возвратом шлюза монитор снова проверяет SOCKS и маршрут.
Настройки площадки, учётные данные и закрытые ключи храните вне
публичного репозитория.

Для работы нужны Bash, curl, Python 3, iproute2, iptables, flock и timeout.

### Установка

```bash
# из каталога с проектом:
cp tunnel-monitor.conf.example tunnel-monitor.conf
# заполнить TG_BOT_TOKEN, TG_CHAT_ID, PRIMARY_SOCKS, MONITOR_NAME:
nano tunnel-monitor.conf

# установка (спросит каталог, по умолчанию /opt/xray-multiwan):
sudo bash install-monitor.sh
```

`install-monitor.sh` скопирует проект в выбранный каталог, сгенерирует
systemd-юниты `tunnel-monitor.service` и `tunnel-monitor.timer` с
правильным путём и включит таймер. Первый запуск происходит через пять
минут после загрузки, дальше — раз в час. Чтобы изменить интервал и
сохранить первый запуск, задайте оба условия в override таймера.

```ini
[Timer]
OnUnitActiveSec=
OnBootSec=5min
OnUnitActiveSec=5min
```

Откройте override командой `sudo systemctl edit tunnel-monitor.timer` и
перезапустите таймер командой `sudo systemctl restart tunnel-monitor.timer`.

### Конфигурация (`tunnel-monitor.conf`)

| Параметр | Назначение |
| --- | --- |
| `MONITOR_NAME` | Имя сервера в тексте алерта (если пусто — `hostname`) |
| `TG_BOT_TOKEN` | Токен Telegram-бота |
| `TG_CHAT_ID` | ID чата/пользователя для алертов |
| `PRIMARY_SOCKS` | Внешний SOCKS для отправки (пробуется первым; пусто — только локальные выходы) |
| `ALERT_MODE` | `always`, `on_fail`, `persistent` для отдельных выходов или `global` для площадки |
| `ALERT_DOWN_DELAY` | Порог уведомления в `persistent` и `global`, секунды (по умолчанию 600) |
| `RESTART_WAIT` | Пауза после рестарта перед повторной проверкой (сек) |
| `CHECK_ROUNDS` | Сколько проверок подряд должно не пройти, чтобы выход считался упавшим (по умолчанию 3) |
| `ROUND_PAUSE` | Пауза между этими проверками (сек, по умолчанию 5) |
| `CHECK_URLS` | URL для проверки выхода (перебор) |
| `SOCKS_PORT` | Порт SOCKS5 локальных выходов (обычно 10808) |
| `ROUTED_CHECK_URLS` | Массив Bash с HTTPS-адресами для сквозной проверки |
| `REPAIR_HOOK_DIR` | Каталог необязательных обработчиков для отдельных выходов |
| `UPSTREAM_RETRY_INTERVAL` | Минимальный интервал между вызовами обработчика в секундах |

Файл с секретами (`tunnel-monitor.conf`) в репозиторий не коммитится
(в `.gitignore`); в репозитории — только `tunnel-monitor.conf.example`.

### Проверка

```bash
# проверка SOCKS и маршрута без изменений:
sudo /opt/xray-multiwan/tunnel-monitor.sh --check

# прогон монитора с восстановлением:
sudo /opt/xray-multiwan/tunnel-monitor.sh
sudo journalctl -u tunnel-monitor.service --no-pager -n 20
sudo tail -n 20 /opt/xray-multiwan/tunnel-monitor.log

# статус таймера и время следующего запуска:
systemctl list-timers tunnel-monitor.timer
```
## Повторный запуск install.sh поверх рабочей системы

`install.sh` идемпотентен — его можно безопасно накатывать поверх уже работающей конфигурации (например, когда меняется список выходов или нужно актуализировать версию).

**Что перезаписывается своим же содержимым (безопасно):**

- `/etc/sysctl.d/99-arp.conf`, `/etc/sysctl.d/99-forward.conf`
- `/etc/systemd/system/tun2socks@.service.d/link-up.conf`
- `/usr/local/sbin/setup-macvlan.sh`, `/usr/local/sbin/setup-routing.sh`
- `/etc/systemd/system/setup-macvlan.service`, `/etc/systemd/system/setup-routing.service`

**Идемпотентно по логике:**

- `/etc/iproute2/rt_tables` — строки добавляются только если их ещё нет (через `grep -q`).
- macvlan-интерфейсы создаются только если отсутствуют; IP добавляется, только если его нет.
- iptables mangle — `iptables -t mangle -F PREROUTING` очищает старое, потом ставятся актуальные правила.
- iptables NAT — через `-C ... || -A ...`.
- `ip rule` — `del ... 2>/dev/null; add ...` (снимаем возможный старый вариант, ставим свежий).
- `systemctl enable` для всех сервисов — если уже enabled, это no-op.

**Что скрипт НЕ трогает:**

- Конфиги `/etc/tun2socks/*.yaml`.
- Конфиги xray.
- `/etc/sysconfig/iptables` — он перезапишется в самом конце скриптом `setup-routing.sh` через `iptables-save`.

**Единственный заметный эффект:**

Все сервисы будут `restart`'нуты (macvlan → xray@* → tun2socks@* → setup-routing). **Будет кратковременный разрыв клиентских соединений на ~2–5 секунд.** Если критично — запускай в окно обслуживания.

**Как запустить повторно:**

```bash
bash install.sh --install
```

Запуск `bash install.sh` без аргументов показывает справку.

**Как проверить, что именно будет сделано, без реального запуска:**

```bash
bash install.sh --install --dry-run
```

В этом режиме скрипт показывает все команды, которые он выполнил бы, и содержимое всех файлов, которые он создал бы, — но реальных изменений в системе не делает. Проверки предусловий (наличие интерфейса, tun2socks, конфигов, xray-юнитов) выполняются как обычно — dry-run имеет смысл запускать там, где система уже готова.

Если нужно поменять список выходов — отредактируй массив `EXITS` в [`config.sh`](config.sh) и запусти `install.sh` заново (или просто перезагрузись). `setup-macvlan.sh` и `setup-routing.sh` — **config-driven**: они читают `EXITS` из `config.sh` в рантайме и приводят живое состояние к нему. Поэтому уменьшение списка чистое — у убранного выхода сносятся macvlan-интерфейс, маршруты, `ip rule`, mangle-метка и NAT, а его сервисы `xray@<код>` / `tun2socks@<код>` останавливаются и выключаются. Руками ничего делать не нужно.

Единственное, что остаётся, — безвредная неиспользуемая строка `via_<код>` в `/etc/iproute2/rt_tables`; при желании убери её вручную.

## Добавление нового выхода

setup-скрипты config-driven, поэтому добавление выхода — это: создать два
per-exit конфига, дописать выход в `EXITS` и **перезагрузиться** (или запустить
`install.sh --install`). Всё остальное — таблица `via_<code>`, macvlan-интерфейс,
маршруты, `ip rule`, mangle-метка, NAT и **старт сервисов** `xray@/tun2socks@` —
делается автоматически.

Чтобы добавить четвёртый выход (код `wan4`, IP `192.168.0.104`, tun `tunwan4`,
xray socks5 на `192.168.0.104:10808`):

1. Создать per-exit конфиги — в них секреты ноды, это единственная ручная часть:
   `/etc/xray/wan4.json` (xray inbound на новом IP плюс outbound до ноды) и
   `/etc/tun2socks/wan4.yaml`.
2. Дописать выход в массив `EXITS` в [`config.sh`](config.sh): `"wan4:192.168.0.104:103"`.
3. Перезагрузиться — или запустить `install.sh --install`, чтобы применить без ребута.

Подробный разбор — в [ADD-EXIT.md](ADD-EXIT.md).

### Удаление выхода

Убери строку выхода из `EXITS` в [`config.sh`](config.sh) и запусти `install.sh`
заново (или перезагрузись). Всё, что относится к выходу — macvlan, маршруты,
`ip rule`, mangle-метка, NAT и сервисы `xray@/tun2socks@` — удалится
автоматически. При желании убери его строку `via_<код>` из
`/etc/iproute2/rt_tables` и его конфиги `/etc/xray/<код>.json` /
`/etc/tun2socks/<код>.yaml`.

## Миграция на новую адресацию

`migrate.sh` — для случая, когда меняется вся подсеть: провайдер переделал IP-план, или контейнер переезжает на другой бридж с другим диапазоном. Скрипт за один проход переписывает xray-конфиги, tun2socks-конфиги и живые macvlan-интерфейсы.

### Конфигурация

В самом `migrate.sh` править нечего — он читает целевой план из [`config.sh`](config.sh). Отредактируй `config.sh` под новое состояние (новый `NETMASK_BITS` и новые IP для каждого WAN-выхода — каждый выход это произвольный xray outbound, не обязательно привязанный к стране) и запусти `migrate.sh`. Коды выходов и fwmark'и не меняются — только IP и префикс.

### Предусловие: IP на хосте PVE меняется сначала

Скрипт **не** меняет IP на `eth0` сам — он только проверяет, что новый адрес уже прописан. На хосте PVE до запуска:

```bash
pct set <VMID> -net0 name=eth0,bridge=<...>,ip=192.168.1.20/28,gw=<новый-gw>
pct reboot <VMID>
```

Дальше в контейнере:

```bash
bash migrate.sh --dry-run   # посмотреть, что будет сделано
bash migrate.sh             # применить
```

Если `eth0` ещё не в ожидаемой подсети, скрипт останавливается и печатает нужную команду `pct set`.

### Что делает (по порядку)

1. **Проверки** — `eth0` в подсети первого элемента `EXITS` (грубое сравнение по /24); `install.sh`, `diag.sh`, `config.sh` есть по ожидаемым путям (`/root/files/` по умолчанию, переопределяется через `INSTALL_SH=` / `DIAG_SH=` / `CONFIG_SH=`).
2. **Бэкап** — `/etc/xray/<код>.json`, `/etc/tun2socks/<код>.yaml`, `install.sh`, `diag.sh` копируются в `/root/migrate-backup-<YYYYMMDD-HHMMSS>/`.
3. **xray-конфиги** — в каждом `/etc/xray/<код>.json` переписывается поле `"listen"` на новый IP выхода из `config.sh`.
4. **tun2socks-конфиги** — в каждом `/etc/tun2socks/<код>.yaml` переписывается `proxy: socks5://<старый-ip>:10808` на новый.
5. **Снятие старых IP** — любые адреса на `xray-<код>`, которых нет в новом плане, снимаются через `ip addr del`.
6. **Перезапуск xray** — `xray@<код>` перечитывает конфиг с новым `listen`.
7. **Запуск install.sh** — перегенерирует `/usr/local/sbin/setup-*.sh` и systemd-юниты, перезапускает все сервисы, сохраняет iptables.
8. **Запуск diag.sh** — печатает итоговый отчёт, чтобы сразу видеть, что миграция отработала.

### Чего НЕ делает

- **Не** меняет IP на `eth0` (это делается на стороне PVE).
- **Не** чистит устаревшие записи в `/etc/iproute2/rt_tables` (они безвредны — ключ там fwmark).
- **Не** удаляет macvlan-интерфейсы тех выходов, которых больше нет в `EXITS` — снимаются только IP.

### Dry run

```bash
bash migrate.sh --dry-run
```

Печатает каждый файл, который был бы записан, и каждую команду, которая была бы выполнена, — без реальных изменений. Проверки предусловий (parent IP, пути к скриптам) при этом выполняются как обычно.

## Автор

Юрий Хачатурян — <https://yukh.net>
