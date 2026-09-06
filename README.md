# CNBlock

> 使用 nftables 阻止中国大陆 IP 访问指定服务器端口。
> 支持 IPv4 / IPv6、TCP / UDP、Docker / 转发流量，并提供自动更新和 systemd 开机恢复。

**Current Version: `1.1.0`**

---

## ✨ 特性

* 🇨🇳 自动获取 APNIC 中国大陆 IP 段
* IPv4 支持
* IPv6 支持
* TCP 支持
* UDP 支持
* INPUT 流量支持
* FORWARD 流量支持
* 支持 Docker / 容器转发场景
* 只封锁指定端口
* 不影响其他端口
* 不影响服务器主动访问外网
* 不执行 `nft flush ruleset`
* 不修改其他 nftables 表
* systemd 开机自动恢复
* 每 24 小时自动更新 IP 数据
* 支持手动立即更新
* 支持 TCP / UDP 独立开关
* 支持在线自更新
* 支持查看 DROP counter
* 支持安全卸载

---

# 📦 安装

## 默认封锁 8888 端口

```bash
curl -fsSL https://raw.githubusercontent.com/Showell595/cnblock/main/cnblock.sh | bash
```

或者：

```bash
wget -qO- https://raw.githubusercontent.com/Showell595/cnblock/main/cnblock.sh | bash
```

默认配置：

```text
端口：8888
TCP：开启
UDP：开启
IPv4：开启
IPv6：开启
```

---

# 🚀 指定端口安装

例如封锁 `8443`：

```bash
curl -fsSL https://raw.githubusercontent.com/Showell595/cnblock/main/cnblock.sh | bash -s -- --port 8443
```

例如你的 Xray / VLESS Reality 使用：

```text
8443
```

则可以直接：

```bash
curl -fsSL https://raw.githubusercontent.com/Showell595/cnblock/main/cnblock.sh | bash -s -- --port 8443
```

---

# ⚙️ 工作原理

CNBlock 使用 nftables 创建独立的：

```text
inet cnblock
```

结构：

```text
inet
└── cnblock
    ├── cn_ipv4
    ├── cn_ipv6
    ├── input
    │   └── DROP CN → 指定端口
    │
    └── forward
        └── DROP CN → 指定端口
```

核心逻辑：

```text
中国大陆 IPv4
       │
       ├── 指定 TCP 端口 → DROP
       │
       └── 指定 UDP 端口 → DROP


中国大陆 IPv6
       │
       ├── 指定 TCP 端口 → DROP
       │
       └── 指定 UDP 端口 → DROP
```

其他流量保持正常。

---

# 🔥 只封指定端口

例如：

```bash
cnblock port 8888
```

那么：

```text
CN → TCP 8888    ❌
CN → UDP 8888    ❌

CN → TCP 22      ✅
CN → TCP 80      ✅
CN → TCP 443     ✅
CN → TCP 8443    ✅

美国 → TCP 8888   ✅
日本 → TCP 8888   ✅
香港 → TCP 8888   ✅
```

CNBlock 不会把整台服务器变成“中国 IP 全封”。

---

# 🌐 不影响服务器出站

CNBlock 只针对：

```text
INPUT
FORWARD
```

不会创建：

```text
OUTPUT DROP
```

因此服务器主动访问外部网络不受影响。

例如：

```text
服务器 → GitHub       ✅
服务器 → Docker Hub   ✅
服务器 → APNIC        ✅
服务器 → Google       ✅
服务器 → 其他服务器   ✅
```

---

# 🐳 Docker 支持

CNBlock 同时处理：

```text
INPUT
FORWARD
```

因此对于 Docker 端口映射场景也可以生效。

例如：

```text
Internet
   │
   ▼
服务器:8888
   │
   ▼
Docker Container:8888
```

中国大陆 IP：

```text
CN → 服务器:8888
          ↓
       CNBlock
          ↓
        DROP
```

其他地区：

```text
US / JP / SG / HK
        ↓
    服务器:8888
        ↓
      Docker
        ↓
       服务
```

