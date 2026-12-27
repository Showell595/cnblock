# CNBlock

## 一键安装、升级、卸载

在 Debian 12 / 13 或 Alpine Linux 的 root 终端复制这一行。自动使用 curl 或 wget 打开菜单。

```sh
u=https://raw.githubusercontent.com/Showell595/cnblock/main/install.sh; (s=$(curl -fsSL "$u" 2>/dev/null) || s=$(wget -qO- "$u") || exit 1; sh -c "$s")
```

| 选项 | 操作 |
| --- | --- |
| `1` 安装 | 自动安装依赖，设置 TCP 和 UDP 封锁端口，回车默认 `8888`，注册开机恢复服务 |
| `2` 升级 | 备份程序和配置到 `/root/cnblock-backup.*`，保留开关、端口和缓存，更新程序并重新加载服务 |
| `3` 卸载 | 输入 `YES` 确认后删除 CNBlock 的规则、配置、缓存、服务和程序，保留系统依赖和升级备份 |
| `0` 退出 | 不做更改 |

**不要选择 SSH 或管理面板端口。** 升级会重建规则并重置计数器。安装或升级后用 `cnblock status` 查看配置，用 `cnblock counters` 核对规则。

也可以先[查看菜单脚本](install.sh)，下载后运行 `sh install.sh`。下方保留手动安装和排查说明。

---

**CNBlock** 使用 nftables 限制来自中国大陆 IP 的入站端口访问，支持 Debian（systemd）和 Alpine Linux（OpenRC）。

它使用 **APNIC 官方 delegated 数据**自动获取中国大陆 IPv4 / IPv6 地址段，并通过 nftables Set 对指定端口进行入站封锁。

CNBlock 适合用于：

* VPS / 云服务器
* Debian 12 / 13、Alpine Linux
* Docker / Docker Compose
* Xray / VLESS / Reality
* Remnawave / RemnaNode
* Web 服务
* 游戏服务器
* 其他需要限制中国大陆来源访问的服务

---

## ✨ 特性

### 🌏 中国大陆 IP 数据

数据来源：

> APNIC 官方 delegated-apnic-latest

默认地址：

```text
https://ftp.apnic.net/stats/apnic/delegated-apnic-latest
```

自动识别：

* IPv4
* IPv6
* APNIC
* CN
* allocated
* assigned

同时会自动处理和合并重叠 CIDR，生成适用于 nftables `interval` Set 的地址集合。

---

### 🔥 指定端口封锁

CNBlock **只封锁指定端口**。

默认：

```text
8888
```

例如：

```bash
cnblock port 8443
```

修改为：

```text
8443
```

其他端口不会受到 CNBlock 规则影响。

例如：

```text
22      不影响
80      不影响
443     不影响
8443    CNBlock 处理
8888    不影响
```

---

### 🌐 IPv4 + IPv6

同时支持：

```text
IPv4
IPv6
```

分别使用：

```text
cn_ipv4
cn_ipv6
```

两个 nftables Set。

---

### 🚦 TCP + UDP

TCP 和 UDP 可以独立控制：

```bash
cnblock tcp on
cnblock tcp off

cnblock udp on
cnblock udp off
```

默认：

```text
TCP = ON
UDP = ON
```

---

### 🐳 Docker / DNAT 支持

CNBlock 同时处理：

```text
INPUT
FORWARD
```

因此除了直接访问服务器本机端口之外，也可以覆盖 Docker DNAT / 转发场景。

典型结构：

```text
Internet
   │
   ▼
服务器
   │
   ├── INPUT
   │
   └── FORWARD
          │
          ▼
       Docker
          │
          ▼
       Container
```

例如：

```text
公网 TCP 8443
       │
       ▼
Docker DNAT
       │
       ▼
容器 8443
```

CNBlock 可以在 `FORWARD` 路径上进行拦截。

---

## 🔒 安全设计

CNBlock 只操作自己的 nftables 表：

```text
inet cnblock
```

不会执行：

```bash
nft flush ruleset
```

因此不会清空服务器上其他 nftables 规则。

CNBlock 创建：

```text
inet cnblock
├── cn_ipv4
├── cn_ipv6
├── input
└── forward
```

