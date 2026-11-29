#!/usr/bin/env bash
# nya-netns：把指定的 nyanpass 节点端放进独立网络命名空间（独立网卡），
# 探针 COUNT_INTERFACE 指向该网卡，只统计这一个 ny 进程自己的流量。
#
# 用法：
#   bash nya-netns.sh            交互菜单（安装 / 卸载 / 状态）
#   nya-netns up|down <名称>     由 systemd 调用：创建 / 销毁网卡
#   nya-netns sync <名称> [wait] 同步 DNAT 端口（ny 端口随机，启动后自动探测）
set -euo pipefail

SELF=/usr/local/sbin/nya-netns
CONF_DIR=/etc/nya-netns
RUN_DIR=/run/nya-netns
UNIT_DIR=/etc/systemd/system
DROPIN_NAME=nya-netns.conf

red() { printf '\033[31m%s\033[0m\n' "$*"; }
grn() { printf '\033[32m%s\033[0m\n' "$*"; }
ylw() { printf '\033[33m%s\033[0m\n' "$*"; }
die() { red "错误: $*"; exit 1; }
join() { local IFS=,; echo "$*"; }

# 无论当前处于哪个 netns（ExecStartPost 会在 ny 的 netns 里执行），都在宿主机网络里运行
hostnet() { nsenter --net=/proc/1/ns/net -- "$@"; }

need_root() { [ "$(id -u)" -eq 0 ] || die "请用 root 运行"; }

