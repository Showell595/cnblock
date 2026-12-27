#!/bin/sh
# POSIX sh entry point for Debian and Alpine, including BusyBox ash.
set -eu

manager=/usr/local/sbin/cnblock
config=/etc/cnblock.conf
source_url=https://raw.githubusercontent.com/Showell595/cnblock/main/cnblock.sh

fail() {
    echo "[错误] $*" >&2
    exit 1
}

prepare_system() {
    if [ -f /etc/alpine-release ] && [ -x /sbin/openrc-run ]; then
        apk add --no-cache bash ca-certificates curl python3 nftables flock
    elif [ -f /etc/debian_version ] && [ -d /run/systemd/system ]; then
        apt-get update
        DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
            bash ca-certificates curl python3 nftables util-linux
    else
        fail "支持 Debian（systemd）和 Alpine Linux（OpenRC）。"
    fi
}

deploy() {
    if [ -f "$config" ]; then
        port=$(sed -n 's/^PORT=\([0-9][0-9]*\)$/\1/p' "$config")
        echo "保留已有配置和地址缓存，重新加载规则会重置计数器。"
    else
        printf '要限制大陆来源访问的 TCP/UDP 端口 [8888]（请避开 SSH 和管理面板）> '
        IFS= read -r port || exit 1
        port=${port:-8888}
    fi
    case "$port" in
        ''|0*|*[!0-9]*|??????*) fail "端口应为 1 到 65535 的十进制整数，请检查输入或配置。" ;;
    esac
    [ "$port" -le 65535 ] || fail "端口超出范围。"
    [ "$port" != "${SSH_CONNECTION##* }" ] || fail "该端口是当前 SSH 连接端口，已取消。"

    prepare_system
    tmp=$(mktemp /tmp/cnblock-install.XXXXXX)
    trap 'rm -f "$tmp"' EXIT
    curl -fsSL --connect-timeout 15 --max-time 120 "$source_url?$(date +%s)" -o "$tmp"
    bash -n "$tmp"
    grep -Eq '^readonly CNBLOCK_VERSION="[0-9]+\.[0-9]+\.[0-9]+"$' "$tmp" ||
        fail "下载内容无法识别，未替换管理程序。"
    if [ -f "$manager" ]; then
        backup=$(mktemp -d /root/cnblock-backup.XXXXXX)
        cp -p "$manager" "$backup/cnblock"
        if [ -f "$config" ]; then cp -p "$config" "$backup/cnblock.conf"; fi
        echo "升级前备份已保存到 $backup"
    fi
    bash "$tmp" install "$port"
}

menu() {
    [ "$(id -u)" = 0 ] || fail "请以 root 运行。"
    SSH_CONNECTION=${SSH_CONNECTION:-}
    printf '\nCNBlock 管理菜单\n'
    if [ -f "$manager" ]; then
        printf '当前版本  '
        bash "$manager" version || echo "版本未知"
    else
        echo "当前未安装"
    fi
    printf '\n  1) 安装\n  2) 升级并刷新开机服务\n  3) 卸载\n  0) 退出\n\n请选择 > '
    IFS= read -r choice || exit 1
    case "$choice" in
        1)
            [ ! -f "$manager" ] || fail "已安装，请选择 2 升级。"
            deploy
            ;;
        2)
            [ -f "$manager" ] || fail "尚未安装，请选择 1。"
            deploy
            ;;
        3)
            [ -f "$manager" ] || fail "尚未安装。"
            printf '将删除 CNBlock 规则、配置、缓存、服务和管理程序。输入 YES 确认卸载 > '
            IFS= read -r confirm || exit 1
            if [ "$confirm" = YES ]; then
                bash "$manager" uninstall
            else
                echo "已取消卸载。"
            fi
            ;;
        0) exit 0 ;;
        *) fail "请选择 0、1、2 或 3。" ;;
    esac
}

# A pipe may carry the script itself. Only read choices from the terminal.
if [ -t 0 ]; then menu; else menu </dev/tty; fi