其他 nftables 表不会被 CNBlock 修改。

---

# 📦 手动安装

请以 root 运行。首次安装默认开启 TCP 和 UDP，端口为 `8888`。如果 SSH 或管理面板正在使用该端口，请先设置其他端口，避免被拦截。重新安装保留现有 `/etc/cnblock.conf` 和 APNIC 缓存。

## 安装依赖

Alpine Linux（OpenRC，脚本需要 Bash，不能用 ash 直接执行）

```sh
apk add --no-cache bash ca-certificates curl python3 nftables flock
```

Debian 12 / 13（systemd）

```bash
apt-get update
apt-get install -y bash ca-certificates curl python3 nftables util-linux
```

## 安装或重新生成服务文件

```bash
(
    set -e
    script=$(mktemp /tmp/cnblock-install.XXXXXX)
    trap 'rm -f "$script"' EXIT
    curl -fsSL "https://raw.githubusercontent.com/Showell595/cnblock/main/cnblock.sh?$(date +%s)" -o "$script"
    bash -n "$script"
    bash "$script" install
)
```

安装程序会自动：

1. 检查 root 权限
2. 检查 nft
3. 检查 curl
4. 检查 Python 3
5. 创建 `/opt/cnblock`
6. 安装管理程序
7. 创建 nftables 表
8. 下载 APNIC 数据
9. 生成 IPv4 / IPv6 Set
10. 验证 nftables 语法
11. 应用 IP Set
12. 注册 OpenRC 或 systemd 开机服务
13. 创建 Alpine 每日任务或 systemd 定时器
14. 启动服务并检查恢复结果

管理程序：

```text
/usr/local/sbin/cnblock
```

---

# ⚙️ 默认配置

默认配置文件：

```text
/etc/cnblock.conf
```

默认内容：

```ini
ENABLED=1
PORT=8888
BLOCK_TCP=1
BLOCK_UDP=1
APNIC_URL="https://ftp.apnic.net/stats/apnic/delegated-apnic-latest"
UPDATE_INTERVAL="24h"
```

默认：

| 配置       | 默认值     |
| -------- | ------- |
| CNBlock  | ON      |
| 端口       | 8888    |
| TCP      | ON      |
| UDP      | ON      |
| IPv4     | ON      |
| IPv6     | ON      |
| APNIC 更新 | 每 24 小时 |

---

# 🛠️ 命令

## 查看状态

```bash
cnblock status
```

示例：

```text
==============================================
 CNBlock 1.2.1
==============================================
 配置开关   : ON
 封锁端口   : 8888
 TCP        : ON
 UDP        : ON
 APNIC URL  : https://ftp.apnic.net/stats/apnic/delegated-apnic-latest
 最后更新   : 2026-09-07 12:00:00 +0000
```

---

## 开启

```bash
cnblock on
```

---

## 关闭

```bash
cnblock off
```

关闭 CNBlock 后：

* 不再执行中国大陆 IP DROP
* 不删除 IP Set
* 不删除 CNBlock 表
* 不影响其他 nftables 规则

---

# 🔌 修改封锁端口

例如修改成：

```text
8443
```

执行：

```bash
cnblock port 8443
```

修改后 CNBlock 将针对：

```text
TCP 8443
UDP 8443
```

进行封锁。

---

# TCP 控制

开启：

```bash
cnblock tcp on
```

关闭：

```bash
cnblock tcp off
```

例如只封锁 UDP：

```bash
cnblock tcp off
cnblock udp on
```

---

# UDP 控制

开启：

```bash
cnblock udp on
```

关闭：

```bash
cnblock udp off
```

---

# 🔄 手动更新 APNIC IP

```bash
cnblock update
```

更新流程：

```text
下载 APNIC
    │
    ▼
解析 CN IPv4 / IPv6
    │
    ▼
合并重叠 CIDR
    │
    ▼
生成 nftables Set
    │
    ▼
nft -c 语法检查
    │
    ├── 失败 → 保留旧数据
    │
    └── 成功
          │
          ▼
       更新 Set
```

---

# ♻️ Counter 保留机制

CNBlock 1.1.2 特别设计了 IP 数据和 nftables 规则分离。

执行：

```bash
cnblock update
```

