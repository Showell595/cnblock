cat > /root/install-cnblock.sh <<'EOF'
#!/bin/bash
set -euo pipefail

INSTALL_DIR="/opt/cnblock"
CONFIG="/etc/cnblock.conf"
MANAGER="/usr/local/sbin/cnblock"
UPDATE="/opt/cnblock/update.sh"
NFT_RULE="/opt/cnblock/cnblock.nft"

echo "=============================================="
echo " CNBlock - 中国大陆 IP 入站端口封锁管理器"
echo " Debian 13 / nftables / IPv4 + IPv6"
echo "=============================================="

if [ "$(id -u)" -ne 0 ]; then
    echo "错误：请使用 root 执行。"
    exit 1
fi

apt-get update
apt-get install -y nftables curl ca-certificates python3

mkdir -p "$INSTALL_DIR"
chmod 700 "$INSTALL_DIR"

# ------------------------------------------------
# 默认配置
# ------------------------------------------------

if [ ! -f "$CONFIG" ]; then
cat > "$CONFIG" <<'CONF'
# CNBlock configuration

# 1 = 开启
# 0 = 关闭
ENABLED=1

# 要封锁的端口
PORT=8888

# 1 = 封锁 TCP
# 0 = 不封锁 TCP
BLOCK_TCP=1

# 1 = 封锁 UDP
# 0 = 不封锁 UDP
BLOCK_UDP=1

# 中国大陆 IP 数据源
APNIC_URL="https://ftp.apnic.net/stats/apnic/delegated-apnic-latest"
CONF
fi

chmod 600 "$CONFIG"

# ------------------------------------------------
# 更新 IP + 生成 nftables
# ------------------------------------------------

cat > "$UPDATE" <<'UPDATE'
#!/bin/bash
set -euo pipefail

INSTALL_DIR="/opt/cnblock"
CONFIG="/etc/cnblock.conf"
DATA="$INSTALL_DIR/data"
NFT_RULE="$INSTALL_DIR/cnblock.nft"

mkdir -p "$DATA"

source "$CONFIG"

TMP="$DATA/delegated-apnic-latest.tmp"
SOURCE="$DATA/delegated-apnic-latest"
NEW_RULE="$DATA/cnblock.nft.tmp"

echo "[CNBlock] 下载 APNIC 数据..."

curl -fL \
    --retry 3 \
    --connect-timeout 15 \
    --max-time 180 \
    "$APNIC_URL" \
    -o "$TMP"

if [ ! -s "$TMP" ]; then
    echo "[CNBlock] 错误：APNIC 数据为空"
    rm -f "$TMP"
    exit 1
fi

# 基本完整性检查
if ! grep -q "^apnic|CN|ipv4|" "$TMP"; then
    echo "[CNBlock] 错误：APNIC IPv4 数据异常"
    rm -f "$TMP"
    exit 1
fi

if ! grep -q "^apnic|CN|ipv6|" "$TMP"; then
    echo "[CNBlock] 警告：没有找到 CN IPv6 数据"
fi

mv "$TMP" "$SOURCE"

echo "[CNBlock] 生成中国大陆 IPv4 / IPv6 CIDR..."

python3 - "$SOURCE" "$NEW_RULE" "$PORT" "$BLOCK_TCP" "$BLOCK_UDP" <<'PY'
import sys
import ipaddress

source = sys.argv[1]
output = sys.argv[2]
port = int(sys.argv[3])
block_tcp = int(sys.argv[4])
block_udp = int(sys.argv[5])

v4 = set()
v6 = set()

with open(source, "r", errors="ignore") as f:
    for line in f:
        line = line.strip()

        if not line or line.startswith("#"):
            continue

        parts = line.split("|")

        if len(parts) < 7:
            continue

        registry = parts[0]
        cc = parts[1]
        typ = parts[2]
        start = parts[3]
        value = parts[4]
        status = parts[6]

        if registry != "apnic":
            continue

        if cc != "CN":
            continue

        if status not in ("allocated", "assigned"):
            continue

        try:
            if typ == "ipv4":
                count = int(value)

                first = int(ipaddress.IPv4Address(start))
                last = first + count - 1

                networks = ipaddress.summarize_address_range(
                    ipaddress.IPv4Address(first),
                    ipaddress.IPv4Address(last)
                )

                for net in networks:
                    v4.add(str(net))

            elif typ == "ipv6":
                prefix = int(value)

                net = ipaddress.IPv6Network(
                    f"{start}/{prefix}",
                    strict=False
                )

                v6.add(str(net))

        except Exception:
            continue

v4 = sorted(
    v4,
    key=lambda x: (
        int(ipaddress.ip_network(x).network_address),
        ipaddress.ip_network(x).prefixlen
    )
)

v6 = sorted(
    v6,
    key=lambda x: (
        int(ipaddress.ip_network(x).network_address),
        ipaddress.ip_network(x).prefixlen
    )
)

print(f"[CNBlock] IPv4 CIDR: {len(v4)}")
print(f"[CNBlock] IPv6 CIDR: {len(v6)}")

