#!/usr/bin/env bash

# ============================================================
# CNBlock
# China Mainland IP inbound port blocker
#
# Version: 1.1.0
# GitHub: https://github.com/Showell595/cnblock
#
# Features:
#   - IPv4 / IPv6
#   - TCP / UDP
#   - INPUT / FORWARD
#   - Dynamic nftables set update
#   - Counters preserved during IP updates
#   - systemd automatic update
#   - Safe uninstall
#   - Self update
#
# License: MIT
# ============================================================

set -Eeuo pipefail

readonly VERSION="1.1.0"
readonly PROJECT="CNBlock"
readonly GITHUB_RAW="https://raw.githubusercontent.com/Showell595/cnblock/main/cnblock.sh"

readonly INSTALL_DIR="/opt/cnblock"
readonly DATA_DIR="${INSTALL_DIR}/data"

readonly CONFIG_FILE="/etc/cnblock.conf"

readonly MANAGER="/usr/local/sbin/cnblock"

readonly STRUCTURE_FILE="${INSTALL_DIR}/structure.nft"
readonly ELEMENTS_FILE="${INSTALL_DIR}/elements.nft"

readonly UPDATE_SCRIPT="${INSTALL_DIR}/update.sh"

readonly LAST_UPDATE="${INSTALL_DIR}/last-update"
readonly LOCK_FILE="/run/cnblock.lock"

readonly SERVICE_FILE="/etc/systemd/system/cnblock.service"
readonly UPDATE_SERVICE="/etc/systemd/system/cnblock-update.service"
readonly TIMER_FILE="/etc/systemd/system/cnblock-update.timer"

readonly NFT_FAMILY="inet"
readonly NFT_TABLE="cnblock"

readonly APNIC_DEFAULT_URL="https://ftp.apnic.net/stats/apnic/delegated-apnic-latest"

# ============================================================
# Colors
# ============================================================

if [[ -t 1 ]]; then
    RED='\033[0;31m'
    GREEN='\033[0;32m'
    YELLOW='\033[1;33m'
    CYAN='\033[0;36m'
    RESET='\033[0m'
else
    RED=''
    GREEN=''
    YELLOW=''
    CYAN=''
    RESET=''
fi

info() {
    echo -e "${CYAN}[INFO]${RESET} $*"
}

success() {
    echo -e "${GREEN}[ OK ]${RESET} $*"
}

warn() {
    echo -e "${YELLOW}[WARN]${RESET} $*"
}

error() {
    echo -e "${RED}[ERROR]${RESET} $*" >&2
}

die() {
    error "$*"
    exit 1
}

# ============================================================
# Root
# ============================================================

require_root() {
    [[ "$(id -u)" -eq 0 ]] ||
        die "请使用 root 用户执行。"
}

# ============================================================
# OS
# ============================================================

check_os() {

    [[ -f /etc/os-release ]] ||
        die "无法检测操作系统。"

    # shellcheck disable=SC1091
    source /etc/os-release

    if [[ "${ID:-}" != "debian" ]]; then
        warn "当前系统：${PRETTY_NAME:-unknown}"
        warn "CNBlock 主要针对 Debian 设计。"
    fi
}

# ============================================================
# Dependencies
# ============================================================

