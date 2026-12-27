#!/bin/bash
set -euo pipefail

readonly CNBLOCK_VERSION="1.2.1"

readonly INSTALL_DIR="/opt/cnblock"
readonly DATA_DIR="${INSTALL_DIR}/data"
readonly CONFIG_FILE="/etc/cnblock.conf"

readonly MANAGER="/usr/local/sbin/cnblock"
readonly STRUCTURE_FILE="${INSTALL_DIR}/structure.nft"

readonly APNIC_CACHE="${DATA_DIR}/delegated-apnic-latest"
readonly APNIC_DEFAULT_URL="https://ftp.apnic.net/stats/apnic/delegated-apnic-latest"

readonly LOCK_FILE="/run/cnblock.lock"

readonly SYSTEMD_SERVICE="/etc/systemd/system/cnblock.service"
readonly UPDATE_SERVICE="/etc/systemd/system/cnblock-update.service"
readonly UPDATE_TIMER="/etc/systemd/system/cnblock-update.timer"
readonly OPENRC_SERVICE="/etc/init.d/cnblock"
readonly DAILY_JOB="/etc/periodic/daily/cnblock"

readonly GITHUB_RAW_URL="https://raw.githubusercontent.com/Showell595/cnblock/main/cnblock.sh"

RED=""
GREEN=""
YELLOW=""
BLUE=""
NC=""

if [[ -t 1 ]]; then
    RED=$'\033[31m'
    GREEN=$'\033[32m'
    YELLOW=$'\033[33m'
    BLUE=$'\033[34m'
    NC=$'\033[0m'
fi

log() {
    echo "[INFO] $*"
}

ok() {
    echo "${GREEN}[OK]${NC} $*"
}

warn() {
    echo "${YELLOW}[WARN]${NC} $*"
}

err() {
    echo "${RED}[ERROR]${NC} $*" >&2
}

die() {
    err "$*"
    exit 1
}

require_root() {
    if [[ "${EUID}" -ne 0 ]]; then
        die "请使用 root 运行。"
    fi
}

command_exists() {
    command -v "$1" >/dev/null 2>&1
}

check_dependencies() {
    command_exists nft || die "未找到 nft，请先安装 nftables。"
    command_exists curl || die "未找到 curl。"
    command_exists python3 || die "未找到 python3。"
    command_exists flock || die "未找到 flock，Alpine 请运行 apk add flock。"
}

detect_init() {
    if [[ -d /run/systemd/system ]] && command_exists systemctl; then
        INIT_SYSTEM=systemd
    elif [[ -x /sbin/openrc-run ]] && command_exists rc-update && command_exists rc-service; then
        INIT_SYSTEM=openrc
    else
        die "未检测到 systemd 或 OpenRC，无法管理开机服务。"
    fi
}

load_config() {
    ENABLED=1
    PORT=8888
    BLOCK_TCP=1
    BLOCK_UDP=1
    APNIC_URL="${APNIC_DEFAULT_URL}"
    UPDATE_INTERVAL="24h"

    if [[ -f "${CONFIG_FILE}" ]]; then
        # shellcheck disable=SC1090
        source "${CONFIG_FILE}"
    fi

    [[ "${PORT}" =~ ^[0-9]+$ ]] || PORT=8888
    (( PORT >= 1 && PORT <= 65535 )) || PORT=8888

    [[ "${ENABLED}" == "0" || "${ENABLED}" == "1" ]] || ENABLED=1
    [[ "${BLOCK_TCP}" == "0" || "${BLOCK_TCP}" == "1" ]] || BLOCK_TCP=1
    [[ "${BLOCK_UDP}" == "0" || "${BLOCK_UDP}" == "1" ]] || BLOCK_UDP=1
}

save_config() {
    mkdir -p "$(dirname "${CONFIG_FILE}")"

    cat > "${CONFIG_FILE}" <<EOF
ENABLED=${ENABLED}
PORT=${PORT}
BLOCK_TCP=${BLOCK_TCP}
BLOCK_UDP=${BLOCK_UDP}
APNIC_URL="${APNIC_URL}"
UPDATE_INTERVAL="${UPDATE_INTERVAL}"
EOF

    chmod 600 "${CONFIG_FILE}"
}

ensure_dirs() {
    mkdir -p "${INSTALL_DIR}" "${DATA_DIR}"
    chmod 700 "${DATA_DIR}"
}

