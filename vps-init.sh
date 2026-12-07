#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
用法
  sudo bash vps-init.sh [setup] [--ssh-port PORT] [--firewall auto|ufw|iptables]
      [--interactive] [--vless-port PORT|off] [--hy2-port PORT|off]
      [--hop-range START-END|off] [--allow PORT/tcp|PORT/udp] [--dry-run]
      [--bench MODULES|menu|off] [--bench-user USER]
  bash vps-init.sh bench [--bench MODULES|menu|off] [--bench-user USER]

默认一键初始化端口、防火墙、Fail2ban，并执行全部原生测速。
默认 SSH 22，自动选择主机防火墙；--bench off 或 --no-bench 仅初始化。
bench 子命令默认打开菜单，也可指定逗号分隔的模块。
模块  network,ip,hardware,quality4,quality6,trace4,trace6,bgp4,bgp6,perf,all
可选开源报告  network-full,ip-full,hardware-full；all-full 包含原生及完整报告。
示例  sudo bash vps-init.sh setup --ssh-port 2222 --bench network,ip
      bash vps-init.sh bench --bench bgp4,bgp6

--ssh-port 启用指定的 SSH 端口，同时保留现有监听，避免远程断连。
--firewall auto 自动识别 UFW 或常见的原生 iptables 防火墙。
--interactive 逐项确认端口并选择测速模块，可用 --bench 覆盖测速选项。
--allow 可重复指定。--dry-run 只检查并显示计划，无需 sudo。
基础测速可以直接使用 root；完整第三方报告可通过 --bench-user root 显式授权。
EOF
}

die() {
  printf '%s\n' "$*" >&2
  if [[ -n ${setup_log:-} ]]; then
    printf '[失败] %s\n详细日志：%s\n' "$*" "$setup_log" >&3
  fi
  exit 1
}

setup_message() {
  printf '%s\n' "$*"
  if [[ -n ${setup_log:-} ]]; then printf '%s\n' "$*" >&3; fi
}

valid_port() {
  [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#$1 <= 65535 ))
}

prompt_ports() {
  local answer item extras
  [[ -t 0 ]] || die '端口向导需要交互终端，请使用命令行参数。'
  read -r -p "SSH TCP 端口 [$ssh_port] > " answer
  ssh_prompt_done=1
  if [[ -n $answer ]]; then ssh_port_explicit=1; fi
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
  local -a requested group
  local -A seen=()
  local -a native=(network ip hardware quality4 quality6 trace4 trace6 bgp4 bgp6 perf)
  local -a available=("${native[@]}" network-full ip-full hardware-full)
  choice=$1
  if [[ $choice == menu ]]; then
    [[ -t 0 ]] || die '菜单需要交互终端，请用 --bench 指定模块。'
    printf '%s\n' '1 网络质量     2 出口 IP / ASN    3 硬件概况' \
      '4 IPv4 质量    5 IPv6 质量   6 IPv4 路由' \
      '7 IPv6 路由    8 IPv4 BGP    9 IPv6 BGP' \
      '10 CPU/磁盘性能' '11 完整开源网络报告   12 完整开源 IP 报告   13 完整开源硬件报告' \
      'a 全部原生模块   f 原生及完整报告   0 跳过'
    read -r -p '输入编号或用逗号组合，例如 1,2；回车执行原生全部 > ' entered
    choice=${entered:-all}
  fi

  choice=${choice// /}
  [[ $choice != off && $choice != 0 ]] || return 0
  [[ -n $choice && $choice != ,* && $choice != *, && $choice != *,,* ]] \
    || die '测速模块请以逗号分隔。'
  IFS=, read -r -a requested <<< "$choice"
  for item in "${requested[@]}"; do
    case $item in
      a|all|f|all-full)
        group=("${native[@]}")
        if [[ $item == f || $item == all-full ]]; then group=("${available[@]}"); fi
        for alias in "${group[@]}"; do
          [[ -n ${seen[$alias]+x} ]] || modules+=("$alias")
          seen[$alias]=1
        done
        continue ;;
      [1-9]|1[0-3]) item=${available[item-1]} ;;
      network|ip|hardware|quality4|quality6|trace4|trace6|bgp4|bgp6|perf|network-full|ip-full|hardware-full) ;;
      *) die "未知测速模块 $item" ;;
    esac
    [[ -n ${seen[$item]+x} ]] || modules+=("$item")
    seen[$item]=1
  done
}

bench_get() {
  command -v curl >/dev/null || { printf '%s\n' '请先安装 curl。' >&2; return 1; }
  curl -fsSL --noproxy '*' --proto '=https' --proto-redir '=https' \
    --connect-timeout 5 --max-time 15 "$@"
}