install_dependencies() {

    local packages=()

    command -v nft >/dev/null 2>&1 ||
        packages+=("nftables")

    command -v curl >/dev/null 2>&1 ||
        packages+=("curl")

    command -v python3 >/dev/null 2>&1 ||
        packages+=("python3")

    command -v flock >/dev/null 2>&1 ||
        packages+=("util-linux")

    if (( ${#packages[@]} > 0 )); then

        info "安装依赖：${packages[*]}"

        export DEBIAN_FRONTEND=noninteractive

        apt-get update
        apt-get install -y "${packages[@]}"
    fi

    command -v nft >/dev/null 2>&1 ||
        die "nftables 安装失败。"

    command -v curl >/dev/null 2>&1 ||
        die "curl 安装失败。"

    command -v python3 >/dev/null 2>&1 ||
        die "python3 安装失败。"

    success "依赖检查完成。"
}

# ============================================================
# Config
# ============================================================

create_config() {

    if [[ ! -f "$CONFIG_FILE" ]]; then

        cat > "$CONFIG_FILE" <<EOF
# ============================================================
# CNBlock Configuration
# ============================================================

# 1 = enabled
# 0 = disabled
ENABLED=1

# Block destination port
PORT=8888

# 1 = block TCP
# 0 = allow TCP
BLOCK_TCP=1

# 1 = block UDP
# 0 = allow UDP
BLOCK_UDP=1

# APNIC source
APNIC_URL="$APNIC_DEFAULT_URL"

# Automatic update interval
UPDATE_INTERVAL="24h"
EOF

        chmod 600 "$CONFIG_FILE"
    fi
}

load_config() {

    [[ -f "$CONFIG_FILE" ]] ||
        create_config

    # shellcheck disable=SC1090
    source "$CONFIG_FILE"

    ENABLED="${ENABLED:-1}"
    PORT="${PORT:-8888}"
    BLOCK_TCP="${BLOCK_TCP:-1}"
    BLOCK_UDP="${BLOCK_UDP:-1}"
    APNIC_URL="${APNIC_URL:-$APNIC_DEFAULT_URL}"
    UPDATE_INTERVAL="${UPDATE_INTERVAL:-24h}"
}

validate_config() {

    [[ "$ENABLED" =~ ^[01]$ ]] ||
        die "ENABLED 必须为 0 或 1。"

    [[ "$PORT" =~ ^[0-9]+$ ]] ||
        die "PORT 必须为数字。"

    (( PORT >= 1 && PORT <= 65535 )) ||
        die "PORT 必须在 1-65535。"

    [[ "$BLOCK_TCP" =~ ^[01]$ ]] ||
        die "BLOCK_TCP 必须为 0 或 1。"

    [[ "$BLOCK_UDP" =~ ^[01]$ ]] ||
        die "BLOCK_UDP 必须为 0 或 1。"
}

set_config() {

    local key="$1"
    local value="$2"

    if grep -q "^${key}=" "$CONFIG_FILE"; then

        sed -i \
            "s/^${key}=.*/${key}=${value}/" \
            "$CONFIG_FILE"

    else

        echo "${key}=${value}" >> "$CONFIG_FILE"
    fi
}

# ============================================================
# Lock
# ============================================================

acquire_lock() {

    mkdir -p "$(dirname "$LOCK_FILE")"

    exec 9>"$LOCK_FILE"

    flock -n 9 ||
        die "另一个 CNBlock 操作正在运行。"
}

# ============================================================
# Download APNIC
# ============================================================

download_apnic() {

    mkdir -p "$DATA_DIR"

    local tmp="${DATA_DIR}/delegated-apnic-latest.tmp"
    local target="${DATA_DIR}/delegated-apnic-latest"

    info "下载 APNIC 最新数据..."

    rm -f "$tmp"

    curl \
        --fail \
        --location \
        --silent \
        --show-error \
        --retry 4 \
        --retry-delay 3 \
        --connect-timeout 15 \
        --max-time 180 \
        "$APNIC_URL" \
        -o "$tmp"

    [[ -s "$tmp" ]] ||
        die "APNIC 数据为空。"

    grep -qE '^apnic\|CN\|ipv4\|' "$tmp" ||
        die "APNIC IPv4 数据异常。"

    if ! grep -qE '^apnic\|CN\|ipv6\|' "$tmp"; then
        warn "没有发现 CN IPv6 数据。"
    fi

    mv -f "$tmp" "$target"

    success "APNIC 数据下载完成。"
}

# ============================================================
# Generate NFT structure
#
# IMPORTANT:
# Structure and IP elements are separated.
#
# During normal IP update:
#
#   table stays
#   chains stay
#   rules stay
#   counters stay
#
# Only sets are atomically replaced.
# ============================================================

generate_structure() {

    local tmp="${INSTALL_DIR}/structure.nft.tmp"

    info "生成 nftables 规则结构..."

    cat > "$tmp" <<EOF
#!/usr/sbin/nft -f

# ============================================================
# CNBlock ${VERSION}
# AUTO GENERATED
# ============================================================

add table inet cnblock

add set inet cnblock cn_ipv4 {
    type ipv4_addr
    flags interval
}

add set inet cnblock cn_ipv6 {
    type ipv6_addr
    flags interval
}

add chain inet cnblock input {
    type filter hook input priority -100;
    policy accept;
}

add chain inet cnblock forward {
    type filter hook forward priority -100;
    policy accept;
}
EOF

    if [[ "$BLOCK_TCP" == "1" ]]; then

        cat >> "$tmp" <<EOF

add rule inet cnblock input \
ip saddr @cn_ipv4 tcp dport $PORT \
counter drop

add rule inet cnblock input \
ip6 saddr @cn_ipv6 tcp dport $PORT \
counter drop

add rule inet cnblock forward \
ip saddr @cn_ipv4 tcp dport $PORT \
counter drop

add rule inet cnblock forward \
ip6 saddr @cn_ipv6 tcp dport $PORT \
counter drop
EOF

    fi

    if [[ "$BLOCK_UDP" == "1" ]]; then

        cat >> "$tmp" <<EOF

add rule inet cnblock input \
ip saddr @cn_ipv4 udp dport $PORT \
counter drop

add rule inet cnblock input \
ip6 saddr @cn_ipv6 udp dport $PORT \
counter drop

add rule inet cnblock forward \
ip saddr @cn_ipv4 udp dport $PORT \
counter drop

add rule inet cnblock forward \
ip6 saddr @cn_ipv6 udp dport $PORT \
counter drop
EOF

    fi

    mv -f "$tmp" "$STRUCTURE_FILE"

    success "规则结构生成完成。"
}

# ============================================================
# Generate IP elements
# ============================================================

generate_elements() {

    local source="${DATA_DIR}/delegated-apnic-latest"
    local tmp="${INSTALL_DIR}/elements.nft.tmp"

    [[ -s "$source" ]] ||
        die "APNIC 数据不存在。"

    info "生成中国大陆 IPv4 / IPv6 CIDR..."

    python3 - "$source" "$tmp" <<'PY'
import ipaddress
import sys

source = sys.argv[1]
output = sys.argv[2]

ipv4 = set()
ipv6 = set()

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

                for net in ipaddress.summarize_address_range(
                    ipaddress.IPv4Address(first),
                    ipaddress.IPv4Address(last)
                ):
                    ipv4.add(str(net))

            elif typ == "ipv6":

                prefix = int(value)

                net = ipaddress.IPv6Network(
                    f"{start}/{prefix}",
                    strict=False
                )

                ipv6.add(str(net))

        except Exception:
            continue


def sort_networks(values):

    networks = [
        ipaddress.ip_network(x)
        for x in values
    ]

    return sorted(
        networks,
        key=lambda x: (
            x.version,
            int(x.network_address),
            x.prefixlen
        )
    )


v4 = sort_networks(ipv4)
v6 = sort_networks(ipv6)

print(f"[CNBlock] IPv4 CIDR: {len(v4)}")
print(f"[CNBlock] IPv6 CIDR: {len(v6)}")

if len(v4) < 100:
    raise SystemExit(
        f"IPv4 数据异常，仅生成 {len(v4)} 个网段。"
    )

if len(v6) < 10:
    print(
        f"[CNBlock] WARNING: IPv6 CIDR 数量较少：{len(v6)}"
    )


with open(output, "w") as f:

    f.write("# CNBlock AUTO GENERATED\n")
    f.write("# Do not edit manually\n\n")

    # ========================================================
    # IPv4
    # ========================================================

    f.write("flush set inet cnblock cn_ipv4\n")

    if v4:

        f.write("add element inet cnblock cn_ipv4 {\n")

        for i, net in enumerate(v4):

            comma = "," if i < len(v4) - 1 else ""

            f.write(
                f"    {net}{comma}\n"
            )

        f.write("}\n")

    # ========================================================
    # IPv6
    # ========================================================

    f.write("\n")

    f.write("flush set inet cnblock cn_ipv6\n")

    if v6:

        f.write("add element inet cnblock cn_ipv6 {\n")

        for i, net in enumerate(v6):

            comma = "," if i < len(v6) - 1 else ""

            f.write(
                f"    {net}{comma}\n"
            )

        f.write("}\n")

PY

    [[ -s "$tmp" ]] ||
        die "IP 集合生成失败。"

    mv -f "$tmp" "$ELEMENTS_FILE"

    success "中国大陆 IP 集合生成完成。"
}

# ============================================================
# Validate structure
# ============================================================

validate_structure() {

    [[ -f "$STRUCTURE_FILE" ]] ||
        die "规则结构不存在。"

    nft -c -f "$STRUCTURE_FILE"
}

# ============================================================
# Validate elements
# ============================================================

validate_elements() {

    [[ -f "$ELEMENTS_FILE" ]] ||
        die "IP 集合不存在。"

    nft -c -f "$ELEMENTS_FILE"
}

# ============================================================
# Check whether table exists
# ============================================================

table_exists() {

    nft list table inet cnblock >/dev/null 2>&1
}

# ============================================================
# Create structure if missing
# ============================================================

ensure_structure() {

    if ! table_exists; then

        info "CNBlock nftables 表不存在，创建结构..."

        validate_structure

        nft -f "$STRUCTURE_FILE"

        success "CNBlock nftables 结构创建完成。"
    fi
}

# ============================================================
# Apply IP elements
#
# THIS IS THE IMPORTANT 1.1 FEATURE.
#
# It does NOT recreate:
#   - table
#   - chains
#   - rules
#
# Therefore DROP counters survive normal IP updates.
#
# nft executes a single transaction for the file.
# ============================================================

apply_elements() {

    validate_elements

    ensure_structure

    info "原子更新中国大陆 IP 集合..."

    nft -f "$ELEMENTS_FILE"

    success "中国大陆 IP 集合更新完成。"
}

# ============================================================
# Rebuild structure
#
# Used when:
#   - port changed
#   - TCP changed
#   - UDP changed
#
# This intentionally recreates CNBlock's own table.
#
# Other nftables tables are untouched.
# ============================================================

rebuild_structure() {

    load_config
    validate_config

    generate_structure

    validate_structure

    if table_exists; then

        info "重新加载 CNBlock 规则结构..."

        nft delete table inet cnblock

    fi

    nft -f "$STRUCTURE_FILE"

    success "CNBlock 规则结构已重新加载。"
}

# ============================================================
# Update
# ============================================================

perform_update() {

    require_root
    acquire_lock

    load_config
    validate_config

    download_apnic

    generate_elements

    validate_elements

    # If structure does not exist, create it.
    ensure_structure

    # Only update sets.
    # Existing counters remain untouched.
    apply_elements

    date '+%Y-%m-%d %H:%M:%S %Z' > "$LAST_UPDATE"

    if [[ "$ENABLED" == "1" ]]; then
        info "CNBlock 当前已开启。"
    else
        info "CNBlock 当前已关闭，仅更新 IP 数据。"
    fi

    success "更新完成。"
}

# ============================================================
# Enable
# ============================================================

enable_cnblock() {

    require_root
    acquire_lock

    load_config
    validate_config

    set_config ENABLED 1

    # If structure doesn't exist, generate it.
    if ! table_exists; then

        generate_structure
        validate_structure

        nft -f "$STRUCTURE_FILE"

    fi

    # Always update IP set before enabling.
    if [[ ! -f "$ELEMENTS_FILE" ]]; then

        download_apnic
        generate_elements
        validate_elements

    fi

    apply_elements

    success "CNBlock 已开启。"
}

# ============================================================
# Disable
# ============================================================

disable_cnblock() {

    require_root
    acquire_lock

    set_config ENABLED 0

    # Only delete our own table.
    nft delete table inet cnblock 2>/dev/null || true

    success "CNBlock 已关闭。"
}

# ============================================================
# Change port
# ============================================================

change_port() {

    require_root

    local new_port="${1:-}"

    [[ -n "$new_port" ]] ||
        die "用法：cnblock port 8888"

    [[ "$new_port" =~ ^[0-9]+$ ]] ||
        die "端口必须是数字。"

    (( new_port >= 1 && new_port <= 65535 )) ||
        die "端口必须在 1-65535。"

    acquire_lock

    load_config

    local old_port="$PORT"

    set_config PORT "$new_port"

    load_config

    if [[ "$ENABLED" == "1" ]]; then

        info "端口：$old_port -> $new_port"

        rebuild_structure

        # Structure rebuild creates empty sets.
        # Restore existing IP elements.
        if [[ -f "$ELEMENTS_FILE" ]]; then
            validate_elements
            nft -f "$ELEMENTS_FILE"
        else
            download_apnic
            generate_elements
            validate_elements
            nft -f "$ELEMENTS_FILE"
        fi

    fi

    success "封锁端口已修改为：$new_port"
}

# ============================================================
# TCP
# ============================================================

set_tcp() {

    require_root

    case "${1:-}" in

        on)
            set_config BLOCK_TCP 1
            ;;

        off)
            set_config BLOCK_TCP 0
            ;;

        *)
            die "用法：cnblock tcp on|off"
            ;;
    esac

    load_config

    if [[ "$ENABLED" == "1" ]]; then
        rebuild_structure

        if [[ -f "$ELEMENTS_FILE" ]]; then
            nft -f "$ELEMENTS_FILE"
        fi
    fi

    success "TCP 设置已修改。"
}

