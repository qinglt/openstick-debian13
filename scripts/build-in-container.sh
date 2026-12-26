#!/bin/bash
# 在 Debian 13 (trixie) 容器内执行：
#   克隆 kinsamanka/OpenStick-Builder -> 打 Debian 13 / UFI001C 补丁 -> 构建 -> 收集产物
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RELEASE="${RELEASE:-trixie}"
BOARD="${BOARD:-thwc-ufi001c}"
ROOTFS_MB="${ROOTFS_MB:-1536}"
# FREE_MPSS=1: 删除 DTB 里 modem 的保留内存（+86 MiB，4G 不可用）；=0: 保留 LTE 支持
FREE_MPSS_RAW="${FREE_MPSS:-1}"
# OC14=1: 实验性 CPU 超频到 1.4016 GHz（仅 DTB 追加 OPP 档位，复用 6.6 a53pll 静态表，不调压）
OC14_RAW="${OC14:-0}"
OUT_DIR="${OUT_DIR:-/work/out}"
WORK="${WORK:-/tmp/openstick-build}"
BUILDER_REPO="${BUILDER_REPO:-https://github.com/kinsamanka/OpenStick-Builder.git}"

case "$FREE_MPSS_RAW" in
  1 | true | TRUE | yes | YES) FREE_MPSS=1 ;;
  0 | false | FALSE | no | NO) FREE_MPSS=0 ;;
  *) echo "FREE_MPSS 参数非法: $FREE_MPSS_RAW（应为 1/0）" >&2; exit 1 ;;
esac
case "$OC14_RAW" in
  1 | true | TRUE | yes | YES) OC14=1 ;;
  0 | false | FALSE | no | NO) OC14=0 ;;
  *) echo "OC14 参数非法: $OC14_RAW（应为 1/0）" >&2; exit 1 ;;
esac
case "$BOARD" in
  "" | *[!a-z0-9-]*) echo "BOARD 参数非法: $BOARD" >&2; exit 1 ;;
esac
# UFI003 与 UFI001C 共用同一份设备树（内核只提供 msm8916-thwc-ufi001c.dtb），
# 避免选错板型名时在 [5/7] 才报“找不到设备树”，这里统一归一化。
case "$BOARD" in
  thwc-ufi003 | thwc-ufi003-* | ufi003)
    echo "提示: BOARD=$BOARD 与 UFI001C 共用设备树，已归一化为 thwc-ufi001c"
    BOARD="thwc-ufi001c"
    ;;
esac
case "$ROOTFS_MB" in
  "" | *[!0-9]*) echo "ROOTFS_MB 参数非法: $ROOTFS_MB" >&2; exit 1 ;;
esac

export DEBIAN_FRONTEND=noninteractive

echo "==> 安装 git / python3"
apt-get update -qq
apt-get install -y -qq --no-install-recommends git ca-certificates python3 cpio

echo "==> 克隆 OpenStick-Builder (含子模块)"
rm -rf "$WORK"
mkdir -p "$WORK"
git clone --depth 1 --recurse-submodules "$BUILDER_REPO" "$WORK/OpenStick-Builder"
cd "$WORK/OpenStick-Builder"

echo "==> 打补丁: Debian 13 (trixie) + UFI001C"

# 1) trixie 里 libconfig9 已不存在，改用 libconfig11（对应上游 PR #32）
sed -i 's/\blibconfig9\b/libconfig11/g' scripts/setup.sh
grep -q 'libconfig11' scripts/setup.sh || { echo "libconfig 补丁失败"; exit 1; }

# 2) trixie 的 NetworkManager / wpa_supplicant 下热点需要固定信道、关闭 PMF、固定 MAC 才能起来（对应上游 PR #32）
sed -i '/^band=bg$/a channel=6\ncloned-mac-address=permanent' configs/hotspot.nmconnection
sed -i '/^key-mgmt=wpa-psk$/a pmf=1' configs/hotspot.nmconnection
grep -q '^channel=6' configs/hotspot.nmconnection || { echo "hotspot 补丁失败"; exit 1; }
grep -q '^pmf=1' configs/hotspot.nmconnection || { echo "hotspot 补丁失败"; exit 1; }