时，只更新：

```text
cn_ipv4
cn_ipv6
```

不会删除：

```text
inet cnblock
```

也不会重新创建：

```text
input chain
forward chain
```

因此正常 APNIC IP 更新不会因为重载规则而清零 DROP counter。

例如：

```text
counter packets 1250 bytes 987654
```

在正常 IP 数据更新后仍然保持。

---

# 🔢 查看 Counter

```bash
cnblock counters
```

示例：

```text
===== INPUT counters =====
tcp dport 8888 ip saddr @cn_ipv4 counter packets 123 bytes 45678 drop
tcp dport 8888 ip6 saddr @cn_ipv6 counter packets 12 bytes 3456 drop
udp dport 8888 ip saddr @cn_ipv4 counter packets 456 bytes 78901 drop
udp dport 8888 ip6 saddr @cn_ipv6 counter packets 8 bytes 1234 drop
```

同时会显示：

```text
INPUT
FORWARD
```

两个 Chain。

---

# 👀 查看完整 nftables 配置

```bash
cnblock show
```

等价于查看：

```bash
nft list table inet cnblock
```

可以看到：

* IPv4 Set
* IPv6 Set
* INPUT Chain
* FORWARD Chain
* TCP DROP
* UDP DROP
* Counter

---

# 🔃 Reload

```bash
cnblock reload
```

`reload` 用于重新根据当前配置生成规则。

例如修改：

```text
PORT
BLOCK_TCP
BLOCK_UDP
```

之后，可以重新加载规则。

与：

```bash
cnblock update
```

不同。

### update

只更新：

```text
中国大陆 IP Set
```

不会重新加载 DROP 规则。

### reload

根据当前配置重新生成：

```text
INPUT
FORWARD
```

规则。

---

# 🕐 自动更新

## Alpine Linux

安装程序创建 `/etc/periodic/daily/cnblock`，由 Alpine 默认的 root 定时任务每天运行一次。它只更新 IP 集合，不重建规则。安装程序不会擅自启用系统的其他定时任务。

```sh
rc-service crond status
run-parts --test /etc/periodic/daily
```

使用默认 BusyBox crond 且尚未启用时，执行以下命令。若已使用其他调度器，每天调用一次 `/usr/local/sbin/cnblock update` 即可。

```sh
rc-update add crond default
rc-service crond start
```

## Debian

安装后会创建：

```text
cnblock.service
cnblock-update.service
cnblock-update.timer
```

查看 Timer：

```bash
systemctl status cnblock-update.timer
```

或者：

```bash
systemctl list-timers | grep cnblock
```

---

### Debian 自动更新时间

默认：

```text
每 24 小时
```

第一次启动：

```text
OnBootSec=15min
```

同时加入：

```text
RandomizedDelaySec=30min
```

避免所有服务器在完全相同的时间同时访问 APNIC。

开机恢复由独立的 `cnblock.service` 执行。更新定时器只刷新 IP 集合，不负责重建 DROP 规则。

---

# 🚀 开机恢复

v1.2.0 包含 v1.1.2 缺少 `boot` 命令入口的修复。两种系统都通过 `cnblock boot` 按保存的开关恢复规则。

## Alpine Linux（OpenRC）

安装时把 `/etc/init.d/cnblock` 加入 default 运行级别。服务在启动时执行一次恢复，不常驻。它在已启用的 nftables 服务之后运行。无需为 CNBlock 额外启用 nftables 服务。

```sh
rc-update show default | grep cnblock
rc-service cnblock status
rc-service cnblock restart
cnblock counters
```

`restart` 会重建规则并重置计数器。用 `cnblock off` 关闭封锁，单独停止 OpenRC 服务不会清空规则。

## Debian 从 v1.1.2 升级

先确认 `/etc/cnblock.conf` 的 `PORT` 没有指向你正在使用的 SSH 管理端口。以下步骤适用于已安装原版服务的机器，在修复版 `cnblock.sh` 所在目录以 root 执行。保留现有配置和缓存，重新加载规则会重置计数器。

