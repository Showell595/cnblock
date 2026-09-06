# CNBlock

<p align="center">

**基于 nftables 的中国大陆 IP 入站端口封锁工具**

针对 Debian / Linux 服务器，使用 APNIC 分配数据自动获取中国大陆 IPv4 / IPv6 网段，并通过 nftables 对指定端口进行入站封锁。

</p>

---

## ✨ 特性

* 🚀 一键安装
* 🇨🇳 自动获取中国大陆 IPv4 / IPv6 网段
* 🧱 基于 nftables 实现
* 🎯 只封锁指定端口，不影响其他端口
* 🔄 自动更新中国大陆 IP 段
* 🔌 支持开启 / 关闭封锁
* 🔢 支持随时修改封锁端口
* 🌐 支持 IPv4 + IPv6
* 🔀 支持 TCP / UDP 独立控制
* 🐳 支持本机服务和 Docker 转发流量
* 📊 支持查看封锁计数器
* 💾 使用 systemd timer 自动更新
* 🧩 使用独立的 `inet cnblock` nftables 表
* 🛡️ 不会执行 `nft flush ruleset`，不会主动清除其他 nftables / Docker 规则
* 🗑️ 支持完整卸载

---

## 📦 一键安装

> 建议使用 Debian 12 / Debian 13，并使用 root 用户执行。

### curl

```bash
curl -fsSL https://raw.githubusercontent.com/Showell595/cnblock/main/cnblock.sh | bash
```

### wget

```bash
wget -qO- https://raw.githubusercontent.com/Showell595/cnblock/main/cnblock.sh | bash
```

安装完成后会自动：

1. 安装 nftables、curl、Python 3 等依赖
2. 创建 CNBlock 配置
3. 下载 APNIC IP 数据
4. 自动生成中国大陆 IPv4 / IPv6 CIDR
5. 创建 nftables 规则
6. 创建 `cnblock` 管理命令
7. 创建 systemd 自动更新任务
8. 立即启用中国大陆 IP 封锁

---

## 🚀 默认配置

默认配置：

```text
封锁状态：开启
封锁端口：8888
TCP：开启
UDP：开启
IPv4：开启
IPv6：开启
```

也就是说：

```text
中国大陆 IPv4 → TCP 8888   ❌
中国大陆 IPv4 → UDP 8888   ❌
中国大陆 IPv6 → TCP 8888   ❌
中国大陆 IPv6 → UDP 8888   ❌

海外 IPv4 / IPv6 → 8888     ✅

中国大陆 → 22               ✅
中国大陆 → 80               ✅
中国大陆 → 443              ✅
中国大陆 → 其他端口           ✅
```

服务器主动访问中国大陆不会受到影响。

---

# 🛠️ 管理命令

安装完成后可以直接使用：

```bash
cnblock
```

查看帮助。

---

## 查看状态

```bash
cnblock status
```

示例：

```text
==========================================
 CNBlock 状态
==========================================

启用状态 : 1
封锁端口 : 8888
TCP      : 1
UDP      : 1

nftables 表：
状态     : ACTIVE
```

---

## 开启封锁

```bash
cnblock on
```

---

## 关闭封锁

```bash
cnblock off
```

关闭后不会删除配置和 IP 数据，只会删除 CNBlock 自己的 nftables 表。

再次执行：

```bash
cnblock on
```

即可恢复。

---

# 🔢 修改封锁端口

例如把默认的 `8888` 修改为 `8443`：

```bash
cnblock port 8443
```

修改后会自动重新生成并加载 nftables 规则。

例如：

```text
原端口：8888
新端口：8443
```

之后：

```text
中国大陆 → 8443    ❌
中国大陆 → 8888    ✅
```

---

# 🌐 TCP / UDP 控制

## 开启 TCP 封锁

```bash
cnblock tcp on
```

## 关闭 TCP 封锁

```bash
cnblock tcp off
```

## 开启 UDP 封锁

```bash
cnblock udp on
```

## 关闭 UDP 封锁

```bash
cnblock udp off
```

例如只封 TCP：

```bash
cnblock tcp on
cnblock udp off
```

例如只封 UDP：

```bash
cnblock tcp off
cnblock udp on
```

---

# 🔄 更新中国大陆 IP

手动更新：

```bash
cnblock update
```

CNBlock 会从 APNIC 获取最新分配数据，并重新生成 IPv4 / IPv6 CIDR。

更新过程中会进行基本的数据完整性检查，避免因为数据下载异常导致错误规则被加载。

---

# ⏰ 自动更新

安装后会创建：

```text
cnblock-update.service
cnblock-update.timer
```

默认：

```text
开机约 15 分钟后执行
↓
之后每 24 小时更新一次
↓
随机增加最多 30 分钟延迟
```

