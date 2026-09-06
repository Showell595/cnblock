#!/usr/bin/env bash
set -Eeuo pipefail

# ============================================================
# CNBlock
# 中国大陆 IP 入站端口封锁
#
# Version: 1.1.1
# GitHub: https://github.com/Showell595/cnblock
# ============================================================

readonly CNBLOCK_VERSION="1.1.1"

readonly APP_NAME="cnblock"

readonly INSTALL_DIR="/opt/cnblock"
readonly DATA_DIR="/opt/cnblock/data"

readonly CONFIG_FILE="/etc/cnblock.conf"
readonly MANAGER="/usr/local/sbin/cnblock"

readonly STRUCTURE_FILE="${INSTALL_DIR}/structure.nft"
readonly ELEMENTS_FILE="${INSTALL_DIR}/elements.nft"

readonly APNIC_CACHE="${DATA_DIR}/delegated-apnic-latest"
readonly LAST_UPDATE="${DATA_DIR}/last-update"

readonly LOCK_FILE="/run/cnblock.lock"

readonly SYSTEMD_SERVICE="/etc/systemd/system/cnblock.service"
readonly UPDATE_SERVICE="/etc/systemd/system/cnblock-update.service"
readonly UPDATE_TIMER="/etc/systemd/system/cnblock-update.timer"

readonly APNIC_DEFAULT_URL="https://ftp.apnic.net/stats/apnic/delegated-apnic-latest"

TMP_DIR=""

# ============================================================
# Colors
# ============================================================

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
RESET='\033[0m'

info() {
    echo -e "${BLUE}[INFO]${RESET} $*"
}