if len(v4) < 100:
    raise SystemExit(
        f"IPv4 数据异常，仅得到 {len(v4)} 个网段，拒绝更新。"
    )

with open(output, "w") as f:

    f.write("# ==================================================\n")
    f.write("# CNBlock - AUTO GENERATED\n")
    f.write("# Do not edit manually\n")
    f.write("# ==================================================\n\n")

    f.write("table inet cnblock {\n\n")

    # IPv4
    f.write("    set cn_ipv4 {\n")
    f.write("        type ipv4_addr\n")
    f.write("        flags interval\n")
    f.write("        elements = {\n")

    for i, net in enumerate(v4):
        comma = "," if i < len(v4) - 1 else ""
        f.write(f"            {net}{comma}\n")

    f.write("        }\n")
    f.write("    }\n\n")

    # IPv6
    f.write("    set cn_ipv6 {\n")
    f.write("        type ipv6_addr\n")
    f.write("        flags interval\n")
    f.write("        elements = {\n")

    for i, net in enumerate(v6):
        comma = "," if i < len(v6) - 1 else ""
        f.write(f"            {net}{comma}\n")

    f.write("        }\n")
    f.write("    }\n\n")

    # INPUT
    f.write("    chain input {\n")
    f.write("        type filter hook input priority -100; policy accept;\n\n")

    if block_tcp:
        f.write(
            f"        tcp dport {port} ip saddr @cn_ipv4 "
            f"counter drop\n"
        )
        f.write(
            f"        tcp dport {port} ip6 saddr @cn_ipv6 "
            f"counter drop\n"
        )

    if block_udp:
        f.write(
            f"        udp dport {port} ip saddr @cn_ipv4 "
            f"counter drop\n"
        )
        f.write(
            f"        udp dport {port} ip6 saddr @cn_ipv6 "
            f"counter drop\n"
        )

    f.write("    }\n\n")

    # FORWARD
    f.write("    chain forward {\n")
    f.write("        type filter hook forward priority -100; policy accept;\n\n")

    if block_tcp:
        f.write(
            f"        tcp dport {port} ip saddr @cn_ipv4 "
            f"counter drop\n"
        )
        f.write(
            f"        tcp dport {port} ip6 saddr @cn_ipv6 "
            f"counter drop\n"
        )

    if block_udp:
        f.write(
            f"        udp dport {port} ip saddr @cn_ipv4 "
            f"counter drop\n"
        )
        f.write(
            f"        udp dport {port} ip6 saddr @cn_ipv6 "
            f"counter drop\n"
        )

    f.write("    }\n")
    f.write("}\n")

PY

echo "[CNBlock] 检查 nftables 配置..."

nft -c -f "$NEW_RULE"

echo "[CNBlock] 应用规则..."

# 只删除 CNBlock 自己的表
nft delete table inet cnblock 2>/dev/null || true

nft -f "$NEW_RULE"

mv "$NEW_RULE" "$NFT_RULE"

echo "[CNBlock] 更新完成。"
echo "[CNBlock] TCP: $BLOCK_TCP"
echo "[CNBlock] UDP: $BLOCK_UDP"
echo "[CNBlock] PORT: $PORT"
UPDATE

chmod 700 "$UPDATE"

# ------------------------------------------------
# Manager
# ------------------------------------------------

cat > "$MANAGER" <<'MANAGER'
#!/bin/bash
set -euo pipefail

CONFIG="/etc/cnblock.conf"
UPDATE="/opt/cnblock/update.sh"
NFT_RULE="/opt/cnblock/cnblock.nft"

source "$CONFIG"

usage() {
    echo
    echo "CNBlock 中国大陆 IP 入站封锁管理器"
    echo
    echo "用法："
    echo "  cnblock on                 开启"
    echo "  cnblock off                关闭"
    echo "  cnblock status             查看状态"
    echo "  cnblock port 8888          修改端口"
    echo "  cnblock tcp on             开启 TCP"
    echo "  cnblock tcp off            关闭 TCP"
    echo "  cnblock udp on             开启 UDP"
    echo "  cnblock udp off            关闭 UDP"
    echo "  cnblock update              更新中国 IP"
    echo "  cnblock reload              重新加载规则"
    echo "  cnblock counters            查看封锁计数"
    echo "  cnblock show                查看完整 nft 规则"
    echo "  cnblock uninstall           卸载 CNBlock"
    echo
}

apply_disabled() {
    echo "[CNBlock] 关闭封锁..."
    nft delete table inet cnblock 2>/dev/null || true
    echo "[CNBlock] 已关闭。"
}

apply_enabled() {
    if [ ! -f "$NFT_RULE" ]; then
        echo "[CNBlock] 规则文件不存在，正在生成..."
        "$UPDATE"
        return
    fi

    echo "[CNBlock] 加载规则..."

    nft -c -f "$NFT_RULE"

    nft delete table inet cnblock 2>/dev/null || true

    nft -f "$NFT_RULE"

    echo "[CNBlock] 已启用。"
}

set_value() {
    local key="$1"
    local value="$2"

    sed -i "s/^${key}=.*/${key}=${value}/" "$CONFIG"
}