# ============================================================
# UDP
# ============================================================

set_udp() {

    require_root

    case "${1:-}" in

        on)
            set_config BLOCK_UDP 1
            ;;

        off)
            set_config BLOCK_UDP 0
            ;;

        *)
            die "用法：cnblock udp on|off"
            ;;
    esac

    load_config

    if [[ "$ENABLED" == "1" ]]; then
        rebuild_structure

        if [[ -f "$ELEMENTS_FILE" ]]; then
            nft -f "$ELEMENTS_FILE"
        fi
    fi

    success "UDP 设置已修改。"
}

# ============================================================
# Status
# ============================================================

show_status() {

    load_config

    echo
    echo "=============================================="
    echo " CNBlock v${VERSION}"
    echo "=============================================="
    echo
    echo "启用状态 : $ENABLED"
    echo "封锁端口 : $PORT"
    echo "TCP      : $BLOCK_TCP"
    echo "UDP      : $BLOCK_UDP"
    echo

    if table_exists; then
        echo "nftables  : ACTIVE"
    else
        echo "nftables  : INACTIVE"
    fi

    echo

    if [[ -f "$LAST_UPDATE" ]]; then
        echo "最后更新 : $(cat "$LAST_UPDATE")"
    else
        echo "最后更新 : 从未更新"
    fi

    echo

    if systemctl is-active --quiet cnblock-update.timer 2>/dev/null; then
        echo "自动更新 : ACTIVE"
    else
        echo "自动更新 : INACTIVE"
    fi

    echo

    if [[ -f "$ELEMENTS_FILE" ]]; then

        local v4_count
        local v6_count

        v4_count="$(
            grep -cE \
            '^[[:space:]]*[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/' \
            "$ELEMENTS_FILE" \
            || true
        )"

        v6_count="$(
            grep -cE \
            '^[[:space:]]*[0-9a-fA-F:]+/' \
            "$ELEMENTS_FILE" \
            || true
        )"

        echo "IPv4 CIDR : $v4_count"
        echo "IPv6 CIDR : $v6_count"

    else

        echo "IP 数据   : 不存在"

    fi

    echo
}