table_exists() {
    nft list table inet cnblock >/dev/null 2>&1
}

set_exists() {
    local name="$1"
    nft list set inet cnblock "${name}" >/dev/null 2>&1
}

chain_exists() {
    local name="$1"
    nft list chain inet cnblock "${name}" >/dev/null 2>&1
}

ensure_structure() {
    local created=0

    if ! table_exists; then
        nft add table inet cnblock
        created=1
    fi

    if ! set_exists cn_ipv4; then
        nft 'add set inet cnblock cn_ipv4 { type ipv4_addr; flags interval; }'
    fi

    if ! set_exists cn_ipv6; then
        nft 'add set inet cnblock cn_ipv6 { type ipv6_addr; flags interval; }'
    fi

    if ! chain_exists input; then
        nft 'add chain inet cnblock input { type filter hook input priority -100; policy accept; }'
    fi

    if ! chain_exists forward; then
        nft 'add chain inet cnblock forward { type filter hook forward priority -100; policy accept; }'
    fi

    if [[ "${created}" == "1" ]]; then
        ok "已创建 inet cnblock 表。"
    fi
}

write_structure_file() {
    cat > "${STRUCTURE_FILE}" <<'EOF'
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
}

download_apnic() {
    local tmp_file="$1"

    log "下载 APNIC 中国大陆 IP 数据..."

    if ! curl \
        --fail \
        --silent \
        --show-error \
        --location \
        --connect-timeout 15 \
        --max-time 180 \
        "${APNIC_URL}" \
        -o "${tmp_file}"; then

        warn "APNIC 数据下载失败，保留当前有效数据。"
        return 1
    fi

    if [[ ! -s "${tmp_file}" ]]; then
        warn "APNIC 返回空文件，保留当前有效数据。"
        return 1
    fi

    local size
    size="$(stat -c '%s' "${tmp_file}" 2>/dev/null || echo 0)"

    if (( size < 100000 )); then
        warn "APNIC 文件异常过小 (${size} bytes)，保留当前有效数据。"
        return 1
    fi

    if ! grep -q '^apnic|CN|' "${tmp_file}"; then
        warn "APNIC 文件中未找到 CN 数据，保留当前有效数据。"
        return 1
    fi

    ok "APNIC 数据下载完成。"
    return 0
}

generate_elements() {
    local source_file="$1"
    local output_file="$2"

    local ipv4_count
    local ipv6_count

    ipv4_count=0
    ipv6_count=0

    python3 - "${source_file}" "${output_file}" <<'PY'
import ipaddress
import sys

src = sys.argv[1]
out = sys.argv[2]

ipv4 = []
ipv6 = []

with open(src, "r", encoding="utf-8", errors="ignore") as f:
    for raw in f:
        line = raw.strip()

        if not line or line.startswith("#"):
            continue

        parts = line.split("|")

        if len(parts) < 7:
            continue

        registry = parts[0]
        cc = parts[1].upper()
        typ = parts[2]
        start = parts[3]
        value = parts[4]
        status = parts[6].lower()

        if registry.lower() != "apnic":
            continue

        if cc != "CN":
            continue

        if status not in ("allocated", "assigned"):
            continue

        try:
            if typ == "ipv4":
                count = int(value)

                if count <= 0:
                    continue

                first = ipaddress.IPv4Address(start)
                last_int = int(first) + count - 1

                if last_int > 2**32 - 1:
                    continue

                last = ipaddress.IPv4Address(last_int)

                ipv4.extend(
                    ipaddress.summarize_address_range(first, last)
                )

            elif typ == "ipv6":
                prefix = int(value)

                if not 0 <= prefix <= 128:
                    continue

                network = ipaddress.IPv6Network(
                    f"{start}/{prefix}",
                    strict=False
                )

                ipv6.append(network)

        except Exception:
            continue

ipv4 = list(ipaddress.collapse_addresses(ipv4))
ipv6 = list(ipaddress.collapse_addresses(ipv6))

ipv4.sort(key=lambda n: (int(n.network_address), n.prefixlen))
ipv6.sort(key=lambda n: (int(n.network_address), n.prefixlen))

if len(ipv4) < 100:
    raise SystemExit(
        f"IPv4 数据异常：只有 {len(ipv4)} 个 CIDR"
    )

if len(ipv6) < 100:
    raise SystemExit(
        f"IPv6 数据异常：只有 {len(ipv6)} 个 CIDR"
    )

def write_chunks(f, set_name, networks):
    chunk_size = 500

    for i in range(0, len(networks), chunk_size):
        chunk = networks[i:i + chunk_size]

        f.write(
            f"add element inet cnblock {set_name} {{\n"
        )

        for j, network in enumerate(chunk):
            comma = "," if j < len(chunk) - 1 else ""
            f.write(f"    {network}{comma}\n")

        f.write("}\n")

with open(out, "w", encoding="utf-8") as f:
    f.write("flush set inet cnblock cn_ipv4\n")

    if ipv4:
        write_chunks(f, "cn_ipv4", ipv4)

    f.write("\n")
    f.write("flush set inet cnblock cn_ipv6\n")

    if ipv6:
        write_chunks(f, "cn_ipv6", ipv6)

print(f"IPv4 CIDR: {len(ipv4)}", file=sys.stderr)
print(f"IPv6 CIDR: {len(ipv6)}", file=sys.stderr)
PY
}

