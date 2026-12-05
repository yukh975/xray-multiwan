**🇬🇧 English** | [🇷🇺 Русский](README_RU.md)

# Multi-WAN gateway on xray + tun2socks

[![Shell](https://img.shields.io/badge/shell-bash-121011?logo=gnu-bash&logoColor=white)](#)
[![Linux](https://img.shields.io/badge/Linux-Debian%20%7C%20ALT-FCC624?logo=linux&logoColor=black)](#)
[![Proxmox](https://img.shields.io/badge/Proxmox-LXC-E57000?logo=proxmox&logoColor=white)](https://www.proxmox.com/)
[![Xray](https://img.shields.io/badge/xray--core-VLESS-blue)](https://github.com/XTLS/Xray-core)
[![tun2socks](https://img.shields.io/badge/tun2socks-xjasonlyu-green)](https://github.com/xjasonlyu/tun2socks)
[![Idempotent](https://img.shields.io/badge/install-idempotent-success)](#re-running-installsh-on-a-live-system)

A single Linux host running multiple xray+tun2socks stacks — one per WAN exit. The client picks an exit by pointing its default gateway at a different IP: e.g. `.101` → first exit, `.102` → second, `.103` → third.

The host can be anything — a Proxmox LXC container, a VM on any hypervisor, a bare-metal server. The setup was developed on a Proxmox container (hence the prerequisites below referring to LXC/TUN passthrough), but the scheme itself only relies on Linux networking primitives (macvlan, iptables, policy routing, tun). Where you run it doesn't matter — the principle and the traffic flow do.

## Contents

- [Architecture](#architecture)
- [Prerequisites](#prerequisites)
- [Before first run: edit `config.sh`](#before-first-run-edit-configsh)
- [Uninstall](#uninstall)
- [Step-by-step installation](#step-by-step-installation)
- [Diagnostics](#diagnostics)
- [Tunnel monitoring (tunnel-monitor)](#tunnel-monitoring-tunnel-monitor)
  - [Installation](#installation)
  - [Configuration](#configuration-tunnel-monitorconf)
  - [Checking](#checking)
- [Re-running install.sh on a live system](#re-running-installsh-on-a-live-system)
- [Adding a new exit](#adding-a-new-exit)
- [Migration to a new address plan](#migration-to-a-new-address-plan)
- [Author](#author)

## Architecture

```
Client (192.168.0.100)
  │
  │ gateway = 192.168.0.101 (or .102, .103)
  ↓
┌────────────────────────────────────────────────────────┐
│ Container (ALT Linux / Debian)                         │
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

**How gateway differentiation works:**

1. Three macvlan sub-interfaces are created on top of `eth0`, each with its own MAC and IP.
2. When the client sets `.101` as its gateway, ARP resolves that IP to the `xray-wan1` MAC — and frames arrive at that specific interface.
3. `iptables -t mangle` matches `-i xray-wan1` and stamps `fwmark 100` on the packet.
4. `ip rule fwmark 100` routes the packet through table `via_wan1`.
5. That table's default route goes through `tunwan1`.
6. tun2socks picks up the packet, forwards it to the local xray socks5, and xray tunnels it out via VLESS to the upstream.
7. On the tun output side, `MASQUERADE` rewrites the source IP so the remote endpoint sees the container, not the client.

## Prerequisites

1. **Proxmox container** with a single interface (`eth0`), privileged (required for macvlan and TUN).
2. **TUN passthrough** on the PVE host — in `/etc/pve/lxc/<VMID>.conf`:
   ```
   lxc.cgroup2.devices.allow: c 10:200 rwm
   lxc.mount.entry: /dev/net/tun dev/net/tun none bind,create=file
   ```
3. **xray** installed as a systemd template `xray@.service`, one instance per exit:
   - `xray@wan1` listens on socks5 at `192.168.0.101:10808`
   - `xray@wan2` listens on socks5 at `192.168.0.102:10808`
   - `xray@wan3` listens on socks5 at `192.168.0.103:10808`
4. **tun2socks** (xjasonlyu/tun2socks) installed at `/usr/bin/tun2socks`, with a systemd template `/usr/lib/systemd/system/tun2socks@.service`.
5. **tun2socks configs** in `/etc/tun2socks/<n>.yaml`, where `<n>` = `wan1`, `wan2`, `wan3`. Required fields:
   - `device: tun://tun<n>` (tun2socks will create the tun device with that name)
   - `proxy: socks5://192.168.0.<IP>:10808` — points to the matching xray instance
6. **iptables-service** (classic sysvinit-style) with `/etc/sysconfig/iptables`. Ships with ALT Linux by default; on Debian you may need `iptables-persistent`.

## Before first run: edit `config.sh`

The repo ships [`config.sh.example`](config.sh.example); the real `config.sh` is gitignored. Copy the template and edit your copy:

```bash
cp config.sh.example config.sh
```

All tunables live in `config.sh`, sourced by `install.sh`, `diag.sh` and `migrate.sh`. Edit it in one place:

```bash
PARENT_IF="eth0"                      # parent interface (e.g. eth0)
NETMASK_BITS="24"                       # subnet prefix length

EXITS=(
    "wan1:192.168.0.101:100"              # code:IP:fwmark
    "wan2:192.168.0.102:101"
    "wan3:192.168.0.103:102"
)
```

Each `EXITS` entry is a WAN exit: `code` matches `/etc/tun2socks/<code>.yaml`, `xray@<code>.service`, `tun<code>` and `xray-<code>`; `IP` is the macvlan address the client sets as its default gateway; `fwmark` is any unique integer (convention: 100+).

> ⚠ **`wan1` / `wan2` / `wan3` are placeholders, not magic names.** Each `<code>` must match the names of the xray instance and tun2socks config you actually prepared for that exit — i.e. `xray@<code>.service`, `/etc/xray/<code>.json` and `/etc/tun2socks/<code>.yaml`. If your exits are named, say, `de01` and `uk01`, put `de01:...` / `uk01:...` in `EXITS` **and** create `/etc/xray/de01.json`, `/etc/tun2socks/de01.yaml`, `xray@de01.service`, etc. to match. The defaults in `config.sh.example` only work if you also create `wan1/wan2/wan3` resources with those exact names.

## Uninstall

```bash
bash install.sh --uninstall
```

Removes every artifact `install.sh` creates — services, scripts, systemd units, iptables rules, `ip rule` entries, macvlan interfaces, sysctl drop-ins. User configs (`/etc/xray/*.json`, `/etc/tun2socks/*.yaml`) and binaries are preserved.

## Step-by-step installation

### Step 1. Prepare xray configs and tun2socks configs

Before anything else, set up each exit's xray instance and tun2socks config and confirm they actually work. This is where the `<code>` names in `EXITS` come from — you can't use `wan1/wan2/wan3` unless you create those instances with exactly those names.

For each exit `<code>` (e.g. `wan1`):

1. Write the xray config at `/etc/xray/<code>.json` with an outbound (VLESS/VMess/Trojan/etc.) to the upstream, and a SOCKS inbound bound to the macvlan IP of that exit (e.g. `192.168.0.101:10808`). Different exits **must** bind to different macvlan IPs — otherwise only one instance will listen.
2. Make sure the systemd template `xray@.service` exists (it comes with XTLS/Xray-install) and start `xray@<code>` to verify the SOCKS inbound comes up.
3. Write the tun2socks config at `/etc/tun2socks/<code>.yaml`:
   - `device: tun://tun<code>` — the tun device tun2socks will create
   - `proxy: socks5://<that-macvlan-IP>:10808` — points to the matching xray
4. Start `tun2socks@<code>` and sanity-check it: `curl --interface tun<code> https://api.ipify.org` should return the upstream exit's IP.

Only once each xray+tun2socks pair works on its own should you move on to the macvlan / policy-routing plumbing below. `install.sh --install` and `systemctl enable --now setup-routing.service` in later steps assume these services already exist and work.

### Step 2. Bring up three IPs on `eth0` via macvlan

Each macvlan gets its own MAC — this is critical so the client's ARP cache can tell the gateways apart.

```bash
# Create macvlan sub-interfaces:
ip link add link eth0 name xray-wan1 type macvlan mode bridge
ip link add link eth0 name xray-wan2 type macvlan mode bridge
ip link add link eth0 name xray-wan3 type macvlan mode bridge

# Assign IPs:
ip addr add 192.168.0.101/24 dev xray-wan1
ip addr add 192.168.0.102/24 dev xray-wan2
ip addr add 192.168.0.103/24 dev xray-wan3

# Bring links up:
ip link set xray-wan1 up
ip link set xray-wan2 up
ip link set xray-wan3 up

# Verify:
ip -4 addr show
ip link show | grep ether
```

### Step 3. ARP tuning

Without this, the interface answers ARP for any IP on the host — the client sees identical MACs for all gateways, and gateway differentiation breaks.

```bash
cat > /etc/sysctl.d/99-arp.conf <<'EOF'
net.ipv4.conf.all.arp_ignore = 1
net.ipv4.conf.all.arp_announce = 2
net.ipv4.conf.default.arp_ignore = 1
net.ipv4.conf.default.arp_announce = 2
EOF
sysctl -p /etc/sysctl.d/99-arp.conf
```

### Step 4. Forwarding and rp_filter

```bash
cat > /etc/sysctl.d/99-forward.conf <<'EOF'
net.ipv4.ip_forward = 1
net.ipv4.conf.all.rp_filter = 0
net.ipv4.conf.default.rp_filter = 0
EOF
sysctl -p /etc/sysctl.d/99-forward.conf
```

`rp_filter=0` is required because routing here is asymmetric (packet arrives on `xray-wan1`, reply goes out via `tunwan1`) — strict reverse-path filtering would drop these packets.

### Step 5. Routing tables

```bash
cat >> /etc/iproute2/rt_tables <<'EOF'
100 via_wan1
101 via_wan2
102 via_wan3
EOF
```

### Step 6. ExecStartPost for tun2socks (bringing tun interfaces up)

xjasonlyu/tun2socks creates the tun device but doesn't bring it up. Add a drop-in:

```bash
mkdir -p /etc/systemd/system/tun2socks@.service.d
cat > /etc/systemd/system/tun2socks@.service.d/link-up.conf <<'EOF'
[Service]
ExecStartPost=/bin/sh -c 'for i in 1 2 3 4 5; do ip link show tun%i >/dev/null 2>&1 && break; sleep 1; done; ip link set tun%i up'
EOF
systemctl daemon-reload
```

### Step 7. macvlan setup script + systemd unit

So macvlan interfaces come back on every boot:

> **Note:** the repo ships config-driven [`setup-macvlan.sh`](setup-macvlan.sh) and [`setup-routing.sh`](setup-routing.sh) that read `EXITS` from `config.sh` at runtime — those are what `install.sh` installs. The inline versions below are a minimal, hand-built illustration with the exit list hard-coded; fine for learning, but prefer `install.sh` so that adding or removing an exit stays a `config.sh`-only change.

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

### Step 8. Policy-routing script + systemd unit

```bash
cat > /usr/local/sbin/setup-routing.sh <<'EOF'
#!/bin/bash
# Wait for tun interfaces (up to 30s)
for t in tunwan1 tunwan2 tunwan3; do
    for i in $(seq 1 30); do
        ip link show "$t" &>/dev/null && break
        sleep 1
    done
done

# Default routes in each table
ip route replace default dev tunwan1 table via_wan1
ip route replace default dev tunwan2 table via_wan2
ip route replace default dev tunwan3 table via_wan3

# ip rule: fwmark → table (delete first to avoid duplicates)
for mark_table in "100:via_wan1" "101:via_wan2" "102:via_wan3"; do
    mark="${mark_table%%:*}"
    table="${mark_table##*:}"
    ip rule del fwmark "$mark" table "$table" 2>/dev/null
    ip rule add fwmark "$mark" table "$table"
done

# Mark packets by input interface
iptables -t mangle -F PREROUTING
iptables -t mangle -A PREROUTING -i xray-wan1 -j MARK --set-mark 100
iptables -t mangle -A PREROUTING -i xray-wan2 -j MARK --set-mark 101
iptables -t mangle -A PREROUTING -i xray-wan3 -j MARK --set-mark 102

# Egress NAT
for t in tunwan1 tunwan2 tunwan3; do
    iptables -t nat -C POSTROUTING -o "$t" -j MASQUERADE 2>/dev/null || \
        iptables -t nat -A POSTROUTING -o "$t" -j MASQUERADE
done

# rp_filter=0 on every involved interface
for i in xray-wan1 xray-wan2 xray-wan3 tunwan1 tunwan2 tunwan3 eth0; do
    sysctl -w net.ipv4.conf.$i.rp_filter=0 >/dev/null 2>&1 || true
done

ip route flush cache

# Persist iptables (on ALT / RHEL-like distros)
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

### Step 9. Enable xray and tun2socks services

Ordering matters: xray must start **before** tun2socks, because tun2socks connects to xray's socks5 at startup. Systemd's `Before=`/`After=` handles this automatically; for manual restarts, start xray first, then tun2socks.

```bash
systemctl enable --now xray@wan1 xray@wan2 xray@wan3
systemctl enable --now tun2socks@wan1 tun2socks@wan2 tun2socks@wan3
```

### Step 10. Start routing

```bash
systemctl start setup-routing.service
```

### Step 11. Verify

From inside the container (bypassing the client path):

```bash
curl --interface tunwan1 -s -m 10 https://api.ipify.org; echo
curl --interface tunwan2 -s -m 10 https://api.ipify.org; echo
curl --interface tunwan3 -s -m 10 https://api.ipify.org; echo
```

You should see three **different** IPs — the upstream exit for each WAN.

From a Windows client:

```cmd
route delete 0.0.0.0
route add 0.0.0.0 mask 0.0.0.0 192.168.0.101
arp -d *
```

Open `https://api.ipify.org` in a browser — you should see the IP of the first upstream. Switch the gateway to `.102` / `.103` to get the IPs of the second and third upstreams.

**Important:** ICMP (`ping`, `tracert`) does **not** work through VLESS. Test strictly over TCP (HTTP/HTTPS).

## Diagnostics

### diag.sh

The fastest way to check a live system. `diag.sh` walks through every layer of the setup and prints a green ✓ / yellow ! / red ✗ line per check, plus a summary at the end.

```bash
bash diag.sh          # full report
bash diag.sh --quiet  # summary only
```

Exit code: `0` if everything is green, `1` if any check failed. All scripts source the same `config.sh`, so what's checked matches what's installed automatically.

What it checks:

- **sysctl** — `ip_forward`, `rp_filter`, `arp_ignore`, `arp_announce`, plus presence of `/etc/sysctl.d/99-*.conf` (so settings survive reboot).
- **Routing tables** — every `via_<code>` entry is present in `/etc/iproute2/rt_tables`.
- **Scripts** — `/usr/local/sbin/setup-macvlan.sh` and `/usr/local/sbin/setup-routing.sh` exist and are executable.
- **systemd units** — `setup-macvlan.service`, `setup-routing.service`, `xray@<code>`, `tun2socks@<code>` all enabled and active, plus the `tun2socks@` `link-up.conf` drop-in.
- **Interfaces** — parent (`eth0`) exists; each `xray-<code>` is macvlan, has its own MAC (distinct from the parent — critical for ARP), has the expected IP, is `UP`, has `rp_filter=0`; each `tun<code>` is up with `rp_filter=0`.
- **ip rule** — fwmark → table routing rule present for every exit.
- **Routing per table** — `via_<code>` has a default route through the right `tun<code>`.
- **iptables** — mangle `-i xray-<code> → MARK` and NAT `-o tun<code> → MASQUERADE` rules present.
- **Live connectivity** — HTTP through each SOCKS5 listener, with the public IP and request time.

### Manual commands

If `diag.sh` isn't enough, drop to the raw commands it wraps:

```bash
# Are all macvlan/tun interfaces up:
ip -4 addr show
ip link show

# Rules and tables:
ip rule show
ip route show table via_wan1
ip route show table via_wan2
ip route show table via_wan3

# Mangle counters — these grow under client traffic:
iptables -t mangle -L PREROUTING -v -n

# NAT counters:
iptables -t nat -L POSTROUTING -v -n

# Service status:
systemctl status setup-macvlan setup-routing
systemctl status xray@wan1 xray@wan2 xray@wan3
systemctl status tun2socks@wan1 tun2socks@wan2 tun2socks@wan3

# Where packets actually go:
tcpdump -ni xray-wan1 -c 10 'host <client-IP> and not port 22'
tcpdump -ni tunwan1  -c 10 'host <client-IP> and not port 22'
```


## Tunnel monitoring (tunnel-monitor)

### How automatic recovery works

The systemd timer runs `tunnel-monitor.sh`. A lock prevents scheduled and
manual recovery runs from overlapping. The monitor processes each entry in
`EXITS` from `config.sh` separately.

1. **Check the interface and SOCKS.** Recreate a missing macvlan, bring it up,
   and restore its configured IP. Query the echo endpoints in `CHECK_URLS`
   through `curl --socks5-hostname`. The exit resolves the hostname, and the
   response must contain a valid IP address.
2. **Recover the local tunnel.** After `CHECK_ROUNDS` consecutive SOCKS
   failures, restart `xray@<code>` and `tun2socks@<code>`, wait
   `RESTART_WAIT` seconds, and repeat the SOCKS checks. If SOCKS still fails,
   try the optional upstream repair hook and check again.
3. **Restore and verify the forwarding path.** Once SOCKS works, make sure the
   TUN device exists and restore missing `fwmark`, iptables marking, and
   MASQUERADE rules. Restore IPv4 forwarding and the expected `rp_filter`
   settings when required. Replace a missing or blackholed default route with
   `default dev tun<code>` in the exit's policy table. The monitor verifies
   the rules and uses `xwan-probe-route.py` to send an HTTPS request from a
   socket with `SO_MARK` through that route. The first default HTTPS probe
   uses `1.1.1.1` and works without a local DNS lookup.
4. **Advertise the gateway only after the routed test passes.** Remove the
   ICMP block so the downstream router can use the gateway again. If recovery
   fails, set `blackhole default` and block echo requests to the gateway IP
   so the router's health check can fail over. The next timer run tests the
   exit again. Each exit may legitimately share a public IP with another exit.

The log records results for each exit in `tunnel-monitor.log`. A working
forwarding path reports `routed HTTPS OK`. Telegram notifications use the
configured delivery settings. With `ALERT_MODE=persistent`, each exit
gets its own `ALERT_DOWN_DELAY` threshold and an outage is reported once,
even when other exits work. The monitor batches alerts from the same run
and sends a recovery update for each delivered outage alert. Brief
failures and restarts stay in the log. Use `ALERT_MODE=global` to apply
the threshold to all exits collectively.

### Optional upstream repair hooks

For exit `<code>`, place an executable at
`/etc/xray-multiwan/repair.d/<code>` or under `REPAIR_HOOK_DIR`. The hook
receives no arguments and runs with the monitor's privileges. Keep both
the hook and its directory owned by root and writable only by root.
The monitor allows up to 70 seconds per invocation and waits at least
`UPSTREAM_RETRY_INTERVAL` seconds between attempts for the same exit
(20 minutes by default).

Use a hook for a specific, verifiable repair on a system you administer.
For example, it can check whether a known client is still linked to its
expected inbound and restore that one association if missing. The monitor
repeats the SOCKS and routed checks before reopening the gateway. Keep
site configuration, credentials, and private keys outside the public
repository.

The monitor uses Bash, curl, Python 3, iproute2, iptables, flock and timeout.

### Installation

```bash
# from the project directory:
cp tunnel-monitor.conf.example tunnel-monitor.conf
# fill in TG_BOT_TOKEN, TG_CHAT_ID, PRIMARY_SOCKS, MONITOR_NAME:
nano tunnel-monitor.conf

# install (asks for target dir, default /opt/xray-multiwan):
sudo bash install-monitor.sh
```

`install-monitor.sh` copies the project to the chosen directory,
generates the `tunnel-monitor.service` and `tunnel-monitor.timer`
systemd units with the correct path and enables the timer. The generated
timer runs five minutes after boot and then once an hour. To keep the boot
trigger while changing the interval, add both triggers in a timer override.

```ini
[Timer]
OnUnitActiveSec=
OnBootSec=5min
OnUnitActiveSec=5min
```

Open the override with `sudo systemctl edit tunnel-monitor.timer` and
restart the timer with `sudo systemctl restart tunnel-monitor.timer`.

### Configuration (`tunnel-monitor.conf`)

| Parameter | Purpose |
| --- | --- |
| `MONITOR_NAME` | Server name in alert text (empty — uses `hostname`) |
| `TG_BOT_TOKEN` | Telegram bot token |
| `TG_CHAT_ID` | Chat/user ID for alerts |
| `PRIMARY_SOCKS` | External SOCKS for delivery (tried first; empty — local exits only) |
| `ALERT_MODE` | `always`, `on_fail`, `persistent` per exit, or `global` per site |
| `ALERT_DOWN_DELAY` | Minimum outage duration in `persistent` and `global`, in seconds (default 600) |
| `RESTART_WAIT` | Pause after restart before re-check (sec) |
| `CHECK_ROUNDS` | Failed checks in a row before an exit is considered down (default 3) |
| `ROUND_PAUSE` | Pause between those checks (sec, default 5) |
| `CHECK_URLS` | URLs to verify an exit (tried in order) |
| `SOCKS_PORT` | Local exits SOCKS5 port (usually 10808) |
| `ROUTED_CHECK_URLS` | Bash array of HTTPS URLs checked through the marked route |
| `REPAIR_HOOK_DIR` | Directory for optional per-exit executables |
| `UPSTREAM_RETRY_INTERVAL` | Minimum seconds between hook attempts for one exit |

The secrets file (`tunnel-monitor.conf`) is not committed (in
`.gitignore`); only `tunnel-monitor.conf.example` is in the repo.

### Checking

```bash
# read-only SOCKS and routed HTTPS check:
sudo /opt/xray-multiwan/tunnel-monitor.sh --check

# run the monitor with repairs enabled:
sudo /opt/xray-multiwan/tunnel-monitor.sh
sudo journalctl -u tunnel-monitor.service --no-pager -n 20
sudo tail -n 20 /opt/xray-multiwan/tunnel-monitor.log

# timer status and next run time:
systemctl list-timers tunnel-monitor.timer
```
## Re-running install.sh on a live system

`install.sh` is idempotent — it can be safely re-applied on top of an already-configured container (e.g. when changing the exit list or bumping a version).

**Files overwritten with identical content (safe):**

- `/etc/sysctl.d/99-arp.conf`, `/etc/sysctl.d/99-forward.conf`
- `/etc/systemd/system/tun2socks@.service.d/link-up.conf`
- `/usr/local/sbin/setup-macvlan.sh`, `/usr/local/sbin/setup-routing.sh`
- `/etc/systemd/system/setup-macvlan.service`, `/etc/systemd/system/setup-routing.service`

**Idempotent by logic:**

- `/etc/iproute2/rt_tables` — entries are appended only if not already present (via `grep -q`).
- macvlan interfaces are created only if missing; IPs are added only if not already assigned.
- iptables mangle — `iptables -t mangle -F PREROUTING` flushes old rules, fresh rules are added.
- iptables NAT — guarded by `-C ... || -A ...`.
- `ip rule` — `del ... 2>/dev/null; add ...` (remove any stale version, add the fresh one).
- `systemctl enable` on all services — a no-op if already enabled.

**What the script does NOT touch:**

- `/etc/tun2socks/*.yaml` configs.
- xray configs.
- `/etc/sysconfig/iptables` — gets rewritten at the very end by `setup-routing.sh` via `iptables-save`.

**Only visible side effect:**

All services get `restart`'ed (macvlan → xray@* → tun2socks@* → setup-routing). **Client connections will drop for ~2–5 seconds.** Schedule a maintenance window if that matters.

**Running it:**

```bash
bash install.sh --install
```

Running `bash install.sh` with no arguments prints the help.

**Previewing without applying changes:**

```bash
bash install.sh --install --dry-run
```

In dry-run mode the script prints every command it would execute and every file it would create, without making any real changes. Preconditions (interface presence, tun2socks, configs, xray units) are still checked — dry-run only makes sense on an already-prepared system.

To change the exit list, edit the `EXITS` array in [`config.sh`](config.sh) and re-run `install.sh` (or just reboot). `setup-macvlan.sh` and `setup-routing.sh` are **config-driven**: they read `EXITS` from `config.sh` at runtime and reconcile the live state to it. So shrinking the list is clean — a removed exit's macvlan interface, routes, `ip rule`, mangle mark and NAT are torn down, and its `xray@<code>` / `tun2socks@<code>` services are stopped and disabled, with no manual steps.

The only thing left behind is the (harmless, unused) `via_<code>` line in `/etc/iproute2/rt_tables`; drop it by hand if you like.

## Adding a new exit

The setup scripts are config-driven, so adding an exit is: create its two
per-exit configs, add it to `EXITS`, and **reboot** (or run `install.sh --install`).
Everything else — the `via_<code>` routing table, macvlan interface, routes,
`ip rule`, mangle mark, NAT, and starting its `xray@/tun2socks@` services — is
done automatically.

To add a fourth exit (code `wan4`, IP `192.168.0.104`, tun `tunwan4`, xray socks5
on `192.168.0.104:10808`):

1. Create the per-exit configs — these carry the node's secrets, so they are the
   only hand-written part: `/etc/xray/wan4.json` (xray inbound on the new IP plus
   the outbound to the node) and `/etc/tun2socks/wan4.yaml`.
2. Add the entry to the `EXITS` array in [`config.sh`](config.sh): `"wan4:192.168.0.104:103"`.
3. Reboot — or run `install.sh --install` to apply without a reboot.

See [ADD-EXIT.md](ADD-EXIT.md) for the detailed walkthrough.

### Removing an exit

Delete the exit's line from `EXITS` in [`config.sh`](config.sh) and re-run
`install.sh` (or reboot). Everything belonging to that exit — macvlan, routes,
`ip rule`, mangle mark, NAT and the `xray@/tun2socks@` services — is removed
automatically. Optionally drop its `via_<code>` line from
`/etc/iproute2/rt_tables` and its `/etc/xray/<code>.json` /
`/etc/tun2socks/<code>.yaml` configs.

## Migration to a new address plan

Use `migrate.sh` when the whole subnet changes — your provider shuffles IPs, or you move the container to a different bridge with a different address range. It rewires xray configs, tun2socks configs, and the live macvlan interfaces in one pass.

### Configuration

There is nothing to edit in `migrate.sh` itself — it reads the target plan from [`config.sh`](config.sh). Edit `config.sh` to reflect the new state (new `NETMASK_BITS` and new per-exit IPs — each exit is an arbitrary xray outbound, not necessarily tied to a country), then run `migrate.sh`. Exit codes and fwmarks stay the same; only IPs and the prefix change.

### Precondition: change the IP on the PVE host first

The script **will not** change the `eth0` IP for you — it only verifies the new address is already in place. On the PVE host, before running the script:

```bash
pct set <VMID> -net0 name=eth0,bridge=<...>,ip=192.168.1.20/28,gw=<new-gw>
pct reboot <VMID>
```

Then, inside the container, run:

```bash
bash migrate.sh --dry-run   # preview every change
bash migrate.sh             # apply
```

If `eth0` isn't on the expected subnet yet, the script stops with the exact `pct set` command to run.

### What it does (in order)

1. **Checks** — `eth0` is on the subnet of the first `EXITS` entry (coarse /24 prefix match); `install.sh`, `diag.sh`, `config.sh` exist at the expected paths (`/root/files/` by default, override via `INSTALL_SH=` / `DIAG_SH=` / `CONFIG_SH=`).
2. **Backup** — `/etc/xray/<code>.json`, `/etc/tun2socks/<code>.yaml`, `install.sh`, `diag.sh` are copied to `/root/migrate-backup-<YYYYMMDD-HHMMSS>/`.
3. **xray configs** — rewrites the `"listen"` field in each `/etc/xray/<code>.json` to the new per-exit IP from `config.sh`.
4. **tun2socks configs** — rewrites `proxy: socks5://<old-ip>:10808` to the new IP in each `/etc/tun2socks/<code>.yaml`.
5. **Strip old IPs** — any address still sitting on `xray-<code>` interfaces that isn't in the new plan gets removed with `ip addr del`.
6. **Restart xray** — `xray@<code>` reloads with the new `listen` address.
7. **Run install.sh** — regenerates `/usr/local/sbin/setup-*.sh` and systemd units, restarts all services, saves iptables.
8. **Run diag.sh** — prints a final report so you see immediately whether the migration landed cleanly.

### What it does NOT do

- Does **not** change the IP on `eth0` itself (you do that on the PVE host).
- Does **not** clean up stale routing-table entries in `/etc/iproute2/rt_tables` (they're harmless, keyed by fwmark).
- Does **not** remove old macvlan interfaces whose codes no longer exist in `EXITS` — only IPs are stripped.

### Dry run

```bash
bash migrate.sh --dry-run
```

Prints every file it would write and every command it would run, without touching anything. Preconditions (parent IP, script paths) are still enforced.

## Author

Yuriy Khachaturian — <https://yukh.net>