success() {
    echo -e "${GREEN}[OK]${RESET} $*"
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

cleanup() {
    if [[ -n "${TMP_DIR:-}" && -d "${TMP_DIR}" ]]; then
        rm -rf "${TMP_DIR}"
    fi
}

trap cleanup EXIT

# ============================================================
# Root
# ============================================================

require_root() {
    if [[ "${EUID}" -ne 0 ]]; then
        die "请使用 root 运行。"
    fi
}

# ============================================================
# OS
# ============================================================

check_os() {
    [[ -f /etc/os-release ]] || die "找不到 /etc/os-release"

    local os_id=""
    local os_name=""

    os_id="$(. /etc/os-release && printf '%s' "${ID:-}")"
    os_name="$(. /etc/os-release && printf '%s' "${PRETTY_NAME:-}")"

    if [[ "${os_id}" != "debian" ]]; then
        warn "当前系统不是 Debian。"
        warn "检测到: ${os_name:-unknown}"
        warn "CNBlock 主要针对 Debian 13 测试。"
    else
        info "系统: ${os_name}"
    fi
}

# ============================================================
# Dependencies
# ============================================================

check_dependencies() {

    local need_install=0

    command -v nft >/dev/null 2>&1 || need_install=1
    command -v curl >/dev/null 2>&1 || need_install=1
    command -v python3 >/dev/null 2>&1 || need_install=1
    command -v flock >/dev/null 2>&1 || need_install=1

    if [[ "${need_install}" == "1" ]]; then

        info "正在安装依赖..."

        export DEBIAN_FRONTEND=noninteractive

        apt-get update

        apt-get install -y \
            nftables \
            curl \
            ca-certificates \
            python3 \
            util-linux
    fi
}

# ============================================================
# Directories
# ============================================================

prepare_dirs() {

    mkdir -p "${INSTALL_DIR}"
    mkdir -p "${DATA_DIR}"

    chmod 700 "${INSTALL_DIR}"
    chmod 700 "${DATA_DIR}"
}

# ============================================================
# Config
# ============================================================

create_default_config() {

    if [[ ! -f "${CONFIG_FILE}" ]]; then

        cat > "${CONFIG_FILE}" <<EOF
# ============================================================
# CNBlock configuration
# ============================================================

# 1 = enabled
# 0 = disabled
ENABLED=1

# Port to protect
PORT=8888

# Block TCP
BLOCK_TCP=1

# Block UDP
BLOCK_UDP=1

# APNIC source
APNIC_URL="${APNIC_DEFAULT_URL}"

# Automatic update interval
UPDATE_INTERVAL="24h"
EOF

    fi

    chmod 600 "${CONFIG_FILE}"
}

load_config() {

    create_default_config

    # shellcheck disable=SC1090
    source "${CONFIG_FILE}"

    ENABLED="${ENABLED:-1}"
    PORT="${PORT:-8888}"
    BLOCK_TCP="${BLOCK_TCP:-1}"
    BLOCK_UDP="${BLOCK_UDP:-1}"
    APNIC_URL="${APNIC_URL:-${APNIC_DEFAULT_URL}}"
    UPDATE_INTERVAL="${UPDATE_INTERVAL:-24h}"

    validate_config
}

validate_config() {

    if ! [[ "${PORT}" =~ ^[0-9]+$ ]]; then
        die "PORT 必须是数字。"
    fi

    if (( PORT < 1 || PORT > 65535 )); then
        die "PORT 必须在 1-65535 之间。"
    fi

    if [[ "${ENABLED}" != "0" && "${ENABLED}" != "1" ]]; then
        die "ENABLED 必须为 0 或 1。"
    fi

    if [[ "${BLOCK_TCP}" != "0" && "${BLOCK_TCP}" != "1" ]]; then
        die "BLOCK_TCP 必须为 0 或 1。"
    fi

    if [[ "${BLOCK_UDP}" != "0" && "${BLOCK_UDP}" != "1" ]]; then
        die "BLOCK_UDP 必须为 0 或 1。"
    fi
}

save_config() {

    cat > "${CONFIG_FILE}" <<EOF
# ============================================================
# CNBlock configuration
# ============================================================

ENABLED=${ENABLED}

PORT=${PORT}

BLOCK_TCP=${BLOCK_TCP}
BLOCK_UDP=${BLOCK_UDP}

APNIC_URL="${APNIC_URL}"

UPDATE_INTERVAL="${UPDATE_INTERVAL}"
EOF

    chmod 600 "${CONFIG_FILE}"
}

# ============================================================
# nftables table detection
# ============================================================

table_exists() {

    nft list table inet cnblock >/dev/null 2>&1
}

# ============================================================
# Create nftables structure
# ============================================================

create_structure() {

    local file="${TMP_DIR}/structure.nft"

    cat > "${file}" <<EOF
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
    type filter hook input priority -100
    policy accept
}

add chain inet cnblock forward {
    type filter hook forward priority -100
    policy accept
}
EOF

    if ! nft -c -f "${file}" >/dev/null 2>&1; then
        die "nftables 基础结构检查失败。"
    fi

    mv -f "${file}" "${STRUCTURE_FILE}"

    chmod 600 "${STRUCTURE_FILE}"
}

ensure_table() {

    if ! table_exists; then

        info "创建 inet cnblock..."

        create_structure

        nft -f "${STRUCTURE_FILE}"

        success "inet cnblock 创建完成。"
    fi
}

# ============================================================
# APNIC Download
# ============================================================

download_apnic() {

    local tmp_file="${TMP_DIR}/delegated-apnic-latest"

    info "下载 APNIC 中国大陆 IP 数据..."

    if ! curl \
        --fail \
        --silent \
        --show-error \
        --location \
        --retry 3 \
        --retry-delay 2 \
        --connect-timeout 15 \
        --max-time 180 \
        "${APNIC_URL}" \
        -o "${tmp_file}"; then

        die "APNIC 数据下载失败。"
    fi

    if [[ ! -s "${tmp_file}" ]]; then
        die "APNIC 数据为空，拒绝更新。"
    fi

    if ! grep -qE '^apnic\|CN\|ipv4\|' "${tmp_file}"; then
        die "APNIC 数据异常：没有 CN IPv4 数据。"
    fi

    if ! grep -qE '^apnic\|CN\|ipv6\|' "${tmp_file}"; then
        warn "没有发现 CN IPv6 数据。"
    fi

    # 原子替换缓存
    mv -f "${tmp_file}" "${APNIC_CACHE}"

    chmod 600 "${APNIC_CACHE}"

    success "APNIC 数据下载完成。"
}

