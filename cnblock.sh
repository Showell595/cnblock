#!/usr/bin/env bash
set -Eeuo pipefail

# ============================================================
# CNBlock
# Block China mainland IPs on selected inbound TCP/UDP ports
#
# Version: 1.1.1
# Project: https://github.com/Showell595/cnblock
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
# Basic
# ============================================================

require_root() {
    if [[ "${EUID}" -ne 0 ]]; then
        die "请使用 root 运行。"
    fi
}

check_dependencies() {
    local missing=()

    command -v nft >/dev/null 2>&1 || missing+=("nftables")
    command -v curl >/dev/null 2>&1 || missing+=("curl")
    command -v python3 >/dev/null 2>&1 || missing+=("python3")
    command -v flock >/dev/null 2>&1 || missing+=("util-linux")

    if [[ "${#missing[@]}" -gt 0 ]]; then
        info "正在安装依赖: ${missing[*]}"

        apt-get update

        apt-get install -y \
            nftables \
            curl \
            python3 \
            util-linux
    fi
}

check_os() {
    if [[ ! -f /etc/os-release ]]; then
        die "找不到 /etc/os-release。"
    fi

    # 注意：
    # 不使用 VERSION 变量，避免和 /etc/os-release 中的 VERSION 冲突。
    local os_id=""
    local os_name=""

    os_id="$(. /etc/os-release && printf '%s' "${ID:-}")"
    os_name="$(. /etc/os-release && printf '%s' "${PRETTY_NAME:-}")"

    if [[ "${os_id}" != "debian" ]]; then
        warn "当前系统不是 Debian，检测到: ${os_name:-unknown}"
        warn "脚本主要针对 Debian 13 测试。"
    else
        info "系统: ${os_name}"
    fi
}

# ============================================================
# Config
# ============================================================

write_default_config() {
    if [[ ! -f "${CONFIG_FILE}" ]]; then
        cat > "${CONFIG_FILE}" <<EOF
# CNBlock configuration

ENABLED=1

# Port to protect
PORT=8888

# Protocol switches
BLOCK_TCP=1
BLOCK_UDP=1

# APNIC source
APNIC_URL="${APNIC_DEFAULT_URL}"

# Automatic update interval
UPDATE_INTERVAL="24h"
EOF

        chmod 600 "${CONFIG_FILE}"
    fi
}

load_config() {
    write_default_config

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
        die "ENABLED 必须是 0 或 1。"
    fi

    if [[ "${BLOCK_TCP}" != "0" && "${BLOCK_TCP}" != "1" ]]; then
        die "BLOCK_TCP 必须是 0 或 1。"
    fi

    if [[ "${BLOCK_UDP}" != "0" && "${BLOCK_UDP}" != "1" ]]; then
        die "BLOCK_UDP 必须是 0 或 1。"
    fi
}