查看定时器：

```bash
systemctl status cnblock-update.timer
```

或者：

```bash
systemctl list-timers | grep cnblock
```

---

# 📊 查看封锁计数

```bash
cnblock counters
```

可以查看 nftables 的 `counter`。

例如：

```text
tcp dport 8888 ip saddr @cn_ipv4 counter packets 1234 bytes 56789 drop
```

其中：

```text
packets
```

表示匹配并被封锁的数据包数量。

可以用它来判断是否真的有中国大陆 IP 尝试连接指定端口。

---

# 🔍 查看 nftables 规则

```bash
cnblock show
```

底层对应：

```bash
nft list table inet cnblock
```

---

# 🧩 与 Docker / Remnawave / Xray 配合

CNBlock 不需要修改 Xray、Remnawave 或 Docker 配置。

规则同时处理：

```text
INPUT
```

以及：

```text
FORWARD
```

因此既可以处理：

```text
Internet
   ↓
Debian
   ↓
本机服务
   ↓
8888
```

也可以处理：

```text
Internet
   ↓
Debian
   ↓
Docker DNAT
   ↓
Container:8888
```

对于 Remnawave / Xray / Docker 环境，可以直接在服务器防火墙层进行封锁。

---

# 🛡️ 安全设计

CNBlock 使用独立的 nftables 表：

```text
table inet cnblock
```

不会执行：

```bash
nft flush ruleset
```

因此不会主动清空服务器已有的 nftables 规则。

CNBlock 只管理自己的：

```text
inet cnblock
```

关闭时只删除：

```text
table inet cnblock
```

不会主动删除其他 Docker、Nginx、SSH 或服务器防火墙规则。

---

# 📁 文件位置

安装完成后主要文件：

```text
/etc/cnblock.conf
```

配置文件。

```text
/opt/cnblock/
```

CNBlock 工作目录。

```text
/opt/cnblock/update.sh
```

IP 数据更新程序。

```text
/opt/cnblock/cnblock.nft
```

生成的 nftables 规则。

```text
/opt/cnblock/data/
```

APNIC 数据文件。

```text
/usr/local/sbin/cnblock
```

管理命令。

---

# 🗑️ 卸载

执行：

```bash
cnblock uninstall
```

程序会要求确认：

```text
确定卸载？输入 YES:
```

输入：

```text
YES
```

之后会：

* 停止自动更新
* 删除 CNBlock nftables 表
* 删除 systemd service
* 删除 systemd timer
* 删除配置
* 删除工作目录
* 删除 `cnblock` 命令

不会主动修改其他 nftables / Docker 规则。

---

# 📋 常用命令速查

| 命令                  | 功能             |
| ------------------- | -------------- |
| `cnblock`           | 显示帮助           |
| `cnblock status`    | 查看状态           |
| `cnblock on`        | 开启封锁           |
| `cnblock off`       | 关闭封锁           |
| `cnblock port 8888` | 修改封锁端口         |
| `cnblock tcp on`    | 开启 TCP         |
| `cnblock tcp off`   | 关闭 TCP         |
| `cnblock udp on`    | 开启 UDP         |
| `cnblock udp off`   | 关闭 UDP         |
| `cnblock update`    | 手动更新 IP        |
| `cnblock reload`    | 重新加载规则         |
| `cnblock counters`  | 查看封锁计数         |
| `cnblock show`      | 查看 nftables 规则 |
| `cnblock uninstall` | 卸载             |

---

# ⚠️ 注意事项

### 1. 请确认服务器使用 nftables

检查：

```bash
nft --version
```

CNBlock 基于 nftables，不适用于仅使用旧版 iptables 的环境。

### 2. 首次安装建议保持 SSH 会话

虽然 CNBlock 不会执行：

```bash
nft flush ruleset
```

但防火墙修改仍然属于高风险操作。

建议首次安装时保留当前 SSH 连接。

### 3. CNBlock 是入站封锁

CNBlock 默认只匹配：

```text
INPUT
FORWARD
```

不会通过 OUTPUT 规则限制服务器主动访问中国大陆。

因此：

```text
服务器 → 中国大陆
```

不会因为 CNBlock 被阻断。

### 4. IP 地理位置不是绝对准确

IP 地址归属可能发生变化，CNBlock 使用 APNIC 分配数据生成中国大陆网段，因此实际地理位置判断仍然取决于 IP 注册和路由信息。

---

# 📜 数据来源

中国大陆 IP 数据来自 APNIC delegated statistics：

```text
https://ftp.apnic.net/stats/apnic/delegated-apnic-latest
```

CNBlock 根据其中 `CN` 的 IPv4 / IPv6 分配记录生成 nftables CIDR 集合。

---

# 📄 License

MIT License

Copyright © 2026 Showell595