# ============================================================
# Generate nftables dynamic elements
# ============================================================

generate_elements() {

    local source="${APNIC_CACHE}"
    local output="${TMP_DIR}/elements.nft"

    [[ -s "${source}" ]] || die "APNIC 缓存不存在。"

    info "生成中国大陆 IPv4 / IPv6 IP Set..."

    python3 - "${source}" "${output}" <<'PY'
import ipaddress
import sys

source = sys.argv[1]
output = sys.argv[2]

ipv4_networks = set()
ipv6_networks = set()

with open(source, "r", encoding="utf-8", errors="ignore") as f:

    for raw in f:

        line = raw.strip()

        if not line or line.startswith("#"):
            continue

        parts = line.split("|")

        if len(parts) < 7:
            continue

        registry = parts[0]
        cc = parts[1]
        addr_type = parts[2]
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

            if addr_type == "ipv4":

                count = int(value)

                first = ipaddress.IPv4Address(start)

                last = ipaddress.IPv4Address(
                    int(first) + count - 1
                )

                for network in ipaddress.summarize_address_range(
                    first,
                    last
                ):
                    ipv4_networks.add(str(network))

            elif addr_type == "ipv6":

                prefix = int(value)

                network = ipaddress.IPv6Network(
                    f"{start}/{prefix}",
                    strict=False
                )

                ipv6_networks.add(str(network))

        except Exception:
            continue


ipv4_networks = sorted(
    ipv4_networks,
    key=lambda x: (
        int(ipaddress.ip_network(x).network_address),
        ipaddress.ip_network(x).prefixlen
    )
)

ipv6_networks = sorted(
    ipv6_networks,
    key=lambda x: (
        int(ipaddress.ip_network(x).network_address),
        ipaddress.ip_network(x).prefixlen
    )
)


print(f"[CNBlock] IPv4 CIDR: {len(ipv4_networks)}")
print(f"[CNBlock] IPv6 CIDR: {len(ipv6_networks)}")


if len(ipv4_networks) < 100:

    raise SystemExit(
        f"IPv4 数据异常，仅得到 {len(ipv4_networks)} 个网段。"
    )


with open(output, "w", encoding="utf-8") as f:

    f.write(
        "flush set inet cnblock cn_ipv4\n"
    )

    if ipv4_networks:

        f.write(
            "add element inet cnblock cn_ipv4 {\n"
        )

        for i, network in enumerate(ipv4_networks):

            comma = "," if i < len(ipv4_networks) - 1 else ""

            f.write(
                f"    {network}{comma}\n"
            )

        f.write("}\n")


    f.write("\n")

    f.write(
        "flush set inet cnblock cn_ipv6\n"
    )

    if ipv6_networks:

        f.write(
            "add element inet cnblock cn_ipv6 {\n"
        )

        for i, network in enumerate(ipv6_networks):

            comma = "," if i < len(ipv6_networks) - 1 else ""

            f.write(
                f"    {network}{comma}\n"
            )

        f.write("}\n")

PY

    if [[ ! -s "${output}" ]]; then
        die "IP Set 生成失败。"
    fi

    # 检查 nft 语法
    if ! nft -c -f "${output}" >/dev/null 2>&1; then
        die "生成的 IP Set nftables 语法检查失败。"
    fi

    mv -f "${output}" "${ELEMENTS_FILE}"

    chmod 600 "${ELEMENTS_FILE}"

    success "IP Set 生成完成。"
}