save_config() {
    cat > "${CONFIG_FILE}" <<EOF
# CNBlock configuration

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
# Directories
# ============================================================

prepare_dirs() {
    mkdir -p "${INSTALL_DIR}"
    mkdir -p "${DATA_DIR}"

    chmod 700 "${INSTALL_DIR}"
    chmod 700 "${DATA_DIR}"
}

# ============================================================
# APNIC
# ============================================================

download_apnic() {
    local tmp_file="${TMP_DIR}/delegated-apnic-latest"

    info "正在下载 APNIC 中国大陆 IP 数据..."

    if ! curl \
        --fail \
        --silent \
        --show-error \
        --location \
        --connect-timeout 15 \
        --max-time 180 \
        "${APNIC_URL}" \
        -o "${tmp_file}"; then

        die "APNIC 数据下载失败，保留现有数据。"
    fi

    if [[ ! -s "${tmp_file}" ]]; then
        die "APNIC 数据为空，拒绝更新。"
    fi

    if ! grep -qE '^apnic\|CN\|ipv4\|' "${tmp_file}"; then
        die "APNIC 数据校验失败：没有发现 CN IPv4 数据。"
    fi

    mv -f "${tmp_file}" "${APNIC_CACHE}"

    chmod 600 "${APNIC_CACHE}"

    success "APNIC 数据下载完成。"
}

generate_elements() {
    local source_file="${APNIC_CACHE}"
    local output_file="${TMP_DIR}/elements.nft"

    [[ -s "${source_file}" ]] || die "APNIC 缓存不存在。"

    info "正在生成 IPv4 / IPv6 nftables IP Set..."

    python3 - "${source_file}" "${output_file}" <<'PY'
import ipaddress
import sys

source = sys.argv[1]
output = sys.argv[2]

ipv4_networks = []
ipv6_networks = []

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
                last = ipaddress.IPv4Address(int(first) + count - 1)

                ipv4_networks.extend(
                    ipaddress.summarize_address_range(first, last)
                )

            elif addr_type == "ipv6":
                prefix = int(value)

                network = ipaddress.IPv6Network(
                    f"{start}/{prefix}",
                    strict=False
                )

                ipv6_networks.append(network)

        except Exception:
            continue

# Remove duplicates
ipv4_networks = sorted(set(ipv4_networks), key=lambda x: (int(x.network_address), x.prefixlen))
ipv6_networks = sorted(set(ipv6_networks), key=lambda x: (int(x.network_address), x.prefixlen))

if len(ipv4_networks) < 100:
    raise SystemExit(
        f"IPv4 network count suspiciously low: {len(ipv4_networks)}"
    )

if len(ipv6_networks) < 10:
    print(
        f"WARNING: IPv6 network count low: {len(ipv6_networks)}",
        file=sys.stderr
    )

with open(output, "w", encoding="utf-8") as f:
    f.write("flush set inet cnblock cn_ipv4\n")

    if ipv4_networks:
        f.write("add element inet cnblock cn_ipv4 {\n")

        for i, net in enumerate(ipv4_networks):
            comma = "," if i < len(ipv4_networks) - 1 else ""
            f.write(f"    {net}{comma}\n")

        f.write("}\n")

    f.write("\n")
    f.write("flush set inet cnblock cn_ipv6\n")

    if ipv6_networks:
        f.write("add element inet cnblock cn_ipv6 {\n")

        for i, net in enumerate(ipv6_networks):
            comma = "," if i < len(ipv6_networks) - 1 else ""
            f.write(f"    {net}{comma}\n")

        f.write("}\n")

print(f"IPv4 networks: {len(ipv4_networks)}")
print(f"IPv6 networks: {len(ipv6_networks)}")
PY

    [[ -s "${output_file}" ]] || die "生成 nftables IP Set 失败。"

    if ! nft -c -f "${output_file}" >/dev/null 2>&1; then
        die "生成的 nftables IP Set 校验失败。"
    fi

    mv -f "${output_file}" "${ELEMENTS_FILE}"

    chmod 600 "${ELEMENTS_FILE}"

    success "IP Set 生成完成。"
}

# ============================================================
# nftables structure
# ============================================================

table_exists() {
    nft list table inet cnblock >/dev/null 2>&1
}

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
        die "nftables 基础结构校验失败。"
    fi

    mv -f "${file}" "${STRUCTURE_FILE}"
    chmod 600 "${STRUCTURE_FILE}"
}

ensure_table() {
    if ! table_exists; then
        info "CNBlock nftables 表不存在，正在创建..."

        create_structure

        nft -f "${STRUCTURE_FILE}"

        success "CNBlock nftables 表创建完成。"
    fi
}

# ============================================================
# Rules
# ============================================================

generate_rules() {
    local output="${TMP_DIR}/rules.nft"

    : > "${output}"

    cat >> "${output}" <<EOF
flush chain inet cnblock input
flush chain inet cnblock forward
EOF

    if [[ "${BLOCK_TCP}" == "1" ]]; then

        cat >> "${output}" <<EOF
add rule inet cnblock input tcp dport ${PORT} ip saddr @cn_ipv4 counter drop
add rule inet cnblock input tcp dport ${PORT} ip6 saddr @cn_ipv6 counter drop

add rule inet cnblock forward tcp dport ${PORT} ip saddr @cn_ipv4 counter drop
add rule inet cnblock forward tcp dport ${PORT} ip6 saddr @cn_ipv6 counter drop
EOF

    fi

    if [[ "${BLOCK_UDP}" == "1" ]]; then

        cat >> "${output}" <<EOF
add rule inet cnblock input udp dport ${PORT} ip saddr @cn_ipv4 counter drop
add rule inet cnblock input udp dport ${PORT} ip6 saddr @cn_ipv6 counter drop

add rule inet cnblock forward udp dport ${PORT} ip saddr @cn_ipv4 counter drop
add rule inet cnblock forward udp dport ${PORT} ip6 saddr @cn_ipv6 counter drop
EOF

    fi

    if ! nft -c -f "${output}" >/dev/null 2>&1; then
        die "CNBlock nftables 规则校验失败。"
    fi

    mv -f "${output}" "${TMP_DIR}/rules.validated.nft"

    chmod 600 "${TMP_DIR}/rules.validated.nft"
}

