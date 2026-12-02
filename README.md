# lxc-singbox (`lsb`)

面向 **65MB – 512MB 低配 NAT / LXC 容器** 与 **独立内核 KVM / 物理机 VPS** 打造的极致轻量多租户 `sing-box` 节点合租管理脚本。  
原生兼容 **Debian / Ubuntu (`systemd` + `apt`)** 与 **Alpine Linux (`OpenRC` + `apk` + `BusyBox` + `musl`)**，零常驻面板进程，自动识别 LXC 与 KVM 虚拟化环境并自适应调优。

---

## 核心特性

- **极致轻量 & LXC / KVM 自适应调优**
  - **0 MB 管理面常驻内存**：无 Web 面板、无 Python、无 Node、无 Caddy/Nginx、无数据库守护进程。
  - **虚拟化与内存四档自适应**：自动区分 **LXC/Docker 容器** 与 **KVM/Xen/物理机**，读取 cgroup 真实内存上限，动态写入 `GOMEMLIMIT` / `GOGC` / `GOMAXPROCS` / `LimitNOFILE`（LXC 防 OOM，1GB+ KVM 释放全性能）。
  - **自适应网络优化（含 BBR + FQ 探测）**：LXC 下温和探测宿主机 `bbr` 支持与保守缓冲（只读自动跳过，绝不爆内存）；KVM / 独立内核下自动加载 `tcp_bbr`/`sch_fq` 开启 BBR+FQ，并按内存放开高吞吐 QUIC/TCP 缓冲与连接队列；自动提示 `ufw`/`firewalld` 端口放行。
  - **零 GeoIP 进程内存占用**：代理内核不加载 30MB+ 的 `geoip.dat`/`geosite.dat`，全部 IP 拦截与计费下沉至内核态 `nftables`（仅 ~2MB 内核内存）。
  - **Alpine 原生一等支持**：优先拉取 `sing-box` 官方 `-musl` 二进制，完整适配 BusyBox `ash` 与 OpenRC `supervise-daemon`。
- **7 大主流加密协议（交互选择时附中文特点与端口映射提示）**
  - `VLESS-Reality`（内置中国大陆可访问 Top-10 优选 SNI 延迟实测）、`Shadowsocks`（含经典 AEAD 及新一代 `2022-blake3-aes-256-gcm` 等全 6 种加密，完全兼容 SIP022）、`Hysteria2`、`TUIC v5`、`AnyTLS`、`Trojan`、`SOCKS5`
  - **首次启动配置向导**：引导一步步录入本机备注名、公网地址、可用端口映射数、总流量、总带宽、月结重置日、纯落地防护与 LXC 温和网络优化；后续创建节点自动提示剩余未分配流量与剩余端口映射数。
  - 自动分配高位随机端口（`20000–59999`），同时支持设置 **外网 NAT 映射端口** 与自定义 **公网 IP / DDNS 域名**。
- **3x-ui 风格极简多租户节点全生命周期管理（1 节点 = 1 租户）**
  - **紧凑编号 & 隐私隔离**：节点采用 `n01`、`n02`... 紧凑编号（支持输 `1` 快捷选中），每个节点拥有独立的 **仅本机可见备注**（`chmod 600` 存于本地数据库），对外分享链接仅包含脱敏对外名称，绝不泄露租户私密备注。
  - **精准流量监控与计费**：内核态 `nftables` 命名 `counter` + `quota`（限速 → 配额 → 计数顺序确保超限丢包绝不误计费），支持 **双向/仅出站计费**、**计费倍率**、**每月自动重置日**、**重启流量快照持久化** 与超量自动断流。
  - **多维限控**：支持每条协议独立设置 **速率上限 (Mbps)**、**最大并发连接数**、**单节点独立最大同时在线 IP 数（0ms 内核实时限流 + 在线 IP 实时查看）**、**到期日（`YYYY-MM-DD` 或 `+N` 天，独立列表展示）**，续期/清零流量自动恢复节点。
  - **清晰的超售与分配看板**：可填写本机月套餐参考值，直观展示名义超售率与各节点实时消耗占比（纯统计展示，不设强行熔断总闸）。
  - **纯净分享链接 + 按需独立二维码**：默认只输出标准客户端链接（`vless://` 等）；二维码放在单独菜单选项中按需生成。
- **纯落地节点防护（屏蔽中国 IP 直连）**
  - **黑名单模式**：多源拉取并严格校验中国大陆 IPv4 + IPv6 地址库，仅针对托管代理端口丢弃国内直连流量，**自动保护 SSH 端口防误锁**，支持自定义中转机/管理员白名单 IP。
  - **纯中转白名单模式**：仅允许白名单内的中转机 IP 连接代理端口，其余全球扫描流量一律丢弃。
  - **出站防滥用**：基于专属低权限系统用户 `lsb`（最小权限 `CAP_NET_BIND_SERVICE`），零内存屏蔽域名解析后内网 SSRF、SMTP 发信（25/465/587）及可选禁止回国出站。
  - **权限自动探测与优雅降级**：自动探测容器 `nftables` 各项内核特性（仅原子操作自有 `table inet lsb`，绝不触碰宿主机其他防火墙表），受限 LXC 自动降级为 `iptables`/`ip6tables` 或纯代理模式。
