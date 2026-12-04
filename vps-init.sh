#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
用法
  sudo bash vps-init.sh [setup] [--ssh-port PORT] [--firewall ufw|iptables]
      [--interactive] [--vless-port PORT|off] [--hy2-port PORT|off]
      [--hop-range START-END|off] [--allow PORT/tcp|PORT/udp] [--dry-run]
      [--bench MODULES|menu] [--bench-user USER]
  bash vps-init.sh bench [--bench MODULES|menu] [--bench-user USER]

默认执行 setup，SSH 端口为 22，防火墙为 UFW，测速默认跳过。
bench 子命令默认打开菜单，也可指定逗号分隔的模块。
模块  network,ip,hardware,quality4,quality6,trace4,trace6,bgp4,bgp6,all
示例  sudo bash vps-init.sh setup --ssh-port 2222 --bench network,ip
      bash vps-init.sh bench --bench bgp4,bgp6

--ssh-port 配置防火墙和 Fail2ban，同时保留已探测到的 SSH 端口。
--firewall iptables 适用于已有原生 iptables 防火墙的 VPS。
--interactive 逐项确认或修改端口，额外端口支持逗号组合。
--allow 可重复指定。--dry-run 只检查并显示计划，无需 sudo。
EOF
}

die() { printf '%s\n' "$*" >&2; exit 1; }

