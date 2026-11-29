#!/usr/bin/env bash
# NY 单实例 IPv4 网络隔离。下载后用 sudo bash ny-netns.sh 运行。
# 适用 systemd 节点；需要 iproute2、iptables、python3、flock。
set -Eeuo pipefail
export LC_ALL=C
umask 077

fail() { printf '错误：%s\n' "$*" >&2; exit 1; }
ask() { read -r -p "$1" "$2" </dev/tty; }
valid_if() { [[ $1 =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]{0,14}$ && $1 != lo ]]; }

# 按目标目录原子替换。只有内容变化时才更新文件。
put() {
    local path=$1 mode=$2 tmp
    tmp=$(mktemp -- "$path.tmp.XXXXXX")
    cat >"$tmp"
    if [[ -f $path ]] && cmp -s "$tmp" "$path"; then rm -f "$tmp"; return; fi
    chmod "$mode" "$tmp"
    mv -T "$tmp" "$path"
}

ports_ok() {
    local token low high
    [[ -z $1 ]] && return 0
    [[ $1 =~ ^[0-9]+(-[0-9]+)?(,[0-9]+(-[0-9]+)?)*$ ]] || return 1
    local -a parts
    IFS=, read -ra parts <<<"$1"
    for token in "${parts[@]}"; do
        low=${token%-*}; high=${token##*-}
        [[ $low =~ ^[1-9][0-9]{0,4}$ && $high =~ ^[1-9][0-9]{0,4}$ ]] || return 1
        (( low <= high && high <= 65535 )) || return 1
    done
}

rule() {
    local table=$1 chain=$2
    shift 2
    if ! iptables -w 5 -t "$table" -C "$chain" "$@" 2>/dev/null; then
        iptables -w 5 -t "$table" -I "$chain" 1 "$@"
    fi
}

# 挑一个和宿主机现有 IPv4 路由、其他已配置实例均不重叠的 /30。
choose_pair() {
    python3 - <<'PY'
import glob, ipaddress as ip, json, subprocess, sys
rows = json.loads(subprocess.check_output(["ip","-j","-4","route","show","table","all"]))
used = [ip.ip_network(r["dst"], strict=False) for r in rows if r.get("dst") not in (None,"default","0.0.0.0/0")]
for f in glob.glob("/etc/ny-netns/*/addresses"):
    with open(f) as stream:
        used.append(ip.ip_network(stream.readline().strip()+"/30", strict=False))
for block in ip.ip_network("10.253.0.0/16").subnets(new_prefix=30):
    if not any(block.overlaps(n) for n in used):
        print(*block.hosts(), sep="\n")
        break
else:
    sys.exit("没有可用的 /30 子网")
PY
}

setup_network() {
    local uplink pair idx remote_idx proto spec port
    local -a ranges
    mapfile -t pair <"$dir/addresses"
    local gw=${pair[0]} addr=${pair[1]}
    uplink=$(ip -4 route get 1.1.1.1 | awk 'NR==1 {for(i=1;i<NF;i++) if($i=="dev"){print $(i+1);exit}}')
    [[ -n $uplink && $uplink != "$peer" ]] || fail "找不到 IPv4 出口"
    if [[ -e /run/netns/$ns ]]; then
        [[ $(ip netns exec "$ns" cat /sys/class/net/lo/ifalias) == "$tag" ]] ||
            fail "命名空间 $ns 已存在，归属不符，已跳过"
    else
        ip netns add "$ns"
        ip -n "$ns" link set lo alias "$tag"
    fi
    if ip link show dev "$peer" >/dev/null 2>&1 || ip -n "$ns" link show dev "$nic" >/dev/null 2>&1; then
        [[ $(cat "/sys/class/net/$peer/ifalias" 2>/dev/null) == "$tag" ]] ||
            fail "已有网卡归属不符，已跳过"
        idx=$(cat "/sys/class/net/$peer/ifindex")
        remote_idx=$(ip netns exec "$ns" cat "/sys/class/net/$nic/iflink")
        [[ $idx == "$remote_idx" ]] || fail "已有网卡的 veth 对端不符"
    else
        ip link add "$peer" type veth peer name "$nic" netns "$ns"
        ip link set "$peer" alias "$tag"
    fi
    ip address replace "$gw/30" dev "$peer"
    ip link set "$peer" up
    ip -n "$ns" link set lo up
    ip -n "$ns" address replace "$addr/30" dev "$nic"
    ip -n "$ns" link set "$nic" up
    ip -n "$ns" route replace default via "$gw" dev "$nic"
    # 预建虚拟网卡时，公网端口仍留给正在运行的服务。
    if [[ ${1:-} == prepare ]]; then return; fi
    # 只打开该 veth 和上行接口的 IPv4 转发，保留系统默认路由。
    printf '1\n' >"/proc/sys/net/ipv4/conf/$peer/forwarding"
    printf '1\n' >"/proc/sys/net/ipv4/conf/$uplink/forwarding"
    rule nat POSTROUTING -s "$addr/32" -o "$uplink" -j MASQUERADE
    rule filter FORWARD -i "$peer" -s "$addr/32" -o "$uplink" -j ACCEPT
    rule filter FORWARD -i "$uplink" -o "$peer" -d "$addr/32" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
    for proto in tcp udp; do
        spec=$(cat "$dir/$proto")
        IFS=, read -ra ranges <<<"$spec"
        for port in "${ranges[@]}"; do
            port=${port/-/:}
            rule nat PREROUTING -i "$uplink" -m addrtype --dst-type LOCAL -p "$proto" --dport "$port" -j DNAT --to-destination "$addr"
            rule filter FORWARD -i "$uplink" -o "$peer" -d "$addr/32" -p "$proto" --dport "$port" -m conntrack --ctstate DNAT -j ACCEPT
        done
    done
}

[[ $EUID == 0 ]] || fail "请用 sudo bash 运行"
for cmd in ip iptables python3 flock systemctl; do command -v "$cmd" >/dev/null || fail "缺少 $cmd"; done
exec 9>/run/ny-netns.lock
flock -x 9
if [[ ${1:-} == --up ]]; then nic=${2:?}; else
    ask '你的虚拟网卡名（如 ny0）: ' nic
fi
valid_if "$nic" || fail "网卡名限 1–15 位字母、数字、下划线或连字符"
ns=ny-"$nic"
tag=ny-netns:"$nic"
peer=nyh$(printf '%s' "$nic" | sha256sum | cut -c1-12)
dir=/etc/ny-netns/"$nic"
helper=ny-netns-"$nic".service
if [[ ${1:-} == --up ]]; then setup_network; exit; fi

ask 'NY 实例的 env.sh 绝对路径或安装目录 [/opt/nyanpass]: ' target
target=${target:-/opt/nyanpass}
[[ -d $target ]] && target=${target%/}/env.sh
[[ $target == /*/env.sh && -d $(dirname -- "$target") && ! -L $target ]] || fail "请指定已存在的安装目录或其中的 env.sh"
target=$(realpath -m -- "$target")
guess=$(basename -- "$(dirname -- "$target")")
ask "NY 的 systemd 服务名 [$guess]: " unit
unit=${unit:-$guess}; unit=${unit%.service}
[[ $unit =~ ^[a-zA-Z0-9_@.-]+$ && $unit != .* && $unit != -* && $unit != ny-netns-* ]] || fail "服务名无效"
unit+=.service
[[ $(systemctl show -p LoadState --value "$unit") == loaded ]] || fail "找不到 $unit"
drop=/etc/systemd/system/"$unit".d/90-ny-netns.conf
if [[ -e $drop ]]; then
    grep -Fxq "# $tag" "$drop" || fail "该服务已有其他实例的配置"
fi
if [[ -f $dir/unit ]]; then
    [[ $(cat "$dir/unit") == "$unit" && $(cat "$dir/target") == "$target" ]] ||
        fail "该网卡已经分配给另一实例，已跳过"
fi
if ip link show dev "$nic" >/dev/null 2>&1; then fail "宿主机已存在同名网卡 $nic，已跳过"; fi
if [[ -e /run/netns/$ns ]]; then
    [[ $(ip netns exec "$ns" cat /sys/class/net/lo/ifalias) == "$tag" ]] || fail "已有同名命名空间，已跳过"
fi
if ip link show dev "$peer" >/dev/null 2>&1; then
    [[ $(cat "/sys/class/net/$peer/ifalias") == "$tag" ]] || fail "宿主机对端网卡同名，已跳过"
fi

install -d -m 700 "$dir"
if [[ ! -f $dir/tcp || ! -f $dir/udp ]]; then
    printf '%s\n' '请仅填写分配给这个实例的公网入站端口。如需被动隧道，请先固定隧道监听端口。'
    ask 'TCP 端口（如 12345,20000-20100；纯出站留空）: ' tcp
    ask 'UDP 端口（同上）: ' udp
    ports_ok "$tcp" && ports_ok "$udp" || fail "端口格式无效"
    printf '%s\n' "$tcp" | put "$dir/tcp" 600
    printf '%s\n' "$udp" | put "$dir/udp" 600
fi
if [[ ! -f $dir/resolv.conf ]]; then
    dns=$(awk '$1=="nameserver" && $2 ~ /^[0-9.]+$/ && $2 !~ /^127\./ {print $2;exit}' /etc/resolv.conf)
    if [[ -z $dns && -r /run/systemd/resolve/resolv.conf ]]; then
        dns=$(awk '$1=="nameserver" && $2 ~ /^[0-9.]+$/ && $2 !~ /^127\./ {print $2;exit}' /run/systemd/resolve/resolv.conf)
    fi
    ask "命名空间可达的 IPv4 DNS 服务器 [$dns]: " answer
    dns=${answer:-$dns}
    python3 -c 'import sys,ipaddress; a=ipaddress.IPv4Address(sys.argv[1]);sys.exit(a.is_loopback or a.is_unspecified or a.is_multicast)' "$dns" || fail "DNS 地址无效"
    printf 'nameserver %s\n' "$dns" | put "$dir/resolv.conf" 644
fi
if [[ ! -s $dir/addresses ]]; then
    pair=$(choose_pair)
    printf '%s\n' "$pair" | put "$dir/addresses" 600
fi
printf '%s\n' "$unit" | put "$dir/unit" 600
printf '%s\n' "$target" | put "$dir/target" 600
put "$dir/setup.sh" 700 <"$0"
unitfile=/etc/systemd/system/"$helper"
[[ ! -e $unitfile ]] || grep -Fxq "# $tag" "$unitfile" || fail "$unitfile 已被占用"
put "$unitfile" 644 <<EOF
# $tag
[Unit]
Description=IPv4 network for $unit
Wants=network-online.target
After=network-online.target
Before=$unit

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/bash $dir/setup.sh --up $nic
EOF
setup_network prepare
mkdir -p -- "$(dirname "$drop")"
put "$drop" 644 <<EOF
# $tag
[Unit]
Requires=$helper
After=$helper

[Service]
NetworkNamespacePath=/run/netns/$ns
BindReadOnlyPaths=$dir/resolv.conf:/etc/resolv.conf
Environment=COUNT_INTERFACE=$nic
EOF
line="export COUNT_INTERFACE='$nic'"
if [[ -e $target ]]; then
    [[ -f $target ]] || fail "$target 不是普通文件"
    if [[ $(tail -n 1 -- "$target") != "$line" ]]; then
        backup=$(mktemp -- "$target.bak.XXXXXX")
        cp -p -- "$target" "$backup"
        tmp=$(mktemp -- "$target.tmp.XXXXXX")
        cp -p -- "$target" "$tmp"
        printf '\n%s\n' "$line" >>"$tmp"
        mv -T "$tmp" "$target"
        printf '原 env.sh 已备份至 %s\n' "$backup"
    fi
else
    printf '%s\n' "$line" | put "$target" 644
fi
systemctl daemon-reload
# helper 自己也会拿锁。
flock -u 9
printf '配置已保存。生效后查看计数：ip -n %s -s link show %s\n' "$ns" "$nic"
pid=$(systemctl show "$unit" -p MainPID --value)
if [[ $pid != 0 && /proc/$pid/ns/net -ef /run/netns/$ns ]]; then
    /bin/bash "$dir/setup.sh" --up "$nic"
    printf '%s 已在目标命名空间运行，跳过重启。\n' "$unit"
else
    ask "现在重启 $unit 以切换网络？[y/N] " restart
    if [[ $restart == [yY] ]]; then
        systemctl restart "$unit"
        pid=$(systemctl show "$unit" -p MainPID --value)
        [[ $pid != 0 && /proc/$pid/ns/net -ef /run/netns/$ns ]] || fail "请检查 $unit 的启动日志"
        printf '%s 已切换。\n' "$unit"
    else
        printf '待生效。准备好后执行：systemctl restart %s\n' "$unit"
    fi
fi
