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
# RTL8188GU=1: 额外编译并装入 McMCCRU/rtl8188gu USB WiFi 驱动；=0: 不编译
RTL8188GU_RAW="${RTL8188GU:-1}"
OUT_DIR="${OUT_DIR:-/work/out}"
WORK="${WORK:-/tmp/openstick-build}"
BUILDER_REPO="${BUILDER_REPO:-https://github.com/kinsamanka/OpenStick-Builder.git}"

case "$FREE_MPSS_RAW" in
  1 | true | TRUE | yes | YES) FREE_MPSS=1 ;;
  0 | false | FALSE | no | NO) FREE_MPSS=0 ;;
  *) echo "FREE_MPSS 参数非法: $FREE_MPSS_RAW（应为 1/0）" >&2; exit 1 ;;
esac
case "$RTL8188GU_RAW" in
  1 | true | TRUE | yes | YES) RTL8188GU=1 ;;
  0 | false | FALSE | no | NO) RTL8188GU=0 ;;
  *) echo "RTL8188GU 参数非法: $RTL8188GU_RAW（应为 1/0）" >&2; exit 1 ;;
esac
case "$BOARD" in
  "" | *[!a-z0-9-]*) echo "BOARD 参数非法: $BOARD" >&2; exit 1 ;;
esac
case "$ROOTFS_MB" in
  "" | *[!0-9]*) echo "ROOTFS_MB 参数非法: $ROOTFS_MB" >&2; exit 1 ;;
esac

export DEBIAN_FRONTEND=noninteractive

echo "==> 安装 git / python3"
apt-get update -qq
apt-get install -y -qq --no-install-recommends git ca-certificates python3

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

# 4) rootfs 镜像大小可配置（上游写死为 1610612736 = 1536 MiB）
ROOTFS_BYTES=$((ROOTFS_MB * 1024 * 1024))
sed -i "s/truncate -s 1610612736 rootfs\.raw/truncate -s ${ROOTFS_BYTES} rootfs.raw/" scripts/build_images.sh
grep -q "truncate -s ${ROOTFS_BYTES} rootfs.raw" scripts/build_images.sh || { echo "rootfs 大小补丁失败"; exit 1; }

# 5) 装上 zram-tools：512MB 内存下用压缩 swap 当“内存扩容”（配置在 rootfs 调优里写）；
#    启用 RTL8188GU 时再装 usb-modeswitch，把 dongle 从 CD-ROM 模式切到 WiFi 模式
EXTRA_PKGS="zram-tools"
if [ "$RTL8188GU" = "1" ]; then
  EXTRA_PKGS="zram-tools usb-modeswitch"
fi
sed -i "s/^    wpasupplicant$/    wpasupplicant ${EXTRA_PKGS}/" scripts/setup.sh
grep -q "wpasupplicant ${EXTRA_PKGS}" scripts/setup.sh || { echo "额外软件包补丁失败"; exit 1; }

# 6) debian:trixie 基础镜像里没有 mkfs.ext2 / mkfs.ext4（e2fsprogs），上游 install_deps.sh 也没装，
#    打包 boot/rootfs 时会报 mkfs.ext2: not found；顺带显式装上 util-linux（mount/umount/truncate）
sed -i 's|^    fdisk \\$|    e2fsprogs \\\n    fdisk \\|' scripts/install_deps.sh
grep -q '^    e2fsprogs \\$' scripts/install_deps.sh || { echo "e2fsprogs 补丁失败"; exit 1; }
sed -i 's|^    unzip \\$|    unzip \\\n    util-linux \\|' scripts/install_deps.sh
grep -q '^    util-linux \\$' scripts/install_deps.sh || { echo "util-linux 补丁失败"; exit 1; }

echo "==> 上游改动一览"
git --no-pager diff

echo "==> [1/8] 安装构建依赖"
./scripts/install_deps.sh

echo "==> [2/8] 编译 hyp / lk1st (aboot)"
./scripts/build_hyp_aboot.sh

echo "==> [3/8] 生成 GPT 并提取高通固件"
./scripts/extract_fw.sh

echo "==> [4/8] 注册 arm64 binfmt_misc 并 debootstrap Debian ${RELEASE} (arm64) 并安装软件包"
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

if [ "$RTL8188GU" = "1" ]; then
  echo "==> [5/8] 编译 rtl8188gu USB WiFi 驱动 (RTL8188GU / RTL8710B, 0bda:b711)"
  bash "$SCRIPT_DIR/build-rtl8188gu.sh" "$PWD/rootfs" "$WORK"
else
  echo "==> [5/8] 跳过 rtl8188gu 驱动 (RTL8188GU=0)"
fi

echo "==> [6/8] rootfs 调优: zram + $( [ "$FREE_MPSS" = 1 ] && echo '删除 modem 保留内存 (+86 MiB)' || echo '保留 4G 调制解调器内存' )"
ROOTFS="$PWD/rootfs"
[ -d "$ROOTFS/boot/dtbs/qcom" ] || { echo "rootfs 里没有 /boot/dtbs/qcom"; exit 1; }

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
  DTB="$ROOTFS/boot/dtbs/qcom/msm8916-${BOARD}.dtb"
  [ -f "$DTB" ] || { echo "找不到设备树: $DTB"; exit 1; }
  python3 "$SCRIPT_DIR/patch-dtb.py" free-mpss "$DTB"
  # modem 都删了，顺手屏蔽两个只为调制解调器服务的 systemd 服务（省几 MB 内存）
  for svc in ModemManager.service rmtfs.service; do
    ln -sf /dev/null "$ROOTFS/etc/systemd/system/$svc"
  done
fi

# 重新打包 rootfs.tgz（后面的 build_images.sh 用的是它）
tar cpzf rootfs.tgz --exclude="usr/bin/qemu-aarch64-static" -C rootfs .

echo "==> [7/8] 编译 gt (USB gadget)"
./scripts/build_gt.sh

echo "==> [8/8] 打包 boot.bin / rootfs.bin"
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
  echo "zram: zram-tools (ALGO=lz4, PERCENT=75, PRIORITY=100)"
  echo "usb wifi: $([ "$RTL8188GU" = 1 ] && echo "rtl8188gu (8188gu.ko, McMCCRU @ ${DRIVER_COMMIT:-c2b79fc}, firmware embedded, usb-modeswitch)" || echo "not included")"
  echo "built (UTC): $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo
  (cd "$OUT_DIR" && sha256sum ./*.bin)
} > "$OUT_DIR/SHA256SUMS.txt"

ls -lh "$OUT_DIR"