validate_elements() {
    local elements_file="$1"

    if ! nft -c -f "${elements_file}"; then
        err "生成的 IP Set nftables 语法检查失败。"
        return 1
    fi

    return 0
}

apply_elements() {
    local elements_file="$1"

    nft -f "${elements_file}"
}

generate_rules() {
    local rules_file
    rules_file="$(mktemp /tmp/cnblock-rules.XXXXXX)"

    cat > "${rules_file}" <<EOF
flush chain inet cnblock input
flush chain inet cnblock forward
EOF

    if [[ "${BLOCK_TCP}" == "1" ]]; then
        cat >> "${rules_file}" <<EOF
add rule inet cnblock input tcp dport ${PORT} ip saddr @cn_ipv4 counter drop
add rule inet cnblock input tcp dport ${PORT} ip6 saddr @cn_ipv6 counter drop
add rule inet cnblock forward tcp dport ${PORT} ip saddr @cn_ipv4 counter drop
add rule inet cnblock forward tcp dport ${PORT} ip6 saddr @cn_ipv6 counter drop
EOF
    fi

    if [[ "${BLOCK_UDP}" == "1" ]]; then
        cat >> "${rules_file}" <<EOF
add rule inet cnblock input udp dport ${PORT} ip saddr @cn_ipv4 counter drop
add rule inet cnblock input udp dport ${PORT} ip6 saddr @cn_ipv6 counter drop
add rule inet cnblock forward udp dport ${PORT} ip saddr @cn_ipv4 counter drop
add rule inet cnblock forward udp dport ${PORT} ip6 saddr @cn_ipv6 counter drop
EOF
    fi

    if ! nft -c -f "${rules_file}"; then
        err "生成的 nftables 规则检查失败。"
        rm -f "${rules_file}"
        return 1
    fi

    nft -f "${rules_file}"

    rm -f "${rules_file}"
}

reload_rules() {
    load_config
    ensure_structure

    if [[ "${ENABLED}" == "1" ]]; then
        generate_rules
        ok "CNBlock 规则已加载：端口 ${PORT}。"
    else
        nft flush chain inet cnblock input
        nft flush chain inet cnblock forward
        ok "CNBlock 已关闭，规则链已清空。"
    fi
}

update_database() {
    load_config
    ensure_dirs
    ensure_structure

    exec 9>"${LOCK_FILE}"

    if ! flock -n 9; then
        err "无法获得 CNBlock 更新锁。"
        return 1
    fi

    log "开始更新 CNBlock IP 数据..."

    local apnic_tmp
    local elements_tmp

    apnic_tmp="$(mktemp "${DATA_DIR}/apnic.XXXXXX")"
    elements_tmp="$(mktemp "${DATA_DIR}/elements.XXXXXX")"

    trap 'rm -f "${apnic_tmp:-}" "${elements_tmp:-}"' RETURN

    if ! download_apnic "${apnic_tmp}"; then
        return 1
    fi

    log "生成中国大陆 IPv4 / IPv6 IP Set..."

    if ! generate_elements "${apnic_tmp}" "${elements_tmp}"; then
        err "APNIC 数据解析失败，保留当前有效数据。"
        return 1
    fi

    log "检查 nftables IP Set..."

    if ! validate_elements "${elements_tmp}"; then
        err "当前 IP 数据不会应用到 nftables。"
        err "原有 CNBlock IP Set 保持不变。"
        return 1
    fi

    log "应用新的 IP Set..."

    if ! apply_elements "${elements_tmp}"; then
        err "IP Set 应用失败，当前数据可能未更新。"
        return 1
    fi

    mv -f "${apnic_tmp}" "${APNIC_CACHE}"
    chmod 600 "${APNIC_CACHE}"

    date '+%Y-%m-%d %H:%M:%S %z' > "${DATA_DIR}/last-update"

    ok "CNBlock IP 数据更新完成。"

    # 重要：
    # 这里绝对不调用 reload_rules。
    # 这样只更新 set，不会重建 DROP 规则，也不会清零 counter。
    if [[ "${ENABLED}" == "1" ]]; then
        ok "现有 DROP 规则和 counter 保持不变。"
    fi

    rm -f "${elements_tmp}"
    trap - RETURN
}

