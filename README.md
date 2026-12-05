# VpsScript

自用的 VPS 初始化和测速脚本，适用于使用 systemd 的 Ubuntu / Debian。买新机用 `setup`，只想测速用 `bench`。以后仅需加开一个端口，直接用 [日常运维手册](OPERATIONS.md) 里的单条命令。

## 新 VPS 快速开始

先确认 SSH 能登录，并在云厂商控制台保留当前 SSH 端口。将 `vps-init.sh` 上传到 VPS，或者从仓库下载。

```bash
curl -fsSL 'https://raw.githubusercontent.com/JamesGrry/VpsScript/main/vps-init.sh' -o vps-init.sh
bash -n ./vps-init.sh
bash ./vps-init.sh setup --interactive --dry-run
```

如果新机没有 `curl`，先执行 `sudo apt-get update && sudo apt-get install -y curl ca-certificates`。用向导预览时，回车保留默认值，输入 `off` 跳过可选项，额外端口可输入 `443/tcp,8443/udp`。确认端口计划后，用相同的选项正式运行。

```bash
sudo bash ./vps-init.sh setup --interactive
```

愿意直接采用默认端口时，可以合并下载和初始化。长期保留的命令可将下载地址中的 `main` 换成自己检查过的完整 Git 提交 SHA。

```bash
curl -fsSL 'https://raw.githubusercontent.com/JamesGrry/VpsScript/main/vps-init.sh' -o vps-init.sh && sudo bash ./vps-init.sh setup
```

`setup` 安装 UFW、Fail2ban、curl 等依赖，应用主机防火墙，并安装 `vps-init-firewall.service`。Fail2ban 为 SSH jail 配置 10 分钟内失败 5 次、封禁 1 小时。测速默认跳过。使用中的代理服务、云防火墙、DNS 和证书需另行配置。

## 默认端口和参数

| 用途 | 云防火墙入站 | VPS 主机 |
| --- | --- | --- |
| SSH | TCP 22 或实际 SSH 端口 | 放行指定端口以及检测到的现有 SSH 端口 |
| VLESS | TCP 51154 | 放行 TCP 51154 |
| Hysteria2（HY2）直连 | UDP 51155 | 放行 UDP 51155 |
| HY2 端口跳跃 | UDP 20000–20100 | 将 IPv4 入站转发至 UDP 51155 |

自定义端口后，云防火墙应放行客户端实际访问的端口，服务端应监听预定的服务端口。HY2 端口跳跃时，本机入站过滤看到的是转发后的 UDP 端口。固定端口直连需要在云端单独放行该端口。若使用 AAAA 记录，IPv6 直连的监听和入站规则需单独验证，脚本的跳跃转发仅覆盖 IPv4。

| 参数 | 用法 |
| --- | --- |
| `--interactive` | 逐项设置 SSH、VLESS、HY2、跳跃端口段及额外端口 |
| `--dry-run` | 打印计划中的端口，可与向导一起使用，无需 sudo |
| `--ssh-port PORT` | 设置防火墙和 Fail2ban 的 SSH 端口，sshd 监听需单独修改 |
| `--vless-port PORT\|off` | 设置 TCP 端口，或跳过放行 |
| `--hy2-port PORT\|off` | 设置 UDP 服务端口，或跳过 HY2 |
| `--hop-range START-END\|off` | 设置 IPv4 UDP 跳跃端口段，或仅使用固定端口 |
| `--allow PORT/tcp` 或 `--allow PORT/udp` | 额外放行一个端口，可重复 |
| `--firewall ufw\|iptables` | 选择主机防火墙管理方式，默认 UFW |
| `--bench MODULES\|menu` | 初始化后执行选定测速，或打开测速菜单 |
| `--bench-user USER` | 指定测速账号；原生测速支持直接在 root 下执行，完整第三方报告需显式授权或使用普通账号 |