```bash
(
    set -e
    bash -n ./cnblock.sh
    systemctl cat cnblock.service | grep -Fx 'ExecStart=/usr/local/sbin/cnblock boot'
    backup=$(mktemp -d /root/cnblock-backup.XXXXXX)
    cp -a /usr/local/sbin/cnblock /etc/cnblock.conf "$backup/"
    echo "备份目录 $backup"
    install -m 0755 ./cnblock.sh /usr/local/sbin/cnblock
    systemctl enable cnblock.service
    systemctl restart cnblock.service
    systemctl is-active cnblock.service
    journalctl -b -u cnblock.service -n 20 --no-pager
)
```

如需回退脚本，从备份目录将 `cnblock` 复制回 `/usr/local/sbin/cnblock`。旧版仍有开机恢复缺陷。

## 恢复逻辑

`cnblock boot` 遵循配置开关。之前执行过 `cnblock off` 的机器重启后仍关闭。开启时优先恢复本地缓存，缓存缺失或验证失败才尝试下载。恢复失败会返回非零退出码，网络恢复后在 Debian 上用 `systemctl restart cnblock.service`，在 Alpine 上用 `rc-service cnblock restart` 重试。

`cnblock status` 显示配置开关。验证实际效果时，请检查 `cnblock counters` 中两条链的规则，以及 `nft list set inet cnblock cn_ipv4` 和 `nft list set inet cnblock cn_ipv6` 中的地址元素。计数器为零只代表尚未记录到匹配的流量。

systemd 服务：

```text
cnblock.service
```

启动后会：

1. 创建 `inet cnblock`
2. 恢复本地 APNIC 数据
3. 恢复 IPv4 Set
4. 恢复 IPv6 Set
5. 加载 INPUT 规则
6. 加载 FORWARD 规则

本地数据目录：

```text
/opt/cnblock/data/
```

---

# 💾 数据目录

CNBlock 数据目录：

```text
/opt/cnblock
```

主要文件：

```text
/opt/cnblock/
├── data/
│   ├── delegated-apnic-latest
│   └── last-update
└── structure.nft
```

配置：

```text
/etc/cnblock.conf
```

管理程序：

```text
/usr/local/sbin/cnblock
```

---

# 🛡️ APNIC 更新失败保护

CNBlock 不会因为一次 APNIC 网络故障而清空现有封锁数据。

如果：

```text
APNIC 下载失败
```

或者：

```text
APNIC 文件为空
```

或者：

```text
APNIC 数据异常
```

或者：

```text
IPv4 / IPv6 CIDR 解析失败
```

或者：

```text
nft -c 验证失败
```

CNBlock 会：

```text
保留最后一次正常数据
```

不会将错误数据应用到 nftables。

---

# 🧩 CIDR 合并

APNIC 数据可能包含：

```text
重复 CIDR
```

或者：

```text
存在包含关系的 CIDR
```

例如：

```text
1.2.3.0/24
1.2.3.0/25
1.2.3.128/25
```

CNBlock 使用 Python `ipaddress` 对地址进行：

```text
summarize_address_range()
collapse_addresses()
```

处理。

最终生成适合 nftables：

```text
flags interval
```

的地址集合。

这样可以减少：

* 重复地址
* 重叠地址
* nftables Set 冲突
* 不必要的规则数量

---

# 🔥 nftables 结构

CNBlock 使用：

```text
table inet cnblock
```

IPv4：

```text
set cn_ipv4
```

IPv6：

```text
set cn_ipv6
```

两个 Chain：

```text
chain input
chain forward
```

结构：

```text
inet cnblock
│
├── cn_ipv4
│
├── cn_ipv6
│
├── input
│   ├── TCP IPv4 DROP
│   ├── TCP IPv6 DROP
│   ├── UDP IPv4 DROP
│   └── UDP IPv6 DROP
│
└── forward
    ├── TCP IPv4 DROP
    ├── TCP IPv6 DROP
    ├── UDP IPv4 DROP
    └── UDP IPv6 DROP
```

规则使用：

```text
counter drop
```

因此可以统计实际拦截数量。

---

# 🐳 Docker 使用建议

如果你的服务运行在 Docker 中，例如：

```text
公网
  │
  ▼
服务器:8443
  │
  ▼
Docker DNAT
  │
  ▼
容器:8443
```

建议 CNBlock 使用：