reload_rules() {
    load_config
    ensure_table
    generate_rules

    nft -f "${TMP_DIR}/rules.validated.nft"

    success "规则已重新加载。"
}

# ============================================================
# Elements
# ============================================================

apply_elements() {
    [[ -s "${ELEMENTS_FILE}" ]] || die "没有可用的 IP Set 数据。"

    if ! nft -c -f "${ELEMENTS_FILE}" >/dev/null 2>&1; then
        die "现有 IP Set 文件校验失败，拒绝应用。"
    fi

    nft -f "${ELEMENTS_FILE}"

    success "中国大陆 IP Set 已加载。"
}

# ============================================================
# Full update
# ============================================================

update_database() {
    require_root
    load_config
    prepare_dirs

    exec 9>"${LOCK_FILE}"

    if ! flock -n 9; then
        warn "另一个 CNBlock 更新任务正在运行。"
        return 0
    fi

    TMP_DIR="$(mktemp -d /tmp/cnblock.XXXXXX)"

    info "开始更新 CNBlock IP 数据..."

    local old_cache_exists=0

    if [[ -s "${APNIC_CACHE}" ]]; then
        old_cache_exists=1
    fi

    if ! download_apnic; then
        if [[ "${old_cache_exists}" == "1" ]]; then
            warn "APNIC 更新失败，继续使用旧数据。"
            return 0
        fi

        return 1
    fi

    generate_elements

    # 只有到了这里，数据已经通过 nft -c 验证。
    # 再应用到正在运行的 nftables。
    if [[ "${ENABLED}" == "1" ]]; then
        ensure_table
        apply_elements
        reload_rules
    fi

    date '+%Y-%m-%d %H:%M:%S %z' > "${LAST_UPDATE}"

    success "CNBlock IP 数据更新完成。"
}

# ============================================================
# Enable / Disable
# ============================================================

enable_block() {
    require_root
    load_config
    prepare_dirs

    ENABLED=1
    save_config

    if [[ ! -s "${APNIC_CACHE}" || ! -s "${ELEMENTS_FILE}" ]]; then
        info "本地没有 IP 数据，先执行首次更新。"
        update_database
        return
    fi

    ensure_table
    reload_rules
    apply_elements

    success "CNBlock 已启用。"
}

disable_block() {
    require_root
    load_config

    ENABLED=0
    save_config

    if table_exists; then
        nft delete table inet cnblock
        success "CNBlock nftables 规则已删除。"
    else
        info "CNBlock nftables 表不存在。"
    fi

    success "CNBlock 已关闭。"
}

# ============================================================
# Status
# ============================================================