bench_public_ip() {
  local address
  address=$(bench_get "-$1" https://api64.ipify.org) || return 1
  case $1 in
    4) [[ $address =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1 ;;
    6) [[ $address == *:* && $address =~ ^[0-9a-fA-F:]+$ ]] || return 1 ;;
  esac
  printf '%s\n' "$address"
}

bench_record() {
  printf '%s\n' "$*" >> "$benchmark_log"
}

bench_quality() {
  local family=$1 target=1.1.1.1 raw loss avg metrics
  [[ $family != 6 ]] || target=2606:4700:4700::1111
  printf '\n[网络 IPv%s] Cloudflare 单目标测试\n' "$family"
  if command -v ip >/dev/null; then
    if raw=$(ip "-$family" route get "$target" 2>&1); then
      bench_record "$raw"
    else
      bench_record "$raw"
      printf '  路由不可用，跳过 IPv%s。\n' "$family"
      if [[ $family == 6 ]]; then return 0; else return 1; fi
    fi
  fi
  if command -v ping >/dev/null; then
    raw=$(LC_ALL=C ping "-$family" -c 4 -W 2 "$target" 2>&1) || true
    bench_record "$raw"
    loss=$(awk '/packet loss/ { for(i=1;i<=NF;i++) if($i ~ /^[0-9.]+%$/) print $i }' <<< "$raw")
    avg=$(awk '/min\/avg\/max/ { for(i=1;i<=NF;i++) if($i=="=") { split($(i+1),a,"/"); print a[2] } }' <<< "$raw")
    printf '  ICMP   平均延迟 %s ms    丢包 %s\n' "${avg:-N/A}" "${loss:-N/A}"
  else
    printf '%s\n' '  ICMP   缺少 ping，跳过'
  fi
  if metrics=$(bench_get "-$family" --max-time 20 --max-filesize 5000000 -o /dev/null \
    -w '%{http_code}\t%{time_connect}\t%{time_appconnect}\t%{time_starttransfer}\t%{time_total}\t%{size_download}\t%{speed_download}\n' \
    'https://speed.cloudflare.com/__down?bytes=5000000' 2>>"$benchmark_log"); then
    bench_record "HTTPS $metrics"
    LC_ALL=C awk -F '\t' 'NF==7 {
      printf "  HTTPS  HTTP %s    TCP %.1f ms    TLS %.1f ms    首字节 %.1f ms\n", $1, $2*1000, ($3-$2)*1000, $4*1000
      printf "  下载   %.2f Mbps    样本 %.2f MB    总耗时 %.2f s\n", $7*8/1000000, $6/1000000, $5
      ok=1
    } END {exit !ok}' <<< "$metrics" || { printf '%s\n' '  HTTPS 返回的测速指标无法解析。'; return 1; }
  else
    bench_record "HTTPS $metrics"
    printf '%s\n' '  HTTPS 下载失败，详情见测速日志。'
    return 1
  fi
}