# ============================================================
# Generate rules
# ============================================================

generate_rules() {

    local output="${TMP_DIR}/rules.nft"

    cat > "${output}" <<EOF
flush chain inet cnblock input
flush chain inet cnblock forward
EOF

    # TCP
    if [[ "${BLOCK_TCP}" == "1" ]]; then

        cat >> "${output}" <<EOF
add rule inet cnblock input tcp dport ${PORT} ip saddr @cn_ipv4 counter drop
add rule inet cnblock input tcp dport ${PORT} ip6 saddr @cn_ipv6 counter drop

add rule inet cnblock forward tcp dport ${PORT} ip saddr @cn_ipv4 counter drop
add rule inet cnblock forward tcp dport ${PORT} ip6 saddr @cn_ipv6 counter drop
EOF

    fi

    # UDP
    if [[ "${BLOCK_UDP}" == "1" ]]; then

        cat >> "${output}" <<EOF
add rule inet cnblock input udp dport ${PORT} ip saddr @cn_ipv4 counter drop
add rule inet cnblock input udp dport ${PORT} ip6 saddr @cn_ipv6 counter drop

add rule inet cnblock forward udp dport ${PORT} ip saddr @cn_ipv4 counter drop
add rule inet cnblock forward udp dport ${PORT} ip6 saddr @cn_ipv6 counter drop
EOF

    fi

    if ! nft -c -f "${output}" >/dev/null 2>&1; then
        die "nftables 规则检查失败。"
    fi

    mv -f "${output}" "${TMP_DIR}/rules.validated.nft"
}

# ============================================================
# Reload only CNBlock chains
# ============================================================

reload_rules() {

    load_config
    ensure_table

    generate_rules

    nft -f "${TMP_DIR}/rules.validated.nft"

    success "CNBlock 规则已重新加载。"
}

# ============================================================
# Apply IP elements
#
# 注意：
# 这里只 flush set，不删除 table / chain / rule。
#
# 因此正常 update 不会重置 DROP counter。
# ============================================================

apply_elements() {

    [[ -s "${ELEMENTS_FILE}" ]] || die "IP Set 文件不存在。"

    if ! nft -c -f "${ELEMENTS_FILE}" >/dev/null 2>&1; then
        die "IP Set 文件检查失败，拒绝加载。"
    fi

    nft -f "${ELEMENTS_FILE}"

    success "中国大陆 IP Set 已加载。"
}

# ============================================================
# Update database
# ============================================================

update_database() {

    require_root
    load_config
    prepare_dirs

    exec 9>"${LOCK_FILE}"

    if ! flock -n 9; then
        warn "已有另一个 CNBlock 更新任务正在运行。"
        return 0
    fi

    TMP_DIR="$(mktemp -d /tmp/cnblock.XXXXXX)"

    info "开始更新 CNBlock IP 数据..."

    local old_cache=0

    if [[ -s "${APNIC_CACHE}" ]]; then
        old_cache=1
    fi

    if ! download_apnic; then

        if [[ "${old_cache}" == "1" ]]; then
            warn "APNIC 更新失败，继续使用旧数据。"
            return 0
        fi

        return 1
    fi

    generate_elements

    # 如果启用，立即加载
    if [[ "${ENABLED}" == "1" ]]; then

        ensure_table

        apply_elements

        reload_rules
    fi

    date '+%Y-%m-%d %H:%M:%S %z' > "${LAST_UPDATE}"

    success "CNBlock IP 数据更新完成。"
}

# ============================================================
# Enable
# ============================================================

enable_block() {

    require_root

    load_config
    prepare_dirs

    ENABLED=1
    save_config

    if [[ ! -s "${ELEMENTS_FILE}" ]]; then

        info "没有本地 IP Set，执行首次更新。"

        update_database

        return 0
    fi

    ensure_table

    reload_rules

    apply_elements

    success "CNBlock 已启用。"
}