# 3) 默认设备树从 UZ801 改为 UFI001C
sed -i "s/msm8916-yiming-uz801v3\.dtb/msm8916-${BOARD}.dtb/g" configs/extlinux.conf
grep -q "msm8916-${BOARD}.dtb" configs/extlinux.conf || { echo "extlinux 设备树补丁失败"; exit 1; }
# 3b) 固件 initramfs（regulatory.db，见 5e）+ 默认无线法规域 CN
grep -q '^initrd ' configs/extlinux.conf || sed -i '/^linux /a initrd /initramfs.gz' configs/extlinux.conf
grep -q 'ieee80211_regdom=' configs/extlinux.conf || sed -i '/^append /s/$/ cfg80211.ieee80211_regdom=CN/' configs/extlinux.conf
grep -q '^initrd /initramfs.gz' configs/extlinux.conf || { echo "extlinux initrd 补丁失败"; exit 1; }
grep -q 'cfg80211.ieee80211_regdom=CN' configs/extlinux.conf || { echo "extlinux regdom 补丁失败"; exit 1; }

# 4) rootfs 镜像大小可配置（上游写死为 1610612736 = 1536 MiB）
ROOTFS_BYTES=$((ROOTFS_MB * 1024 * 1024))
sed -i "s/truncate -s 1610612736 rootfs\.raw/truncate -s ${ROOTFS_BYTES} rootfs.raw/" scripts/build_images.sh
grep -q "truncate -s ${ROOTFS_BYTES} rootfs.raw" scripts/build_images.sh || { echo "rootfs 大小补丁失败"; exit 1; }

# 5) 装上 zram-tools：512MB 内存下用压缩 swap 当“内存扩容”（配置在 [5/7] 里写）
sed -i 's/^    wpasupplicant$/    wpasupplicant zram-tools/' scripts/setup.sh
grep -q 'wpasupplicant zram-tools' scripts/setup.sh || { echo "zram-tools 补丁失败"; exit 1; }

# 6) debian:trixie 基础镜像里没有 mkfs.ext2 / mkfs.ext4（e2fsprogs），上游 install_deps.sh 也没装，
#    打包 boot/rootfs 时会报 mkfs.ext2: not found；顺带显式装上 util-linux（mount/umount/truncate）
sed -i 's|^    fdisk \\$|    e2fsprogs \\\n    fdisk \\|' scripts/install_deps.sh
grep -q '^    e2fsprogs \\$' scripts/install_deps.sh || { echo "e2fsprogs 补丁失败"; exit 1; }
sed -i 's|^    unzip \\$|    unzip \\\n    util-linux \\|' scripts/install_deps.sh
grep -q '^    util-linux \\$' scripts/install_deps.sh || { echo "util-linux 补丁失败"; exit 1; }

echo "==> 上游改动一览"
git --no-pager diff

echo "==> [1/7] 安装构建依赖"
./scripts/install_deps.sh

echo "==> [2/7] 编译 hyp / lk1st (aboot)"
./scripts/build_hyp_aboot.sh

echo "==> [3/7] 生成 GPT 并提取高通固件"
./scripts/extract_fw.sh

echo "==> [4/7] 注册 arm64 binfmt_misc 并 debootstrap Debian ${RELEASE} (arm64) 并安装软件包"
# 容器里没有 systemd，qemu-user-static 的 binfmt 配置不会被自动加载；
# 手动挂载 binfmt_misc 并把 Debian 自带的 qemu-aarch64 配置写进内核 register，
# 否则 chroot 里执行 arm64 的 grep/apt-config 会报 Exec format error。
BINFMT_DIR=/proc/sys/fs/binfmt_misc
if [ ! -e "$BINFMT_DIR/register" ]; then
  mkdir -p "$BINFMT_DIR"
  mount -t binfmt_misc binfmt_misc "$BINFMT_DIR" || true
fi
if [ ! -e "$BINFMT_DIR/register" ]; then
  echo "无法挂载 binfmt_misc，docker run 需要 --privileged" >&2
  exit 1