bench_ip() {
  local family=$1 address result prefix asns asn holder raw
  printf '\n[IP / ASN IPv%s]\n' "$family"
  if ! address=$(bench_public_ip "$family" 2>>"$benchmark_log"); then
    printf '%s\n' '  未能验证该地址族的公网出口。'
    if [[ $family == 6 ]]; then return 0; else return 1; fi
  fi
  printf '  公网 IP    %s\n' "$address"
  bench_record "公网出口 IP $address"
  if command -v getent >/dev/null; then
    raw=$(timeout 8 getent hosts "$address" 2>>"$benchmark_log") || true
    bench_record "PTR $raw"
    if [[ -n $raw ]]; then printf '  PTR        %s\n' "$(awk 'NR==1 {print $2}' <<< "$raw")"; fi
  fi
  if ! command -v python3 >/dev/null; then
    printf '%s\n' '缺少 python3，跳过 BGP 解析。'
    return 1
  fi
  result=$(bench_get --get --data-urlencode "resource=$address" \
    https://stat.ripe.net/data/network-info/data.json 2>>"$benchmark_log" | python3 -c '
import json, sys
r = json.load(sys.stdin)
if r.get("status") != "ok":
    sys.exit(1)
d = r["data"]
print(str(d.get("prefix") or "N/A") + "\t" + " ".join(str(a) for a in d.get("asns") or []))
') || { printf '%s\n' '  RIPEstat 公告查询失败。'; return 1; }
  IFS=$'\t' read -r prefix asns <<< "$result"
  printf '  公告前缀   %s\n' "$prefix"
  bench_record "BGP $result"
  if [[ -z $asns ]]; then
    printf '%s\n' '未返回起源 ASN。'
    return 0
  fi
  for asn in $asns; do
    [[ $asn =~ ^[0-9]+$ ]] || continue
    holder=$(bench_get --get --data-urlencode "resource=AS$asn" \
      https://stat.ripe.net/data/as-overview/data.json 2>>"$benchmark_log" | python3 -c '
import json, sys
r = json.load(sys.stdin)
if r.get("status") != "ok":
    sys.exit(1)
print(r["data"].get("holder") or "N/A")
') || holder='名称查询失败'
    printf '  AS%-8s %s\n' "$asn" "$holder"
    bench_record "AS$asn $holder"
  done
}

bench_trace() {
  local family=$1 target=1.1.1.1 raw rc=0
  [[ $family != 6 ]] || target=2606:4700:4700::1111
  printf '\n[路由 IPv%s] → %s\n' "$family" "$target"
  if command -v ip >/dev/null && ! ip "-$family" route get "$target" >>"$benchmark_log" 2>&1; then
    printf '%s\n' '  到测试目标无可用路由，跳过。'
    if [[ $family == 6 ]]; then return 0; else return 1; fi
  fi
  if ! command -v traceroute >/dev/null; then
    printf '%s\n' '  缺少 traceroute，跳过。'
    return 1
  fi
  raw=$(LC_ALL=C timeout 45 traceroute "-$family" -n -q 1 -w 2 -m 20 "$target" 2>&1) || rc=$?
  bench_record "$raw"
  awk -v target="$target" '$1 ~ /^[0-9]+$/ {
      hops++; if($2 != "*"){reply++; last=$2; if($2==target) reached=1}
    } END {
      printf "  响应 %d/%d 跳    最后响应 %s    %s\n",reply,hops,(last?last:"N/A"),(reached?"到达目标":"未观察到目标响应")
    }' <<< "$raw"
  return "$rc"
}

bench_hardware() {
  local raw
  printf '\n[硬件概况]\n'
  raw=$(uname -m -r); bench_record "$raw"; printf '  架构/内核  %s\n' "$raw"
  if command -v lscpu >/dev/null; then
    raw=$(LC_ALL=C lscpu 2>&1) || true
    bench_record "$raw"
    awk -F ':' '/^(Model name|CPU\(s\)|Hypervisor vendor|Virtualization type):/ {
      sub(/^[[:space:]]+/, "", $2); printf "  %-18s %s\n", $1, $2
    }' <<< "$raw"
  fi
  if command -v free >/dev/null; then
    raw=$(LC_ALL=C free -h 2>&1) || true
    bench_record "$raw"
    awk '/^Mem:/ {printf "  内存       总量 %s    已用 %s    可用 %s\n",$2,$3,$7}
         /^Swap:/ {printf "  Swap       总量 %s    已用 %s\n",$2,$3}' <<< "$raw"
  fi
  raw=$(LC_ALL=C df -hT / 2>&1) || true
  bench_record "$raw"
  awk 'NR==2 {printf "  根磁盘     总量 %s    可用 %s    使用率 %s\n",$3,$5,$6}' <<< "$raw"
  if command -v lsblk >/dev/null; then
    LC_ALL=C lsblk -o NAME,SIZE,TYPE,FSTYPE >>"$benchmark_log" 2>&1 || true
  fi
  uptime >>"$benchmark_log" 2>&1 || true
}

bench_cpu_result() {
  local threads=$1 raw
  if raw=$(LC_ALL=C sysbench cpu --threads="$threads" --time=5 --cpu-max-prime=10000 run 2>&1); then
    bench_record "$raw"
    awk -v n="$threads" '/events per second:/ {
      printf "  CPU        %s 线程  %.2f events/s\n",n,$NF; ok=1
    } END{exit !ok}' <<< "$raw" ||
      { printf '  CPU        %s 线程：指标无法解析，详情见日志。\n' "$threads"; return 1; }
  else
    bench_record "$raw"
    printf '  CPU        %s 线程：测试失败，详情见日志。\n' "$threads"
    return 1
  fi
}