# ============================================================
# Disable
# ============================================================

disable_block() {

    require_root

    load_config

    ENABLED=0
    save_config

    if table_exists; then

        nft delete table inet cnblock

        success "CNBlock nftables 表已删除。"

    else

        info "CNBlock nftables 表不存在。"
    fi

    success "CNBlock 已关闭。"
}

# ============================================================
# Status
# ============================================================

show_status() {

    load_config

    echo
    echo "========================================"
    echo " CNBlock ${CNBLOCK_VERSION}"
    echo "========================================"

    if [[ "${ENABLED}" == "1" ]]; then
        echo "状态       : 已启用"
    else
        echo "状态       : 已关闭"
    fi

    echo "端口       : ${PORT}"

    if [[ "${BLOCK_TCP}" == "1" ]]; then
        echo "TCP        : ON"
    else
        echo "TCP        : OFF"
    fi

    if [[ "${BLOCK_UDP}" == "1" ]]; then
        echo "UDP        : ON"
    else
        echo "UDP        : OFF"
    fi

    echo "APNIC      : ${APNIC_URL}"
    echo "更新间隔   : ${UPDATE_INTERVAL}"

    if [[ -f "${LAST_UPDATE}" ]]; then
        echo "最后更新   : $(cat "${LAST_UPDATE}")"
    else
        echo "最后更新   : 从未更新"
    fi

    if table_exists; then
        echo "nftables    : ACTIVE"
    else
        echo "nftables    : INACTIVE"
    fi

    if [[ -s "${APNIC_CACHE}" ]]; then
        echo "APNIC缓存   : OK"
    else
        echo "APNIC缓存   : MISSING"
    fi

    if [[ -s "${ELEMENTS_FILE}" ]]; then
        echo "IP Set      : OK"
    else
        echo "IP Set      : MISSING"
    fi

    echo "========================================"
    echo
}

# ============================================================
# Show rules
# ============================================================

show_rules() {

    require_root

    if ! table_exists; then
        echo "CNBlock 当前没有运行。"
        return 0
    fi

    nft list table inet cnblock
}

# ============================================================
# Counters
# ============================================================

show_counters() {

    require_root

    if ! table_exists; then
        echo "CNBlock 当前没有运行。"
        return 0
    fi

    echo
    echo "========== INPUT =========="
    nft -a list chain inet cnblock input

    echo
    echo "========== FORWARD =========="
    nft -a list chain inet cnblock forward

    echo
}

# ============================================================
# Set port
# ============================================================

set_port() {

    require_root

    local new_port="${1:-}"

    if [[ -z "${new_port}" ]]; then
        die "用法: cnblock port 8443"
    fi

    if ! [[ "${new_port}" =~ ^[0-9]+$ ]]; then
        die "端口必须是数字。"
    fi

    if (( new_port < 1 || new_port > 65535 )); then
        die "端口必须在 1-65535。"
    fi

    load_config

    PORT="${new_port}"

    save_config

    success "端口已修改为 ${PORT}。"

    if [[ "${ENABLED}" == "1" ]]; then

        # 只重新生成规则
        reload_rules

        # 重新加载现有 IP Set
        apply_elements
    fi
}

# ============================================================
# TCP
# ============================================================

set_tcp() {

    require_root

    local value="${1:-}"

    load_config

    case "${value}" in

        on)
            BLOCK_TCP=1
            ;;

        off)
            BLOCK_TCP=0
            ;;

        *)
            die "用法: cnblock tcp on|off"
            ;;
    esac

    save_config

    success "TCP: ${value}"

    if [[ "${ENABLED}" == "1" ]]; then

        reload_rules

        apply_elements
    fi
}

# ============================================================
# UDP
# ============================================================