- **完善运维、换鸡迁移与洁癖级卸载**
  - 内置内核状态/日志监控、启停重启、原子检查更新（失败自动回滚）、脚本自更新。
  - **一键备份与换鸡迁移**：打包用户账本、本机备注、当前累计流量与证书，新机器一键恢复并更新公网 IP。
  - **精准追踪自动安装的依赖**：安装记录自动写入 `.installed_pkgs`，彻底卸载时提供 **双重二次确认**，可干净清理包括 `jq`/`nftables`/`qrencode` 在内的全部自动安装依赖与系统环境。

---

## 一键安装

使用 `curl`：

```sh
curl -fsSL https://raw.githubusercontent.com/bingobango0503/lxc-singbox/main/install.sh | sh
```

或使用 `wget`（Alpine 裸机自带 BusyBox `wget` 即可运行）：

```sh
wget -qO- https://raw.githubusercontent.com/bingobango0503/lxc-singbox/main/install.sh | sh
```

安装完成后，直接输入快捷命令即可呼出交互式菜单：

```sh
lsb
```

---

## 内存自适应档位说明

| 实际可用内存 (cgroup / RAM) | 档位 | `GOMEMLIMIT` | `GOGC` | `GOMAXPROCS` | 默认日志级别 |
|---|---|---|---|---|---|
| `≤ 96 MB`（如 65MB LXC） | `ultra`（极限档） | `32–48 MiB`（~55%） | `20` | `1` | `disabled` |
| `97 – 256 MB` | `standard`（标准档） | 可用内存 ~58% | `30` | `2` | `error` |
| `257 – 768 MB`（如 512MB） | `comfort`（充裕档） | 可用内存 ~65%（上限 480MiB） | `50` | 自动 | `error` |
| `> 768 MB`（1GB+ KVM / 独服） | `performance`（高性能档） | 可用内存 ~70%（上限 1024MiB） | `100` | 自动 | `error` |

---

## 支持协议一览

| 协议 | 传输 | 典型特点 |
|---|---|---|
| **VLESS-Reality** | TCP | 免域名免证书，伪装知名大站 TLS 握手，抗封锁最强、通用性最好（推荐首选） |
| **Shadowsocks 2022** | TCP+UDP | 极简轻量 BLAKE3 加密，CPU/内存占用极低，适合 65MB 极低配与中转拉流 |
| **Hysteria2** | UDP (QUIC) | 暴力抗高丢包与晚高峰拥堵，支持协议原生上下行限速 |
| **TUIC v5** | UDP (QUIC) | QUIC + BBR 拥塞控制，低延迟多路复用，体验顺滑 |
| **AnyTLS** | TCP | `sing-box ≥1.12` 新一代抗特征 TLS 隧道，内置填充混淆防主动探测 |
| **Trojan** | TCP (TLS) | 经典伪装 HTTPS 协议，全平台客户端兼容稳定 |
| **SOCKS5** | TCP+UDP | 账号密码鉴权转发，零加密开销，专供海外中转机链式拉流 |

---

## 目录结构（运行态）

```text
/usr/local/bin/lsb                     # 快捷命令入口
/usr/local/lib/lxc-singbox/            # 模块化 POSIX sh 脚本与 sing-box 二进制
/etc/lxc-singbox/
├── db.json                            # 用户/节点/本机备注/流量配额数据库 (chmod 600)
├── config.json                        # 自动生成的 sing-box 配置文件
├── cert/                              # 共享自签 TLS 证书 (self.cer / self.key)
├── geo/                               # 中国大陆 IPv4 + IPv6 地址库 (cn_v4.txt / cn_v6.txt)
├── nft/ruleset.nft                    # 独立 table inet lsb 防火墙规则
├── .installed_pkgs                    # 脚本自动安装的依赖包清单（用于彻底卸载清理）
└── backups/                           # 本地打包备份目录
/var/log/lxc-singbox/sing-box.log      # 自动截断上限（2MB）的运行日志
```

---

## 常见问题

1. **NAT 机器的端口怎么填？**  
   创建节点时脚本会自动随机分配一个 `20000–59999` 之间的容器内网端口；如果商家后台面板将宿主机外网端口 `12345` 映射到容器内网 `34567`，只需在提示「外网 NAT 映射端口」时填入 `12345` 即可，生成的分享链接会自动使用外网端口。
2. **开启「屏蔽中国 IP 直连」会把我自己的 SSH 锁死吗？**  
   不会。防火墙规则严格限定在 `lsb` 管理的代理端口上，且会自动读取 `/etc/ssh/sshd_config` 与当前 SSH 连接端口并在入站链最顶部放行；同时你还可以把自己的跳板机或中转机 IP 加入白名单。
3. **部分低价非特权 LXC 没有 `nftables` 权限怎么办？**  
   脚本启动时会自动逐项探测内核能力：若无 `nftables` 自动降级 `iptables`；若彻底无 `CAP_NET_ADMIN` 权限，则降级为纯代理模式（节点部署、到期自动停用、Hysteria2 原生限速、双备注隔离与备份迁移均可正常使用，不会报错中断）。
4. **如何干净卸载？**  
   运行 `lsb` → `6. 内核与脚本维护` → `9. 彻底卸载脚本及全部环境`。脚本采用双重确认机制，并会单独展示由脚本自动安装的依赖包清单供你二次确认是否一并清理。

---

## License

[MIT](LICENSE)
