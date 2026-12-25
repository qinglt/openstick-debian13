#!/bin/sh
# 首次启动把 rootfs 文件系统扩到整个 rootfs 分区（在线扩容，不丢数据）。
#
# 背景：rootfs.bin 里的 ext4 只有 ROOTFS_MB（默认 1536 MiB），而 GPT 里
# rootfs 分区（mmcblk0p14）占满整块 eMMC 的剩余空间（约 3.4 GiB）。
# 由 openstick-growroot.service 在首次启动时执行一次，之后靠 stamp 文件跳过。
set -eu

DEV=/dev/disk/by-partlabel/rootfs
STAMP=/var/lib/openstick-growroot.done

[ -e "$STAMP" ] && exit 0
[ -b "$DEV" ] || exit 0

# 文件系统已经和分区一样大时，resize2fs 会打印 "Nothing to do!" 并返回 0
resize2fs "$DEV"
sync
mkdir -p "${STAMP%/*}"
touch "$STAMP"