# ============================================================
# Counters
# ============================================================

show_counters() {

    require_root

    if ! table_exists; then
        echo "CNBlock 当前未启用。"
        return
    fi

    echo
    echo "================ INPUT ================"

    nft list chain inet cnblock input

    echo
    echo "=============== FORWARD ==============="

    nft list chain inet cnblock forward

    echo
}

# ============================================================
# Show
# ============================================================

show_rules() {

    require_root

    if ! table_exists; then
        echo "CNBlock 当前未运行。"
        return
    fi

    nft list table inet cnblock
}

# ============================================================
# Reload
# ============================================================

reload_cnblock() {

    require_root
    acquire_lock

    load_config
    validate_config

    if [[ "$ENABLED" == "1" ]]; then

        if ! table_exists; then

            generate_structure
            validate_structure

            nft -f "$STRUCTURE_FILE"

        fi

        if [[ -f "$ELEMENTS_FILE" ]]; then
            validate_elements
            nft -f "$ELEMENTS_FILE"
        else
            download_apnic
            generate_elements
            validate_elements
            nft -f "$ELEMENTS_FILE"
        fi

        success "CNBlock 已重新加载。"

    else

        nft delete table inet cnblock 2>/dev/null || true

        info "CNBlock 当前处于关闭状态。"
    fi
}