fi
if [ ! -e "$BINFMT_DIR/qemu-aarch64" ]; then
  if [ -r /usr/share/qemu/binfmt.d/qemu-aarch64.conf ]; then
    cat /usr/share/qemu/binfmt.d/qemu-aarch64.conf > "$BINFMT_DIR/register" || true
  fi
fi
if [ ! -e "$BINFMT_DIR/qemu-aarch64" ]; then
  # 兜底：直接指定静态解释器 /usr/bin/qemu-aarch64-static（容器内为 x86_64 程序）
  printf '%b\n' ':qemu-aarch64:M::\x7f\x45\x4c\x46\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\xb7\x00:\xff\xff\xff\xff\xff\xff\xff\x00\xff\xff\xff\xff\xff\xff\xff\xff\xfe\xff\xff\xff:/usr/bin/qemu-aarch64-static:PF' > "$BINFMT_DIR/register" || true
fi
[ -e "$BINFMT_DIR/qemu-aarch64" ] || { echo "qemu-aarch64 binfmt 注册失败" >&2; exit 1; }
head -n 3 "$BINFMT_DIR/qemu-aarch64"

RELEASE="$RELEASE" ./scripts/debootstrap.sh

echo "==> [5/7] rootfs 调优: zram + $( [ "$FREE_MPSS" = 1 ] && echo '删除 modem 保留内存 (+86 MiB)' || echo '保留 4G 调制解调器内存' )$( [ "$OC14" = 1 ] && echo ' + CPU 1.4GHz 实验超频 (DTB-only)' || true )"
ROOTFS="$PWD/rootfs"
DTB="$ROOTFS/boot/dtbs/qcom/msm8916-${BOARD}.dtb"
[ -d "$ROOTFS/boot/dtbs/qcom" ] || { echo "rootfs 里没有 /boot/dtbs/qcom"; exit 1; }
[ -f "$DTB" ] || {
  echo "找不到设备树: $DTB" >&2
  echo "  rootfs 内可用的 UFI 设备树: $(ls "$ROOTFS/boot/dtbs/qcom" | grep -i -E 'ufi|thwc' | tr '\n' ' ')" >&2
  echo "  UFI001C / UFI003 都应使用 BOARD=thwc-ufi001c" >&2
  exit 1
}

# 5a) zram 配置：lz4 压缩（A53 上延迟低、发热小），容量为可用内存的 75%，优先级高于任何磁盘 swap
mkdir -p "$ROOTFS/etc/default"
cat > "$ROOTFS/etc/default/zramswap" <<'EOF'
# 由 openstick-debian13 构建脚本生成
ALGO=lz4
PERCENT=75
PRIORITY=100
EOF
mkdir -p "$ROOTFS/etc/systemd/system/multi-user.target.wants"
ln -sf /usr/lib/systemd/system/zramswap.service \
       "$ROOTFS/etc/systemd/system/multi-user.target.wants/zramswap.service"

# 5b) 可选：删掉 DTB 中 modem 的保留内存（= 旧超频包“释放内存版”v 镜像的做法）
if [ "$FREE_MPSS" = "1" ]; then
  python3 "$SCRIPT_DIR/patch-dtb.py" free-mpss "$DTB"
  # modem 都删了，顺手屏蔽两个只为调制解调器服务的 systemd 服务（省几 MB 内存）
  for svc in ModemManager.service rmtfs.service; do
    ln -sf /dev/null "$ROOTFS/etc/systemd/system/$svc"
  done
fi

# 5b2) 可选（实验）：CPU 超频到 1.4016 GHz，仅 DTB 追加 CPU OPP 档位。
#      6.6 a53pll 静态表自带 1094.4/1152/1209.6/1248/1363.2/1401.6 MHz，
#      但 CPU OPP 表只暴露到 998.4 MHz；补上后 cpufreq 才能请求这些频率。
#      不修改电压，属实验性选项，可能不稳定/挂死；回退重刷原 boot.bin 即可。
if [ "$OC14" = "1" ]; then
  python3 "$SCRIPT_DIR/patch-dtb.py" oc-14 "$DTB"
fi

