#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
用法
  sudo bash vps-init.sh [setup] [--ssh-port PORT] [--firewall ufw|iptables]
      [--bench MODULES|menu] [--bench-user USER]
  bash vps-init.sh bench [--bench MODULES|menu] [--bench-user USER]

默认执行 setup，SSH 端口为 22，防火墙为 UFW，测速默认跳过。
bench 子命令默认打开菜单，也可指定逗号分隔的模块。
模块  network,ip,hardware,quality4,quality6,trace4,trace6,bgp4,bgp6,all
示例  sudo bash vps-init.sh setup --ssh-port 2222 --bench network,ip
      bash vps-init.sh bench --bench bgp4,bgp6

--ssh-port 配置防火墙和 Fail2ban，同时保留已探测到的 SSH 端口。
--firewall iptables 适用于已有原生 iptables 防火墙的 VPS。
EOF
}

die() { printf '%s\n' "$*" >&2; exit 1; }

valid_port() {
  [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#$1 <= 65535 ))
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
  local port
  {
    printf '#!/usr/bin/env bash\nset -euo pipefail\nfirewall_mode=%s\n' "$firewall"
    # Store only this script's rules. Other services own their own tables.
    declare -f apply_firewall_rules
    printf 'apply_firewall_rules'
    for port in "${ssh_ports[@]}"; do printf ' %s' "$port"; done
    printf '\n'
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
  local -a redirect=(-p udp -m addrtype --dst-type LOCAL --dport 20000:20100
                     -j REDIRECT --to-ports 51155)
  if [[ $firewall_mode == iptables ]]; then
    for port in "$@" 51154; do
      iptables -w -C INPUT -p tcp --dport "$port" -m comment --comment vps-init -j ACCEPT 2>/dev/null ||
        iptables -w -I INPUT 1 -p tcp --dport "$port" -m comment --comment vps-init -j ACCEPT
    done
    iptables -w -C INPUT -p udp --dport 51155 -m comment --comment vps-init -j ACCEPT 2>/dev/null ||
      iptables -w -I INPUT 1 -p udp --dport 51155 -m comment --comment vps-init -j ACCEPT
  fi

  iptables -w -t nat -C PREROUTING "${redirect[@]}" 2>/dev/null ||
    iptables -w -t nat -C PREROUTING -p udp --dport 20000:20100 -j REDIRECT --to-ports 51155 2>/dev/null ||
    iptables -w -t nat -I PREROUTING 1 "${redirect[@]}"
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
  for port in "${ssh_ports[@]}"; do
    [[ $port != 51154 ]] || die 'SSH 使用了 VLESS 预留的 TCP 51154，请先处理监听端口冲突。'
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
    for port in "${ssh_ports[@]}"; do ufw allow "$port/tcp"; done
    ufw allow 51154/tcp
    # PREROUTING has already applied REDIRECT when the packet reaches INPUT.
    ufw allow 51155/udp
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
  printf '\n云防火墙入站按需放行 SSH TCP %s、VLESS TCP 51154、HY2 UDP 51155 和 UDP 20000–20100。\n' "$csv"
  printf 'HY2 端口段转发持久化在 vps-init-firewall.service，目前支持 IPv4。\n'
  exec 9>&-
}

mode=setup
ssh_port=22
firewall=ufw
bench_selection=
bench_user=
modules=()

case ${1:-} in
  setup|bench) mode=$1; shift ;;
esac
while (( $# )); do
  case $1 in
    -h|--help) usage; exit 0 ;;
    --ssh-port|--firewall|--bench|--bench-user)
      (( $# >= 2 )) && [[ -n $2 && $2 != --* ]] || die "$1 缺少参数。"
      case $1 in
        --ssh-port) ssh_port=$2 ;;
        --firewall) firewall=$2 ;;
        --bench) bench_selection=$2 ;;
        --bench-user) bench_user=$2 ;;
      esac
      shift 2 ;;
    *) die "未知参数 $1，运行 --help 查看用法。" ;;
  esac
done

valid_port "$ssh_port" || die 'SSH 端口须在 1–65535 之间。'
[[ $firewall == ufw || $firewall == iptables ]] || die '--firewall 仅支持 ufw 或 iptables。'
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