# ============================================================
# Boot
# ============================================================

boot_cnblock() {

    require_root

    load_config
    validate_config

    if [[ "$ENABLED" != "1" ]]; then

        nft delete table inet cnblock 2>/dev/null || true

        info "CNBlock 当前关闭。"

        return
    fi

    if [[ ! -f "$STRUCTURE_FILE" ]]; then

        warn "规则结构不存在。"

        generate_structure
        validate_structure

    fi

    if ! table_exists; then

        info "加载 CNBlock nftables 结构..."

        nft -f "$STRUCTURE_FILE"

    fi

    if [[ -f "$ELEMENTS_FILE" ]]; then

        validate_elements

        nft -f "$ELEMENTS_FILE"

    else

        warn "IP 集合不存在，执行首次更新。"

        download_apnic
        generate_elements
        validate_elements

        nft -f "$ELEMENTS_FILE"
    fi

    success "CNBlock 启动完成。"
}

# ============================================================
# Systemd
# ============================================================

install_systemd() {

    cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=CNBlock China IP Firewall
After=network-online.target nftables.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$MANAGER boot
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

    cat > "$UPDATE_SERVICE" <<EOF
[Unit]
Description=CNBlock China IP Database Update
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$MANAGER update
EOF

    cat > "$TIMER_FILE" <<EOF
[Unit]
Description=CNBlock automatic IP database update

[Timer]
OnBootSec=15min
OnUnitActiveSec=24h
RandomizedDelaySec=30min
Persistent=true

[Install]
WantedBy=timers.target
EOF

    systemctl daemon-reload

    systemctl enable cnblock.service >/dev/null 2>&1 || true

    systemctl enable --now cnblock-update.timer >/dev/null 2>&1 || true

    success "systemd 配置完成。"
}

# ============================================================
# Install manager
# ============================================================

install_manager() {

    # Save the GitHub bootstrap script separately.
    # This file is used for self-update.
    cp "$0" /usr/local/sbin/cnblock-bootstrap 2>/dev/null || true

    chmod 755 /usr/local/sbin/cnblock-bootstrap 2>/dev/null || true

    # The current script itself becomes the manager.
    #
    # When installed from curl | bash, $0 may be /dev/fd/...,
    # therefore the manager is generated below.

    cat > "$MANAGER" <<'MANAGER'
#!/usr/bin/env bash

set -Eeuo pipefail

VERSION="1.1.0"

CONFIG="/etc/cnblock.conf"
INSTALL_DIR="/opt/cnblock"
UPDATE="$INSTALL_DIR/update.sh"

MANAGER="/usr/local/sbin/cnblock"

info() {
    echo "[CNBlock] $*"
}

error() {
    echo "[CNBlock] ERROR: $*" >&2
}

die() {
    error "$*"
    exit 1
}

require_root() {
    [[ "$(id -u)" -eq 0 ]] ||
        die "请使用 root 用户执行。"
}

load_config() {

    [[ -f "$CONFIG" ]] ||
        die "配置文件不存在。"

    # shellcheck disable=SC1090
    source "$CONFIG"
}

set_config() {

    local key="$1"
    local value="$2"

    if grep -q "^${key}=" "$CONFIG"; then

        sed -i \
            "s/^${key}=.*/${key}=${value}/" \
            "$CONFIG"

    else

        echo "${key}=${value}" >> "$CONFIG"
    fi
}

run_update() {

    require_root

    "$UPDATE"
}

cmd_on() {

    require_root

    set_config ENABLED 1

    "$UPDATE"

    # Re-load in case table didn't exist.
    systemctl start cnblock.service >/dev/null 2>&1 || true

    echo "[CNBlock] 已开启。"
}

cmd_off() {

    require_root

    set_config ENABLED 0

    nft delete table inet cnblock 2>/dev/null || true

    echo "[CNBlock] 已关闭。"
}

cmd_status() {

    load_config

    echo
    echo "=============================================="
    echo " CNBlock v${VERSION}"
    echo "=============================================="
    echo
    echo "启用状态 : ${ENABLED:-0}"
    echo "封锁端口 : ${PORT:-8888}"
    echo "TCP      : ${BLOCK_TCP:-1}"
    echo "UDP      : ${BLOCK_UDP:-1}"
    echo

    if nft list table inet cnblock >/dev/null 2>&1; then
        echo "nftables  : ACTIVE"
    else
        echo "nftables  : INACTIVE"
    fi

    echo

    if [[ -f "$INSTALL_DIR/last-update" ]]; then
        echo "最后更新 : $(cat "$INSTALL_DIR/last-update")"
    else
        echo "最后更新 : 从未更新"
    fi

    echo

    if systemctl is-active --quiet cnblock-update.timer 2>/dev/null; then
        echo "自动更新 : ACTIVE"
    else
        echo "自动更新 : INACTIVE"
    fi

    echo
}

cmd_port() {

    require_root

    local port="${2:-}"

    [[ -n "$port" ]] ||
        die "用法：cnblock port 8888"

    [[ "$port" =~ ^[0-9]+$ ]] ||
        die "端口必须是数字。"

    (( port >= 1 && port <= 65535 )) ||
        die "端口必须在 1-65535。"

    set_config PORT "$port"

    load_config

    if [[ "${ENABLED:-0}" == "1" ]]; then
        "$UPDATE"
    fi

    echo "[CNBlock] 封锁端口：$port"
}

cmd_tcp() {

    require_root

    case "${2:-}" in
        on)
            set_config BLOCK_TCP 1
            ;;
        off)
            set_config BLOCK_TCP 0
            ;;
        *)
            die "用法：cnblock tcp on|off"
            ;;
    esac

    load_config

    if [[ "${ENABLED:-0}" == "1" ]]; then
        "$UPDATE"
    fi
}