# 5c) 内置 WiFi / 视频 / 法规固件
#     新 GPT 里 modem 与 persist 分区是空的（原厂分区表没有这两个分区），
#     msm-firmware-loader 从分区里提不到任何 blob，必须把固件直接放进 rootfs 的 /lib/firmware：
#       - wcnss.* + wlan/prima/WCNSS_qcom_wlan_nv.bin  -> WiFi (wcn36xx) 与热点
#       - qcom/venus-1.8/venus.*                       -> 视频硬件编解码
#       - regulatory.db + regulatory.db.p7s            -> 无线法规域（wireless-regdb）
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
[ -d "$REPO_ROOT/firmware" ] || { echo "找不到固件目录: $REPO_ROOT/firmware"; exit 1; }
mkdir -p "$ROOTFS/lib/firmware"
cp -a "$REPO_ROOT/firmware/." "$ROOTFS/lib/firmware/"
chmod -R u=rwX,go=rX "$ROOTFS/lib/firmware"
for f in wcnss.mdt wcnss.b00 wlan/prima/WCNSS_qcom_wlan_nv.bin \
         qcom/venus-1.8/venus.mdt regulatory.db regulatory.db.p7s; do
  [ -f "$ROOTFS/lib/firmware/$f" ] || { echo "固件缺失: $f"; exit 1; }
done

# 5d) msm-firmware-loader.service 里 RequiresMountsFor 写在了 [Service] 段（systemd 会警告并忽略），挪回 [Unit]
for unit in "$ROOTFS/etc/systemd/system/msm-firmware-loader.service" \
            "$ROOTFS/usr/lib/systemd/system/msm-firmware-loader.service"; do
  if [ -f "$unit" ] && grep -q '^RequiresMountsFor=' "$unit"; then
    sed -i '/^RequiresMountsFor=/d' "$unit"
    sed -i '/^\[Unit\]/a RequiresMountsFor=/lib/firmware /usr/sbin' "$unit"
  fi
done

# 5e) 固件 initramfs：regulatory.db 在内核 initcall 阶段（约 0.9s）就被请求，此时 rootfs 还没挂载
#     （约 1.1s），只放 /lib/firmware 会报 -2；把 regulatory.db(.p7s) 打进无 /init 的 initramfs，
#     内核会继续挂载真实 rootfs。注意用 2022.04.08 的 upstream 签名：6.6 内核内置的 regulatory key
#     不认 2026 版新签名（会报 malformed or signature is missing/invalid）。
IR_DIR=$(mktemp -d)
mkdir -p "$IR_DIR/lib/firmware" "$ROOTFS/boot"
cp "$ROOTFS/lib/firmware/regulatory.db" "$ROOTFS/lib/firmware/regulatory.db.p7s" "$IR_DIR/lib/firmware/"
( cd "$IR_DIR" && find . | cpio -H newc -o --owner=0:0 2>/dev/null | gzip -9 ) > "$ROOTFS/boot/initramfs.gz"
rm -rf "$IR_DIR"
[ -s "$ROOTFS/boot/initramfs.gz" ] || { echo "initramfs 生成失败"; exit 1; }

# 5f) 若 rootfs 里也有 extlinux.conf（build_images.sh 可能直接拷它到 boot 分区），同样加上 initrd 与 regdom
for cfg in configs/extlinux.conf "$ROOTFS/boot/extlinux/extlinux.conf"; do
  [ -f "$cfg" ] || continue
  grep -q '^initrd ' "$cfg" || sed -i '/^linux /a initrd /initramfs.gz' "$cfg"
  grep -q 'ieee80211_regdom=' "$cfg" || sed -i '/^append /s/$/ cfg80211.ieee80211_regdom=CN/' "$cfg"
  grep -q '^initrd /initramfs.gz' "$cfg" && grep -q 'cfg80211.ieee80211_regdom=CN' "$cfg" \
    || { echo "extlinux 固件启动参数补丁失败: $cfg"; exit 1; }
done