```bash
# SSH 2222，VLESS 31154，HY2 41155，跳跃端口段 30000–30100
sudo bash ./vps-init.sh setup \
  --ssh-port 2222 --vless-port 31154 \
  --hy2-port 41155 --hop-range 30000-30100

# 保留 SSH 和两个手动指定的端口
sudo bash ./vps-init.sh setup \
  --vless-port off --hy2-port off \
  --allow 443/tcp --allow 8443/udp

# HY2 保留直连，关闭本次跳跃转发配置
sudo bash ./vps-init.sh setup --hop-range off
```

本脚本优先面向新机。旧机重跑时，已有 UFW 放行和运行中的手工转发规则会保留。`off` 只跳过此次添加。换端口或清理旧规则，参照 [日常运维手册](OPERATIONS.md)。

### 选择 UFW 或原生 iptables

通常使用默认的 UFW 模式。UFW 保存入站规则，独立的 `vps-init-firewall.service` 负责恢复脚本生成的 IPv4 UDP 转发。

部分 OCI 镜像已有原生 `iptables` 入站拒绝规则。确认 UFW 未启用、原生 IPv4 `INPUT` 末尾有拒绝规则或默认策略为 DROP 后，可沿用镜像的原生防火墙。

```bash
sudo bash ./vps-init.sh setup --firewall iptables
```

原生模式用同一个 systemd 服务保存脚本生成的 IPv4 入站和转发规则。厂商原本的基础规则由原有组件继续管理。如果发现另一套防火墙正在管理系统，脚本可能停止并提示。修改现有主机前先确认 SSH 管理路径与各规则的归属。

## 单独测速（默认使用原生工具）

```bash
bash ./vps-init.sh bench
bash ./vps-init.sh bench --bench network
bash ./vps-init.sh bench --bench network,ip
bash ./vps-init.sh bench --bench bgp4,bgp6
bash ./vps-init.sh bench --bench hardware,perf
bash ./vps-init.sh bench --bench all
sudo bash ./vps-init.sh setup --bench menu
```

| 菜单 | 参数 | 内容 |
| --- | --- | --- |
| 1 | `network` | 同时运行 IPv4 和 IPv6 基础网络质量 |
| 2 | `ip` | 同时查询 IPv4 和 IPv6 出口 IP、反向解析及 BGP 公告 |
| 3 | `hardware` | CPU、内存、磁盘、内核、运行时间和虚拟化信息 |
| 4 / 5 | `quality4` / `quality6` | 对应地址族的 ICMP 丢包、HTTPS 建连/TLS/首字节耗时和 5 MB 下载 |
| 6 / 7 | `trace4` / `trace6` | 从 VPS 到 Cloudflare DNS 的出站路由 |
| 8 / 9 | `bgp4` / `bgp6` | 对应地址族的公网出口 IP、公告前缀、起源 ASN 及 AS 名称 |
| 10 | `perf` | sysbench CPU 与 fio 磁盘性能实测（需安装这两个工具） |
| 11 / 12 / 13 | `network-full` / `ip-full` / `hardware-full` | 可选 Check.Place 对应的开源完整报告 |
| a / 0 | `all` / 跳过 | 全部原生模块 / 本次不测速 |