bench_fio_result() {
  local label=$1 direction=$2 raw metrics bandwidth iops
  shift 2
  if raw=$(timeout 30 fio --output-format=json "$@" 2>>"$benchmark_log"); then
    bench_record "$raw"
    if ! command -v python3 >/dev/null ||
      ! metrics=$(python3 -c '
import json, sys
r = json.load(sys.stdin)["jobs"][0]
if r.get("error", 0):
    sys.exit(1)
d = r[sys.argv[1]]
print("{:.2f}\t{:.1f}".format(d["bw"]/1024, d["iops"]))
' "$direction" <<< "$raw" 2>>"$benchmark_log"); then
      printf '  %s：指标无法解析，详情见日志。\n' "$label"
      return 1
    fi
    IFS=$'\t' read -r bandwidth iops <<< "$metrics"
    printf '  %-12s %s MiB/s    %s IOPS\n' "$label" "$bandwidth" "$iops"
  else
    bench_record "$raw"
    printf '  %s：测试失败，详情见日志。\n' "$label"
    return 1
  fi
}

bench_perf() {
  local available_kb filesystem threads failed=0
  printf '\n[CPU / 磁盘性能] 小规模短时测试\n'
  if command -v sysbench >/dev/null; then
    bench_cpu_result 1 || failed=1
    threads=$(nproc 2>/dev/null || printf '1')
    (( threads <= 4 )) || threads=4
    if (( threads > 1 )); then bench_cpu_result "$threads" || failed=1; fi
  else
    printf '%s\n' '  CPU        未安装 sysbench，跳过'
  fi
  if command -v fio >/dev/null && [[ $(fio --version 2>/dev/null) == fio-* ]]; then
    filesystem=$(stat -f -c %T .)
    available_kb=$(df -Pk . | awk 'NR==2 {print $4}')
    if [[ $filesystem == tmpfs || $filesystem == ramfs ]]; then
      printf '%s\n' '  磁盘       测试目录为内存文件系统，跳过'
    elif [[ ! $available_kb =~ ^[0-9]+$ ]] || (( available_kb < 131072 )); then
      printf '%s\n' '  磁盘       剩余空间不足，跳过'
    else
      if bench_fio_result '顺序写入' write --name=seqwrite --filename=fio-sample.bin --size=64M \
        --rw=write --bs=1M --direct=1 --ioengine=psync --fsync_on_close=1 \
        --runtime=10 --group_reporting; then
        bench_fio_result '4K 随机读取' read --name=randread --filename=fio-sample.bin --size=64M \
          --io_size=16M --rw=randread --bs=4k --direct=1 --ioengine=psync \
          --runtime=10 --group_reporting || failed=1
      else
        failed=1
      fi
    fi
  else
    printf '%s\n' '  磁盘       未安装 fio，跳过'
  fi
  return "$failed"
}

bench_full() {
  local repo commit checksum file
  case $1 in
    network-full)
      repo=NetQuality; file=net.sh
      commit=709e7670e9b2c8be7fa6cfbfb1d606c789dd5ad9
      checksum=6c40fe1ae40d969255cb63075c94882733b82ba43831341eb1aadeea7b1fbfcd ;;
    ip-full)
      repo=IPQuality; file=ip.sh
      commit=625a7750e34ab10f5f70c9f806e654f6d066ad9a
      checksum=5dd9e105cbf39bcbcf4143339ae9c2a6335a123690135097847e8b39b9c2a8ea ;;
    hardware-full)
      repo=HardwareQuality; file=hardware.sh
      commit=229e1934dc4681c4e2e304f25996ad85c4025f16
      checksum=73e032ef5409e014cca411a71c677a76db19a94ef0a96a73827b41b2059cd86c ;;
  esac
  printf '\n可选开源完整检测 xykt/%s @ %s\n' "$repo" "$commit"
  printf '%s\n' '此模块可能下载其他工具、安装依赖、使用外部检测服务。'
  bench_get --max-time 90 "https://raw.githubusercontent.com/xykt/$repo/$commit/$file" -o "$file" ||
    return 1
  printf '%s  %s\n' "$checksum" "$file" | sha256sum -c - || return 1
  # Full reports use Unicode charts; preserve a working UTF-8 locale.
  if [[ $(locale charmap 2>/dev/null || true) != UTF-8 ]] &&
    [[ $(LC_ALL=C.UTF-8 locale charmap 2>/dev/null || true) == UTF-8 ]]; then
    LC_ALL=C.UTF-8 bash "./$file"
  else
    bash "./$file"
  fi
}

benchmark_payload() {
  local work module part failed=0 benchmark_log
  local -A completed=()
  local -a parts
  benchmark_log=$(mktemp /var/tmp/vps-bench.XXXXXXXX.log) || return 1
  work=$(mktemp -d /var/tmp/vps-bench.XXXXXXXX) || return 1
  trap 'rm -rf -- "$work"' EXIT
  cd "$work" || exit 1
  for module in "$@"; do
    case $module in
      network) parts=(quality4 quality6) ;;
      ip) parts=(bgp4 bgp6) ;;
      *) parts=("$module") ;;
    esac
    for part in "${parts[@]}"; do
      if [[ -n ${completed[$part]+x} ]]; then continue; fi
      completed[$part]=1
      bench_record "========= $part ========="
      case $part in
        quality4|quality6) bench_quality "${part: -1}" || failed=1 ;;
        bgp4|bgp6) bench_ip "${part: -1}" || failed=1 ;;
        trace4|trace6) bench_trace "${part: -1}" || failed=1 ;;
        hardware) bench_hardware || failed=1 ;;
        perf) bench_perf || failed=1 ;;
        network-full|ip-full|hardware-full) bench_full "$part" || failed=1 ;;
      esac
    done
  done
  printf '\n结果参考：ICMP 丢包越低越好；延迟随目标距离变化，5 MB 下载仅为单目标短时样本。\n'
  printf 'CPU 分数应对比同版本、同线程数；磁盘结果代表 1 MiB 顺序写入及 4 KiB 随机读取小样本。\n'
  printf '原生测速详细日志：%s\n' "$benchmark_log"
  exit "$failed"
}