check_deps() {
  local c miss=()
  for c in ip nft ss nsenter systemctl; do
    command -v "$c" >/dev/null 2>&1 || miss+=("$c")
  done
  if [ ${#miss[@]} -gt 0 ]; then
    ylw "缺少命令: ${miss[*]}，正在安装 nftables iproute2 util-linux ..."
    apt-get update -qq && apt-get install -y -qq nftables iproute2 util-linux || die "安装依赖失败"
  fi
}

load_conf() {
  local f="$CONF_DIR/$1.conf"
  [ -f "$f" ] || die "找不到配置 $f"
  # shellcheck disable=SC1090
  . "$f"
}

netns_exists() { ip netns list 2>/dev/null | awk '{print $1}' | grep -qx "$1"; }

# ---------- 端口探测 / nft 规则 ----------

# netns 内正在监听的端口（排除仅本地回环的），$1 = t|u
ns_ports() {
  ip netns exec "$NAME" ss -H -ln"$1" 2>/dev/null | awk '{print $4}' \
    | grep -vE '^(127\.|\[::1\]|::1)' | sed -E 's/.*:([0-9]+)$/\1/' | grep -E '^[0-9]+$' | sort -un || true
}

# 宿主机上是否已有进程占用该端口（别人的 ny），$1 = t|u，$2 = 端口
host_busy() { hostnet ss -H -ln"$1" "sport = :$2" 2>/dev/null | grep -q .; }

apply_nft() {
  local p tbl="nya_${NAME//-/_}" list_t=() list_u=()
  for p in $(ns_ports t); do
    if host_busy t "$p"; then ylw "TCP $p 与宿主机已有端口冲突，跳过"; else list_t+=("$p"); fi
  done
  for p in $(ns_ports u); do
    if host_busy u "$p"; then ylw "UDP $p 与宿主机已有端口冲突，跳过"; else list_u+=("$p"); fi
  done

  local sig="${list_t[*]:-}|${list_u[*]:-}"
  mkdir -p "$RUN_DIR"
  if [ "${1:-}" != force ] && [ "$(cat "$RUN_DIR/$NAME.sig" 2>/dev/null)" = "$sig" ] \
    && hostnet nft list table ip "$tbl" >/dev/null 2>&1; then
    return 0
  fi

  {
    echo "table ip $tbl"
    echo "delete table ip $tbl"
    echo "table ip $tbl {"
    echo "  chain pre {"
    echo "    type nat hook prerouting priority dstnat; policy accept;"
    if [ ${#list_t[@]} -gt 0 ]; then
      echo "    iifname != \"$HVETH\" fib daddr type local tcp dport { $(join "${list_t[@]}") } dnat to $NS_IP"
    fi
    if [ ${#list_u[@]} -gt 0 ]; then
      echo "    iifname != \"$HVETH\" fib daddr type local udp dport { $(join "${list_u[@]}") } dnat to $NS_IP"
    fi
    echo "  }"
    echo "  chain post {"
    echo "    type nat hook postrouting priority srcnat; policy accept;"
    echo "    ip saddr $SUBNET oifname != \"$HVETH\" masquerade"
    echo "  }"
    echo "}"
  } | hostnet nft -f -

  echo "$sig" >"$RUN_DIR/$NAME.sig"
  echo "DNAT 已同步  TCP: ${list_t[*]:-无}  UDP: ${list_u[*]:-无}"
}

# 兼容 iptables FORWARD 默认 DROP 的环境（docker / ufw），$1 = add|del
fw_allow() {
  command -v iptables >/dev/null 2>&1 || return 0
  local r
  for r in "-i $HVETH -j ACCEPT" \
           "-o $HVETH -m conntrack --ctstate RELATED,ESTABLISHED,DNAT -j ACCEPT"; do
    # shellcheck disable=SC2086
    if [ "$1" = add ]; then
      hostnet iptables -C FORWARD $r 2>/dev/null || hostnet iptables -I FORWARD $r
    else
      while hostnet iptables -D FORWARD $r 2>/dev/null; do :; done
    fi
  done
}

# ---------- systemd 调用的子命令 ----------

cmd_up() {
  load_conf "$1"
  sysctl -qw net.ipv4.ip_forward=1
  netns_exists "$NAME" || ip netns add "$NAME"
  if ! ip link show "$HVETH" >/dev/null 2>&1; then
    # 对端直接创建在 netns 里，避免与宿主机同名网卡冲突
    ip link add "$HVETH" type veth peer name "$NAME" netns "$NAME"
  fi
  ip addr replace "$HOST_IP/30" dev "$HVETH"
  ip link set "$HVETH" up
  ip -n "$NAME" link set lo up
  ip -n "$NAME" addr replace "$NS_IP/30" dev "$NAME"
  ip -n "$NAME" link set "$NAME" up
  ip -n "$NAME" route replace default via "$HOST_IP"
  fw_allow add
  apply_nft force
}

cmd_down() {
  load_conf "$1"
  hostnet nft delete table ip "nya_${NAME//-/_}" 2>/dev/null || true
  fw_allow del
  ip link del "$HVETH" 2>/dev/null || true
  ip netns del "$NAME" 2>/dev/null || true
  rm -f "$RUN_DIR/$NAME.sig"
}

cmd_sync() {
  load_conf "$1"
  netns_exists "$NAME" || exit 0
  if [ "${2:-}" = wait ]; then
    # ny 启动后端口是随机的，等端口出现并稳定 3 秒（最多 30 秒）
    local i prev="" cur stable=0
    for i in $(seq 1 30); do
      cur="$(ns_ports t | tr '\n' ' ')|$(ns_ports u | tr '\n' ' ')"
      if [ "$cur" != "|" ] && [ "$cur" = "$prev" ]; then
        stable=$((stable + 1)); [ "$stable" -ge 3 ] && break
      else
        stable=0
      fi
      prev=$cur
      sleep 1
    done
  fi
  apply_nft
}

# ---------- 交互安装 ----------

scan_dirs() {
  find /opt /root /home /usr/local /srv -maxdepth 3 -type f -name rel_nodeclient 2>/dev/null \
    | xargs -r -n1 dirname | sort -u
}

# 找到引用该目录的 systemd 服务名，找不到就用目录名
find_svc() {
  local f re
  re="$(printf '%s' "$1" | sed 's/[.[\*^$]/\\&/g')(/|[[:space:]]|\"|$)"
  for f in /etc/systemd/system/*.service /lib/systemd/system/*.service; do
    [ -f "$f" ] && grep -qE -- "$re" "$f" && { basename "$f" .service; return; }
  done
  basename "$1"
}

svc_ports() {
  local pid
  pid="$(systemctl show -p MainPID --value "$1" 2>/dev/null || echo 0)"
  [ "${pid:-0}" != 0 ] || { echo "-"; return; }
  ss -H -lntup 2>/dev/null | grep "pid=$pid," | awk '{print $5}' \
    | sed -E 's/.*:([0-9]+)$/\1/' | sort -un | tr '\n' ' '
}

pick_subnet() {
  local i used
  used="$(cat "$CONF_DIR"/*.conf 2>/dev/null; ip -4 addr; ip -4 route)"
  for i in $(seq 1 254); do
    if ! echo "$used" | grep -q "10\.233\.$i\."; then
      SUBNET="10.233.$i.0/30"; HOST_IP="10.233.$i.1"; NS_IP="10.233.$i.2"
      return
    fi
  done
  die "10.233.x.0/30 网段已用完"
}

# 宿主机 DNS 是 127.0.0.53 之类时，netns 内访问不到，需要单独给一份
setup_dns() {
  BIND_LINE=""
  grep -qE '^nameserver[[:space:]]+127\.' /etc/resolv.conf || return 0
  local out="/etc/netns/$NAME/resolv.conf" up=""
  mkdir -p "/etc/netns/$NAME"
  [ -f /run/systemd/resolve/resolv.conf ] \
    && up="$(grep -E '^nameserver[[:space:]]+[0-9.]+$' /run/systemd/resolve/resolv.conf | grep -vE '[[:space:]]127\.' || true)"
  if [ -n "$up" ]; then echo "$up" >"$out"; else printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' >"$out"; fi
  BIND_LINE="BindReadOnlyPaths=$out:/etc/resolv.conf"
}

write_env() {
  local env="$NY_DIR/env.sh"
  if [ -f "$env" ]; then
    cp -a "$env" "$env.bak.$(date +%Y%m%d%H%M%S)"
    sed -i -E '/^[[:space:]]*(export[[:space:]]+)?COUNT_INTERFACE=/d' "$env"
  else
    echo '#!/bin/bash' >"$env"
  fi
  echo "export COUNT_INTERFACE=\"$NAME\"" >>"$env"
  grn "已写入 $env: COUNT_INTERFACE=\"$NAME\""
  if ! grep -qs 'env.sh' "$NY_DIR"/*.sh 2>/dev/null; then
    ylw "提示: 目录内脚本没有发现引用 env.sh，已在 systemd 里同时注入 COUNT_INTERFACE 作保底"
  fi
}

install_units() {
  local src
  src="$(readlink -f "${BASH_SOURCE[0]}")"
  [ -f "$src" ] || die "请先把脚本下载到本地文件再运行（不要用 bash <(curl ...)）"
  [ "$src" = "$SELF" ] || install -m 755 "$src" "$SELF"

  cat >"$UNIT_DIR/nya-netns@.service" <<EOF
[Unit]
Description=nya netns %i
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$SELF up %i
ExecStop=$SELF down %i

[Install]
WantedBy=multi-user.target
EOF

  cat >"$UNIT_DIR/nya-netns-sync@.service" <<EOF
[Unit]
Description=nya netns %i 端口同步

[Service]
Type=oneshot
ExecStart=$SELF sync %i
EOF

  cat >"$UNIT_DIR/nya-netns-sync@.timer" <<EOF
[Unit]
Description=nya netns %i 端口同步定时器

[Timer]
OnBootSec=2min
OnUnitActiveSec=1min

[Install]
WantedBy=timers.target
EOF

  echo 'net.ipv4.ip_forward=1' >/etc/sysctl.d/99-nya-netns.conf
}

write_dropin() {
  mkdir -p "$UNIT_DIR/$NY_SVC.service.d"
  cat >"$UNIT_DIR/$NY_SVC.service.d/$DROPIN_NAME" <<EOF
[Unit]
Requires=nya-netns@$NAME.service
After=nya-netns@$NAME.service

[Service]
NetworkNamespacePath=/run/netns/$NAME
Environment=COUNT_INTERFACE=$NAME
ExecStartPost=-+$SELF sync $NAME wait
$BIND_LINE
EOF
}

do_install() {
  check_deps
  mkdir -p "$CONF_DIR"

  # 1. 网卡名称
  local n
  while :; do
    read -rp "请输入网卡名称（字母/数字/_/-，最多 12 位，例如 mynya）: " n
    [[ $n =~ ^[A-Za-z0-9_-]{1,12}$ ]] && break
    red "名称不合法"
  done
  NAME=$n
  local exists=0
  if [ -f "$CONF_DIR/$NAME.conf" ]; then
    exists=1
    load_conf "$NAME"
    ylw "网卡 $NAME 已存在（绑定目录: $NY_DIR），跳过创建"
  elif netns_exists "$NAME"; then
    die "已存在同名网络命名空间 $NAME（不是本脚本创建的），请换个名称"
  fi

  # 2. 扫描 ny 目录
  local dirs=() d i=1 sel
  while IFS= read -r d; do dirs+=("$d"); done < <(scan_dirs)
  [ ${#dirs[@]} -gt 0 ] || die "没有扫描到 nyanpass 目录（rel_nodeclient）"
  echo
  echo "扫描到以下 nyanpass 目录："
  printf '  %-3s %-28s %-20s %-9s %s\n' "#" "目录" "服务" "状态" "监听端口"
  for d in "${dirs[@]}"; do
    local s st tag=""
    s="$(find_svc "$d")"
    st="$(systemctl is-active "$s" 2>/dev/null || true)"
    [ -f "$UNIT_DIR/$s.service.d/$DROPIN_NAME" ] && tag=" [已绑定网卡]"
    printf '  %-3s %-28s %-20s %-9s %s%s\n' "$i" "$d" "$s" "$st" "$(svc_ports "$s")" "$tag"
    i=$((i + 1))
  done
  while :; do
    read -rp "选择你自己的 ny 目录编号: " sel
    [[ $sel =~ ^[0-9]+$ ]] && [ "$sel" -ge 1 ] && [ "$sel" -le ${#dirs[@]} ] && break
    red "编号无效"
  done
  local pick_dir="${dirs[$((sel - 1))]}" pick_svc
  pick_svc="$(find_svc "$pick_dir")"

  if [ "$exists" = 1 ] && [ "$NY_DIR" != "$pick_dir" ]; then
    die "网卡 $NAME 已绑定 $NY_DIR，一个网卡只能给一个 ny 用（否则统计会混在一起），请换个名称"
  fi
  if [ -f "$UNIT_DIR/$pick_svc.service.d/$DROPIN_NAME" ] && [ "$exists" = 0 ]; then
    die "$pick_svc 已绑定了其他网卡，请先卸载"
  fi
  NY_DIR=$pick_dir
  NY_SVC=$pick_svc

  if [ "$exists" = 0 ]; then
    pick_subnet
    HVETH="vh-${NAME:0:11}"
  fi

  echo
  echo "即将执行："
  echo "  网卡(netns 内): $NAME    宿主机端: $HVETH    网段: $SUBNET"
  echo "  ny 目录: $NY_DIR    服务: $NY_SVC"
  echo "  修改 $NY_DIR/env.sh 写入 COUNT_INTERFACE=\"$NAME\"，然后重启 $NY_SVC"
  echo "  其他 ny 进程不会被改动"
  read -rp "确认继续？[y/N] " n
  [[ $n =~ ^[Yy]$ ]] || { echo "已取消"; exit 0; }

  # 3. 写配置、创建网卡
  cat >"$CONF_DIR/$NAME.conf" <<EOF
NAME="$NAME"
HVETH="$HVETH"
SUBNET="$SUBNET"
HOST_IP="$HOST_IP"
NS_IP="$NS_IP"
NY_DIR="$NY_DIR"
NY_SVC="$NY_SVC"
EOF
  install_units
  systemctl daemon-reload
  systemctl enable "nya-netns@$NAME.service" >/dev/null 2>&1
  systemctl start "nya-netns@$NAME.service" || die "创建网卡失败，查看: journalctl -u nya-netns@$NAME"
  grn "网卡 $NAME 就绪"

  # 4. 修改 env.sh + systemd drop-in
  setup_dns
  write_env
  write_dropin
  systemctl daemon-reload

  # 5. 重启当前 ny 进程
  echo "正在重启 $NY_SVC（等待端口就绪，最多 30 秒）..."
  systemctl restart "$NY_SVC" || die "重启失败，查看: journalctl -u $NY_SVC"
  systemctl enable --now "nya-netns-sync@$NAME.timer" >/dev/null 2>&1

  echo
  show_one "$NAME"
  grn "完成。面板上该节点的流量 / 网速现在只统计网卡 $NAME。"
}

show_one() {
  load_conf "$1"
  local rx tx
  rx="$(cat /sys/class/net/"$HVETH"/statistics/tx_bytes 2>/dev/null || echo 0)"
  tx="$(cat /sys/class/net/"$HVETH"/statistics/rx_bytes 2>/dev/null || echo 0)"
  echo "[$NAME] 目录 $NY_DIR  服务 $NY_SVC ($(systemctl is-active "$NY_SVC" 2>/dev/null || true))"
  echo "  netns 内监听 TCP: $(ns_ports t | tr '\n' ' ')  UDP: $(ns_ports u | tr '\n' ' ')"
  echo "  累计 入站 $((rx / 1048576)) MiB / 出站 $((tx / 1048576)) MiB"
}

do_status() {
  local f found=0
  for f in "$CONF_DIR"/*.conf; do
    [ -f "$f" ] || continue
    found=1
    show_one "$(basename "$f" .conf)"
  done
  [ "$found" = 1 ] || echo "还没有创建任何网卡"
}

do_uninstall() {
  local names=() f i=1 sel n
  for f in "$CONF_DIR"/*.conf; do [ -f "$f" ] && names+=("$(basename "$f" .conf)"); done
  [ ${#names[@]} -gt 0 ] || { echo "没有可卸载的网卡"; return; }
  for n in "${names[@]}"; do
    load_conf "$n"; echo "  $i) $n  ->  $NY_DIR ($NY_SVC)"; i=$((i + 1))
  done
  read -rp "选择要卸载的编号: " sel
  [[ $sel =~ ^[0-9]+$ ]] && [ "$sel" -ge 1 ] && [ "$sel" -le ${#names[@]} ] || die "编号无效"
  load_conf "${names[$((sel - 1))]}"
  read -rp "将把 $NY_SVC 移回主网卡并删除网卡 $NAME，确认？[y/N] " n
  [[ $n =~ ^[Yy]$ ]] || { echo "已取消"; return; }

  rm -f "$UNIT_DIR/$NY_SVC.service.d/$DROPIN_NAME"
  rmdir "$UNIT_DIR/$NY_SVC.service.d" 2>/dev/null || true
  if [ -f "$NY_DIR/env.sh" ]; then
    cp -a "$NY_DIR/env.sh" "$NY_DIR/env.sh.bak.$(date +%Y%m%d%H%M%S)"
    sed -i -E '/^[[:space:]]*(export[[:space:]]+)?COUNT_INTERFACE=/d' "$NY_DIR/env.sh"
  fi
  systemctl daemon-reload
  systemctl restart "$NY_SVC" || ylw "重启 $NY_SVC 失败，请手动检查"
  systemctl disable --now "nya-netns-sync@$NAME.timer" >/dev/null 2>&1 || true
  systemctl disable --now "nya-netns@$NAME.service" >/dev/null 2>&1 || true
  cmd_down "$NAME"
  rm -rf "/etc/netns/$NAME" "$CONF_DIR/$NAME.conf"
  grn "已卸载 $NAME，$NY_SVC 已回到主网卡"
}

menu() {
  need_root
  echo "==== nyanpass 独立网卡 ===="
  echo "  1) 安装 / 绑定网卡"
  echo "  2) 卸载网卡"
  echo "  3) 查看状态"
  echo "  0) 退出"
  local c
  read -rp "请选择: " c
  case "$c" in
    1) do_install ;;
    2) do_uninstall ;;
    3) do_status ;;
    *) exit 0 ;;
  esac
}

case "${1:-}" in
  up)     need_root; cmd_up "${2:?缺少名称}" ;;
  down)   need_root; cmd_down "${2:?缺少名称}" ;;
  sync)   need_root; cmd_sync "${2:?缺少名称}" "${3:-}" ;;
  status) need_root; do_status ;;
  *)      menu ;;
esac