set_udp() {

    require_root

    local value="${1:-}"

    load_config

    case "${value}" in

        on)
            BLOCK_UDP=1
            ;;

        off)
            BLOCK_UDP=0
            ;;

        *)
            die "用法: cnblock udp on|off"
            ;;
    esac

    save_config

    success "UDP: ${value}"

    if [[ "${ENABLED}" == "1" ]]; then

        reload_rules

        apply_elements
    fi
}

# ============================================================
# Reload
# ============================================================

reload_all() {

    require_root

    load_config

    if [[ "${ENABLED}" != "1" ]]; then

        warn "CNBlock 当前处于关闭状态。"

        if table_exists; then
            nft delete table inet cnblock
        fi

        return 0
    fi

    ensure_table

    reload_rules

    if [[ -s "${ELEMENTS_FILE}" ]]; then

        apply_elements

    else

        update_database
    fi

    success "CNBlock 已重新加载。"
}

# ============================================================
# Boot
# ============================================================

boot_restore() {

    require_root

    load_config
    prepare_dirs

    if [[ "${ENABLED}" != "1" ]]; then

        if table_exists; then
            nft delete table inet cnblock || true
        fi

        info "CNBlock 当前关闭，不加载规则。"

        return 0
    fi

    ensure_table

    if [[ ! -s "${ELEMENTS_FILE}" ]]; then

        warn "没有缓存 IP Set，执行首次更新。"

        update_database

        return 0
    fi

    reload_rules

    apply_elements

    success "CNBlock 开机恢复完成。"
}

# ============================================================
# systemd
# ============================================================

install_systemd() {

    cat > "${SYSTEMD_SERVICE}" <<EOF
[Unit]
Description=CNBlock China IP Firewall
After=network-online.target nftables.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=${MANAGER} boot
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF


    cat > "${UPDATE_SERVICE}" <<EOF
[Unit]
Description=CNBlock China IP Database Update
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=${MANAGER} update
EOF


    cat > "${UPDATE_TIMER}" <<EOF
[Unit]
Description=CNBlock China IP Database Update Timer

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

    success "systemd 服务和自动更新定时器已安装。"
}

# ============================================================
# Resolve current script
#
# 关键：
# 支持：
#
#   ./cnblock.sh
#   bash cnblock.sh
#   curl ... | bash
#
# 不再直接使用：
#
#   BASH_SOURCE[0]
#
# 从而解决：
#
#   bash: BASH_SOURCE[0]: unbound variable
# ============================================================

resolve_script_source() {

    local source=""

    if [[ -n "${BASH_SOURCE[0]:-}" ]]; then

        if [[ -f "${BASH_SOURCE[0]}" ]]; then
            source="${BASH_SOURCE[0]}"
        fi
    fi

    if [[ -n "${source}" ]]; then

        printf '%s' "${source}"

        return 0
    fi

    # curl | bash 场景
    #
    # 当前脚本来自 stdin，没有可复制的文件。
    # 从 GitHub 下载当前版本作为安装源。
    local downloaded

    downloaded="$(mktemp /tmp/cnblock-installer.XXXXXX.sh)"

    if ! curl \
        --fail \
        --silent \
        --show-error \
        --location \
        --connect-timeout 15 \
        --max-time 60 \
        "https://raw.githubusercontent.com/Showell595/cnblock/main/cnblock.sh" \
        -o "${downloaded}"; then

        rm -f "${downloaded}"

        die "无法获取 CNBlock 安装文件。"
    fi

    if ! bash -n "${downloaded}"; then

        rm -f "${downloaded}"

        die "下载的 CNBlock 安装文件语法检查失败。"
    fi

    printf '%s' "${downloaded}"
}

# ============================================================
# Install manager
# ============================================================

install_manager() {

    local source="${1:-}"

    [[ -n "${source}" ]] || die "安装源为空。"

    [[ -f "${source}" ]] || die "找不到安装源: ${source}"

    install -m 0755 "${source}" "${MANAGER}"

    success "管理程序安装到:"
    echo "  ${MANAGER}"
}