valid_port() {
  [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#$1 <= 65535 ))
}

prompt_ports() {
  local answer item extras
  [[ -t 0 ]] || die '端口向导需要交互终端，请使用命令行参数。'
  read -r -p "SSH TCP 端口 [$ssh_port] > " answer
  ssh_port=${answer:-$ssh_port}
  read -r -p "VLESS TCP 端口 [$vless_port]，输入 off 跳过 > " answer
  vless_port=${answer:-$vless_port}
  read -r -p "HY2 UDP 端口 [$hy2_port]，输入 off 跳过 > " answer
  hy2_port=${answer:-$hy2_port}
  if [[ $hy2_port != off ]]; then
    read -r -p "HY2 UDP 跳跃端口段 [$hop_range]，输入 off 跳过 > " answer
    hop_range=${answer:-$hop_range}
  else
    hop_range=off
  fi
  read -r -p '额外端口（如 80/tcp,8443/tcp,30000/udp），回车跳过 > ' answer
  extras=${answer// /}
  if [[ -n $extras ]]; then
    [[ $extras != ,* && $extras != *, && $extras != *,,* ]] || die '额外端口之间请使用一个逗号。'
    local -a entered
    IFS=, read -r -a entered <<< "$extras"
    for item in "${entered[@]}"; do extra_ports+=("$item"); done
  fi
}

validate_ports() {
  local item port start end
  valid_port "$ssh_port" || die 'SSH 端口须在 1–65535 之间。'
  for item in "$vless_port" "$hy2_port"; do
    [[ $item == off ]] || valid_port "$item" || die "服务端口无效 $item"
  done
  [[ $ssh_port != "$vless_port" ]] || die 'SSH 与 VLESS 不能使用同一个 TCP 端口。'
  [[ $vless_port == off ]] || tcp_ports+=("$vless_port")
  [[ $hy2_port == off ]] || udp_ports+=("$hy2_port")

  if [[ $hop_range != off ]]; then
    [[ $hy2_port != off ]] || die '跳跃端口段需要 HY2 服务端口。'
    [[ $hop_range =~ ^([0-9]+)-([0-9]+)$ ]] || die '端口段格式应为 START-END，例如 20000-20100。'
    start=${BASH_REMATCH[1]} end=${BASH_REMATCH[2]}
    if ! valid_port "$start" || ! valid_port "$end" || (( start >= end )); then
      die '跳跃端口段需从小到大填写两个不同的有效端口。'
    fi
    hop_rule=$start:$end
  fi

  for item in "${extra_ports[@]}"; do
    port=${item%/*}
    valid_port "$port" || die "额外端口无效 $item"
    case $item in
      "$port/tcp") tcp_ports+=("$port") ;;
      "$port/udp") udp_ports+=("$port") ;;
      *) die "额外端口请明确写成 PORT/tcp 或 PORT/udp，收到 $item" ;;
    esac
  done
  if [[ -n $hop_rule ]]; then
    for port in "${udp_ports[@]}"; do
      if (( port >= start && port <= end )); then
        die "直连 UDP 端口 $port 与跳跃端口段 $hop_range 重叠。"
      fi
    done
  fi
}

print_port_plan() {
  printf 'SSH TCP %s（应用时也保留检测到的现有 SSH 端口）\n' "$ssh_port"
  printf '额外 TCP 放行 %s\n' "${tcp_ports[*]:-无}"
  printf 'UDP 直连放行 %s\n' "${udp_ports[*]:-无}"
  if [[ -n $hop_rule ]]; then
    printf 'IPv4 UDP 转发 %s → %s\n' "$hop_range" "$hy2_port"
  fi
}

select_modules() {
  local choice entered item alias
  local -a requested
  local -A seen=()
  local -a available=(network ip hardware quality4 quality6 trace4 trace6 bgp4 bgp6)
  choice=$1
  if [[ $choice == menu ]]; then
    [[ -t 0 ]] || die '菜单需要交互终端，请用 --bench 指定模块。'
    printf '%s\n' '1 网络质量     2 IP 质量     3 硬件' \
      '4 IPv4 质量    5 IPv6 质量   6 IPv4 路由' \
      '7 IPv6 路由    8 IPv4 BGP    9 IPv6 BGP' 'a 全部         0 跳过'
    read -r -p '输入编号或用逗号组合，例如 1,2 > ' entered
    [[ -n $entered && $entered != 0 ]] || return 0
    choice=$entered
  fi

  choice=${choice// /}
  [[ -n $choice && $choice != ,* && $choice != *, && $choice != *,,* ]] \
    || die '测速模块请以逗号分隔。'
  IFS=, read -r -a requested <<< "$choice"
  for item in "${requested[@]}"; do
    case $item in
      a|all)
        for alias in "${available[@]}"; do
          [[ -n ${seen[$alias]+x} ]] || modules+=("$alias")
          seen[$alias]=1
        done
        continue ;;
      [1-9]) item=${available[item-1]} ;;
      network|ip|hardware|quality4|quality6|trace4|trace6|bgp4|bgp6) ;;
      *) die "未知测速模块 $item" ;;
    esac
    [[ -n ${seen[$item]+x} ]] || modules+=("$item")
    seen[$item]=1
  done
}

benchmark_payload() {
  local work module option joined failed=0
  local -a check_opts=() dig_modules=()
  command -v curl >/dev/null || { printf '%s\n' '请先安装 curl。' >&2; return 1; }
  work=$(mktemp -d) || return 1
  trap 'rm -rf -- "$work"' EXIT
  cd "$work" || exit 1
  for module in "$@"; do
    case $module in
      network) check_opts+=(-N) ;;
      ip) check_opts+=(-I) ;;
      hardware) check_opts+=(-H) ;;
      *) dig_modules+=("$module") ;;
    esac
  done

  if (( ${#check_opts[@]} )); then
    if curl -fsSL --proto '=https' --proto-redir '=https' \
      --connect-timeout 15 --max-time 90 'https://Check.Place' -o check-place.sh \
      && [[ -s check-place.sh ]]; then
      for option in "${check_opts[@]}"; do
        printf '\nCheck.Place %s\n' "$option"
        bash ./check-place.sh "$option" || failed=1
      done
    else
      printf '%s\n' 'Check.Place 下载失败。' >&2
      failed=1
    fi
  fi

  if (( ${#dig_modules[@]} )); then
    joined=$(IFS=,; printf '%s' "${dig_modules[*]}")
    printf '\nDigVPS %s\n' "$joined"
    if curl -fsSL --proto '=https' --proto-redir '=https' \
      --connect-timeout 15 --max-time 90 'https://benchmark.digvps.com/install.sh' \
      -o digvps.sh && [[ -s digvps.sh ]]; then
      bash ./digvps.sh --modules "$joined" || failed=1
    else
      printf '%s\n' 'DigVPS 下载失败。' >&2
      failed=1
    fi
  fi
  exit "$failed"
}

service_enabled() {
  systemctl is-active --quiet "$1" || systemctl is-enabled --quiet "$1"
}

check_firewall() {
  local rules manager
  for manager in firewalld.service nftables.service; do
    if service_enabled "$manager"; then
      die "发现 $manager 正在管理规则，请先确认现有防火墙的管理方式。"
    fi
  done

  if [[ $firewall == iptables ]]; then
    if command -v ufw >/dev/null && [[ $(LC_ALL=C ufw status) == 'Status: active'* ]]; then
      die 'UFW 已启用，请使用 --firewall ufw。'
    fi
    if ! command -v iptables >/dev/null; then
      die 'iptables 模式需要已有的原生 IPv4 入站防火墙。'
    fi
    rules=$(iptables -w -S INPUT)
    if ! grep -Eq '^(-P INPUT DROP|-A INPUT -j (REJECT|DROP)( |$))' <<< "$rules"; then
      die '未发现原生 IPv4 INPUT 默认 DROP 或末尾拒绝规则。干净的新机请使用 --firewall ufw。'
    fi
  else
    if service_enabled netfilter-persistent.service ||
      [[ -e /etc/iptables/rules.v4 || -e /etc/iptables/rules.v6 ]]; then
      die '检测到 netfilter-persistent 或已保存的整套规则。OCI 等原生 iptables 镜像请核对后使用 --firewall iptables。'
    fi
    if command -v iptables >/dev/null; then
      rules=$(iptables -w -S INPUT)
      if awk '/^-A INPUT / && !/ -j (ufw-[^ ]+|f2b-[^ ]+)( |$)/ { found=1 }
              END { exit !found }' <<< "$rules"; then
        die '发现非 UFW 管理的 IPv4 INPUT 规则。OCI 原生防火墙请检查后使用 --firewall iptables。'
      fi
    fi
  fi
}

find_ssh_ports() {
  local detected live_port port
  detected=$(ss -H -ltnp | awk '/"sshd"/ { sub(/^.*:/, "", $4); print $4 }')
  if [[ -n ${SSH_CONNECTION:-} ]]; then
    read -r _ _ _ live_port <<< "$SSH_CONNECTION"
    detected+=$'\n'$live_port
  fi
  if systemctl is-active --quiet ssh.socket; then
    detected+=$'\n'$(systemctl show ssh.socket -p Listen --value |
      awk '{ for (i=1; i<=NF; i++) if ($i ~ /:[0-9]+$/) { sub(/^.*:/, "", $i); print $i } }')
  fi
  while IFS= read -r port; do
    if valid_port "$port"; then ssh_ports+=("$port"); fi
  done < <(printf '%s\n' "$ssh_port" "$detected" | sort -nu)
}

install_firewall_service() {
  {
    printf '#!/usr/bin/env bash\nset -euo pipefail\nfirewall_mode=%s\n' "$firewall"
    declare -p ssh_ports tcp_ports udp_ports hop_rule hy2_port
    # Store only this script's rules. Other services own their own tables.
    declare -f apply_firewall_rules
    printf 'apply_firewall_rules\n'
  } > "$staging/vps-init-firewall"
  bash -n "$staging/vps-init-firewall"
  install -m 0755 "$staging/vps-init-firewall" /usr/local/sbin/vps-init-firewall
  cat > "$staging/vps-init-firewall.service" <<'EOF'
[Unit]
Description=VPS initialization firewall rules
After=ufw.service netfilter-persistent.service
Before=fail2ban.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/vps-init-firewall
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
  install -m 0644 "$staging/vps-init-firewall.service" /etc/systemd/system/vps-init-firewall.service
  systemctl daemon-reload
  systemctl enable vps-init-firewall.service
  systemctl restart vps-init-firewall.service
}

apply_firewall_rules() {
  local port
  if [[ $firewall_mode == iptables ]]; then
    for port in "${ssh_ports[@]}" "${tcp_ports[@]}"; do
      iptables -w -C INPUT -p tcp --dport "$port" -m comment --comment vps-init -j ACCEPT 2>/dev/null ||
        iptables -w -I INPUT 1 -p tcp --dport "$port" -m comment --comment vps-init -j ACCEPT
    done
    for port in "${udp_ports[@]}"; do
      iptables -w -C INPUT -p udp --dport "$port" -m comment --comment vps-init -j ACCEPT 2>/dev/null ||
        iptables -w -I INPUT 1 -p udp --dport "$port" -m comment --comment vps-init -j ACCEPT
    done
  fi

  [[ -n $hop_rule ]] || return 0
  local -a redirect=(-p udp -m addrtype --dst-type LOCAL --dport "$hop_rule"
                     -j REDIRECT --to-ports "$hy2_port")
  iptables -w -t nat -C PREROUTING "${redirect[@]}" 2>/dev/null ||
    iptables -w -t nat -C PREROUTING -p udp --dport "$hop_rule" -j REDIRECT --to-ports "$hy2_port" 2>/dev/null ||
    iptables -w -t nat -I PREROUTING 1 "${redirect[@]}"
}

check_redirect_conflicts() {
  local rules range target first last port start=0 end=0
  command -v iptables >/dev/null || return 0
  rules=$(iptables -w -t nat -S PREROUTING)
  if [[ -n $hop_rule ]]; then
    start=${hop_rule%:*} end=${hop_rule#*:}
  fi
  while read -r range target; do
    [[ $range =~ ^[0-9]{1,5}(:[0-9]{1,5})?$ ]] || continue
    first=${range%:*} last=${range#*:}
    for port in "${udp_ports[@]}"; do
      if (( port >= 10#$first && port <= 10#$last )); then
        [[ $target == "$port" ]] || die "直连 UDP $port 已被现有转发 $range → $target 覆盖。请先检查 PREROUTING。"
      fi
    done
    if [[ -n $hop_rule && $target != "$hy2_port" ]] &&
      (( start <= 10#$last && end >= 10#$first )); then
      die "跳跃端口段与现有转发 $range → $target 冲突。请先检查 PREROUTING。"
    fi
  done < <(awk '/^-A PREROUTING / && / -p udp / && / -j REDIRECT / {
    port=target=""
    for(i=1;i<NF;i++) {
      if($i=="--dport") port=$(i+1)
      if($i=="--to-ports") target=$(i+1)
    }
    if(port!="" && target!="") print port, target
  }' <<< "$rules")
}

setup_vps() {
  local port csv prior_mode id try
  local -a ssh_ports=()
  [[ $EUID == 0 ]] || die '初始化需要管理员权限，请在 VPS 上使用 sudo bash。'
  [[ -r /etc/os-release && -d /run/systemd/system ]] || die '只支持使用 systemd 的 Ubuntu/Debian VPS。'
  id=$(awk -F= '$1 == "ID" {gsub(/"/, "", $2); print $2}' /etc/os-release)
  [[ $id == ubuntu || $id == debian ]] || die "当前系统 $id 不在支持范围。"
  exec 9>/run/lock/vps-init.lock
  flock -n 9 || die '已有一个 VPS 初始化进程正在运行。'

  if [[ -f /usr/local/sbin/vps-init-firewall ]]; then
    prior_mode=$(sed -n 's/^firewall_mode=//p' /usr/local/sbin/vps-init-firewall)
    [[ $prior_mode == "$firewall" ]] || die "现有防火墙模式为 $prior_mode，请沿用该模式。"
  fi
  check_firewall
  find_ssh_ports
  check_redirect_conflicts
  for port in "${ssh_ports[@]}"; do
    [[ $port != "$vless_port" ]] || die "现有 SSH 占用 VLESS 的 TCP $port，请先处理端口冲突。"
  done
  csv=$(IFS=,; printf '%s' "${ssh_ports[*]}")
  printf 'SSH 放行及保护端口 %s\n' "$csv"
  printf '防火墙模式 %s\n' "$firewall"

  apt-get update
  DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get install -y \
    ufw iptables fail2ban python3-systemd curl ca-certificates
  staging=$(mktemp -d)
  trap 'rm -rf -- "$staging"' EXIT

  if [[ $firewall == ufw ]]; then
    for port in "${ssh_ports[@]}" "${tcp_ports[@]}"; do ufw allow "$port/tcp"; done
    # PREROUTING has already applied REDIRECT when the packet reaches INPUT.
    for port in "${udp_ports[@]}"; do ufw allow "$port/udp"; done
    ufw default deny incoming
    ufw --force enable
    systemctl enable ufw.service
  fi
  install_firewall_service

  cat > "$staging/99-vps-init.local" <<EOF
[sshd]
enabled = true
port = $csv
backend = systemd
banaction = iptables-multiport
maxretry = 5
findtime = 10m
bantime = 1h
EOF
  install -m 0644 "$staging/99-vps-init.local" /etc/fail2ban/jail.d/99-vps-init.local
  fail2ban-client -t
  systemctl enable fail2ban.service
  systemctl restart fail2ban.service
  for try in {1..4}; do
    fail2ban-client status sshd >/dev/null 2>&1 && break
    sleep 1
  done
  fail2ban-client status sshd
  printf '\n请在云防火墙配置相同的外部入站端口。\n'
  print_port_plan
  exec 9>&-
}

mode=setup
ssh_port=22
vless_port=51154
hy2_port=51155
hop_range=20000-20100
hop_rule=
hop_explicit=0
interactive=0
dry_run=0
firewall=ufw
bench_selection=
bench_user=
modules=()
extra_ports=()
tcp_ports=()
udp_ports=()

case ${1:-} in
  setup|bench) mode=$1; shift ;;
esac
while (( $# )); do
  case $1 in
    -h|--help) usage; exit 0 ;;
    --interactive) interactive=1; shift ;;
    --dry-run) dry_run=1; shift ;;
    --ssh-port|--firewall|--bench|--bench-user|--vless-port|--hy2-port|--hop-range|--allow)
      (( $# >= 2 )) && [[ -n $2 && $2 != --* ]] || die "$1 缺少参数。"
      case $1 in
        --ssh-port) ssh_port=$2 ;;
        --vless-port) vless_port=$2 ;;
        --hy2-port) hy2_port=$2 ;;
        --hop-range) hop_range=$2; hop_explicit=1 ;;
        --allow) extra_ports+=("$2") ;;
        --firewall) firewall=$2 ;;
        --bench) bench_selection=$2 ;;
        --bench-user) bench_user=$2 ;;
      esac
      shift 2 ;;
    *) die "未知参数 $1，运行 --help 查看用法。" ;;
  esac
done

[[ $firewall == ufw || $firewall == iptables ]] || die '--firewall 仅支持 ufw 或 iptables。'
if [[ $mode == setup ]]; then
  if (( interactive )); then prompt_ports; fi
  if [[ $hy2_port == off ]] && (( ! hop_explicit )); then hop_range=off; fi
  validate_ports
  if (( dry_run )); then print_port_plan; exit 0; fi
elif (( interactive || dry_run )); then
  die '--interactive 和 --dry-run 仅用于 setup。'
fi
if [[ $mode == bench && -z $bench_selection ]]; then bench_selection=menu; fi
if [[ -n $bench_selection ]]; then select_modules "$bench_selection"; fi

if (( ${#modules[@]} )) && [[ $EUID == 0 ]]; then
  bench_user=${bench_user:-${SUDO_USER:-}}
  [[ -n $bench_user ]] || die '请使用普通账号测速，或通过 --bench-user 指定 VPS 上的普通账号。'
  uid=$(id -u -- "$bench_user") || die "找不到测速账号 $bench_user"
  (( uid != 0 )) || die '测速账号必须是普通用户。'
fi

if [[ $mode == setup ]]; then setup_vps; fi
if (( ${#modules[@]} )); then
  # The upstream scripts execute under the invoking or explicitly selected non-root account.
  if [[ $EUID == 0 ]]; then
    runuser -u "$bench_user" -- bash -c "$(declare -f benchmark_payload)"$'\nbenchmark_payload "$@"' \
      vps-bench "${modules[@]}"
  else
    benchmark_payload "${modules[@]}"
  fi
fi