case "${1:-}" in

    on)
        set_value ENABLED 1
        apply_enabled
        ;;

    off)
        set_value ENABLED 0
        apply_disabled
        ;;

    status)
        echo
        echo "=========================================="
        echo " CNBlock 状态"
        echo "=========================================="
        echo
        echo "启用状态 : $ENABLED"
        echo "封锁端口 : $PORT"
        echo "TCP      : $BLOCK_TCP"
        echo "UDP      : $BLOCK_UDP"
        echo
        echo "nftables 表："

        if nft list table inet cnblock >/dev/null 2>&1; then
            echo "状态     : ACTIVE"
        else
            echo "状态     : INACTIVE"
        fi

        echo
        ;;

    port)
        if [ -z "${2:-}" ]; then
            echo "请输入端口，例如：cnblock port 8888"
            exit 1
        fi

        NEW_PORT="$2"

        if ! [[ "$NEW_PORT" =~ ^[0-9]+$ ]]; then
            echo "错误：端口必须是数字。"
            exit 1
        fi

        if [ "$NEW_PORT" -lt 1 ] || [ "$NEW_PORT" -gt 65535 ]; then
            echo "错误：端口必须在 1-65535。"
            exit 1
        fi

        echo "原端口：$PORT"
        echo "新端口：$NEW_PORT"

        set_value PORT "$NEW_PORT"

        if [ "$ENABLED" = "1" ]; then
            "$UPDATE"
        else
            echo "[CNBlock] 当前处于关闭状态。"
            echo "[CNBlock] 新端口已保存，但规则暂未启用。"
        fi

        ;;

    tcp)
        case "${2:-}" in
            on)
                set_value BLOCK_TCP 1
                ;;
            off)
                set_value BLOCK_TCP 0
                ;;
            *)
                echo "用法：cnblock tcp on|off"
                exit 1
                ;;
        esac

        if [ "$ENABLED" = "1" ]; then
            "$UPDATE"
        fi
        ;;

    udp)
        case "${2:-}" in
            on)
                set_value BLOCK_UDP 1
                ;;
            off)
                set_value BLOCK_UDP 0
                ;;
            *)
                echo "用法：cnblock udp on|off"
                exit 1
                ;;
        esac

        if [ "$ENABLED" = "1" ]; then
            "$UPDATE"
        fi
        ;;

    update)
        "$UPDATE"
        ;;

    reload)
        if [ "$ENABLED" = "1" ]; then
            apply_enabled
        else
            apply_disabled
        fi
        ;;

    counters)
        echo
        nft list chain inet cnblock input 2>/dev/null || true
        echo
        nft list chain inet cnblock forward 2>/dev/null || true
        ;;

    show)
        nft list table inet cnblock 2>/dev/null || \
            echo "CNBlock 当前没有运行。"
        ;;

    uninstall)
        echo
        echo "警告：这将删除 CNBlock。"
        read -r -p "确定卸载？输入 YES: " answer

        if [ "$answer" != "YES" ]; then
            echo "已取消。"
            exit 0
        fi

        systemctl disable --now cnblock-update.timer 2>/dev/null || true
        nft delete table inet cnblock 2>/dev/null || true

        rm -f /etc/systemd/system/cnblock-update.service
        rm -f /etc/systemd/system/cnblock-update.timer

        systemctl daemon-reload

        rm -rf /opt/cnblock
        rm -f /etc/cnblock.conf
        rm -f /usr/local/sbin/cnblock

        echo "CNBlock 已卸载。"
        ;;

    *)
        usage
        ;;
esac
MANAGER

chmod 700 "$MANAGER"

# ------------------------------------------------
# systemd update service
# ------------------------------------------------

cat > /etc/systemd/system/cnblock-update.service <<'SERVICE'
[Unit]
Description=CNBlock China IP database update
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/opt/cnblock/update.sh
SERVICE

cat > /etc/systemd/system/cnblock-update.timer <<'TIMER'
[Unit]
Description=Daily CNBlock China IP update

[Timer]
OnBootSec=15min
OnUnitActiveSec=24h
RandomizedDelaySec=30min
Persistent=true

[Install]
WantedBy=timers.target
TIMER

systemctl daemon-reload

systemctl enable --now cnblock-update.timer

# ------------------------------------------------
# 第一次更新
# ------------------------------------------------

echo
echo "[CNBlock] 第一次更新中国大陆 IP 数据..."

"$UPDATE"

echo
echo "=============================================="
echo " CNBlock 安装完成"
echo "=============================================="
echo
echo "当前配置："
cat "$CONFIG"
echo
echo "管理命令："
echo
echo "  cnblock status"
echo "  cnblock on"
echo "  cnblock off"
echo "  cnblock port 8888"
echo "  cnblock tcp on"
echo "  cnblock tcp off"
echo "  cnblock udp on"
echo "  cnblock udp off"
echo "  cnblock update"
echo "  cnblock counters"
echo "  cnblock show"
echo
echo "自动更新："
systemctl status cnblock-update.timer --no-pager
echo
EOF

chmod 700 /root/install-cnblock.sh
/root/install-cnblock.sh