原生模块直接调用发行版软件包提供的工具。公网 IP 由 [ipify](https://www.ipify.org/) 返回，公告前缀与 ASN 来自 [RIPEstat API](https://stat.ripe.net/docs/data_api)。HTTP 下载使用 Cloudflare 测速端点。接口响应只作为数据解析。两个 IPv4/IPv6 下载测试合计最多约 10 MB，IPv6 无出口时会提示跳过。组合 `network,quality4` 或 `ip,bgp4` 时不会重复相同检测。

单独在未初始化的 VPS 测试时，可按需从 Ubuntu/Debian 软件源安装基础依赖。

```bash
sudo apt-get install -y curl ca-certificates iproute2 iputils-ping traceroute python3 procps util-linux
# 需要 CPU、磁盘性能实测时额外安装
sudo apt-get install -y sysbench fio
```

性能模块最多使用 4 个 CPU 线程，每次 CPU 测试运行 5 秒；磁盘样本为 `/var/tmp` 下的临时文件，最多 64 MiB，完成后清理。缺少 sysbench/fio、磁盘空间不足或临时目录位于内存文件系统时，脚本会提示相应的跳过情况。生产服务繁忙时可单独选择 `hardware`。

普通账号和直接登录的 root 均可运行原生测速。通过 `sudo` 初始化并选测时，默认使用原来的普通账号。还可通过 `--bench-user` 显式指定执行账号。

### 可选完整质量报告和第三方代码

基础探测覆盖出口、单目标网络质量、出站路由以及公开 BGP 起源信息。专业 IP 风险评分、住宅/机房属性、流媒体解锁，多运营商回程、多个测速点和完整硬件压力测试需要额外的外部数据库、测量节点或工具。需要这些详细报告时可主动选择开源模块。

```bash
bash ./vps-init.sh bench --bench ip-full
bash ./vps-init.sh bench --bench network-full,ip-full
# 已以 root 登录，显式授权执行完整外部脚本
bash ./vps-init.sh bench --bench ip-full --bench-user root
```

2026-12-05 检查了 Check.Place 的重定向和公开主脚本。三个可选入口分别固定在对应 Git 提交，并在执行前验证本项目内记录的 SHA-256。

| 可选报告 | 对应源码 |
| --- | --- |
| network-full | [xykt/NetQuality](https://github.com/xykt/NetQuality/blob/709e7670e9b2c8be7fa6cfbfb1d606c789dd5ad9/net.sh) |
| ip-full | [xykt/IPQuality](https://github.com/xykt/IPQuality/blob/625a7750e34ab10f5f70c9f806e654f6d066ad9a/ip.sh) |
| hardware-full | [xykt/HardwareQuality](https://github.com/xykt/HardwareQuality/blob/229e1934dc4681c4e2e304f25996ad85c4025f16/hardware.sh) |

这些入口为 AGPL-3.0 公开源码。完整报告可能安装依赖、调用 sudo、下载其他工具、访问外部服务或产生大量测试流量。入口校验覆盖指定的主脚本文件，无法覆盖它后续动态获取的内容。执行前可从上面的链接审查固定入口及其依赖。

完整报告包含 Unicode 延迟图表。脚本会保留当前 UTF-8 区域设置；如果当前环境不是 UTF-8，会尝试用系统自带的 `C.UTF-8` 运行报告。可通过 `locale charmap` 查看终端的字符集。

DigVPS 的公开安装入口会要求 root，下载预编译客户端和同一发布源提供的 SHA-256 清单，解包后运行客户端。核心实现未在此次检查中找到对应公开源码，原生模块已经替代其中能简单实现的部分，本项目当前不再自动下载或执行 DigVPS。

从 GitHub Raw 直接运行单个测速模块的 Bash 写法如下。

```bash
bash <(curl -fsSL 'https://raw.githubusercontent.com/JamesGrry/VpsScript/main/vps-init.sh') bench --bench network
```

## 安装后检查

```bash
sudo systemctl is-enabled vps-init-firewall.service
sudo systemctl status vps-init-firewall.service --no-pager
sudo fail2ban-client status sshd
sudo iptables -t nat -vnL PREROUTING --line-numbers
```

使用 UFW 时执行 `sudo ufw status verbose`。原生 iptables 模式执行 `sudo iptables -vnL INPUT --line-numbers`。服务部署后，用 `ss` 核对监听，再从另一台设备做 TCP 或真实 HY2 连接测试。具体命令见 [日常运维手册](OPERATIONS.md)。

## 发布与个人信息

仓库只放通用脚本、文档和 Git 配置文件。真实服务器资产清单、访问链接、密钥、密码、API Token、测速报告和日志请另存。`.gitignore` 用于减少误提交，已经进入公开历史的凭据应先轮换，再处理历史。公开仓库可通过 GitHub 文件页的 Raw 按钮获取脚本链接，也可以用 HTTPS 短域名跳转至 Raw 地址。