```text
INPUT
+
FORWARD
```

这样可以覆盖：

```text
主机本地服务
```

以及：

```text
Docker 转发服务
```

---

# ⚠️ 关于端口

CNBlock 的规则匹配的是：

```text
destination port
```

也就是：

```text
dport
```

例如：

```text
cnblock port 8443
```

匹配：

```text
TCP destination port 8443
UDP destination port 8443
```

不会封锁其他目标端口。

---

# 🌐 出站流量

CNBlock **不创建 OUTPUT DROP 规则**。

因此：

```text
服务器 → Internet
```

的出站流量不会被 CNBlock 封锁。

例如服务器访问：

```text
APNIC
GitHub
Docker Registry
DNS
其他 API
```

不会因为 CNBlock 的规则而被阻止。

CNBlock 的核心目标是：

> **限制中国大陆来源的入站访问，而不是限制服务器出站访问。**

---

# 🔐 与现有 nftables 共存

CNBlock 使用独立表：

```text
inet cnblock
```

不会执行：

```bash
nft flush ruleset
```

因此可以与服务器现有的：

```text
nftables
Docker
UFW
其他 nftables table
```

共存。

不过如果服务器上存在复杂的防火墙规则，建议安装后检查：

```bash
nft list ruleset
```

确认实际规则优先级和流量路径。

---

# 🔄 更新 CNBlock 自身

查看当前版本：

```bash
cnblock version
```

或者：

```bash
cnblock --version
```

更新：

```bash
cnblock update-self
```

更新过程会：

1. 下载 GitHub 最新脚本
2. Bash 语法检查
3. 提取版本号
4. 替换 `/usr/local/sbin/cnblock`

`update-self` 只替换脚本。迁移到新的服务管理器或修复缺失的服务文件时，请重新运行安装命令。

---

# 📤 卸载

```bash
cnblock uninstall
```

卸载时只删除：

```text
inet cnblock
```

以及 CNBlock 自己的：

```text
OpenRC 服务和每日任务，或 systemd 服务和定时器
配置
数据
管理程序
```

不会执行：

```bash
nft flush ruleset
```

也不会删除其他 nftables 表。

---

# 🧪 安装后检查

安装完成后建议依次执行：

```bash
cnblock version
```

```bash
cnblock status
```

```bash
cnblock show
```

```bash
cnblock counters
```

Alpine 检查服务和定时任务：

```sh
rc-service cnblock status
rc-service crond status
run-parts --test /etc/periodic/daily
```

Debian 检查 systemd：

```bash
systemctl status cnblock.service
```

检查自动更新：

```bash
systemctl status cnblock-update.timer
```

---

# 🔍 常用排查

## 查看 CNBlock 日志

手动更新：

```bash
cnblock update
```

systemd 更新：

```bash
journalctl -u cnblock-update.service
```

Debian 开机恢复：

```bash
journalctl -u cnblock.service
```

Alpine 可运行 `rc-service cnblock restart` 查看本次恢复输出。若启用了 OpenRC 启动日志，可同时检查 `/var/log/rc.log`。

---

## 查看 nftables 表

```bash
nft list table inet cnblock
```

---

## 查看 IPv4 Set

```bash
nft list set inet cnblock cn_ipv4
```

---

## 查看 IPv6 Set

```bash
nft list set inet cnblock cn_ipv6
```

---

## 查看 INPUT

```bash
nft list chain inet cnblock input
```

---

## 查看 FORWARD

```bash
nft list chain inet cnblock forward
```

---

# ❗ 常见问题

## 1. APNIC 下载失败

执行：

```bash
curl -I https://ftp.apnic.net/stats/apnic/delegated-apnic-latest
```

如果服务器无法访问 APNIC，可以检查：

```text
DNS
网络
出口
IPv4
IPv6
代理
```

CNBlock 在更新失败时会保留原来的有效 IP 数据。

---

## 2. nftables 未安装

Alpine 缺少 nftables、Python 3 或 flock 时，请按上面的 Alpine 依赖命令安装。

Debian：

```bash
apt update
apt install -y nftables
```

然后重新安装 CNBlock。

---

## 3. Python3 未安装

```bash
apt update
apt install -y python3
```

---

