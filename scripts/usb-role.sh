#!/bin/sh
# OpenStick USB 角色切换工具
#   host   : USB 口作为主机，可接 USB Hub / USB 网卡（会断开 usb0 RNDIS）
#   gadget : USB 口作为设备，恢复 usb0 RNDIS + ADB（默认）
#   auto   : 开机先试 host，若 15s 内没有检测到已连线的 USB 网卡则切回 gadget；
#            host 模式下网卡断开 30s 也会切回 gadget
#   status : 查看当前角色、USB 网卡与地址
# 用法: usb-role.sh [host|gadget|auto|status]
set -u

ROLE_FILE=""
ROLE_KIND=""

ensure_debugfs() {
    if [ ! -d /sys/kernel/debug/usb ] && ! mountpoint -q /sys/kernel/debug 2>/dev/null; then
        mount -t debugfs none /sys/kernel/debug 2>/dev/null || true
    fi
}

# 优先 /sys/class/usb_role/*/role（新内核 usb_role 类，值 host/device），
# 退而求其次 /sys/kernel/debug/usb/ci_hdrc.*/role（值 host/gadget）
find_role_file() {
    for d in /sys/class/usb_role/*; do
        if [ -e "$d/role" ]; then
            ROLE_FILE="$d/role"
            ROLE_KIND="sysfs"
            return 0
        fi
    done
    ensure_debugfs
    for d in /sys/kernel/debug/usb/ci_hdrc.*; do
        if [ -e "$d/role" ]; then
            ROLE_FILE="$d/role"
            ROLE_KIND="debugfs"
            return 0
        fi
    done
    return 1
}

set_role() {
    if ! find_role_file; then
        echo "usb-role: 找不到 USB 角色切换接口（/sys/class/usb_role/*/role 与 debugfs 都没有）" >&2
        return 1
    fi
    case "$ROLE_KIND:$1" in
        sysfs:host)     val=host ;;
        sysfs:gadget)   val=device ;;
        debugfs:host)   val=host ;;
        debugfs:gadget) val=gadget ;;
        *) echo "usb-role: 未知角色 $1" >&2; return 1 ;;
    esac
    if ! echo "$val" > "$ROLE_FILE" 2>/dev/null; then
        echo "usb-role: 写入 $ROLE_FILE 失败（需要 root）" >&2
        return 1
    fi
    echo "usb-role: $ROLE_FILE <- $val"
}

get_role() {
    find_role_file || return 1
    v=$(cat "$ROLE_FILE" 2>/dev/null)
    case "$v" in
        device|gadget) echo gadget ;;
        host) echo host ;;
        *) echo "$v" ;;
    esac
}

# 列出 carrier=1 的 USB 网卡（排除 gadget 的 usb*、无线 wlan* 等）
list_up_eth() {
    for p in /sys/class/net/*; do
        iface=${p##*/}
        case "$iface" in
            lo|usb*|wlan*|sit*|docker*|veth*|br*|zram*) continue ;;
        esac
        [ -e "$p/device" ] || continue
        [ "$(cat "$p/carrier" 2>/dev/null)" = "1" ] && echo "$iface"
    done
}

iface_has_ip() {
    ip -4 addr show dev "$1" 2>/dev/null | grep -q 'inet '
}

# 给网口自动配 DHCP（优先 NetworkManager，其次 dhclient/udhcpc）
ensure_ip() {
    iface=$1
    iface_has_ip "$iface" && return 0

    if command -v nmcli >/dev/null 2>&1; then
        nmcli device set "$iface" managed yes >/dev/null 2>&1 || true
        if ! nmcli -t -f DEVICE con show --active 2>/dev/null | grep -qx "$iface"; then
            nmcli con add type ethernet ifname "$iface" con-name "usb-eth-$iface" \
                ipv4.method auto connection.autoconnect yes >/dev/null 2>&1 || true
            nmcli con up "usb-eth-$iface" >/dev/null 2>&1 || true
        fi
    elif command -v dhclient >/dev/null 2>&1; then
        dhclient -1 "$iface" >/dev/null 2>&1 || true
    elif command -v udhcpc >/dev/null 2>&1; then
        udhcpc -i "$iface" -n -q >/dev/null 2>&1 || true
    fi

    i=0
    while [ "$i" -lt 15 ]; do
        iface_has_ip "$iface" && return 0
        sleep 1
        i=$((i + 1))
    done
    return 1
}

do_auto() {
    set_role host || exit 1

    # 等 USB Hub + 网卡枚举、网线 carrier 起来，最多 15s
    up=""
    i=0
    while [ "$i" -lt 15 ]; do
        up=$(list_up_eth | head -n 1)
        [ -n "$up" ] && break
        sleep 1
        i=$((i + 1))
    done

    if [ -z "$up" ]; then
        echo "usb-role: 15s 内未检测到已连线的 USB 网卡，切回 gadget (RNDIS)"
        set_role gadget
        exit 0
    fi

    echo "usb-role: host 模式，检测到 USB 网口 $up，开始 DHCP ..."
    if ensure_ip "$up"; then
        echo "usb-role: $up 已获取地址: $(ip -4 -o addr show dev "$up" | awk '{print $4}')"
    else
        echo "usb-role: $up link 已 up 但暂未拿到 IP（保留 host 模式，后台继续重试）"
    fi

    # 看门狗：host 模式下网卡 carrier 连续消失 30s 则切回 gadget
    miss=0
    while :; do
        sleep 5
        cur=$(list_up_eth | head -n 1)
        if [ -z "$cur" ]; then
            miss=$((miss + 1))
            if [ "$miss" -ge 6 ]; then
                echo "usb-role: USB 网卡已断开 30s，切回 gadget (RNDIS)"
                set_role gadget
                exit 0
            fi
        else
            miss=0
            iface_has_ip "$cur" || ensure_ip "$cur" >/dev/null 2>&1 || true
        fi
    done
}

case "${1:-auto}" in
    host)   set_role host ;;
    gadget) set_role gadget ;;
    status)
        echo "role: $(get_role 2>/dev/null || echo unknown)"
        for e in $(list_up_eth); do
            echo "usb-eth: $e ($(ip -4 -o addr show dev "$e" 2>/dev/null | awk '{print $4}'))"
        done
        ip -br addr 2>/dev/null || true
        ;;
    auto)   do_auto ;;
    *)
        echo "用法: $0 host|gadget|auto|status" >&2
        exit 2
        ;;
esac