restore_sets() {
    local elements_tmp
    if [[ -s "${APNIC_CACHE}" ]]; then
        log "使用本地 APNIC 缓存恢复 IP Set..."
        elements_tmp="$(mktemp "${DATA_DIR}/boot-elements.XXXXXX")"
        if generate_elements "${APNIC_CACHE}" "${elements_tmp}" &&
           validate_elements "${elements_tmp}"; then
            if ! apply_elements "${elements_tmp}"; then
                rm -f "${elements_tmp}"
                err "无法应用本地 IP Set。"
                return 1
            fi
            rm -f "${elements_tmp}"
            ok "本地 IP Set 已恢复。"
            return 0
        fi
        rm -f "${elements_tmp}"
    fi

    warn "本地 APNIC 缓存缺失或无效，尝试重新下载。"
    update_database
}

boot_restore() {
    load_config
    ensure_dirs
    ensure_structure

    if [[ "${ENABLED}" == "1" ]]; then
        restore_sets
        # 重启以后 counter 本来就已经归零，因此这里重新加载规则没有问题。
        generate_rules

        ok "CNBlock 开机恢复完成。"
    else
        nft flush chain inet cnblock input
        nft flush chain inet cnblock forward
        ok "CNBlock 当前处于关闭状态。"
    fi
}

set_port() {
    local new_port="$1"

    if [[ ! "${new_port}" =~ ^[0-9]+$ ]]; then
        die "端口必须是数字。"
    fi

    if (( new_port < 1 || new_port > 65535 )); then
        die "端口范围必须是 1-65535。"
    fi

    load_config

    PORT="${new_port}"
    save_config

    reload_rules

    ok "封锁端口已修改为 ${PORT}。"
}

set_tcp() {
    local value="$1"

    case "${value}" in
        on)
            BLOCK_TCP=1
            ;;
        off)
            BLOCK_TCP=0
            ;;
        *)
            die "用法：cnblock tcp on|off"
            ;;
    esac

    save_config
    reload_rules
}

set_udp() {
    local value="$1"

    case "${value}" in
        on)
            BLOCK_UDP=1
            ;;
        off)
            BLOCK_UDP=0
            ;;
        *)
            die "用法：cnblock udp on|off"
            ;;
    esac

    save_config
    reload_rules
}

enable_block() {
    load_config

    ENABLED=1
    save_config

    ensure_dirs
    ensure_structure
    restore_sets
    generate_rules

    ok "CNBlock 已开启。"
}

disable_block() {
    load_config

    ENABLED=0
    save_config

    ensure_structure

    nft flush chain inet cnblock input
    nft flush chain inet cnblock forward

    ok "CNBlock 已关闭。"
}

status() {
    load_config

    echo
    echo "=============================================="
    echo " CNBlock ${CNBLOCK_VERSION}"
    echo "=============================================="
    echo " 配置开关   : $([[ "${ENABLED}" == "1" ]] && echo "ON" || echo "OFF")"
    echo " 封锁端口   : ${PORT}"
    echo " TCP        : $([[ "${BLOCK_TCP}" == "1" ]] && echo "ON" || echo "OFF")"
    echo " UDP        : $([[ "${BLOCK_UDP}" == "1" ]] && echo "ON" || echo "OFF")"
    echo " APNIC URL  : ${APNIC_URL}"

    if [[ -f "${DATA_DIR}/last-update" ]]; then
        echo " 最后更新   : $(cat "${DATA_DIR}/last-update")"
    else
        echo " 最后更新   : 尚未更新"
    fi

    echo
}

