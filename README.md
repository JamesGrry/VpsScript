# VPS 初始化与测速

适用于以 systemd 启动的 Ubuntu / Debian 新 VPS。默认安装 UFW、Fail2ban 和 curl，并配置 SSH、VLESS、HY2 所需的主机防火墙。云厂商控制台和 Xboard-Node 的部署仍由你管理。

## 初始化

```bash
sudo bash ./vps-init.sh setup
sudo bash ./vps-init.sh setup --ssh-port 2222
sudo bash ./vps-init.sh setup --interactive
```

向导逐项询问 SSH、VLESS、HY2 和跳跃端口段。回车保留默认值，输入 `off` 跳过可选服务或跳跃端口段。也可额外输入 `80/tcp,8443/tcp,30000/udp`，只开放实际需要的端口。

```bash
# 预览端口计划，无需 sudo
bash ./vps-init.sh setup --dry-run --ssh-port 2222 --vless-port 31154 \
  --hy2-port 41155 --hop-range 30000-30100 --allow 8443/tcp

# 只配置 SSH 和两个自定义端口
sudo bash ./vps-init.sh setup --vless-port off --hy2-port off \
  --allow 443/tcp --allow 8443/udp
```

纯初始化会在一次运行中配置系统软件包、主机防火墙、规则持久化和 Fail2ban。加上 `--bench` 后会继续执行已选的测速模块。

| 服务或用途 | 云防火墙入站 | VPS 主机 |
| --- | --- | --- |
| SSH | TCP 22 或实际 SSH 端口，建议限管理 IP | 允许参数指定及检测到的 SSH 端口 |
| VLESS | TCP 51154 | 允许 TCP 51154 |
| HY2 直连 | UDP 51155 | 允许 UDP 51155 |
| HY2 端口段 | UDP 20000–20100 | IPv4 转发至 UDP 51155 |

表中列出默认值。自定义时以脚本显示的端口计划为准，并同步修改云防火墙。使用 HY2 端口段时，Xboard 的连接端口填所选端口段，服务端口填所选 HY2 UDP 端口。端口段转发目前走 IPv4。

`--ssh-port` 同时配置防火墙和 Fail2ban。若要把 SSH 服务从 22 迁到 2222，请另外配置 sshd 或系统的 SSH socket，并先从另一个终端确认新端口可登录。初始化会保留检测到的当前 SSH 监听端口，重复执行也会保留现有 UFW 放行项。

适用默认模式的 VPS 由 UFW 持久化入站规则。脚本安装独立的 `vps-init-firewall.service`，开机只恢复此脚本所需的 IPv4 转发规则，重复执行会先检查规则是否存在。若外部工具重置了 NAT 表，可执行 `sudo systemctl restart vps-init-firewall.service` 重新应用。

安装以新增规则为主。旧服务器更换端口时，`off` 会跳过此次添加，已有运行时规则仍由你审核和移除。如有指向不同端口的重叠 IPv4 UDP REDIRECT，脚本会在安装前提示冲突。

### 已有原生防火墙的 OCI 镜像

如果 OCI 镜像已有原生 IPv4 INPUT 拒绝规则且 UFW 未启用，沿用镜像原有防火墙。

```bash
sudo bash ./vps-init.sh setup --firewall iptables
```

这个模式用同一个 systemd 服务在开机时添加所需 IPv4 入站及转发规则。已存在的 OCI 基础规则继续由原有组件负责恢复。脚本安装 UFW，但在该模式下由原生 iptables 管理入站。脚本遇到 firewalld 或 nftables 服务时会退出，避免覆盖其他防火墙。

安装过程使用 apt 的非交互模式，并请求 needrestart 仅列出待重启服务。内核升级可在维护窗口安排重启。

## 选测网络、IP、硬件、路由及 BGP

```bash
bash ./vps-init.sh bench
bash ./vps-init.sh bench --bench network
bash ./vps-init.sh bench --bench network,ip
bash ./vps-init.sh bench --bench quality4,quality6,trace4,trace6,bgp4,bgp6
bash ./vps-init.sh bench --bench all
sudo bash ./vps-init.sh setup --bench menu
```

菜单接受单选、逗号组合或 `a` 全选。例如 `1,2` 表示网络及 IP 质量。网络、IP、硬件使用 Check.Place 的 `-N`、`-I`、`-H`。IPv4/IPv6 质量、路由、BGP/ASN 使用 DigVPS 的 `--modules`。IPv6 项目依赖 VPS 具备可用的 IPv6。测速会访问第三方并可能消耗流量。

从普通账号直接测速即可。通过 sudo 初始化并测速时，测速进程降权到调用者。若直接以 root 登录，可通过 `--bench-user ubuntu` 指定机器上已有的普通账号，或者先初始化、随后切换普通账号测速。

## 发布到 GitHub 后一行执行

GitHub 文件页的 Raw 按钮可获得脚本原文的 HTTPS 地址。把本目录的脚本、文档和 Git 配置文件放到仓库根目录。下面以 `JamesGrry/VpsScript` 的 `main` 为例，上传本版后便可使用新参数。

```bash
curl -fsSL 'https://raw.githubusercontent.com/JamesGrry/VpsScript/main/vps-init.sh' -o vps-init.sh && sudo bash ./vps-init.sh setup --interactive
```

长期使用的启动命令，建议把地址里的 `main` 换成审查过的完整提交 SHA。也可发布 Release 标签方便找版本。将自有短域名指向静态脚本，或用 HTTPS 302 跳转到 Raw 地址，就能提供类似 Check.Place 的短链接。

只运行无特权的测速时，可在 Bash 终端使用进程替换。

```bash
bash <(curl -fsSL 'https://raw.githubusercontent.com/JamesGrry/VpsScript/main/vps-init.sh') bench --bench network
```

通用端口默认值、规则和脚本可公开。真实的服务器 IP/域名清单、订阅链接、用户 UUID、Reality 私钥、HY2 密码、云 API Token、SSH 私钥、测速结果和日志请放在独立的私有目录。仓库公开时也应检查旧提交。如凭据曾被推送，先轮换凭据，再处理 Git 历史。附带的 `.gitignore` 仅用于减少后续误加，已有跟踪文件和历史需要另外处理。若仓库设为 Private，在服务器上用 GitHub 认证获取文件，避免把令牌写入下载 URL 或脚本。

## 验证

```bash
sudo systemctl is-enabled vps-init-firewall.service
sudo iptables -t nat -vnL PREROUTING --line-numbers
sudo fail2ban-client status sshd
sudo ufw status verbose
```

安装并配置 Xboard-Node 后检查服务监听。

```bash
sudo ss -lntp 'sport = :51154'
sudo ss -lunp 'sport = :51155'
```

原生 iptables 模式用 `sudo iptables -vnL INPUT --line-numbers` 查看入站规则。再用订阅客户端分别验证固定端口及端口段的 HY2 连接。