# ============================================================
# Install
# ============================================================

install_cnblock() {

    require_root

    echo
    echo "=============================================="
    echo " CNBlock ${CNBLOCK_VERSION}"
    echo " 中国大陆 IP 入站端口封锁"
    echo " Debian / nftables / IPv4 + IPv6"
    echo "=============================================="
    echo

    check_os

    check_dependencies

    prepare_dirs

    create_default_config

    load_config

    if [[ -n "${INSTALL_PORT:-}" ]]; then

        PORT="${INSTALL_PORT}"

        validate_config

        save_config
    fi

    # 获取真实脚本文件
    local source

    source="$(resolve_script_source)"

    install_manager "${source}"

    # 如果 resolve_script_source 下载了临时文件
    if [[ "${source}" == /tmp/cnblock-installer.* ]]; then
        rm -f "${source}" || true
    fi

    install_systemd

    info "开始第一次 APNIC IP 数据更新..."

    update_database

    load_config

    if [[ "${ENABLED}" == "1" ]]; then

        enable_block

    fi

    echo
    echo "=============================================="
    echo " CNBlock ${CNBLOCK_VERSION} 安装完成"
    echo "=============================================="
    echo
    echo "端口 : ${PORT}"
    echo "TCP  : $([[ "${BLOCK_TCP}" == "1" ]] && echo ON || echo OFF)"
    echo "UDP  : $([[ "${BLOCK_UDP}" == "1" ]] && echo ON || echo OFF)"
    echo
    echo "管理命令:"
    echo
    echo "  cnblock status"
    echo "  cnblock on"
    echo "  cnblock off"
    echo "  cnblock port 8443"
    echo "  cnblock tcp on"
    echo "  cnblock tcp off"
    echo "  cnblock udp on"
    echo "  cnblock udp off"
    echo "  cnblock update"
    echo "  cnblock reload"
    echo "  cnblock counters"
    echo "  cnblock show"
    echo "  cnblock update-self"
    echo "  cnblock uninstall"
    echo
}

# ============================================================
# Self Update
# ============================================================

update_self() {

    require_root

    local tmp_script

    tmp_script="$(mktemp /tmp/cnblock-self-update.XXXXXX.sh)"

    info "下载 GitHub 最新 CNBlock..."

    if ! curl \
        --fail \
        --silent \
        --show-error \
        --location \
        --connect-timeout 15 \
        --max-time 60 \
        "https://raw.githubusercontent.com/Showell595/cnblock/main/cnblock.sh" \
        -o "${tmp_script}"; then

        rm -f "${tmp_script}"

        die "下载最新版本失败。"
    fi

    chmod 700 "${tmp_script}"

    if ! bash -n "${tmp_script}"; then

        rm -f "${tmp_script}"

        die "最新版本语法检查失败，拒绝更新。"
    fi

    local remote_version

    remote_version="$(
        grep -E '^readonly CNBLOCK_VERSION=' "${tmp_script}" \
        | head -n1 \
        | sed -E 's/.*="([^"]+)".*/\1/'
    )"

    if [[ -z "${remote_version}" ]]; then

        rm -f "${tmp_script}"

        die "无法读取 GitHub 版本号。"
    fi

    info "当前版本 : ${CNBLOCK_VERSION}"
    info "远程版本 : ${remote_version}"

    install -m 0755 "${tmp_script}" "${MANAGER}"

    rm -f "${tmp_script}"

    install_systemd

    success "CNBlock 已更新。"
}

# ============================================================
# Uninstall
# ============================================================