show_rules() {
    ensure_structure

    echo "===== inet cnblock ====="
    nft list table inet cnblock
}

show_counters() {
    ensure_structure

    echo "===== INPUT counters ====="
    nft -a list chain inet cnblock input

    echo
    echo "===== FORWARD counters ====="
    nft -a list chain inet cnblock forward
}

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

    systemctl enable cnblock.service
    systemctl restart cnblock.service
    systemctl enable --now cnblock-update.timer

    ok "systemd 服务和自动更新定时器已安装。"
}

install_openrc() {
    mkdir -p "$(dirname "${DAILY_JOB}")"
    cat > "${OPENRC_SERVICE}" <<EOF
#!/sbin/openrc-run
description="CNBlock firewall rule restore"

depend() {
    need localmount
    use net
    after nftables
}

start() {
    ebegin "Restoring CNBlock rules"
    ${MANAGER} boot
    eend "\$?"
}

# Stopping this one-shot service must not disable filtering or change ENABLED.
stop() { return 0; }
EOF
    cat > "${DAILY_JOB}" <<EOF
#!/bin/sh
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
exec ${MANAGER} update
EOF
    chmod 0755 "${OPENRC_SERVICE}" "${DAILY_JOB}"
    rc-update add cnblock default
    rc-service cnblock restart
    ok "已注册 OpenRC 开机服务和每日任务 ${DAILY_JOB}。"
    if ! rc-service crond status >/dev/null 2>&1; then
        warn "crond 未运行。如使用 Alpine 默认定时任务，请运行 rc-update add crond default && rc-service crond start。"
    fi
}

# BusyBox 的 mktemp 要求模板以 XXXXXX 结尾。用同目录重命名替换运行中的脚本。
install_manager() {
    local tmp
    mkdir -p "$(dirname "${MANAGER}")"
    tmp="$(mktemp "${MANAGER}.XXXXXX")"
    if ! cp "$1" "${tmp}" || ! chmod 0755 "${tmp}" || ! mv -f "${tmp}" "${MANAGER}"; then
        rm -f "${tmp}"
        die "无法安装管理程序。"
    fi
}

resolve_self() {
    local src=""

    if [[ -n "${BASH_SOURCE[0]:-}" ]]; then
        src="${BASH_SOURCE[0]}"
    fi

    if [[ -n "${src}" && -f "${src}" ]]; then
        echo "${src}"
        return 0
    fi

    local tmp
    tmp="$(mktemp /tmp/cnblock-self.XXXXXX)"

    if ! curl \
        --fail \
        --silent \
        --show-error \
        --location \
        "${GITHUB_RAW_URL}?_=$(date +%s)" \
        -o "${tmp}"; then

        rm -f "${tmp}"
        return 1
    fi

    echo "${tmp}"
}

install_cnblock() {
    require_root
    local initial_port="${1:-8888}"
    [[ "${initial_port}" =~ ^[1-9][0-9]{0,4}$ ]] && (( initial_port <= 65535 )) ||
        die "安装端口必须为 1 到 65535 的十进制整数。"
    check_dependencies
    detect_init
    ensure_dirs

    local source
    source="$(resolve_self)" || die "无法获取 CNBlock 当前脚本。"

    if ! bash -n "${source}"; then
        die "CNBlock 脚本语法检查失败。"
    fi

    local version
    version="$(
        grep -E '^readonly CNBLOCK_VERSION=' "${source}" \
        | head -1 \
        | sed -E 's/.*="([^"]+)".*/\1/'
    )"

    [[ -n "${version}" ]] || die "无法识别 CNBlock 版本。"

    install_manager "${source}"

    if [[ "${source}" == /tmp/cnblock-self.* ]]; then
        rm -f "${source}"
    fi

    if [[ ! -f "${CONFIG_FILE}" ]]; then
        cat > "${CONFIG_FILE}" <<EOF
ENABLED=1
PORT=${initial_port}
BLOCK_TCP=1
BLOCK_UDP=1
APNIC_URL="${APNIC_DEFAULT_URL}"
UPDATE_INTERVAL="24h"
EOF
        chmod 600 "${CONFIG_FILE}"
    fi

    write_structure_file
    case "${INIT_SYSTEM}" in
        systemd) install_systemd ;;
        openrc) install_openrc ;;
    esac

    ok "管理程序安装到："
    echo "  ${MANAGER}"

    echo
    echo "=============================================="
    echo " CNBlock ${CNBLOCK_VERSION} 安装完成"
    echo "=============================================="
    echo
    echo "管理命令："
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
    echo "  cnblock version"
    echo
}