## 4. 查看版本

```bash
cnblock version
```

应该显示：

```text
CNBlock 1.2.1
```

---

# 📋 完整命令速查

| 命令                    | 功能          |
| --------------------- | ----------- |
| `cnblock on`          | 开启 CNBlock  |
| `cnblock boot`        | 按保存的开关恢复地址集合和规则 |
| `cnblock off`         | 关闭 CNBlock  |
| `cnblock status`      | 查看状态        |
| `cnblock port 8443`   | 修改封锁端口      |
| `cnblock tcp on`      | 开启 TCP      |
| `cnblock tcp off`     | 关闭 TCP      |
| `cnblock udp on`      | 开启 UDP      |
| `cnblock udp off`     | 关闭 UDP      |
| `cnblock update`      | 更新 APNIC IP |
| `cnblock reload`      | 重新加载规则      |
| `cnblock counters`    | 查看 DROP 计数  |
| `cnblock show`        | 查看完整规则      |
| `cnblock update-self` | 更新 CNBlock  |
| `cnblock uninstall`   | 卸载 CNBlock  |
| `cnblock version`     | 查看版本        |

---

# 📁 文件位置

| 文件                                           | 作用            |
| -------------------------------------------- | ------------- |
| `/usr/local/sbin/cnblock`                    | CNBlock 管理程序  |
| `/etc/cnblock.conf`                          | 配置文件          |
| `/opt/cnblock/data/delegated-apnic-latest`   | APNIC 本地缓存    |
| `/opt/cnblock/data/last-update`              | 最后更新时间        |
| `/opt/cnblock/structure.nft`                 | nftables 基础结构 |
| `/etc/systemd/system/cnblock.service`        | 开机恢复服务        |
| `/etc/systemd/system/cnblock-update.service` | 更新服务          |
| `/etc/systemd/system/cnblock-update.timer`   | 自动更新 Timer    |
| `/etc/init.d/cnblock` | Alpine 开机恢复服务 |
| `/etc/periodic/daily/cnblock` | Alpine 每日更新任务 |

---

# 🏗️ 工作原理

CNBlock 的整体工作流程：

```text
                 APNIC
                   │
                   ▼
       delegated-apnic-latest
                   │
                   ▼
              Python 解析
                   │
          ┌────────┴────────┐
          │                 │
        IPv4              IPv6
          │                 │
          ▼                 ▼
    CIDR 合并/去重     CIDR 合并/去重
          │                 │
          ▼                 ▼
       cn_ipv4           cn_ipv6
          │                 │
          └────────┬────────┘
                   │
                   ▼
             nftables Set
                   │
          ┌────────┴────────┐
          │                 │
        INPUT            FORWARD
          │                 │
          └────────┬────────┘
                   │
                   ▼
             TCP / UDP
                   │
                   ▼
                  DROP
```

---

# 🧠 设计原则

CNBlock 遵循以下原则：

### 1. 最小影响

只处理：

```text
指定目标端口
```

不会封锁其他端口。

### 2. 只处理入站

不创建：

```text
OUTPUT DROP
```

不会限制服务器正常出站。

### 3. IPv4 / IPv6 同时支持

避免只封 IPv4 而 IPv6 仍然可以访问的问题。

### 4. Docker 兼容

同时处理：

```text
INPUT
FORWARD
```

覆盖 Docker DNAT / 转发场景。

### 5. 数据安全

APNIC 数据更新失败：

```text
保留旧数据
```

新数据验证失败：

```text
不应用
```

### 6. Counter 持久

正常：

```bash
cnblock update
```

只更新 Set，不重建规则。

因此：

```text
DROP counter
```

不会因为每日 IP 更新而被清零。

### 7. 不影响其他防火墙

CNBlock 只使用：

```text
inet cnblock
```

不会：

```bash
nft flush ruleset
```

---

# 📜 License

MIT License

Copyright (c) 2026 Showell595

---

# ⭐ 项目

GitHub：

`Showell595/cnblock`

当前版本：

```text
1.2.1
```

CNBlock 是一个轻量级、独立、面向 nftables 的中国大陆 IP 入站端口封锁工具。

如果这个项目对你有帮助，欢迎给项目一个 ⭐。