service_enabled() {
  systemctl is-active --quiet "$1" || systemctl is-enabled --quiet "$1"
}

detect_firewall() {
  local status rules last
  firewall=ufw
  if command -v ufw >/dev/null; then
    status=$(LC_ALL=C ufw status) || die '无法确认 UFW 状态，请先检查主机防火墙。'
    if [[ $status == 'Status: active'* ]]; then return 0; fi
  fi
  if command -v iptables >/dev/null; then
    rules=$(iptables -w -S INPUT)
    last=${rules##*$'\n'}
    if [[ $last == '-A INPUT -j REJECT --reject-with icmp-host-prohibited' ]] ||
      grep -Fxq -- '-P INPUT DROP' <<< "$rules"; then
      firewall=iptables
    fi
  fi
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
  local detected= live_port port
  if command -v ss >/dev/null; then
    detected=$(ss -H -ltnp | awk '/"sshd"/ { sub(/^.*:/, "", $4); print $4 }')
  else
    if command -v sshd >/dev/null; then
      detected=$(sshd -T 2>/dev/null | awk '$1 == "port" {print $2}' || true)
    fi
    [[ -n $detected || -n ${SSH_CONNECTION:-} ]] ||
      die '缺少 ss 且无法识别 SSH 监听，请先安装 iproute2 后再执行。'
  fi
  if [[ -n ${SSH_CONNECTION:-} ]]; then
    read -r _ _ _ live_port <<< "$SSH_CONNECTION"
    detected+=$'\n'$live_port
  fi
  if systemctl is-active --quiet ssh.socket; then
    detected+=$'\n'$(systemctl show ssh.socket -p Listen --value |
      awk '{ for (i=1; i<=NF; i++) if ($i ~ /:[0-9]+$/ || $i ~ /^[0-9]+$/) { sub(/^.*:/, "", $i); print $i } }')
  fi
  while IFS= read -r port; do
    if valid_port "$port"; then actual_ssh_ports+=("$port"); fi
  done < <(printf '%s\n' "$detected" | sort -nu)
}

choose_ssh_port() {
  local answer port
  if (( ! ssh_port_explicit )) && [[ $ssh_port == 22 ]] && (( ${#actual_ssh_ports[@]} )); then
    if (( ${#actual_ssh_ports[@]} == 1 )) && [[ ${actual_ssh_ports[0]} == 22 ]]; then
      if (( ! ssh_prompt_done )) && [[ -t 0 ]]; then
        setup_message '检测到 SSH 正在使用默认端口 22。输入新的 SSH TCP 端口，直接回车保留 22：'
        while read -r answer; do
          [[ -n $answer ]] || break
          if valid_port "$answer" && [[ $answer != "$vless_port" ]]; then
            ssh_port=$answer
            break
          fi
          setup_message '端口无效或与 TCP 服务冲突，请重新输入（回车保留 22）：'
        done
      fi
    else
      for port in "${actual_ssh_ports[@]}"; do
        if [[ $port != 22 ]]; then ssh_port=$port; break; fi
      done
    fi
  fi
  while IFS= read -r port; do
    if valid_port "$port"; then ssh_ports+=("$port"); fi
  done < <(printf '%s\n' "$ssh_port" "${actual_ssh_ports[@]}" | sort -nu)
}

ssh_listener_ok() {
  ss -Hltnp "sport = :$1" | grep -Eq '"(sshd|systemd)"'
}

check_ssh_listeners() {
  local port
  for port in "$@"; do
    if ! ssh_listener_ok "$port"; then return 1; fi
  done
}

wait_ssh_listeners() {
  local attempt
  for attempt in {1..5}; do
    if check_ssh_listeners "$@"; then return 0; fi
    sleep 1
  done
  return 1
}

enable_new_ssh_port() {
  local file unit old_file="$staging/ssh-config.previous" new_file="$staging/ssh-config.new"
  local port socket_mode=0 token address found=0 settings
  local -a bindings=()
  if systemctl is-active --quiet ssh.socket; then
    socket_mode=1
    unit=ssh.socket
    file=/etc/systemd/system/ssh.socket.d/zz-vps-init-ports.conf
    if systemctl is-active --quiet ssh.service &&
      [[ $(systemctl show ssh.service -p KillMode --value) != process ]]; then
      printf '%s\n' 'SSH socket 使用非标准 KillMode，跳过自动修改。' >&2
      return 1
    fi
    settings=$(systemctl show ssh.socket -p Listen --value) || return 1
    # Retain the listening addresses already used by this socket.
    while IFS= read -r token; do
      if [[ $token =~ ^(.+):([0-9]+)$ ]]; then
        address=${BASH_REMATCH[1]}
        if [[ $address == '*' ]]; then bindings+=("$ssh_port"); else bindings+=("$address:$ssh_port"); fi
      elif valid_port "$token"; then bindings+=("$ssh_port"); fi
    done < <(printf '%s\n' "$settings" | tr '[:space:]' '\n')
    (( ${#bindings[@]} )) || return 1
  else
    if systemctl is-active --quiet ssh.service; then unit=ssh.service
    elif systemctl is-active --quiet sshd.service; then unit=sshd.service
    else printf '%s\n' '无法识别运行中的 SSH 服务。' >&2; return 1; fi
    file=/etc/ssh/sshd_config.d/60-vps-init-ports.conf
  fi
  [[ ! -L $file ]] || return 1
  if [[ -e $file ]]; then cp -p -- "$file" "$old_file" || return 1; found=1; fi
  mkdir -p -- "${file%/*}" || return 1

  if (( socket_mode )); then
    {
      if (( found )); then cat "$old_file"; fi
      printf '\n[Socket]\n'
      printf '%s\n' "${bindings[@]}" | sort -u | while IFS= read -r token; do
        printf 'ListenStream=%s\n' "$token"
      done
    } > "$new_file" || return 1
  else
    printf 'Port %s\n' "${ssh_ports[@]}" > "$new_file" || return 1
  fi
  install -m 0644 "$new_file" "$file" || return 1
  if (( socket_mode )); then
    if systemctl daemon-reload && systemctl restart "$unit" && wait_ssh_listeners "${ssh_ports[@]}"; then
      return 0
    fi
  else
    if sshd -t && settings=$(sshd -T | awk '$1=="port" {print $2}'); then
      local config_ok=1
      for port in "${ssh_ports[@]}"; do
        if ! grep -Fxq -- "$port" <<< "$settings"; then config_ok=0; fi
      done
      if (( config_ok )) && systemctl reload "$unit" && wait_ssh_listeners "${ssh_ports[@]}"; then
        return 0
      fi
    fi
  fi

  printf '%s\n' '新 SSH 监听验证失败，正在恢复原有配置。' >&2
  if (( found )); then cp -p -- "$old_file" "$file" || return 1; else rm -f -- "$file" || return 1; fi
  if (( socket_mode )); then
    systemctl daemon-reload && systemctl restart "$unit" || true
  else
    sshd -t && systemctl reload "$unit" || true
  fi
  return 1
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

verify_hop_rule() {
  [[ -n $hop_rule ]] || return 0
  iptables -w -t nat -C PREROUTING -p udp -m addrtype --dst-type LOCAL \
    --dport "$hop_rule" -j REDIRECT --to-ports "$hy2_port" ||
    iptables -w -t nat -C PREROUTING -p udp --dport "$hop_rule" -j REDIRECT --to-ports "$hy2_port"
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

install_setup_dependencies() {
  local module
  local -a packages=(ufw iptables fail2ban python3-systemd curl ca-certificates
                     iproute2 iputils-ping traceroute python3 procps util-linux)
  for module in "${modules[@]}"; do
    if [[ $module == perf ]]; then packages+=(sysbench fio); break; fi
  done
  apt-get update
  DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get install -y "${packages[@]}"
}

setup_vps() {
  local port csv prior_mode id try new_ssh=0
  local -a ssh_ports=() actual_ssh_ports=()
  [[ $EUID == 0 ]] || die '初始化需要管理员权限，请在 VPS 上使用 sudo bash。'
  [[ -r /etc/os-release && -d /run/systemd/system ]] || die '只支持使用 systemd 的 Ubuntu/Debian VPS。'
  id=$(awk -F= '$1 == "ID" {gsub(/"/, "", $2); print $2}' /etc/os-release)
  [[ $id == ubuntu || $id == debian ]] || die "当前系统 $id 不在支持范围。"
  exec 9>/run/lock/vps-init.lock
  flock -n 9 || die '已有一个 VPS 初始化进程正在运行。'

  setup_message '[1/4] 检查现有 SSH 和防火墙'
  if [[ -f /usr/local/sbin/vps-init-firewall ]]; then
    prior_mode=$(sed -n 's/^firewall_mode=//p' /usr/local/sbin/vps-init-firewall)
    [[ $prior_mode == ufw || $prior_mode == iptables ]] || die '无法识别之前的防火墙模式。'
    if [[ $firewall == auto ]]; then firewall=$prior_mode; fi
    [[ $prior_mode == "$firewall" ]] || die "现有防火墙模式为 $prior_mode，请沿用该模式。"
  fi
  if [[ $firewall == auto ]]; then detect_firewall; fi
  check_firewall
  find_ssh_ports
  choose_ssh_port
  check_redirect_conflicts
  for port in "${ssh_ports[@]}"; do
    [[ $port != "$vless_port" ]] || die "现有 SSH 占用 VLESS 的 TCP $port，请先处理端口冲突。"
  done
  if (( ${#actual_ssh_ports[@]} )) &&
    ! printf '%s\n' "${actual_ssh_ports[@]}" | grep -Fxq -- "$ssh_port"; then
    new_ssh=1
    if command -v ss >/dev/null && [[ -n $(ss -Hltn "sport = :$ssh_port") ]]; then
      die "TCP $ssh_port 已被其他服务占用，请选择其他 SSH 端口。"
    fi
  fi
  csv=$(IFS=,; printf '%s' "${ssh_ports[*]}")
  setup_message "      防火墙 $firewall | SSH 放行端口 $csv"

  setup_message '[2/4] 安装系统依赖与测速工具，请稍候'
  install_setup_dependencies
  staging=$(mktemp -d)
  trap 'rm -rf -- "$staging"' EXIT

  setup_message '[3/4] 应用入站、UDP 转发和持久化规则'
  if [[ $firewall == ufw ]]; then
    for port in "${ssh_ports[@]}" "${tcp_ports[@]}"; do ufw allow "$port/tcp"; done
    # PREROUTING has already applied REDIRECT when the packet reaches INPUT.
    for port in "${udp_ports[@]}"; do ufw allow "$port/udp"; done
    ufw default deny incoming
    ufw --force enable
    systemctl enable ufw.service
  fi
  install_firewall_service
  systemctl is-enabled --quiet vps-init-firewall.service
  systemctl is-active --quiet vps-init-firewall.service
  if [[ -n $hop_rule ]]; then
    verify_hop_rule || die "未找到 UDP $hop_range → $hy2_port 转发规则。"
    hop_verified=1
    setup_message "      [OK] IPv4 UDP $hop_range → $hy2_port 转发已验证"
  fi

  setup_message '[4/4] 配置 Fail2ban 及 SSH 监听'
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
  if (( new_ssh )); then
    if enable_new_ssh_port; then
      ssh_changed=1
      setup_message "      [OK] SSH 新端口 $ssh_port 已开始监听，原有端口保留"
    else
      ssh_change_failed=1
      setup_message "      [失败] SSH 新端口 $ssh_port 未获验证，已尝试恢复原配置"
    fi
  fi
  configured_ssh_ports=("${ssh_ports[@]}")
  for port in "${ssh_ports[@]}"; do
    if ssh_listener_ok "$port"; then listening_ssh_ports+=("$port"); fi
  done
  exec 9>&-
}

setup_error() {
  local rc=$?
  printf '\n[失败] 初始化中断（退出码 %s）\n详细日志：%s\n' "$rc" "$setup_log" >&3
  tail -n 8 -- "$setup_log" >&3 || true
  exit "$rc"
}

print_setup_summary() {
  printf '\n========== VPS 初始化结果 ==========\n'
  printf '主机防火墙       %s\n' "$firewall"
  printf 'SSH 实际监听     %s\n' "${listening_ssh_ports[*]:-未检测到}"
  printf 'SSH 放行端口     %s\n' "${configured_ssh_ports[*]:-无}"
  if (( ssh_changed )); then
    printf '新 SSH 端口      %s（先从新会话测试登录，再关闭旧端口）\n' "$ssh_port"
  elif (( ssh_change_failed )); then
    printf '新 SSH 端口      %s 启用失败，请保留原登录会话并查看日志\n' "$ssh_port"
  fi
  printf '其他 TCP 放行    %s\n' "${tcp_ports[*]:-无}"
  printf 'UDP 直连放行     %s\n' "${udp_ports[*]:-无}"
  if (( hop_verified )); then
    printf 'UDP 跳跃转发     %s → %s (IPv4，已验证)\n' "$hop_range" "$hy2_port"
  else
    printf 'UDP 跳跃转发     未配置\n'
  fi
  printf '规则持久化       vps-init-firewall.service 已启用\n'
  printf 'SSH 防护         Fail2ban 已验证\n'
  printf '云防火墙         请放行上述实际外部端口及 UDP 跳跃范围\n'
  printf '初始化日志       %s\n' "$setup_log"
}

# Default settings for a new VPS.
mode=setup
ssh_port=22
ssh_port_explicit=0
ssh_prompt_done=0
vless_port=51154
hy2_port=51155
hop_range=20000-20100
hop_rule=
hop_explicit=0
interactive=0
dry_run=0
firewall=auto
bench_selection=
bench_user=
modules=()
extra_ports=()
tcp_ports=()
udp_ports=()
setup_log=
hop_verified=0
ssh_changed=0
ssh_change_failed=0
configured_ssh_ports=()
listening_ssh_ports=()

case ${1:-} in
  setup|bench) mode=$1; shift ;;
esac
while (( $# )); do
  case $1 in
    -h|--help) usage; exit 0 ;;
    --interactive) interactive=1; shift ;;
    --dry-run) dry_run=1; shift ;;
    --no-bench) bench_selection=off; shift ;;
    --ssh-port|--firewall|--bench|--bench-user|--vless-port|--hy2-port|--hop-range|--allow)
      (( $# >= 2 )) && [[ -n $2 && $2 != --* ]] || die "$1 缺少参数。"
      case $1 in
        --ssh-port) ssh_port=$2; ssh_port_explicit=1 ;;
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

[[ $firewall == auto || $firewall == ufw || $firewall == iptables ]] ||
  die '--firewall 仅支持 auto、ufw 或 iptables。'
if [[ $mode == setup ]]; then
  if (( interactive )); then prompt_ports; fi
  if [[ $hy2_port == off ]] && (( ! hop_explicit )); then hop_range=off; fi
  validate_ports
elif (( interactive || dry_run )); then
  die '--interactive 和 --dry-run 仅用于 setup。'
fi
if [[ -z $bench_selection ]]; then
  if [[ $mode == bench ]] || (( interactive )); then bench_selection=menu; else bench_selection=all; fi
fi
select_modules "$bench_selection"

if (( dry_run )); then
  print_port_plan
  printf '防火墙模式 %s\n' "$firewall"
  printf '测速模块 %s\n' "${modules[*]:-跳过}"
  exit 0
fi

if (( ${#modules[@]} )); then
  external_bench=0
  for module in "${modules[@]}"; do
    case $module in *-full) external_bench=1 ;; esac
  done
  if (( external_bench )) && [[ $EUID == 0 && -z $bench_user && $bench_selection == menu ]] &&
    [[ -z ${SUDO_USER:-} || $SUDO_USER == root ]]; then
    read -r -p '完整报告会执行第三方代码，是否以 root 运行？[y/N] > ' answer
    case $answer in
      y|Y|yes|YES) bench_user=root ;;
      *) die '未授权完整报告，请重新选择原生模块或指定普通账号。' ;;
    esac
  fi
  if [[ $bench_user == root ]]; then
    [[ $EUID == 0 ]] || die '以 root 测速需要先使用 root 登录或 sudo 执行。'
    if (( external_bench )); then
      printf '%s\n' '已选择以 root 执行第三方完整测速脚本。' >&2
    fi
  elif [[ $EUID == 0 ]]; then
    bench_user=${bench_user:-${SUDO_USER:-}}
    if (( external_bench )); then
      [[ -n $bench_user ]] || die '完整第三方报告请指定 --bench-user 普通账号，或显式授权 --bench-user root。'
      uid=$(id -u -- "$bench_user") || die "找不到测速账号 $bench_user"
      (( uid != 0 )) || die '如确认以 root 执行第三方脚本，请显式指定 --bench-user root。'
    else
      bench_user=${bench_user:-root}
      id -u -- "$bench_user" >/dev/null || die "找不到测速账号 $bench_user"
    fi
  fi
fi

if [[ $mode == setup ]]; then
  [[ $EUID == 0 ]] || die '初始化需要管理员权限，请使用 root 或 sudo。'
  setup_log=$(mktemp /var/tmp/vps-init.XXXXXXXX.log)
  exec 3>&1
  set -E
  trap setup_error ERR
  setup_vps >> "$setup_log" 2>&1
  trap - ERR
  set +E
  printf '\n初始化阶段结束。\n'
fi
bench_rc=0
if (( ${#modules[@]} )); then
  printf '\n========== VPS 测速结果 ==========\n'
  # Run as the selected account.
  if [[ $EUID == 0 && $bench_user != root ]]; then
    runuser -u "$bench_user" -- bash -c "$(declare -f bench_get bench_public_ip bench_record bench_quality bench_ip bench_trace bench_hardware bench_cpu_result bench_fio_result bench_perf bench_full benchmark_payload)"$'\nset -euo pipefail\nbenchmark_payload "$@"' \
      vps-bench "${modules[@]}" || bench_rc=$?
  else
    ( benchmark_payload "${modules[@]}" ) || bench_rc=$?
  fi
  if (( bench_rc )); then
    printf '%s\n' '测速结束，部分项目失败；可使用 bench 子命令单独重测。' >&2
  else
    printf '\n测速结束。\n'
  fi
fi
if [[ $mode == setup ]]; then
  print_setup_summary
  if (( ssh_change_failed && ! bench_rc )); then bench_rc=1; fi
fi
exit "$bench_rc"