uninstall_cnblock() {

    require_root

    echo
    echo "=============================================="
    echo " 卸载 CNBlock"
    echo "=============================================="
    echo
    echo "只会删除 CNBlock 自己的："
    echo
    echo "  inet cnblock"
    echo "  CNBlock systemd"
    echo "  /opt/cnblock"
    echo "  /etc/cnblock.conf"
    echo "  /usr/local/sbin/cnblock"
    echo
    echo "不会执行:"
    echo
    echo "  nft flush ruleset"
    echo
    echo "不会删除其他 nftables 规则。"
    echo

    if [[ "${CNBLOCK_NONINTERACTIVE:-0}" != "1" ]]; then

        read -r -p "确认卸载 CNBlock？输入 YES: " answer

        if [[ "${answer}" != "YES" ]]; then

            echo "已取消。"

            return 0
        fi
    fi

    systemctl disable --now cnblock-update.timer >/dev/null 2>&1 || true

    systemctl disable --now cnblock.service >/dev/null 2>&1 || true

    if table_exists; then

        nft delete table inet cnblock

        success "inet cnblock 已删除。"
    fi

    rm -f "${UPDATE_TIMER}"
    rm -f "${UPDATE_SERVICE}"
    rm -f "${SYSTEMD_SERVICE}"

    systemctl daemon-reload

    rm -rf "${INSTALL_DIR}"

    rm -f "${CONFIG_FILE}"

    rm -f "${MANAGER}"

    success "CNBlock 已完全卸载。"
}

# ============================================================
# Version
# ============================================================

show_version() {

    echo "CNBlock ${CNBLOCK_VERSION}"
}

# ============================================================
# Help
# ============================================================

show_help() {

    cat <<EOF

CNBlock ${CNBLOCK_VERSION}

中国大陆 IP 入站端口封锁

用法:

  cnblock <command>


命令:

  cnblock on
      启用 CNBlock

  cnblock off
      关闭 CNBlock

  cnblock status
      查看状态

  cnblock port 8443
      修改封锁端口

  cnblock tcp on
      开启 TCP

  cnblock tcp off
      关闭 TCP

  cnblock udp on
      开启 UDP

  cnblock udp off
      关闭 UDP

  cnblock update
      更新中国大陆 IP

  cnblock reload
      重新加载规则

  cnblock counters
      查看 DROP 计数

  cnblock show
      查看完整 nftables 规则

  cnblock update-self
      更新 CNBlock 本身

  cnblock uninstall
      卸载

  cnblock version
      查看版本


安装:

  curl -fsSL https://raw.githubusercontent.com/Showell595/cnblock/main/cnblock.sh | bash


安装并指定端口:

  curl -fsSL https://raw.githubusercontent.com/Showell595/cnblock/main/cnblock.sh | bash -s -- --port 8443

EOF
}

# ============================================================
# Main
# ============================================================

main() {

    require_root

    local command="${1:-}"

    case "${command}" in

        "")
            install_cnblock
            ;;

        --port)

            [[ -n "${2:-}" ]] || die "用法: --port 8443"

            INSTALL_PORT="${2}"

            if ! [[ "${INSTALL_PORT}" =~ ^[0-9]+$ ]]; then
                die "端口必须是数字。"
            fi

            if (( INSTALL_PORT < 1 || INSTALL_PORT > 65535 )); then
                die "端口必须在 1-65535。"
            fi

            install_cnblock
            ;;

        --version)
            show_version
            ;;

        --help|-h)
            show_help
            ;;

        on)
            enable_block
            ;;

        off)
            disable_block
            ;;

        status)
            show_status
            ;;

        port)
            set_port "${2:-}"
            ;;

        tcp)
            set_tcp "${2:-}"
            ;;

        udp)
            set_udp "${2:-}"
            ;;

        update)
            update_database
            ;;

        reload)
            reload_all
            ;;

        boot)
            boot_restore
            ;;

        counters)
            show_counters
            ;;

        show)
            show_rules
            ;;

        update-self)
            update_self
            ;;

        uninstall)
            uninstall_cnblock
            ;;

        version)
            show_version
            ;;

        help)
            show_help
            ;;

        *)
            show_help
            exit 1
            ;;

    esac
}

main "$@"