---

# 🔄 1.1 最大改进：动态 IP Set

CNBlock 1.1 与早期版本最大的区别，是中国大陆 IP 数据和防火墙规则进行了分离。

规则结构：

```text
cnblock
├── cn_ipv4
├── cn_ipv6
├── input
└── forward
```

每天更新 IP 时：

```text
旧 IP Set
   ↓
flush set
   ↓
添加最新 APNIC IP
```

而不是：

```text
删除整个 cnblock
        ↓
重新创建 table
        ↓
重新创建 chain
        ↓
重新创建 rule
```

因此正常执行：

```bash
cnblock update
```

时，不需要重新创建 DROP 规则。

---

# 📊 Counter

CNBlock 的 DROP 规则带有 counter。

查看：

```bash
cnblock counters
```

示例：

```text
chain input {
    ip saddr @cn_ipv4 tcp dport 8888 counter packets 12345 bytes 9876543 drop
    ip6 saddr @cn_ipv6 tcp dport 8888 counter packets 123 bytes 45678 drop
}
```

可以通过 counter 观察：

```text
是否有中国大陆 IP 命中
命中了多少数据包
命中了多少流量
```

---

# 🛠️ 管理命令

## 查看状态

```bash
cnblock status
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

关闭后：

```text
中国大陆 IP 不再被 CNBlock 拦截
```

其他 nftables 规则不会被删除。

---

# 🔌 修改端口

例如修改成：

```text
8443
```

执行：

```bash
cnblock port 8443
```

查看：

```bash
cnblock status
```

---

# TCP

开启 TCP：

```bash
cnblock tcp on
```

关闭 TCP：

```bash
cnblock tcp off
```

例如：

```text
TCP 8888 → DROP
UDP 8888 → 正常
```

可以：

```bash
cnblock tcp on
cnblock udp off
```

---

# UDP

开启 UDP：

```bash
cnblock udp on
```

关闭 UDP：

```bash
cnblock udp off
```

---

# 🔄 手动更新

立即从 APNIC 获取最新中国大陆 IP：

```bash
cnblock update
```

更新内容：

```text
APNIC
 ↓
IPv4 CIDR
IPv6 CIDR
 ↓
nftables set
```

---

# ♻️ 重新加载

```bash
cnblock reload
```

用于：

```text
规则异常
修改配置
nftables 重启后
```

重新加载 CNBlock。

---

# 👀 查看完整 nftables 规则

```bash
cnblock show
```

或者：

```bash
nft list table inet cnblock
```

---

# 📈 查看 Counter

```bash
cnblock counters
```

---

# 🕐 自动更新

安装完成后会创建：

```text
cnblock-update.timer
```

默认：

```text
启动后约 15 分钟
        ↓
首次自动检查
        ↓
每 24 小时
        ↓
更新一次 APNIC
```

查看：

```bash
systemctl status cnblock-update.timer
```

查看下一次更新时间：

```bash
systemctl list-timers cnblock-update.timer
```

---

# 🔧 systemd

CNBlock 使用：

```text
cnblock.service
cnblock-update.service
cnblock-update.timer
```

开机时：

```text
系统启动
   ↓
network-online
   ↓
CNBlock
   ↓
恢复 nftables
```

---

# 📁 文件结构

安装完成后：

```text
/etc/cnblock.conf
```

配置文件。

```text
/opt/cnblock/
├── data/
│   └── delegated-apnic-latest
├── structure.nft
├── elements.nft
├── update.sh
└── last-update
```

管理程序：

```text
/usr/local/sbin/cnblock
```

---

# ⚙️ 配置文件

配置：

```bash
cat /etc/cnblock.conf
```

默认：

```ini
ENABLED=1
PORT=8888
BLOCK_TCP=1
BLOCK_UDP=1

APNIC_URL="https://ftp.apnic.net/stats/apnic/delegated-apnic-latest"

