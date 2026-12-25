#!/bin/bash
# 交叉编译 McMCCRU/rtl8188gu 驱动（RTL8188GU / RTL8710B，USB VID:PID 0bda:b711）
# 并装入 rootfs。内核模块必须与设备内核版本/配置一致：
#   postmarketOS v24.06 的 linux-postmarketos-qcom-msm8916 6.6-r5
#   = msm8916-mainline/linux tag v6.6-msm8916 + pmaports 对应 arm64 config
#   uname -r = 6.6.0-msm8916
#
# 用法：build-rtl8188gu.sh <rootfs 目录> [work 目录]
set -euo pipefail

ROOTFS="${1:?用法: build-rtl8188gu.sh <rootfs> [work]}"
WORK="${2:-/tmp/openstick-build}"
ARCH=arm64
CROSS_COMPILE="${CROSS_COMPILE:-aarch64-linux-gnu-}"
KERNEL_TAG="${KERNEL_TAG:-v6.6-msm8916}"
KERNEL_URL="${KERNEL_URL:-https://github.com/msm8916-mainline/linux/archive/refs/tags/${KERNEL_TAG}.tar.gz}"
KCONFIG_URL="${KCONFIG_URL:-https://gitlab.postmarketos.org/postmarketOS/pmaports/-/raw/v24.06/device/community/linux-postmarketos-qcom-msm8916/config-postmarketos-qcom-msm8916.aarch64}"
DRIVER_COMMIT="${DRIVER_COMMIT:-c2b79fc1c085d9fc4a70ac0f5bc730ec929c562b}"
DRIVER_URL="${DRIVER_URL:-https://codeload.github.com/McMCCRU/rtl8188gu/zip/${DRIVER_COMMIT}}"
JOBS="$(nproc)"

echo "==> 安装内核模块交叉编译依赖"
apt-get install -y -qq --no-install-recommends \
  bc bison flex libssl-dev libelf-dev perl kmod

KREL="$(ls "$ROOTFS/lib/modules" | head -n1)"
[ -n "$KREL" ] && [ -d "$ROOTFS/lib/modules/$KREL" ] || { echo "rootfs 里没有内核模块目录" >&2; exit 1; }
echo "    目标内核版本: $KREL"

KSRC="$WORK/linux-${KERNEL_TAG#v}"
if [ ! -f "$KSRC/include/config/kernel.release" ]; then
  echo "==> 下载内核源码 ($KERNEL_TAG)"
  rm -rf "$KSRC"
  mkdir -p "$KSRC"
  KERNEL_TAR="$WORK/linux-${KERNEL_TAG}.tar.gz"
  curl -fL --retry 3 --retry-delay 5 --max-time 900 -o "$KERNEL_TAR" "$KERNEL_URL"
  tar xzf "$KERNEL_TAR" -C "$KSRC" --strip-components=1
  rm -f "$KERNEL_TAR"

  echo "==> 下载内核配置并 modules_prepare（只生成编译外部模块需要的头文件和脚本）"
  curl -fL --retry 3 --retry-delay 5 --max-time 120 -o "$KSRC/.config" "$KCONFIG_URL"
  make -C "$KSRC" ARCH="$ARCH" CROSS_COMPILE="$CROSS_COMPILE" olddefconfig
  make -C "$KSRC" ARCH="$ARCH" CROSS_COMPILE="$CROSS_COMPILE" modules_prepare -j"$JOBS"
fi

BUILT_REL="$(cat "$KSRC/include/config/kernel.release")"
[ "$BUILT_REL" = "$KREL" ] || {
  echo "内核版本不匹配: 编译用 $BUILT_REL，rootfs 是 $KREL" >&2
  exit 1
}

echo "==> 下载并编译 rtl8188gu 驱动 (${DRIVER_COMMIT:0:8})"
DRV_DIR="$WORK/rtl8188gu"
if [ ! -d "$DRV_DIR" ]; then
  rm -rf "$DRV_DIR" "$WORK/rtl8188gu.zip"
  curl -fL --retry 3 --retry-delay 5 --max-time 180 -o "$WORK/rtl8188gu.zip" "$DRIVER_URL"
  mkdir -p "$DRV_DIR"
  unzip -q "$WORK/rtl8188gu.zip" -d "$DRV_DIR"
  rm -f "$WORK/rtl8188gu.zip"
fi
DRV_SRC="$(find "$DRV_DIR" -mindepth 1 -maxdepth 1 -type d | head -n1)"
[ -n "$DRV_SRC" ] || { echo "找不到驱动源码目录" >&2; exit 1; }

# GCC 14 把一些老 C 代码的警告升级为错误，显式降回警告（Realtek 老驱动代码）
KCFLAGS_EXTRA="-Wno-error=implicit-function-declaration -Wno-error=incompatible-pointer-types -Wno-error=int-conversion -Wno-error=return-mismatch"
make -C "$DRV_SRC" ARCH="$ARCH" CROSS_COMPILE="$CROSS_COMPILE" \
  KSRC="$KSRC" KVER="$KREL" KCFLAGS="$KCFLAGS_EXTRA" \
  modules -j"$JOBS"

KO="$DRV_SRC/8188gu.ko"
[ -f "$KO" ] || { echo "编译产物 8188gu.ko 不存在" >&2; ls -la "$DRV_SRC" | head >&2; exit 1; }
VERMAGIC="$(strings "$KO" | grep -m1 '^vermagic=' || true)"
echo "    $VERMAGIC"
case "$VERMAGIC" in
  "vermagic=$KREL "*) ;;
  *) echo "vermagic 不匹配（期望 $KREL）" >&2; exit 1 ;;
esac

echo "==> 装入 rootfs: /lib/modules/$KREL/extra/8188gu.ko"
install -Dm644 "$KO" "$ROOTFS/lib/modules/$KREL/extra/8188gu.ko"
mkdir -p "$ROOTFS/etc/modules-load.d"
echo "8188gu" > "$ROOTFS/etc/modules-load.d/8188gu.conf"

# 8188GU 插上时先以 USB 光驱/存储 (0bda:1a2b) 出现，eject 后才变成 WiFi (0bda:b711)。
# usb-modeswitch-data 自带的 0bda:1a2b 配置是给 D-Link DWA-171 的，这里覆盖成 RTL8188GU。
mkdir -p "$ROOTFS/etc/usb_modeswitch.d"
cat > "$ROOTFS/etc/usb_modeswitch.d/0bda:1a2b" <<'EOF'
# RTL8188GU: CD-ROM mode (0bda:1a2b) -> WiFi mode (0bda:b711)
StandardEject=1
TargetVendor=0x0bda
TargetProduct=0xb711
EOF

depmod -a -b "$ROOTFS" "$KREL"
grep -q 'extra/8188gu.ko' "$ROOTFS/lib/modules/$KREL/modules.dep" || {
  echo "depmod 后 modules.dep 里没有 8188gu.ko" >&2
  exit 1
}
grep -q 'v0BDApB711' "$ROOTFS/lib/modules/$KREL/modules.alias" || \
  echo "    警告: modules.alias 里没找到 0bda:b711（仍会通过 modules-load 加载）"
echo "    modinfo: $(modinfo -F version "$KO" 2>/dev/null || echo unknown) | $(modinfo -F alias "$KO" 2>/dev/null | head -n2 | tr '\n' ' ')"
