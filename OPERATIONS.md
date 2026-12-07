# 日常运维手册

这些命令用于已经上线的 VPS。示例使用 SSH TCP `22`、VLESS TCP `51154`、HY2 UDP `51155` 和 IPv4 跳跃端口段 `20000–20100`。请按实际端口和防火墙模式替换。域名 `vps.example.net`、网段 `203.0.113.10/32` 均为示例。

- [新增或关闭单个端口](#新增或关闭单个端口)
- [SSH 换端口与 Fail2ban](#ssh-换端口与-fail2ban)
- [HY2 端口跳跃与持久化](#hy2-端口跳跃与持久化)
- [访问不通时先做哪项检查](#访问不通时先做哪项检查)
- [系统更新、重启和规则复核](#系统更新重启和规则复核)

## 新增或关闭单个端口

先确认这台机器用哪套主机防火墙，同时看云端入站是否已涵盖新端口。

```bash
sudo ufw status verbose
sudo iptables -S INPUT
sudo systemctl cat vps-init-firewall.service
```

`ufw inactive` 时仍要看 `iptables`。某些镜像的 `INPUT` 默认策略显示 ACCEPT，链尾仍有 `REJECT`，因此新的入站流量可能被拒绝。云防火墙和主机防火墙各自生效。

### UFW

例如加开 TCP `8443` 或 UDP `51200`，只需执行实际要开放的那一条。

```bash
sudo ufw allow 8443/tcp
sudo ufw allow 51200/udp
sudo ufw status numbered
```

UFW 会保存变更。云防火墙如使用端口白名单，也添加相同协议和目标端口。主机放行后，用 `sudo ss -lntp 'sport = :8443'` 或 `sudo ss -lunp 'sport = :51200'` 检查实际监听。

管理端口若只供自己的固定公网 IP 使用，可按来源限制。

```bash
sudo ufw allow from 203.0.113.10/32 to any port 8443 proto tcp
```

若原先已经有向所有来源开放的同端口规则，仍需单独移除那条规则才能完成收紧。关闭普通放行或来源限定放行分别用以下命令，执行前用 `ufw status numbered` 确认对应项。

```bash
sudo ufw delete allow 8443/tcp
sudo ufw delete allow from 203.0.113.10/32 to any port 8443 proto tcp
```

### 原生 iptables

适用于已有原生 IPv4 防火墙的主机。例如添加 TCP `8443`，需置于匹配它的拒绝规则之前。

```bash
sudo iptables -w -C INPUT -p tcp --dport 8443 -m comment --comment vps-manual -j ACCEPT ||
  sudo iptables -w -I INPUT 1 -p tcp --dport 8443 -m comment --comment vps-manual -j ACCEPT

sudo iptables -vnL INPUT --line-numbers
```

此规则即时生效。若也需在重启后保留，且主机已安装本项目的 `vps-init-firewall.service`，用独立的 drop-in 保存新增规则。

```bash
sudo install -d -m 0755 /etc/systemd/system/vps-init-firewall.service.d
sudoedit /etc/systemd/system/vps-init-firewall.service.d/40-local-ports.conf
```

写入以下内容。要加 UDP 端口，可另外写一条 `ExecStartPost=`，使用 `-p udp` 和对应目标端口。

```ini
[Service]
ExecStartPost=/bin/sh -ec '/usr/sbin/iptables -w -C INPUT -p tcp --dport 8443 -m comment --comment vps-manual -j ACCEPT || /usr/sbin/iptables -w -I INPUT 1 -p tcp --dport 8443 -m comment --comment vps-manual -j ACCEPT'
```

```bash
sudo systemctl daemon-reload
sudo systemctl restart vps-init-firewall.service
sudo systemctl status vps-init-firewall.service --no-pager
```

日后关闭这个端口时，在 drop-in 中移除对应项并执行 `daemon-reload`，再删除当前规则和云端放行。

```bash
sudo iptables -w -D INPUT -p tcp --dport 8443 -m comment --comment vps-manual -j ACCEPT
```

旧主机如果已经明确由 `netfilter-persistent` 独占管理整套 iptables 规则，可用 `sudo netfilter-persistent save` 保存并检查 `/etc/iptables/rules.v4`。该命令会保存整个当前规则集。在 UFW、Docker 或 Fail2ban 也在管理规则的机器上，优先将新增规则放进对应管理工具或单独的 systemd 配置。

## SSH 换端口与 Fail2ban

以下以从 TCP `22` 迁移到 `2222` 为例。保留当前 SSH 会话，准备好云控制台的备用登录方式。先在云端和主机同时放行新端口，保留旧端口。UFW 模式可执行 `sudo ufw allow 2222/tcp`，原生模式按上一节添加 IPv4 规则。

确认当前监听方式。`sshd -T` 显示配置计算结果，`ss` 显示实际监听。

初始化脚本自动启用新 SSH 端口时，可能使用 `/etc/ssh/sshd_config.d/60-vps-init-ports.conf` 或 `/etc/systemd/system/ssh.socket.d/zz-vps-init-ports.conf` 保留新旧监听。后续关闭旧端口前，应一起核对这些配置与原有 SSH 配置。

```bash
sudo /usr/sbin/sshd -T | grep '^port '
sudo ss -lntp | grep -E 'sshd|:22[[:space:]]'
systemctl is-active ssh.socket
```

- `ssh.socket` 未启用时，检查 `/etc/ssh/sshd_config` 是否包含 `Include /etc/ssh/sshd_config.d/*.conf`。若有，可用 `sudoedit /etc/ssh/sshd_config.d/90-local-ports.conf` 配置过渡端口。若无，在主配置里修改全局端口。确认没有把端口写进 `Match` 段。
- `ssh.socket` 正在运行时，先通过 `systemctl cat ssh.socket` 和 `systemctl show ssh.socket -p Listen` 查看有效监听。采用 SSH 配置生成器的系统，修改 SSH 配置后需执行 `sudo systemctl daemon-reload`，再在管理控制台重启 `ssh.socket` 并验证。如果单元显式定义了 `ListenStream`，应在 socket 的本地 drop-in 中清空旧的 `ListenStream=`，然后分别写入 `ListenStream=22` 和 `ListenStream=2222`。保留原单元对 IPv4/IPv6 和监听地址的要求。

过渡期间保留两个 `Port` 行。

```text
Port 22
Port 2222
```

修改后先检查 sshd 配置。仅在 `ssh.service` 监听的模式下用 reload 应用配置。不同系统的服务名可能是 `sshd.service`。

```bash
sudo /usr/sbin/sshd -t && sudo systemctl reload ssh.service
sudo ss -lntp 'sport = :2222'
```

在另一台设备或新终端执行 `ssh -p 2222 user@vps.example.net`，成功建立独立登录后，把 `/etc/fail2ban/jail.d/99-vps-init.local` 的 `[sshd]` 段更新为 `port = 22,2222`。过渡期结束后，将 SSH 监听和 Fail2ban 更新为仅使用 `2222`，再次确认登录，最后收紧旧端口的云端及主机规则。若旧端口来自初始化服务生成的原生规则，还要检查该端口是否会被该服务于下次开机重新放行。

```bash
sudo fail2ban-client -t
sudo systemctl restart fail2ban.service
sudo fail2ban-client status sshd
sudo journalctl -u fail2ban.service --since '30 min ago' --no-pager
```

确认自己的公网 IP 被误封时，可仅解封该地址。

```bash
sudo fail2ban-client set sshd unbanip 203.0.113.10
```

## HY2 端口跳跃与持久化

固定端口是最直接的对照项。先确认 HY2 监听正确，并从客户端用真实 HY2 连接测试固定 UDP 端口，再测跳跃端口段。服务商入站放行客户端实际访问的 UDP 端口段。主机 INPUT 链看到转发后的服务端口。

```bash
sudo ss -lunp 'sport = :51155'
sudo iptables -t nat -S PREROUTING
sudo iptables -t nat -vnL PREROUTING --line-numbers
```

脚本生成的规则由 `vps-init-firewall.service` 开机恢复。规则被外部工具清掉时可用 `sudo systemctl restart vps-init-firewall.service` 恢复，再核对计数和回包。列表中相同规则出现两次时，上面的通常先匹配，下面一条可能一直是零。清理前查看完整列表，确认编号和规则所有者。需要删除明确的第二条重复规则时，确认它仍是第 `2` 条，再执行 `sudo iptables -t nat -D PREROUTING 2`。同时核对加载它的持久化来源。

### 手工加一个新端口段

以下将额外的 IPv4 `30000–30100/udp` 转发到 `51155/udp`。先确认新范围与现有服务、转发范围无冲突，云端允许该范围，本机已允许目标 `51155/udp`。

```bash
sudo iptables -w -t nat -C PREROUTING -p udp -m addrtype --dst-type LOCAL \
  --dport 30000:30100 -m comment --comment vps-manual-hop -j REDIRECT --to-ports 51155 ||
  sudo iptables -w -t nat -I PREROUTING 1 -p udp -m addrtype --dst-type LOCAL \
    --dport 30000:30100 -m comment --comment vps-manual-hop -j REDIRECT --to-ports 51155
```

这条手工规则仅在当前运行中的规则表有效。需要开机恢复时，按前面的 drop-in 方法创建 `/etc/systemd/system/vps-init-firewall.service.d/50-local-hops.conf`，内容如下。已由初始化服务管理的范围可沿用现有配置。

```ini
[Service]
ExecStartPost=/bin/sh -ec '/usr/sbin/iptables -w -t nat -C PREROUTING -p udp -m addrtype --dst-type LOCAL --dport 30000:30100 -m comment --comment vps-manual-hop -j REDIRECT --to-ports 51155 || /usr/sbin/iptables -w -t nat -I PREROUTING 1 -p udp -m addrtype --dst-type LOCAL --dport 30000:30100 -m comment --comment vps-manual-hop -j REDIRECT --to-ports 51155'
```

运行 `sudo systemctl daemon-reload` 和 `sudo systemctl restart vps-init-firewall.service` 后，重新核对规则和客户端连接。撤销时，先从 drop-in 移除对应项并重载 systemd，再用下面的精确规则删除当前转发。

```bash
sudo iptables -w -t nat -D PREROUTING -p udp -m addrtype --dst-type LOCAL \
  --dport 30000:30100 -m comment --comment vps-manual-hop -j REDIRECT --to-ports 51155
```

## 访问不通时先做哪项检查

### TCP 端口超时

Windows 先查解析和实际连接地址。在 `Test-NetConnection` 输出里看 `RemoteAddress`、`InterfaceAlias` 和 `SourceAddress`，可判断这次连接走了 IPv4、IPv6、Wi-Fi 还是 VPN。

```powershell
Resolve-DnsName vps.example.net -Type A
Resolve-DnsName vps.example.net -Type AAAA
Test-NetConnection vps.example.net -Port 51154 -InformationLevel Detailed
```

同时在 VPS 开抓包，再触发一次测试。

```bash
sudo ss -lntp 'sport = :51154'
sudo tcpdump -ni any -nn 'tcp port 51154'
```

| 抓包结果 | 优先检查 |
| --- | --- |
| 完全没有 SYN | 解析地址、云防火墙、公网 IP 或客户端到服务器的路径 |
| SYN 到达，服务器看不到 SYN-ACK 发出 | 监听是否匹配地址族、主机 INPUT 拒绝规则与本机路由 |
| SYN-ACK 发出，服务器没收到最终 ACK | 在客户端抓包确认回包是否到达，再区分路径丢包和本机过滤 |
| 三次握手完成，但应用仍失败 | 连接所用端口、服务端日志、认证信息及 TLS 配置 |

`ss -4` 未显示而 `ss -6` 有监听时，可能是 IPv6 套接字同时接收 IPv4。可用外部 IPv4 TCP 测试确认实际行为。`PingSucceeded=False` 只能说明 ICMP 探测未成功，判断 TCP 时看 `TcpTestSucceeded`。

主机防火墙若用 ICMP 拒绝，纯 TCP 的抓包筛选会漏掉这条响应。需要核实时，把筛选条件换成 `'tcp port 51154 or icmp or icmp6'`。

### HY2 超时

保持抓包，分别执行固定端口和端口段的 HY2 测试。Windows 的 `Test-NetConnection -Port` 测的是 TCP。

```bash
sudo ss -lunp 'sport = :51155'
sudo tcpdump -ni any -nn 'udp and (port 51155 or portrange 20000-20100)'
sudo iptables -t nat -vnL PREROUTING --line-numbers
```

固定端口能通、跳跃端口段失败时，检查云端 UDP 范围、客户端实际目的端口、NAT 和本机目标端口规则。两个都失败时，先确认实际监听和当次抓包，再看服务日志中的认证、混淆配置、证书及 SNI。看到了回包也要以客户端成功连接为准。NAT 计数主要反映新连接跟踪流量命中，历史计数无法代替当次测试。

### TLS 证书与 IPv6

自有 TLS 域名需与证书适用名称一致。证书到期前确认续签成功，并确认正在运行的服务加载了新证书。对已有证书文件可执行以下只读检查，将路径和域名替换为实际值。

```bash
sudo openssl x509 -in /path/to/fullchain.pem -noout -dates -subject -issuer \
  -checkhost vps.example.net
```

对普通 TCP TLS 监听可额外验证证书链和主机名。将 `443` 换成实际 TCP TLS 服务端口。

```bash
openssl s_client -connect vps.example.net:443 -servername vps.example.net \
  -verify_hostname vps.example.net -verify_return_error -brief </dev/null
```

HY2 用 QUIC，证书检查应结合实际 HY2 客户端和服务端日志。

IPv6 排查时先确认客户端有全局 IPv6 地址和默认路由，再检查 AAAA、服务端 IPv6 监听及云防火墙。IPv4 的 `0.0.0.0/0` 规则仅影响 IPv4，已有的 IPv4 端口跳跃也不适用于 IPv6。

## 系统更新、重启和规则复核

apt 出现 `Pending kernel upgrade` 可先确认提示，在维护窗口重启以加载新内核。如果 `needrestart` 询问重启服务，远程操作时可将 SSH 和网络相关服务留到维护窗口，并保留备用管理入口。

```bash
uname -r
ls -l /var/run/reboot-required
sudo systemctl is-enabled vps-init-firewall.service
sudo systemctl cat vps-init-firewall.service
```

重启并重新登录后，复查启用状态、入站规则、转发规则与 Fail2ban。

```bash
sudo systemctl status vps-init-firewall.service --no-pager
sudo ufw status verbose
sudo iptables -vnL INPUT --line-numbers
sudo iptables -t nat -vnL PREROUTING --line-numbers
sudo fail2ban-client status sshd
```

如果自定义防火墙服务启动失败，先看 `sudo journalctl -u vps-init-firewall.service -b --no-pager`。规则正常后，从客户端测试一次实际连接。日常变更尽量逐条验证，避免在只有一个 SSH 入口时整表清空规则。