cmd_udp() {

    require_root

    case "${2:-}" in
        on)
            set_config BLOCK_UDP 1
            ;;
        off)
            set_config BLOCK_UDP 0
            ;;
        *)
            die "用法：cnblock udp on|off"
            ;;
    esac

    load_config

    if [[ "${ENABLED:-0}" == "1" ]]; then
        "$UPDATE"
    fi
}

cmd_reload() {

    require_root

    systemctl restart cnblock.service

    echo "[CNBlock] 已重新加载。"
}

cmd_counters() {

    require_root

    echo
    echo "================ INPUT ================"

    nft list chain inet cnblock input 2>/dev/null || true

    echo
    echo "=============== FORWARD ==============="

    nft list chain inet cnblock forward 2>/dev/null || true

    echo
}

cmd_show() {

    require_root

    nft list table inet cnblock 2>/dev/null ||
        echo "CNBlock 当前未启用。"
}

cmd_update_self() {

    require_root

    local tmp="/tmp/cnblock-latest.sh"

    echo "[CNBlock] 从 GitHub 获取最新版本..."

    curl \
        --fail \
        --location \
        --silent \
        --show-error \
        --retry 3 \
        --connect-timeout 15 \
        --max-time 120 \
        "https://raw.githubusercontent.com/Showell595/cnblock/main/cnblock.sh" \
        -o "$tmp"

    [[ -s "$tmp" ]] ||
        die "GitHub 文件为空。"

    bash -n "$tmp" ||
        die "GitHub 最新脚本存在 Bash 语法错误，拒绝更新。"

    chmod 755 "$tmp"

    "$tmp" --upgrade

    rm -f "$tmp"

    echo "[CNBlock] 自更新完成。"
}

cmd_version() {

    echo "CNBlock v${VERSION}"
    echo "https://github.com/Showell595/cnblock"
}

cmd_uninstall() {

    require_root

    echo
    echo "=============================================="
    echo " CNBlock 卸载"
    echo "=============================================="
    echo
    echo "将删除："
    echo
    echo "  CNBlock nftables 表"
    echo "  systemd 服务"
    echo "  systemd timer"
    echo "  /opt/cnblock"
    echo "  /etc/cnblock.conf"
    echo "  cnblock 管理命令"
    echo

    if [[ "${CNBLOCK_NONINTERACTIVE:-0}" != "1" ]]; then

        read -r -p "确定卸载？输入 YES： " answer

        [[ "$answer" == "YES" ]] ||
            die "已取消。"
    fi

    nft delete table inet cnblock 2>/dev/null || true

    systemctl disable --now cnblock-update.timer 2>/dev/null || true
    systemctl disable --now cnblock.service 2>/dev/null || true

    rm -f \
        /etc/systemd/system/cnblock.service \
        /etc/systemd/system/cnblock-update.service \
        /etc/systemd/system/cnblock-update.timer

    systemctl daemon-reload

    rm -rf /opt/cnblock

    rm -f /etc/cnblock.conf

    rm -f /usr/local/sbin/cnblock
    rm -f /usr/local/sbin/cnblock-bootstrap

    echo
    echo "[CNBlock] 卸载完成。"
}

cmd_help() {

    cat <<EOF

CNBlock v${VERSION}

用法：

  cnblock status
      查看状态

  cnblock on
      开启中国大陆 IP 封锁

  cnblock off
      关闭中国大陆 IP 封锁

  cnblock port 8888
      修改封锁端口

  cnblock tcp on
  cnblock tcp off
      开启 / 关闭 TCP

  cnblock udp on
  cnblock udp off
      开启 / 关闭 UDP

  cnblock update
      更新中国大陆 IP 数据

  cnblock reload
      重新加载

  cnblock counters
      查看封锁计数器

  cnblock show
      查看 nftables 规则

  cnblock version
      查看版本

  cnblock update-self
      从 GitHub 更新 CNBlock

  cnblock uninstall
      卸载 CNBlock

EOF
}