# 5g) 首次启动自动扩容 rootfs：镜像里的 ext4 只有 ROOTFS_MB（默认 1536 MiB），
#     而 GPT 的 rootfs 分区（mmcblk0p14）占满整块 eMMC 剩余空间（约 3.4 GiB）。
#     首次启动时由 openstick-growroot.service 在线 resize2fs 一次（stamp 文件保证只跑一次）。
install -D -m 755 "$SCRIPT_DIR/rootfs-growroot.sh" "$ROOTFS/usr/sbin/openstick-growroot.sh"
mkdir -p "$ROOTFS/etc/systemd/system/multi-user.target.wants"
cat > "$ROOTFS/etc/systemd/system/openstick-growroot.service" <<'EOF'
[Unit]
Description=Expand rootfs filesystem to fill rootfs partition (first boot)
After=local-fs.target systemd-remount-fs.service
ConditionPathExists=!/var/lib/openstick-growroot.done

[Service]
Type=oneshot
ExecStart=/usr/sbin/openstick-growroot.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
ln -sf /etc/systemd/system/openstick-growroot.service \
       "$ROOTFS/etc/systemd/system/multi-user.target.wants/openstick-growroot.service"

# 5h) USB 角色自动切换（host 接 USB 网卡 / gadget RNDIS）：
#     默认 auto：开机先试 host，15s 内无已连线 USB 网卡则切回 gadget；
#     可在 /etc/default/openstick-usb-role 改 USB_ROLE=host|gadget|auto
install -D -m 755 "$SCRIPT_DIR/usb-role.sh" "$ROOTFS/usr/local/sbin/usb-role.sh"
install -D -m 644 "$SCRIPT_DIR/openstick-usb-role.service" \
    "$ROOTFS/etc/systemd/system/openstick-usb-role.service"
mkdir -p "$ROOTFS/etc/default"
echo 'USB_ROLE=auto' > "$ROOTFS/etc/default/openstick-usb-role"
ln -sf /etc/systemd/system/openstick-usb-role.service \
       "$ROOTFS/etc/systemd/system/multi-user.target.wants/openstick-usb-role.service"

# 重新打包 rootfs.tgz（后面的 build_images.sh 用的是它）
tar cpzf rootfs.tgz --exclude="usr/bin/qemu-aarch64-static" -C rootfs .

echo "==> [6/7] 编译 gt (USB gadget)"
./scripts/build_gt.sh

echo "==> [7/7] 打包 boot.bin / rootfs.bin"
./scripts/build_images.sh

echo "==> 收集产物到 ${OUT_DIR}"
rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR"
cp files/gpt_both0.bin files/aboot.mbn files/hyp.mbn files/rpm.mbn files/sbl1.mbn \
   files/tz.mbn files/boot.bin files/rootfs.bin "$OUT_DIR"/

KERNEL_APK=$(grep -o 'linux-postmarketos-qcom-msm8916-[0-9A-Za-z._-]*\.apk' scripts/debootstrap.sh | head -n1 || true)
{
  echo "OpenStick Debian ${RELEASE} image for MSM8916"
  echo "board dtb: msm8916-${BOARD}.dtb"
  echo "builder: ${BUILDER_REPO} @ $(git rev-parse --short HEAD)"
  echo "rootfs image: ${ROOTFS_MB} MiB (ext4, android sparse image)"
  echo "kernel: ${KERNEL_APK:-unknown}"
  echo "free mpss (modem reserved memory removed, +86 MiB, no LTE): $([ "$FREE_MPSS" = 1 ] && echo yes || echo no)"
  echo "cpu oc: $([ "$OC14" = 1 ] && echo '1.4 GHz experimental (DTB-only CPU OPP up to 1401600 kHz; no voltage scaling)' || echo none)"
  echo "zram: zram-tools (ALGO=lz4, PERCENT=75, PRIORITY=100)"
  echo "firmware: built-in wcnss (WiFi) + WCNSS_qcom_wlan_nv + venus-1.8 (video) + regulatory.db"
  echo "rootfs auto-grow: first boot resize2fs (openstick-growroot.service)"
  echo "built (UTC): $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo
  (cd "$OUT_DIR" && sha256sum ./*.bin)
} > "$OUT_DIR/SHA256SUMS.txt"

ls -lh "$OUT_DIR"