status() {
    load_config

    echo
    echo "========================================"
    echo " CNBlock ${CNBLOCK_VERSION}"
    echo "========================================"
    echo "状态       : $([[ "${ENABLED}" == "1" ]] && echo "已启用" || echo "已关闭")"
    echo "端口       : ${PORT}"
    echo "TCP        : $([[ "${BLOCK_TCP}" == "1" ]] && echo "ON" || echo "OFF")"
    echo "UDP        : $([[ "${BLOCK_UDP}" == "1" ]] && echo "ON" || echo "OFF")"
    echo "APNIC      : ${APNIC_URL}"
    echo "更新间隔   : ${UPDATE_INTERVAL}"

    if [[ -f "${LAST_UPDATE}" ]]; then
        echo "最后更新   : $(cat "${LAST_UPDATE}")"
    else
        echo "最后更新   : 从未更新"
    fi

    if table_exists; then
        echo "nftables    : 已加载"
    else
        echo "nftables    : 未加载"
    fi

    if [[ -s "${APNIC_CACHE}" ]]; then
        echo "APNIC缓存   : 正常"
    else
        echo "APNIC缓存   : 不存在"
    fi

    if [[ -s "${ELEMENTS_FILE}" ]]; then
        echo "IP Set      : 正常"
    else
        echo "IP Set      : 不存在"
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
        echo "CNBlock nftables 表不存在。"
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
        echo "CNBlock nftables 表不存在。"
        return 0
    fi

    echo
    echo "========== CNBlock Counters =========="
    nft -a list chain inet cnblock input
    echo
    nft -a list chain inet cnblock forward
    echo "======================================"
    echo
}

# ============================================================
# Port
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
        die "端口必须在 1-65535 之间。"
    fi

    load_config

    PORT="${new_port}"
    save_config

    success "端口已设置为 ${PORT}。"

    if [[ "${ENABLED}" == "1" ]]; then
        reload_rules
        apply_elements
    fi
}

# ============================================================
# TCP / UDP
# ============================================================

set_tcp() {
    require_root

    local value="${1:-}"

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

    load_config
    BLOCK_TCP="${BLOCK_TCP}"
    save_config

    success "TCP: ${value}"

    if [[ "${ENABLED}" == "1" ]]; then
        reload_rules
        apply_elements
    fi
}

set_udp() {
    require_root

    local value="${1:-}"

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

    load_config
    BLOCK_UDP="${BLOCK_UDP}"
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
        warn "CNBlock 当前为关闭状态。"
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

        info "CNBlock 当前已关闭，不加载规则。"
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

    success "CNBlock 开机规则恢复完成。"
}

# ============================================================
# Systemd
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
# Install
# ============================================================

install_manager() {
    local source="${1:-$0}"

    if [[ ! -f "${source}" ]]; then
        die "无法找到当前脚本文件。"
    fi

    install -m 0755 "${source}" "${MANAGER}"

    success "管理程序安装到: ${MANAGER}"
}

install_cnblock() {
    require_root

    echo
    echo "========================================"
    echo " CNBlock ${CNBLOCK_VERSION}"
    echo "========================================"
    echo

    check_os
    check_dependencies
    prepare_dirs
    write_default_config

    if [[ -n "${INSTALL_PORT:-}" ]]; then
        load_config
        PORT="${INSTALL_PORT}"
        save_config
    fi

    install_manager "${SCRIPT_SOURCE}"

    install_systemd

    info "执行首次 IP 数据更新..."

    update_database

    load_config

    if [[ "${ENABLED}" == "1" ]]; then
        enable_block
    fi

    echo
    echo "========================================"
    echo " CNBlock ${CNBLOCK_VERSION} 安装完成"
    echo "========================================"
    echo
    echo "当前端口 : ${PORT}"
    echo "TCP      : $([[ "${BLOCK_TCP}" == "1" ]] && echo "ON" || echo "OFF")"
    echo "UDP      : $([[ "${BLOCK_UDP}" == "1" ]] && echo "ON" || echo "OFF")"
    echo
    echo "常用命令:"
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
    echo
}

# ============================================================
# Self update
# ============================================================

update_self() {
    require_root

    local tmp_script
    tmp_script="$(mktemp /tmp/cnblock-update.XXXXXX.sh)"

    info "正在检查 GitHub 最新版本..."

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
        die "GitHub 最新脚本语法检查失败，拒绝更新。"
    fi

    local remote_version

    remote_version="$(
        grep -E '^readonly CNBLOCK_VERSION=' "${tmp_script}" \
        | head -n1 \
        | sed -E 's/.*="([^"]+)".*/\1/'
    )"

    if [[ -z "${remote_version}" ]]; then
        rm -f "${tmp_script}"
        die "无法识别 GitHub 版本号，拒绝更新。"
    fi

    info "GitHub 版本: ${remote_version}"
    info "当前版本 : ${CNBLOCK_VERSION}"

    install -m 0755 "${tmp_script}" "${MANAGER}"

    rm -f "${tmp_script}"

    install_systemd

    success "CNBlock 已更新到 ${remote_version}。"
}