case "${1:-help}" in

    on)
        cmd_on
        ;;

    off)
        cmd_off
        ;;

    status)
        cmd_status
        ;;

    port)
        cmd_port "$@"
        ;;

    tcp)
        cmd_tcp "$@"
        ;;

    udp)
        cmd_udp "$@"
        ;;

    update)
        cmd_update
        ;;

    reload)
        cmd_reload
        ;;

    counters)
        cmd_counters
        ;;

    show)
        cmd_show
        ;;

    version)
        cmd_version
        ;;

    update-self)
        cmd_update_self
        ;;

    uninstall)
        cmd_uninstall
        ;;

    help|-h|--help)
        cmd_help
        ;;

    *)
        die "未知命令：$1"
        ;;

esac
MANAGER

    chmod 755 "$MANAGER"

    success "管理命令安装完成。"
}

# ============================================================
# Generate update.sh
#
# This script is intentionally simple:
# it executes the main CNBlock installer in update mode.
# ============================================================

install_update_script() {

    cat > "$UPDATE_SCRIPT" <<'UPDATE'
#!/usr/bin/env bash

set -Eeuo pipefail

CONFIG="/etc/cnblock.conf"
INSTALL_DIR="/opt/cnblock"

SOURCE="$INSTALL_DIR/data/delegated-apnic-latest"
SOURCE_TMP="$INSTALL_DIR/data/delegated-apnic-latest.tmp"

STRUCTURE="$INSTALL_DIR/structure.nft"
ELEMENTS="$INSTALL_DIR/elements.nft"

LOCK="/run/cnblock.lock"

exec 9>"$LOCK"

flock -n 9 || {
    echo "[CNBlock] Another operation is running."
    exit 1
}

source "$CONFIG"

mkdir -p "$INSTALL_DIR/data"

echo "[CNBlock] Downloading APNIC data..."

curl \
    --fail \
    --location \
    --silent \
    --show-error \
    --retry 4 \
    --retry-delay 3 \
    --connect-timeout 15 \
    --max-time 180 \
    "$APNIC_URL" \
    -o "$SOURCE_TMP"

[[ -s "$SOURCE_TMP" ]] ||
    exit 1

grep -qE '^apnic\|CN\|ipv4\|' "$SOURCE_TMP" ||
    exit 1

mv -f "$SOURCE_TMP" "$SOURCE"

echo "[CNBlock] Generating IP sets..."

python3 - "$SOURCE" "$ELEMENTS.tmp" <<'PY'
import ipaddress
import sys

source = sys.argv[1]
output = sys.argv[2]

v4 = set()
v6 = set()

with open(source, "r", errors="ignore") as f:

    for line in f:

        line = line.strip()

        if not line or line.startswith("#"):
            continue

        p = line.split("|")

        if len(p) < 7:
            continue

        registry = p[0]
        cc = p[1]
        typ = p[2]
        start = p[3]
        value = p[4]
        status = p[6]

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

                for net in ipaddress.summarize_address_range(
                    ipaddress.IPv4Address(first),
                    ipaddress.IPv4Address(last)
                ):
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


def sort_networks(values):

    return sorted(
        [ipaddress.ip_network(x) for x in values],
        key=lambda x: (
            x.version,
            int(x.network_address),
            x.prefixlen
        )
    )


v4 = sort_networks(v4)
v6 = sort_networks(v6)

print(f"[CNBlock] IPv4 CIDR: {len(v4)}")
print(f"[CNBlock] IPv6 CIDR: {len(v6)}")

if len(v4) < 100:
    raise SystemExit("IPv4 数据异常，拒绝更新。")

with open(output, "w") as f:

    f.write("# CNBlock AUTO GENERATED\n\n")

    # Important:
    # Both operations happen inside one nft transaction.
    f.write("flush set inet cnblock cn_ipv4\n")

    if v4:

        f.write("add element inet cnblock cn_ipv4 {\n")

        for i, net in enumerate(v4):

            comma = "," if i < len(v4) - 1 else ""

            f.write(f"    {net}{comma}\n")

        f.write("}\n")

    f.write("\n")

    f.write("flush set inet cnblock cn_ipv6\n")

    if v6:

        f.write("add element inet cnblock cn_ipv6 {\n")

        for i, net in enumerate(v6):

            comma = "," if i < len(v6) - 1 else ""

            f.write(f"    {net}{comma}\n")

        f.write("}\n")

PY

mv -f "$ELEMENTS.tmp" "$ELEMENTS"

echo "[CNBlock] Validating nftables transaction..."

nft -c -f "$ELEMENTS"

# ============================================================
# If table does not exist, create it.
# ============================================================

if ! nft list table inet cnblock >/dev/null 2>&1; then

    echo "[CNBlock] CNBlock table does not exist."

    # Generate structure from current configuration.
    cat > "$STRUCTURE.tmp" <<EOF
add table inet cnblock

add set inet cnblock cn_ipv4 {
    type ipv4_addr
    flags interval
}

add set inet cnblock cn_ipv6 {
    type ipv6_addr
    flags interval
}

add chain inet cnblock input {
    type filter hook input priority -100;
    policy accept;
}

add chain inet cnblock forward {
    type filter hook forward priority -100;
    policy accept;
}
EOF

    if [[ "$BLOCK_TCP" == "1" ]]; then

        cat >> "$STRUCTURE.tmp" <<EOF

add rule inet cnblock input \
ip saddr @cn_ipv4 tcp dport $PORT \
counter drop

add rule inet cnblock input \
ip6 saddr @cn_ipv6 tcp dport $PORT \
counter drop

add rule inet cnblock forward \
ip saddr @cn_ipv4 tcp dport $PORT \
counter drop

add rule inet cnblock forward \
ip6 saddr @cn_ipv6 tcp dport $PORT \
counter drop
EOF

    fi

    if [[ "$BLOCK_UDP" == "1" ]]; then

        cat >> "$STRUCTURE.tmp" <<EOF

add rule inet cnblock input \
ip saddr @cn_ipv4 udp dport $PORT \
counter drop

add rule inet cnblock input \
ip6 saddr @cn_ipv6 udp dport $PORT \
counter drop

add rule inet cnblock forward \
ip saddr @cn_ipv4 udp dport $PORT \
counter drop

add rule inet cnblock forward \
ip6 saddr @cn_ipv6 udp dport $PORT \
counter drop
EOF

    fi

    nft -c -f "$STRUCTURE.tmp"

    nft -f "$STRUCTURE.tmp"

    mv -f "$STRUCTURE.tmp" "$STRUCTURE"

fi

# ============================================================
# IMPORTANT:
# Only replace IP sets.
# Table/chains/rules/counters remain intact.
# ============================================================

echo "[CNBlock] Applying IP sets..."

nft -f "$ELEMENTS"

date '+%Y-%m-%d %H:%M:%S %Z' > "$INSTALL_DIR/last-update"

echo "[CNBlock] Update complete."
UPDATE

    chmod 755 "$UPDATE_SCRIPT"
}