self_update() {
    require_root

    local tmp
    tmp="$(mktemp /tmp/cnblock-update.XXXXXX)"

    log "下载 CNBlock 最新版本..."

    if ! curl \
        --fail \
        --silent \
        --show-error \
        --location \
        "${GITHUB_RAW_URL}?_=$(date +%s)" \
        -o "${tmp}"; then

        rm -f "${tmp}"
        die "下载更新失败。"
    fi

    if ! bash -n "${tmp}"; then
        rm -f "${tmp}"
        die "新版本脚本语法检查失败。"
    fi

    local new_version
    new_version="$(
        grep -E '^readonly CNBLOCK_VERSION=' "${tmp}" \
        | head -1 \
        | sed -E 's/.*="([^"]+)".*/\1/'
    )"

    [[ -n "${new_version}" ]] || {
        rm -f "${tmp}"
        die "无法读取新版本号。"
    }

    install_manager "${tmp}"
    rm -f "${tmp}"

    ok "CNBlock 已更新到 ${new_version}。"
}

uninstall_cnblock() {
    require_root
    detect_init

    echo
    warn "即将删除 CNBlock。"
    echo "只会删除 inet cnblock 表，不会执行 nft flush ruleset。"
    echo

    case "${INIT_SYSTEM}" in
        systemd)
            systemctl disable --now cnblock-update.timer >/dev/null 2>&1 || true
            systemctl disable --now cnblock.service >/dev/null 2>&1 || true
            rm -f "${SYSTEMD_SERVICE}" "${UPDATE_SERVICE}" "${UPDATE_TIMER}"
            systemctl daemon-reload
            ;;
        openrc)
            rm -f "${DAILY_JOB}"
            if [[ -f "${OPENRC_SERVICE}" ]]; then
                rc-service cnblock stop || warn "OpenRC 服务未正常停止。"
                rc-update del cnblock default
                rm -f "${OPENRC_SERVICE}"
            fi
            ;;
    esac

    if table_exists; then
        nft delete table inet cnblock
        ok "inet cnblock 表已删除。"
    fi

    rm -rf "${INSTALL_DIR}"
    rm -f "${CONFIG_FILE}"
    rm -f "${MANAGER}"
    rm -f "${LOCK_FILE}"

    ok "CNBlock 已卸载。"
}

version() {
    echo "CNBlock ${CNBLOCK_VERSION}"
}

usage() {
    cat <<EOF
CNBlock ${CNBLOCK_VERSION}

用法：
  cnblock install [首次安装端口]
  cnblock boot
  cnblock on
  cnblock off
  cnblock status
  cnblock port <端口>
  cnblock tcp on|off
  cnblock udp on|off
  cnblock update
  cnblock reload
  cnblock counters
  cnblock show
  cnblock update-self
  cnblock uninstall
  cnblock version
EOF
}

main() {
    local cmd="${1:-install}"

    case "${cmd}" in
        install)
            install_cnblock "${2:-8888}"
            ;;

        boot)
            require_root
            check_dependencies
            boot_restore
            ;;

        on)
            require_root
            check_dependencies
            enable_block
            ;;

        off)
            disable_block
            ;;

        status)
            status
            ;;

        port)
            [[ $# -ge 2 ]] || die "用法：cnblock port <端口>"
            set_port "$2"
            ;;

        tcp)
            [[ $# -ge 2 ]] || die "用法：cnblock tcp on|off"
            load_config
            set_tcp "$2"
            ;;

        udp)
            [[ $# -ge 2 ]] || die "用法：cnblock udp on|off"
            load_config
            set_udp "$2"
            ;;

        update)
            require_root
            check_dependencies
            update_database
            ;;

        reload)
            require_root
            check_dependencies
            reload_rules
            ;;

        counters)
            require_root
            check_dependencies
            show_counters
            ;;

        show)
            require_root
            check_dependencies
            show_rules
            ;;

        update-self)
            self_update
            ;;

        uninstall)
            uninstall_cnblock
            ;;

        version|--version|-v)
            version
            ;;

        help|--help|-h)
            usage
            ;;

        *)
            usage
            exit 1
            ;;
    esac
}

main "$@"