# ============================================================
# Uninstall
# ============================================================

uninstall_cnblock() {
    require_root

    if [[ "${CNBLOCK_NONINTERACTIVE:-0}" != "1" ]]; then
        echo
        echo "这将删除:"
        echo "  - CNBlock nftables 规则"
        echo "  - CNBlock systemd 服务"
        echo "  - CNBlock IP 数据"
        echo "  - /etc/cnblock.conf"
        echo "  - /usr/local/sbin/cnblock"
        echo

        read -r -p "确认卸载 CNBlock? [y/N]: " answer

        case "${answer}" in
            y|Y|yes|YES)
                ;;
            *)
                echo "已取消。"
                return 0
                ;;
        esac
    fi

    systemctl disable --now cnblock-update.timer >/dev/null 2>&1 || true
    systemctl disable --now cnblock.service >/dev/null 2>&1 || true

    rm -f "${UPDATE_TIMER}"
    rm -f "${UPDATE_SERVICE}"
    rm -f "${SYSTEMD_SERVICE}"

    systemctl daemon-reload

    if table_exists; then
        nft delete table inet cnblock
        success "CNBlock nftables 表已删除。"
    fi

    rm -rf "${INSTALL_DIR}"
    rm -f "${CONFIG_FILE}"
    rm -f "${MANAGER}"

    success "CNBlock 已完全卸载。"
    echo
    echo "注意：其他 nftables 表和规则不会被删除。"
}

# ============================================================
# Version
# ============================================================

version() {
    echo "CNBlock ${CNBLOCK_VERSION}"
}

# ============================================================
# Help
# ============================================================

usage() {
    cat <<EOF

CNBlock ${CNBLOCK_VERSION}

用法:
  cnblock <command>

命令:

  on
      启用 CNBlock

  off
      关闭 CNBlock

  status
      查看当前配置和运行状态

  port <PORT>
      设置需要封锁的端口

  tcp on|off
      开启/关闭 TCP 封锁

  udp on|off
      开启/关闭 UDP 封锁

  update
      更新 APNIC 中国大陆 IP 数据

  reload
      重新加载 CNBlock 规则

  counters
      查看 DROP 计数器

  show
      查看完整 nftables 规则

  update-self
      从 GitHub 更新 CNBlock 本身

  uninstall
      卸载 CNBlock

  version
      查看版本

示例:

  cnblock on

  cnblock off

  cnblock port 8443

  cnblock tcp on

  cnblock udp off

  cnblock update

  cnblock counters

  cnblock show

  cnblock update-self

  cnblock uninstall

安装:

  curl -fsSL https://raw.githubusercontent.com/Showell595/cnblock/main/cnblock.sh | bash

安装并指定端口:

  curl -fsSL https://raw.githubusercontent.com/Showell595/cnblock/main/cnblock.sh | bash -s -- --port 8443

EOF
}

# ============================================================
# Argument parsing
# ============================================================

SCRIPT_SOURCE="${BASH_SOURCE[0]}"

INSTALL_PORT=""

main() {
    require_root

    local command="${1:-}"

    case "${command}" in

        "")
            install_cnblock
            ;;

        --port)
            if [[ -z "${2:-}" ]]; then
                die "用法: $0 --port 8443"
            fi

            INSTALL_PORT="${2}"

            if ! [[ "${INSTALL_PORT}" =~ ^[0-9]+$ ]]; then
                die "端口必须是数字。"
            fi

            if (( INSTALL_PORT < 1 || INSTALL_PORT > 65535 )); then
                die "端口必须在 1-65535 之间。"
            fi

            install_cnblock
            ;;

        --version)
            version
            ;;

        --help|-h)
            usage
            ;;

        --upgrade)
            install_manager "${SCRIPT_SOURCE}"
            install_systemd
            success "CNBlock manager 已升级。"
            ;;

        on)
            enable_block
            ;;

        off)
            disable_block
            ;;

        status)
            status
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
            version
            ;;

        help)
            usage
            ;;

        *)
            usage
            exit 1
            ;;
    esac
}

main "$@"