# ============================================================
# Initial install
# ============================================================

install_cnblock() {

    require_root

    check_os
    install_dependencies

    mkdir -p "$INSTALL_DIR"
    mkdir -p "$DATA_DIR"

    chmod 700 "$INSTALL_DIR"
    chmod 700 "$DATA_DIR"

    create_config

    # Optional installation port
    if [[ -n "${CNBLOCK_INSTALL_PORT:-}" ]]; then

        if [[ "${CNBLOCK_INSTALL_PORT}" =~ ^[0-9]+$ ]] &&
           (( CNBLOCK_INSTALL_PORT >= 1 &&
              CNBLOCK_INSTALL_PORT <= 65535 )); then

            set_config PORT "$CNBLOCK_INSTALL_PORT"

        else

            die "无效端口：${CNBLOCK_INSTALL_PORT}"

        fi
    fi

    load_config
    validate_config

    install_manager
    install_update_script
    install_systemd

    info "执行第一次 IP 更新..."

    "$UPDATE_SCRIPT"

    systemctl enable cnblock.service >/dev/null 2>&1 || true

    load_config

    if [[ "$ENABLED" == "1" ]]; then

        systemctl start cnblock.service

    fi

    echo
    echo "=============================================="
    echo " CNBlock v${VERSION} 安装完成"
    echo "=============================================="
    echo
    echo "端口：$PORT"
    echo "TCP ：$BLOCK_TCP"
    echo "UDP ：$BLOCK_UDP"
    echo
    echo "管理："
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
    echo "  cnblock reload"
    echo "  cnblock counters"
    echo "  cnblock show"
    echo "  cnblock version"
    echo "  cnblock update-self"
    echo "  cnblock uninstall"
    echo
}

# ============================================================
# Upgrade
# ============================================================

upgrade_cnblock() {

    require_root

    check_os
    install_dependencies

    mkdir -p "$INSTALL_DIR"
    mkdir -p "$DATA_DIR"

    create_config

    # Preserve existing config.
    load_config

    install_manager
    install_update_script
    install_systemd

    if [[ "$ENABLED" == "1" ]]; then

        "$UPDATE_SCRIPT"

        systemctl start cnblock.service

    fi

    success "CNBlock v${VERSION} 升级完成。"
}

# ============================================================
# Main
# ============================================================

main() {

    require_root

    case "${1:-install}" in

        --help|-h)

            cat <<EOF

CNBlock v${VERSION}

安装：

  curl -fsSL https://raw.githubusercontent.com/Showell595/cnblock/main/cnblock.sh | bash

指定端口：

  curl -fsSL https://raw.githubusercontent.com/Showell595/cnblock/main/cnblock.sh | bash -s -- --port 8443

升级：

  curl -fsSL https://raw.githubusercontent.com/Showell595/cnblock/main/cnblock.sh | bash -s -- --upgrade

EOF
            ;;

        --port)

            [[ -n "${2:-}" ]] ||
                die "--port 后需要指定端口。"

            export CNBLOCK_INSTALL_PORT="$2"

            install_cnblock

            ;;

        --upgrade)

            upgrade_cnblock

            ;;

        --version)

            echo "CNBlock v${VERSION}"

            ;;

        *)

            install_cnblock

            ;;

    esac
}

main "$@"