UPDATE_INTERVAL="24h"
```

---

# 🔐 安全设计

CNBlock 不执行：

```bash
nft flush ruleset
```

因此不会主动清空：

```text
Docker
UFW
其他 nftables
Remnawave
Xray
系统防火墙
```

CNBlock 只操作：

```text
inet cnblock
```

例如：

```text
inet docker
inet filter
inet nat
inet cnblock
```

CNBlock 只管理：

```text
inet cnblock
```

---

# ⚠️ 注意事项

## 1. 不要手动删除 CNBlock table

不建议直接：

```bash
nft delete table inet cnblock
```

如果误删，可以：

```bash
cnblock reload
```

恢复。

---

## 2. nftables 重启

如果手动执行：

```bash
systemctl restart nftables
```

可能会导致系统 nftables 规则重新加载。

如果 CNBlock 没有自动恢复：

```bash
cnblock reload
```

即可。

---

## 3. APNIC 数据

CNBlock 默认使用：

```text
APNIC delegated-apnic-latest
```

作为中国大陆 IP 数据来源。

IP 数据会随着 APNIC 数据库变化而更新。

---

# 🧪 推荐测试方法

假设：

```text
CNBlock Port = 8888
```

查看：

```bash
cnblock status
```

确认：

```text
启用状态 : 1
封锁端口 : 8888
TCP      : 1
UDP      : 1
```

然后：

```bash
cnblock show
```

确认存在：

```text
cn_ipv4
cn_ipv6
```

以及：

```text
tcp dport 8888 counter drop
udp dport 8888 counter drop
```

最后：

```bash
cnblock counters
```

观察命中数量。

---

# 🔄 更新 CNBlock

查看当前版本：

```bash
cnblock version
```

从 GitHub 更新：

```bash
cnblock update-self
```

更新过程：

```text
GitHub
   ↓
下载最新 cnblock.sh
   ↓
bash -n 语法检查
   ↓
检查通过
   ↓
替换 /usr/local/sbin/cnblock
   ↓
重新安装 systemd
   ↓
保留现有配置
```

---

# 🗑️ 卸载

执行：

```bash
cnblock uninstall
```

卸载内容：

```text
inet cnblock
/etc/cnblock.conf
/opt/cnblock
/usr/local/sbin/cnblock
systemd service
systemd timer
```

不会主动删除其他 nftables 规则。

---

# 🧩 适用场景

CNBlock 特别适合：

### Xray / VLESS

例如：

```text
8443
```

只希望：

```text
中国大陆 → 8443 ❌
海外 → 8443 ✅
```

---

### Web 服务

例如：

```text
8888
```

希望：

```text
CN → 8888 ❌
海外 → 8888 ✅
```

---

### Docker 服务

例如：

```text
公网
 ↓
服务器:8888
 ↓
Docker
```

可以通过 FORWARD 规则阻止中国大陆来源。

---

# 📌 典型部署

例如服务器：

```text
Debian 13
        │
        ├── Docker
        │
        ├── Remnawave
        │
        ├── Xray
        │
        └── CNBlock
              │
              └── 8443
```

执行：

```bash
curl -fsSL https://raw.githubusercontent.com/Showell595/cnblock/main/cnblock.sh | bash -s -- --port 8443
```

最终：

```text
中国大陆
   │
   ▼
服务器:8443
   │
   ▼
CNBlock
   │
   └── DROP


海外
   │
   ▼
服务器:8443
   │
   ▼
Xray / 服务
```

---

# 📜 License

MIT License

---

# ⭐ GitHub

项目地址：

`https://github.com/Showell595/cnblock`

一键安装：

```bash
curl -fsSL https://raw.githubusercontent.com/Showell595/cnblock/main/cnblock.sh | bash
```

指定端口：

```bash
curl -fsSL https://raw.githubusercontent.com/Showell595/cnblock/main/cnblock.sh | bash -s -- --port 8443
```

---

## CNBlock 1.1

**简单、独立、可控。**

只封锁指定端口的中国大陆来源 IP，不影响其他端口，也不主动限制服务器出站流量。
