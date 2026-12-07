# VpsScript

适用于使用 systemd 的 Ubuntu / Debian VPS，一键完成基础环境、端口、防护和测速。原生测试默认启用，可按需选择完整开源质量报告。

## 1. 一键执行（推荐）

以 root 登录 VPS，直接执行。

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/JamesGrry/VpsScript/main/vps-init.sh)
```

<details>
<summary>没有 curl，或通过普通账号 sudo 执行</summary>

以下入口会自动安装缺少的 curl，确认脚本获取成功再执行。普通账号请在命令前加 `sudo`。

```bash
bash -c 'set -e; command -v curl >/dev/null || { apt-get update && DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get install -y curl ca-certificates; }; script=$(curl -fsSL --proto =https --proto-redir =https https://raw.githubusercontent.com/JamesGrry/VpsScript/main/vps-init.sh); test -n "$script"; bash -c "$script" vps-init "$@"' vps-init
```

</details>

默认自动完成：

- 识别 UFW 或常见的原生 iptables 防火墙，保留当前 SSH 管理端口。
- 安装并配置 Fail2ban，启用防火墙规则持久化和 IPv4 UDP 转发。
- 安装测速依赖，执行 IPv4/IPv6 网络质量、IP/ASN、出站路由、硬件概况及 CPU/磁盘性能测试。
- IPv6 无可用出口时提示跳过。原生测试使用系统工具和公开数据接口。

默认端口如下。

| 用途 | 协议 | 端口 |
| --- | --- | --- |
| SSH | TCP | 22，同时保留检测到的现有端口 |
| VLESS | TCP | 51154 |
| Hysteria2 | UDP | 51155 |
| IPv4 UDP 转发 | UDP | 20000–20100 → 51155 |

云厂商的安全组需另外放行实际使用的外部端口。如果主机由其他防火墙管理或已有冲突规则，脚本会提示并停止。

交互终端检测到 SSH 仅监听 22 时，会询问新的端口。回车保留 22；输入新端口会尝试配置并验证新监听，旧端口暂时保留。最后的初始化结果会显示实际监听、新端口和转发验证。

UDP 跳跃范围在 IPv4 NAT 的 PREROUTING 处理，UFW/INPUT 放行转发后的 51155。结果汇总会单独显示该范围及校验状态。

默认只在终端显示初始化进度和测速主要指标，详细日志留在 `/var/tmp`，结束时显示文件路径。

## 2. 按需选择或下载编辑

直接在上一条一键命令末尾追加参数即可。

| 追加参数 | 用途 |
| --- | --- |
| `--interactive` | 交互选择端口和测速项目，回车采用默认值 |
| `--dry-run` | 预览端口及测试计划 |
| `--bench off` 或 `--no-bench` | 仅初始化和防护 |
| `bench --bench all` | 仅执行全部原生测速 |
| `--bench all-full --bench-user root` | 初始化并执行原生及全部开源完整报告 |
| `--help` | 查看全部参数 |

也可以 [下载 vps-init.sh](https://raw.githubusercontent.com/JamesGrry/VpsScript/main/vps-init.sh) 保存到本地，使用交互菜单或者编辑脚本下部的默认配置（Default settings for a new VPS），再运行。

```bash
curl -fsSLO https://raw.githubusercontent.com/JamesGrry/VpsScript/main/vps-init.sh
sudo bash ./vps-init.sh --interactive
```

自定义示例（下载后执行）：

```bash
# SSH 2222、TCP 31154、UDP 41155、转发范围 30000–30100
sudo bash ./vps-init.sh --ssh-port 2222 --vless-port 31154 \
  --hy2-port 41155 --hop-range 30000-30100 --allow 443/tcp

# 只保留 SSH 和自定义端口
sudo bash ./vps-init.sh --vless-port off --hy2-port off --allow 443/tcp --no-bench
```

`--ssh-port` 指定 SSH 新端口，同时保留现有监听和防护；确认新端口可以独立登录后再关闭旧端口。`--ssh-port 22` 可跳过默认端口询问。`--firewall ufw` 或 `--firewall iptables` 可显式指定主机防火墙。

## 3. 测速项目

初始化后需要单独复测时，可使用 `bash ./vps-init.sh bench` 打开菜单，或指定 `--bench` 参数。多个模块以逗号分隔。

| 参数 | 功能 |
| --- | --- |
| `network` / `quality4` / `quality6` | IPv4/IPv6 延迟、丢包、HTTPS 耗时和下载速度 |
| `ip` / `bgp4` / `bgp6` | 公网 IP、反向解析、BGP 公告前缀、ASN |
| `trace4` / `trace6` | IPv4/IPv6 出站路由 |
| `hardware` | CPU、内存、磁盘、内核等信息 |
| `perf` | CPU 和磁盘性能测试 |
| `all` | 全部原生模块 |
| `all-full` | 全部原生及三个完整开源报告 |

例如：

```bash
bash ./vps-init.sh bench --bench network,ip
bash ./vps-init.sh bench --bench all
```

原生测试使用系统工具以及 [RIPEstat](https://stat.ripe.net/)、[ipify](https://www.ipify.org/) 和 Cloudflare 测试端点。性能测试使用发行版软件包中的 sysbench 和 fio。首次初始化执行完整原生测试时会自动安装这些依赖。

### 可选开源完整报告

专业 IP 风险评分、流媒体解锁、三网回程及详细性能测试可以使用对应的开源项目。

| 参数 | 开源项目 |
| --- | --- |
| `network-full` | [xykt/NetQuality](https://github.com/xykt/NetQuality) |
| `ip-full` | [xykt/IPQuality](https://github.com/xykt/IPQuality) |
| `hardware-full` | [xykt/HardwareQuality](https://github.com/xykt/HardwareQuality) |

```bash
bash ./vps-init.sh bench --bench all-full --bench-user root
```

完整报告使用固定提交并校验入口文件；部分模块还会下载依赖或安装工具。root 执行第三方报告需显式授权，也可使用普通账号。

## 4. 日常运维

新增或关闭端口、SSH、Fail2ban、UDP 转发及连接排查见 [日常运维手册](OPERATIONS.md)。
