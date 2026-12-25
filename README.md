# OpenStick Debian 13 (trixie) 镜像构建 — UFI001C

用 GitHub Actions 在 **Debian 13 (trixie)** 容器里运行社区构建器
[kinsamanka/OpenStick-Builder](https://github.com/kinsamanka/OpenStick-Builder)，
自动打上 Debian 13 + UFI001C 的适配补丁，产出可直接刷入的镜像。

仓库地址：<https://github.com/qinglt/openstick-debian13>。

> **当前是 `rtl8188gu` 分支**：在 `master` 的基础上额外把
> [McMCCRU/rtl8188gu](https://github.com/McMCCRU/rtl8188gu)（RTL8188GU / RTL8710B USB WiFi 网卡，
> VID:PID `0bda:b711`）驱动编译进镜像。详见下面「USB WiFi 驱动」一节。

## 仓库里有什么

| 文件 | 作用 |
| --- | --- |
| `.github/workflows/build.yml` | Actions 工作流：起一个 `debian:trixie` 容器跑构建，上传产物 |
| `scripts/build-in-container.sh` | 容器内实际执行的脚本：克隆上游 → 打补丁 → 构建 → 收集 `out/` |
| `scripts/patch-dtb.py` | 构建时修补内核设备树 DTB：删掉 4G 调制解调器独占的保留内存（+86 MiB） |
| `scripts/build-rtl8188gu.sh` | 本分支新增：下载匹配内核源码交叉编译 `8188gu.ko` 并装入 rootfs，附带 usb-modeswitch 配置 |
| `docs/legacy-packages.md` | 对目录外两个旧刷机包（`../UFI001C`、`../ufi001c-debian超频版`）的分析与可复用点 |
| `README.md` | 本说明 |

## 构建流程

1. 仓库已建好：<https://github.com/qinglt/openstick-debian13>，本地目录
   `D:/Documents/git/4G-WiFi/openstick-debian13` 已关联 `origin/master`，后续改完直接：

   ```bash
   cd D:/Documents/git/4G-WiFi/openstick-debian13
   git add -A && git commit -m "..." && git push
   ```

2. 打开仓库的 **Actions** → 左侧 `Build OpenStick Debian 13 (UFI001C)` → **Run workflow**
   - `release` 默认 `trixie`（Debian 13）
   - `board` 默认 `thwc-ufi001c`（UFI001C 的设备树）
   - `rootfs_mb` 默认 `1536`（rootfs 镜像大小）
   - `free_mpss` 默认 **勾选**：释放 86 MiB 调制解调器保留内存（旧包“释放内存版”的做法），
     代价是 **4G 上网/短信不可用**；需要 LTE 就取消勾选
   - `rtl8188gu` 默认 **勾选**（仅本分支有）：编译并内置 RTL8188GU USB WiFi 驱动；
     不需要就取消勾选（产物名不再带 `-8188gu`，构建也快几分钟）
   - `publish_release` 默认 **勾选**：构建成功后自动发布到 GitHub Release
     （tag 形如 `debian13-thwc-ufi001c-freemem-8188gu-r<运行号>`，重跑同一运行会追加 `-a<尝试号>`），
     附带 zip、单个镜像文件和 `SHA256SUMS.txt`；不想发就取消勾选
3. 大约 10~25 分钟跑完，产物有两处：
   - **Releases** 页面：`https://github.com/qinglt/openstick-debian13/releases`
     （直接下载 `openstick-debian13-thwc-ufi001c-freemem-8188gu.zip` 或单个 `.bin`）
   - 该次运行页面底部 **Artifacts**：同名 zip

   文件名 `openstick-debian13-thwc-ufi001c-freemem-8188gu.zip`（取消勾选 `free_mpss` 时为 `...-lte-8188gu.zip`；
   取消勾选 `rtl8188gu` 则不带 `-8188gu` 后缀），解压得到：

   | 文件 | 说明 |
   | --- | --- |
   | `gpt_both0.bin` | 分区表 |
   | `aboot.mbn` `hyp.mbn` | lk1st 引导 + qhypstub（测试签名） |
   | `rpm.mbn` `sbl1.mbn` `tz.mbn` | 高通固件（取自 DragonBoard 410c） |
   | `boot.bin` | ext2 boot 分区（内核 6.6 + dtb + extlinux.conf） |
   | `rootfs.bin` | Debian 13 arm64 ext4 根文件系统（Android sparse 格式） |
   | `SHA256SUMS.txt` | 构建信息与校验和 |

## 对上游做了什么（补丁说明）

`scripts/build-in-container.sh` 每次构建时对克隆下来的上游仓库做以下修改，不改上游源码仓库：

| # | 修改 | 原因 |
| --- | --- | --- |
| 1 | `scripts/setup.sh`：`libconfig9` → `libconfig11` | Debian 13 已移除 `libconfig9`，不改会让 chroot 内 `apt install` 直接失败（对应上游 PR #32） |
| 2 | `configs/hotspot.nmconnection`：增加 `channel=6`、`cloned-mac-address=permanent`、`pmf=1` | Debian 13 的 NetworkManager/wpa_supplicant 下热点默认起不来或很慢（对应上游 PR #32） |
| 3 | `configs/extlinux.conf`：`msm8916-yiming-uz801v3.dtb` → `msm8916-thwc-ufi001c.dtb` | 默认设备树是 UZ801 的，改为 UFI001C，刷完即用 |
| 4 | `scripts/build_images.sh`：根镜像大小改为可配置 | 上游写死 1.5 GiB，Debian 13 偏紧时可以调大 |
| 5 | `scripts/setup.sh`：安装列表追加 `zram-tools`，并在 rootfs 里写好 `/etc/default/zramswap`、启用 `zramswap.service` | 512MB 内存的保底：lz4 压缩 swap，容量为可用内存 75%，避免一跑重活就 OOM |
| 6 | `free_mpss=1` 时用 `scripts/patch-dtb.py` 改 `msm8916-thwc-ufi001c.dtb`：删 `reserved-memory/mpss@86800000`(85 MiB)、`mba`(1 MiB) 和 `qcom,msm8916-mss-pil` 节点；并屏蔽 `ModemManager`、`rmtfs` 服务 | 等价于旧超频包的“释放内存版”，多出约 86 MiB 可用内存；WiFi（wcnss）保留，4G 调制解调器不可用 |
| 7 | （本分支）`scripts/setup.sh` 追加 `usb-modeswitch`；`scripts/build-rtl8188gu.sh` 用与设备一致的内核源码/配置交叉编译 `8188gu.ko`，装入 `/lib/modules/6.6.0-msm8916/extra/` 并 `depmod`，写 `modules-load.d` 和 `/etc/usb_modeswitch.d/0bda:1a2b` | 让 RTL8188GU USB 网卡可用：先 eject 切到 WiFi 模式，再自动加载驱动 |

上游 main 已经合入的 `dnsmasq-base` 修复（PR #30）会自动带上。

> 内核：上游默认用 postmarketOS v24.06 的 `linux-postmarketos-qcom-msm8916-6.6-r5`（6.6 内核），
> 用户态换成 Debian 13 没问题，已验证可启动。想换更新内核可改
> `scripts/debootstrap.sh` 里的 wget 地址，但内核模块/固件布局需对应，建议先用默认版本跑通。

## 内存优化（不超频，等价旧包的“释放内存版”）

旧超频包里的 `1.8v.img` 等 `v` 版本，我把普通版和 `v` 版的 DTB 反编译逐行对比过：`v` 版只做了一件事——
删掉设备树里给 4G 调制解调器预留的 `mpss@86800000`（0x5500000 = **85 MiB**，`no-map`）和 modem 节点。
不涉及任何超频。本构建在 6.6 内核的 DTB 上做了等价（且更彻底一点）的处理：

| 项目 | 说明 | 收益 |
| --- | --- | --- |
| 删 `reserved-memory/mpss@86800000` | 6.6 主线的 modem 固件/运行内存 | +85 MiB |
| 删 `reserved-memory/mba` | 只给 modem 做固件认证的 1 MiB 缓冲 | +1 MiB |
| 删 `qcom,msm8916-mss-pil` remoteproc 节点 | 没有 modem 内存后该驱动也不该再探测 | 避免内核报错 |
| 屏蔽 `ModemManager.service`、`rmtfs.service` | 没有 modem 后它们纯属占内存 | 约 5~10 MiB 常驻 |
| `zram-tools`（两种变体都带） | `ALGO=lz4`、`PERCENT=75`、`PRIORITY=100` | 压缩 swap 兜底，防止 OOM |

- 结果：`MemTotal` 大约从 **380 MiB → 465 MiB**；`wcnss`(WiFi, 6 MiB)、`venus`(视频解码, 5 MiB)、
  `smem/tz/hyp` 等保留内存都没动，WiFi 热点、USB 网卡、SSH 照常。
- 代价：**4G 调制解调器用不了**（LTE 上网、短信、`mmcli` 都没有）。Debian 下这些本来就要原厂固件 +
  `msm-firmware-loader` 才能工作，如果你确实需要 4G，重新跑一次工作流并把 `free_mpss` 取消勾选即可。
- 想从 freemem 版换回 LTE 版：用 `-lte` 产物重刷 `boot.bin`（DTB 在它里面）和 `rootfs.bin`
  （服务 mask 在它里面）；只换 `boot.bin` 则需进系统 `sudo systemctl unmask ModemManager rmtfs` 再重启。
- 进系统后可这样确认：

  ```bash
  free -h                      # total 应接近 460Mi
  swapon --show                # 应看到 /dev/zram0
  zramctl                      # 压缩算法 lz4
  cat /proc/device-tree/reserved-memory/   # 看不到 mpss@86800000
  ```

> 验证范围说明：DTB 的删节点逻辑我在本地用合成 DTS 跑过测试，并对着真实 6.6 内核 apk 里解出的
> `msm8916-thwc-ufi001c.dtb` 核对过节点名/结构（`mpss@86800000` 85 MiB + 动态 `mba` 1 MiB +
> `remoteproc@4080000`）；真正的 `dtc` 编译发生在 CI 里，脚本编译后会重新反编译校验
> （mpss/mss 必须消失，wcnss/smem 必须还在），不满足就直接让构建失败，不会出半成品包。

## USB WiFi 驱动（RTL8188GU，本分支）

针对 USB 网卡 RTL8188GU（芯片 RTL8710B，WiFi 模式 VID:PID `0bda:b711`；刚插上是 USB 存储/光驱模式
`0bda:1a2b`），驱动来自 [McMCCRU/rtl8188gu](https://github.com/McMCCRU/rtl8188gu)
（commit `c2b79fc`，Realtek 官方源码拼出的 out-of-tree 驱动，固件已内嵌在 `hal/rtl8710b/hal8710b_fw.c`，
不需要额外的 firmware 文件）。

**怎么编进去的**（`scripts/build-rtl8188gu.sh`，在 `[5/8]` 步执行）

1. 内核模块必须与设备内核完全匹配：设备内核是 postmarketOS v24.06 的 `6.6.0-msm8916`
   （`msm8916-mainline/linux` tag `v6.6-msm8916`，无 `MODVERSIONS`、无模块签名）。
   脚本下载该 tag 源码 + pmaports v24.06 对应的 arm64 config，在容器里
   `make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- modules_prepare`；
2. 用 `aarch64-linux-gnu-gcc` 编译 `8188gu.ko`（`KSRC` 指向上面准备好的源码树，
   额外加了 `-Wno-error=...` 兼容 GCC 14 对老 Realtek 代码的严格检查）；
3. 校验 `vermagic=6.6.0-msm8916 SMP preempt mod_unload aarch64` 与 rootfs 里的内核版本一致后，
   装入 `rootfs/lib/modules/6.6.0-msm8916/extra/8188gu.ko`，写 `/etc/modules-load.d/8188gu.conf`，
   在容器里跑 `depmod -a -b rootfs 6.6.0-msm8916` 更新 `modules.dep` / `modules.alias`；
4. rootfs 里装 `usb-modeswitch`（`usb-modeswitch-data` 已自带 `0bda:1a2b` 的 udev 规则），
   并用 `/etc/usb_modeswitch.d/0bda:1a2b` 覆盖成 RTL8188GU 的目标 ID，自动把 dongle 从
   CD-ROM 模式切到 WiFi 模式。

**刷机后怎么用**

```bash
lsusb                         # 应看到 0bda:b711（若还是 0bda:1a2b，等几秒 usb_modeswitch 切换）
dmesg | grep -i 8188          # 驱动加载、MAC 等日志
ip link                       # 出现 wlx... 或 wlan0 之类的无线网卡
nmcli device status           # NetworkManager 应能管理它；也可以用 nmtui 连 WiFi
sudo modprobe 8188gu          # 手动加载（正常插上会自动加载）
```

注意：

- 驱动是**针对 6.6.0-msm8916 这一个内核版本**编译的；如果以后换内核（改 `scripts/debootstrap.sh`
  里的 apk 版本），必须同步改 `build-rtl8188gu.sh` 的 `KERNEL_TAG` / config 重新编译，否则
  `insmod` 会报 `invalid module format`（vermagic 不匹配）。
- 设备只有一个 USB 口（对外是 USB 从设备/RNDIS），接 USB 网卡需要 **USB OTG 转接头**并确认
  板子工作在 host 模式；内核已开启 `CONFIG_USB=y`、`CONFIG_USB_EHCI_HCD=y`、`CONFIG_USB_OTG=y`、
  `CONFIG_USB_STORAGE=y`，`cfg80211`/`mac80211` 内建。
- 该驱动仓库已归档，最高在 6.5/6.6 一代内核上验证过；6.7+ 的编译修复没有合并进 master
  （本分支不需要）。如果构建时报驱动编译错误，把日志里 `build-rtl8188gu.sh` 那段贴出来。

## 刷机（UFI001C）

> ⚠️ 会覆盖原机分区表和引导程序，**务必先备份**，尤其是 `modem`/`modemst1`/`modemst2`/`fsg` 这些带 IMEI 和校准数据的分区，
> 丢了基本无法恢复。

### 1. 进入 9008 (EDL) 并备份

设备断电后按住按键插入 USB（或短接测试点），电脑出现
`Qualcomm HS-USB QDLoader 9008`。安装 [edl](https://github.com/bkerler/edl)
（`pip install edlclient` 或按仓库 README 源码安装）。

```bash
# 全盘备份（救砖底牌）
edl rf orig_fw.bin

# 单独备份关键分区
for n in fsc fsg modem modemst1 modemst2 persist sec; do
  edl r ${n} ${n}.bin
done
```

### 2. 写入引导并进 fastboot

```bash
edl w aboot aboot.mbn
edl e boot
edl reset
```

等几秒，确认进入 fastboot：

```bash
fastboot devices
```

> Windows 下如果 `fastboot devices` 看不到设备，多半是驱动问题：
> 设备管理器里给对应设备装 Android Bootloader 驱动（可用 Zadig 装 WinUSB），
> 9008 模式则需要 `Qualcomm HS-USB QDLoader 9008` 驱动。

### 3. 刷入镜像（在解压后的产物目录里执行）

```bash
fastboot flash partition gpt_both0.bin
fastboot flash aboot aboot.mbn
fastboot flash hyp hyp.mbn
fastboot flash rpm rpm.mbn
fastboot flash sbl1 sbl1.mbn
fastboot flash tz tz.mbn
fastboot flash boot boot.bin
fastboot flash rootfs rootfs.bin

# 回写原机关键分区（文件名按你备份时的实际名字）
for n in fsc fsg modem modemst1 modemst2 persist sec; do
  fastboot flash ${n} ${n}.bin
done

fastboot reboot
```

如果机器之前已经刷过 OpenStick（已带 lk1st 的 fastboot），直接从第 2 步的
`fastboot devices` 开始即可。

### 4. 首次登录

重启后等 1~2 分钟，插 USB 会出现 RNDIS 网卡：

```bash
ssh user@192.168.5.1        # 密码 1
```

也可以连 WiFi 热点：SSID `Openstick`，密码 `openstick`，网关 `192.168.4.1`。

首次登录后建议：

```bash
passwd                      # 改密码
sudo resize2fs /dev/disk/by-partlabel/rootfs   # 扩满 rootfs 分区
free -h; swapon --show      # 确认内存 ~460MiB、/dev/zram0 已挂为 swap
sudo poweroff               # 关机后再拔，不要直接断电
```

## 自定义

- **加软件包**：在 `scripts/build-in-container.sh` 的补丁段之后加一行（apt 支持同一行多个包名）：

  ```bash
  sed -i 's/^    wpasupplicant zram-tools$/    wpasupplicant zram-tools curl htop/' scripts/setup.sh
  ```

  `zram-tools` 已内置，不用重复加。
- **换 Debian 版本 / 设备树 / 镜像大小 / 是否释放 modem 内存 / 是否编译 8188gu 驱动 / 是否发布 Release**：直接改 Run workflow 时的输入参数。
- **本地构建（不想用 Actions）**：在 Debian 13 或 WSL2 的 Debian 13 里克隆本仓库后执行
  `sudo bash scripts/build-in-container.sh`（路径按本地调整），流程等价。

## 与旧刷机包的关系

`../UFI001C` 和 `../ufi001c-debian超频版` 是老底包/超频包（Debian 11），**不要把它们里面的
`gpt_both0.bin`、`aboot.bin`、`boot.img` 和新构建的产物混刷**。新镜像请整套使用本构建的
`gpt_both0.bin + aboot.mbn + hyp.mbn + rpm.mbn + sbl1.mbn + tz.mbn + boot.bin + rootfs.bin`。
旧包里的 `adb.exe`/`fastboot.exe` 可以继续用来执行刷机命令，旧包导出的基带分区备份可用于对照/恢复。
详见 `docs/legacy-packages.md`。

## 参考

- 上游构建器：https://github.com/kinsamanka/OpenStick-Builder
- Debian 13 适配 PR：https://github.com/kinsamanka/OpenStick-Builder/pull/32
- 社区项目：https://github.com/OpenStick/OpenStick
- 第三方已打包的 Debian 13 镜像（UFI003/UFI001C 同 dtb，可作对照/救急）：
  https://github.com/joe12801/openstick-debian
