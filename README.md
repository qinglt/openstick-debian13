# OpenStick Debian 13 (trixie) 镜像构建 — UFI001C

用 GitHub Actions 在 **Debian 13 (trixie)** 容器里运行社区构建器
[kinsamanka/OpenStick-Builder](https://github.com/kinsamanka/OpenStick-Builder)，
自动打上 Debian 13 + UFI001C 的适配补丁，产出可直接刷入的镜像。

> **UFI003 通用**：UFI003 与 UFI001C 的分区表、设备树（`msm8916-thwc-ufi001c.dtb`，旧包 dtb model 就是
> `OpenStick UFI001C`）、WiFi 固件（`wcnss.*` + `WCNSS_qcom_wlan_nv.bin`）经比对完全一致，
> 本仓库产物同样适用于 UFI003（`board` 仍填 `thwc-ufi001c`）。区别只在基带分区数据：
> **UFI003 的 `fsc/fsg/modemst1/modemst2/sec` 必须用它自己的备份回写**，不能拿 UFI001C 的顶替。

## 仓库里有什么

| 文件 | 作用 |
| --- | --- |
| `.github/workflows/build.yml` | Actions 工作流：起一个 `debian:trixie` 容器跑构建，上传产物 |
| `scripts/build-in-container.sh` | 容器内实际执行的脚本：克隆上游 → 打补丁 → 构建 → 收集 `out/` |
| `scripts/patch-dtb.py` | 构建时修补内核设备树 DTB：删掉 4G 调制解调器独占的保留内存（+86 MiB），以及可选的 CPU 1.4 GHz 实验超频（追加 OPP 档位） |
| `scripts/rootfs-growroot.sh` | 首次启动自动扩容 rootfs 的脚本（装进 rootfs 的 `/usr/sbin/openstick-growroot.sh`，由 `openstick-growroot.service` 调用） |
| `scripts/usb-role.sh` | USB 角色切换脚本（装进 rootfs 的 `/usr/local/sbin/usb-role.sh`）：`host`（接 USB 网卡/U 盘）/ `gadget`（RNDIS）/ `auto` / `status`，见下文「USB 角色切换」 |
| `scripts/openstick-usb-role.service` | 开机按 `/etc/default/openstick-usb-role`（默认 `USB_ROLE=auto`）执行 `usb-role.sh` 的服务 |
| `firmware/` | 内置进 rootfs `/lib/firmware` 的固件：`wcnss.*` + `wlan/prima/WCNSS_qcom_wlan_nv.bin`（WiFi/热点）、`qcom/venus-1.8/venus.*`（视频硬解）、`regulatory.db`/`regulatory.db.p7s`（无线法规域，来自 Debian `wireless-regdb`） |
| `tools/flash-debian13.ps1` | Windows 一键刷机脚本（打包时放进 Release zip）：刷 GPT/引导/boot/rootfs、回写 `backup\` 里的基带备份、reboot；已是新 GPT 时自动跳过 GPT，换表后掉 9008 会自动经 EDL 写引导链再回 fastboot |
| `tools/backup-edl.bat` | Windows 一键 EDL 备份脚本（打包时放进 Release zip）：9008 模式下读全盘 `orig_fw.bin`（可选）和 `fsc/fsg/modemst1/modemst2/sec` 到 `backup\`，并校验文件大小 |
| `docs/legacy-packages.md` | 对旧刷机包（`../UFI001C`、`../ufi001c-debian超频版` 等，不在本仓库内）的分析与可复用点 |
| `README.md` | 本说明 |

## 构建流程

全过程在 GitHub Actions 上完成，本地无需安装任何工具。

1. 打开 [Actions](https://github.com/qinglt/openstick-debian13/actions) 页面，左侧选中
   `Build OpenStick Debian 13 (UFI001C)`，点 **Run workflow**，按需调整参数：
   - `release` 默认 `trixie`（Debian 13）
   - `board` 默认 `thwc-ufi001c`（UFI001C 的设备树）；填 `thwc-ufi003` 也会被自动归一化为 `thwc-ufi001c`
     （两机型共用 `msm8916-thwc-ufi001c.dtb`，内核里没有 `thwc-ufi003.dtb`，别填错）
   - `rootfs_mb` 默认 `1536`（rootfs 镜像大小）
   - `free_mpss` 默认 **勾选**：释放 86 MiB 调制解调器保留内存（旧包“释放内存版”的做法），
     代价是 **4G 上网/短信不可用**；需要 LTE 就取消勾选
   - `oc14` 默认 **不勾选**：实验性 CPU 超频到 1.4 GHz（DTB-only，只追加 CPU OPP 档位、不调压），
     见下文「CPU 超频实验版」；勾选后产物文件名会多出 `-oc14` 后缀
   - `publish_release` 默认 **勾选**：构建成功后自动发布到 GitHub Release
     （tag 形如 `debian13-thwc-ufi001c-freemem-r<运行号>`，重跑同一运行会追加 `-a<尝试号>`），
     附带 zip、单个镜像文件和 `SHA256SUMS.txt`；不想发就取消勾选
2. 等待约 10~25 分钟构建完成，产物可在两处获取：
   - **Releases** 页面：<https://github.com/qinglt/openstick-debian13/releases>
     （直接下载 zip 或单个 `.bin`）
   - 该次运行页面底部的 **Artifacts**：同名 zip

   产物 zip 文件名形如 `openstick-debian13-thwc-ufi001c-freemem.zip`（取消勾选 `free_mpss` 时为
   `...-lte.zip`；勾选 `oc14` 时再追加 `-oc14`，如 `...-freemem-oc14.zip`）。解压后包含：

   | 文件 | 说明 |
   | --- | --- |
   | `gpt_both0.bin` | 分区表 |
   | `aboot.mbn` `hyp.mbn` | lk1st 引导 + qhypstub（测试签名） |
   | `rpm.mbn` `sbl1.mbn` `tz.mbn` | 高通固件（取自 DragonBoard 410c） |
   | `boot.bin` | ext2 boot 分区（内核 6.6 + dtb + extlinux.conf） |
   | `rootfs.bin` | Debian 13 arm64 ext4 根文件系统（Android sparse 格式） |
   | `SHA256SUMS.txt` | 构建信息与校验和 |
   | `zeros.bin` | 1 MiB 全零文件：Debian 下 `edl w boot zeros.bin` 破坏 boot 头，`lk1st` 才会进 fastboot |
   | `platform-tools/fastboot.exe` | Windows 版 fastboot（Google platform-tools 最新版，连同 `AdbWinApi.dll`、`AdbWinUsbApi.dll`；不含 `adb.exe`） |
   | `flash-debian13.ps1` | Windows 一键刷机脚本（脚本按自身目录找 `platform-tools\fastboot.exe`、镜像和 `backup\`） |
   | `backup-edl.bat` | Windows 一键 EDL 备份脚本：设备进 9008 后双击，自动读全盘 `orig_fw.bin`（可选）+ `fsc/fsg/modemst1/modemst2/sec` 到 `backup\` 并校验大小（需先 `pip install edlclient`） |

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
| 7 | 把 `firmware/` 拷进 rootfs 的 `/lib/firmware`；用 `regulatory.db(.p7s)` 生成 `/boot/initramfs.gz` 并在 `extlinux.conf` 加 `initrd` 与 `cfg80211.ieee80211_regdom=CN`；顺带修正 `msm-firmware-loader.service` 里写错段的 `RequiresMountsFor` | 新 GPT 的 `modem`/`persist` 分区是空的（原厂分区表没有这两个分区），`msm-firmware-loader` 提不到任何固件；不内置会导致 `wcnss.mdt` 加载失败、没有 `wlan0`、热点起不来、`venus` 报错、`regulatory.db` 缺失。`regulatory.db` 在内核 initcall 阶段（~0.9s）就被请求，早于 rootfs 挂载（~1.1s），必须走 initramfs；且 6.6 内核内置的 regulatory key 不认 2026 版新签名，故 `firmware/regulatory.db*` 采用 `wireless-regdb 2022.04.08` 的 upstream 签名版 |
| 8 | 把 `scripts/rootfs-growroot.sh` 装到 rootfs `/usr/sbin/openstick-growroot.sh`，新增并启用 `openstick-growroot.service` | 镜像里的 ext4 只有 `ROOTFS_MB`（默认 1536 MiB），而 GPT 的 rootfs 分区（`mmcblk0p14`）占满 eMMC 剩余空间（约 3.4 GiB）。首次启动自动在线 `resize2fs` 一次（成功后在 `/var/lib/openstick-growroot.done` 打标记，后续启动跳过），无需手动执行 |
| 9 | `oc14=1` 时用 `scripts/patch-dtb.py oc-14` 在 `opp-table-cpu` 下追加 1094.4 / 1152 / 1209.6 / 1248 / 1363.2 / 1401.6 MHz 六个 OPP 节点 | 实验性 CPU 超频到 1.4016 GHz：6.6 内核 a53pll 驱动的静态频率表本来就支持这些档位（均为 19.2 MHz 整数倍，最高 1.4016 GHz = l 73），只是 CPU OPP 表没暴露，cpufreq 不会用。**只改 DTB、不重编内核、不提高电压**，详见下节 |
| 10 | 把 `scripts/usb-role.sh` 装到 rootfs `/usr/local/sbin/usb-role.sh`，写入 `/etc/default/openstick-usb-role`（`USB_ROLE=auto`）并启用 `openstick-usb-role.service` | USB 口可在 host（接 USB 网卡/U 盘）和 gadget（RNDIS）之间切换，不用重刷或改内核，详见下文「USB 角色切换」 |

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

- 结果：实测 `MemTotal` 从约 380 MiB 提升到 **403 MiB**（不同内核/版本略有差异）；`wcnss`(WiFi, 6 MiB)、`venus`(视频解码, 5 MiB)、
  `smem/tz/hyp` 等保留内存都没动，WiFi 热点、USB 网卡、SSH 照常。
- 代价：**4G 调制解调器用不了**（LTE 上网、短信、`mmcli` 都没有）。Debian 下这些本来就要原厂固件 +
  `msm-firmware-loader` 才能工作，如果你确实需要 4G，重新跑一次工作流并把 `free_mpss` 取消勾选即可。
- 想从 freemem 版换回 LTE 版：用 `-lte` 产物重刷 `boot.bin`（DTB 在它里面）和 `rootfs.bin`
  （服务 mask 在它里面）；只换 `boot.bin` 则需进系统 `sudo systemctl unmask ModemManager rmtfs` 再重启。
- 进系统后可这样确认：

  ```bash
  free -h                      # total 应接近 400Mi（实测 403Mi）
  swapon --show                # 应看到 /dev/zram0
  zramctl                      # 压缩算法 lz4
  cat /proc/device-tree/reserved-memory/   # 看不到 mpss@86800000
  ```

> 验证范围说明：DTB 的删节点逻辑我在本地用合成 DTS 跑过测试，并对着真实 6.6 内核 apk 里解出的
> `msm8916-thwc-ufi001c.dtb` 核对过节点名/结构（`mpss@86800000` 85 MiB + 动态 `mba` 1 MiB +
> `remoteproc@4080000`）；真正的 `dtc` 编译发生在 CI 里，脚本编译后会重新反编译校验
> （mpss/mss 必须消失，wcnss/smem 必须还在），不满足就直接让构建失败，不会出半成品包。

## CPU 超频实验版（1.4 GHz，DTB-only）

Run workflow 时勾选 `oc14` 得到的实验产物（文件名带 `-oc14`），把 CPU 上限从默认的 998.4 MHz 提到
**1.4016 GHz**（约 1.4 GHz，+40%），其余与同配置普通版完全一致。

**原理（为什么只改 DTB 就能生效）**

- 6.6 主线内核的 `qcom,msm8916-a53pll` 驱动在 DTB 的 `clock@b016000` 没有 `operating-points-v2`
  时回退到内置静态表：`998.4 / 1094.4 / 1152 / 1209.6 / 1248 / 1363.2 / 1401.6 MHz`
  （全部是 19.2 MHz 的整数倍，倍频系数 l = 52～73）。**这些频率在当前 6.6 内核二进制里本来就有**。
- 但当前 DTB 的 CPU OPP 表 `opp-table-cpu` 只列到 998.4 MHz，cpufreq 只会用表内的档位。
- `scripts/patch-dtb.py oc-14` 只做一件事：在该 OPP 表里追加其余 6 个 PLL 能精确产生的档位
  （节点名 `opp-1094400000` … `opp-1401600000`，属性只有 `opp-hz`，**不加 `opp-microvolt`**）。
- 不重新编译内核、不改模块、不涉及 5.15 旧内核；旧超频包 1.6～2.1 GHz 之所以做不到，
  是因为那需要像旧包作者一样改内核里的 `a53pll_freq[]` 表（见 `docs/legacy-packages.md`）。

**风险提示（务必看）**

- **没有提高 VDD_APC 电压**：PM8916 的 SMPS 电压由引导阶段决定，本方案只加频率档位。
  1.4 GHz 对部分 MSM8916 体质可能稳定、部分可能偶发报错/重启/开机挂死，属于抽奖；
  CPU 重负载（编译、解压、跑分）时发热也明显增加。
- 设备无电池、靠 USB 供电，高负载时注意供电和散热；建议不要用它跑长时间满载。
- **回退很简单**：重刷普通版 `boot.bin`（DTB 在 boot 分区里）即可，rootfs 不用动：
  `fastboot flash boot boot.bin && fastboot reboot`。
- 默认（不勾选 `oc14`）产物不受任何影响。

**刷入后验证**

```bash
# 可用频率应多出 1094400 1152000 1209600 1248000 1363200 1401600（单位 kHz）
cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_available_frequencies
cat /sys/devices/system/cpu/cpu0/cpufreq/cpuinfo_max_freq     # 应为 1401600

# 看当前实际频率随负载变化（可另开一个 ssh 跑 dd/yes 压满一个核）
watch -n 0.5 cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq
```

想恢复默认 998.4 MHz 上限：`echo 998400 | sudo tee /sys/devices/system/cpu/cpu0/cpufreq/scaling_max_freq`
（临时，重启恢复），或直接重刷普通版 `boot.bin`（永久）。

## 刷机（UFI001C / UFI003）

> UFI003 走同一套流程；分区表与 UFI001C 新 GPT 一致，刷前务必用 UFI003 自己的备份（步骤相同，只把
> 备份文件名/设备换成 UFI003 的），基带回写也只能用 UFI003 的 `fsc/fsg/modemst1/modemst2/sec`。

> ⚠️ 会覆盖原机分区表和引导程序，**务必先备份**，尤其是 `fsc`/`fsg`/`modemst1`/`modemst2`/`sec`
> 这些带 IMEI 和射频校准数据的基带分区（原厂分区表里还有 `modem` 分区），丢了基本无法恢复。

### 1. 进入 9008 (EDL) 并备份

设备断电后按住按键插入 USB（或短接测试点），电脑出现
`Qualcomm HS-USB QDLoader 9008`。安装 [edl](https://github.com/bkerler/edl)
（`pip install edlclient` 或按仓库 README 源码安装）。

**Windows 一键备份**：解压新包后双击 `backup-edl.bat`（设备先进 9008 模式；脚本会找 PATH 里的
`edl`，或同目录下的 `edl\edl.bat` / `edl\edl.py`），自动生成 `backup\`：

- `fsc.bin` `fsg.bin` `modemst1.bin` `modemst2.bin` `sec.bin`：回写必需的 5 个分区（刷机脚本会校验大小）
- `cdt.bin` `devinfo.bin`：仅作参考（新 GPT 没有这两个分区，不能回写）
- `orig_fw.bin`：全盘备份（约 3.8GB，救砖底牌，脚本里可选是否做）

手动命令等价如下（把 `backup\` 换成当前目录即可）：

```bash
# 全盘备份（救砖底牌，可选）
edl rf backup/orig_fw.bin

# 单独备份关键分区（cdt/devinfo 仅参考）
for n in fsc fsg modemst1 modemst2 sec cdt devinfo; do
  edl r ${n} backup/${n}.bin
done
```

### 2. 写入引导并进 fastboot

```bash
edl w aboot aboot.mbn
edl w boot zeros.bin     # 关键：edl e boot 只是 discard，实际清不掉 boot 头，设备不会进 fastboot
edl reset
```

> `zeros.bin` 在 Release zip 里（1 MiB 全零）。`edl e boot` 会打印 Erased 但实测无效，
> 必须用 `zeros.bin` 覆盖 boot 头，`lk1st` 找不到系统才会回退到 fastboot。

等几秒，确认进入 fastboot：

```bash
fastboot devices
```

> Windows 下如果 `fastboot devices` 看不到设备，多半是驱动问题：
> 设备管理器里给对应设备装 Android Bootloader 驱动（可用 Zadig 装 WinUSB），
> 9008 模式则需要 `Qualcomm HS-USB QDLoader 9008` 驱动。

### 3. 刷入镜像（在解压后的产物目录里执行）

**Windows 一键脚本**（zip 已自带 `platform-tools\fastboot.exe`、`flash-debian13.ps1`、`backup-edl.bat`）：
先把自己的基带备份放到 `backup\`（直接跑 `backup-edl.bat` 生成即可；要求 `fsc.bin` 1024 字节、`fsg.bin` / `modemst1.bin` / `modemst2.bin` 2 MiB、`sec.bin` 16384 字节），然后：

```powershell
powershell -ExecutionPolicy Bypass -File .\flash-debian13.ps1
```

脚本会自动校验 SHA256、刷 GPT 并 `reboot-bootloader` 重连、刷引导/boot/rootfs、回写基带（备份大于新分区时自动截断到 1.5 MiB）、最后 reboot。
若是已刷过本镜像的机器（新 GPT、`modem` 分区为 64 MiB），脚本会自动跳过 GPT 步骤；换 GPT 后 `reboot-bootloader` 若掉回 9008，脚本会自动经 EDL 写入 `sbl1/rpm/tz/hyp/aboot` + `boot zeros.bin` 再 reset 回 fastboot。也可以手动执行下面的命令：

```bash
fastboot flash partition gpt_both0.bin
fastboot flash aboot aboot.mbn
fastboot flash hyp hyp.mbn
fastboot flash rpm rpm.mbn
fastboot flash sbl1 sbl1.mbn
fastboot flash tz tz.mbn
fastboot flash boot boot.bin
fastboot flash rootfs rootfs.bin

# 回写原机基带分区：新 GPT 里只有这 5 个分区带原机数据（fsc/fsg/modemst1/modemst2/sec）
# 新 GPT 的 fsg/modemst1/modemst2 只有 1.5 MiB，2 MiB 的原备份要先截断，否则报 size too large
fastboot flash fsc fsc.bin
for n in fsg modemst1 modemst2; do
  head -c 1572864 ${n}.bin > ${n}-1536k.bin
  fastboot flash ${n} ${n}-1536k.bin
done
fastboot flash sec sec.bin

fastboot reboot
```

> ⚠️ 手动刷时有两个坑，`flash-debian13.ps1` 已自动处理：
> 一是 `fastboot flash partition gpt_both0.bin` 换表后，旧 SBL1 不在新偏移上，`reboot-bootloader`
> 会掉回 9008（不是变砖）——需在 EDL 下 `edl w sbl1/rpm/tz/hyp/aboot` + `edl w boot zeros.bin` +
> `edl reset` 回到 fastboot 后再继续刷；二是设备已是新 GPT（`fastboot getvar partition-size:modem`
> 返回 `0x4000000`）时**不要重复刷 GPT**，直接从 `fastboot flash aboot` 开始即可。

> 备份时一起导出的 `cdt.bin`、`devinfo.bin`、`orig_fw.bin` **不需要也不能回写**：
> 新 GPT 只有 `fsc fsg modem modemst1 modemst2 persist sec hyp rpm sbl1 tz aboot boot rootfs` 14 个分区，
> 原厂的 `cdt`（2 KiB 硬件配置表）和 `devinfo`（1 MiB 出厂信息）分区已不存在，新系统用 DTB 配置硬件；
> `orig_fw.bin` 是整盘镜像，留作救砖底牌。新 GPT 的 `modem`（64 MiB）、`persist`（32 MiB）是空分区
> （原厂表里没有，没有可回写的内容），WiFi 固件已内置在 rootfs 的 `/lib/firmware` 里。

如果设备已经刷过 OpenStick（能在 fastboot 里看到），可跳过第 1、2 步，直接按第 3 步刷入；
已换成新 GPT 的机器不要再次刷 `gpt_both0.bin`（一键脚本会自动判断并跳过 GPT 步骤）。

### 4. 首次登录

重启后等 1~2 分钟，插 USB 会出现 RNDIS 网卡（新镜像 USB 默认 `auto`：开机先尝试 host 模式约 15 秒，
没接到 USB 网卡会自动切回 gadget，RNDIS 随之出现）：

```bash
ssh user@192.168.5.1        # 密码 1
```

也可以连 WiFi 热点：SSID `Openstick`，密码 `openstick`，网关 `192.168.4.1`。

首次登录后建议：

```bash
passwd                      # 改密码
free -h; swapon --show      # 确认内存 ~400MiB、/dev/zram0 已挂为 swap
df -h /                     # 首次启动已自动扩满 rootfs（约 3.3G），无需手动 resize2fs
sudo poweroff               # 关机后再拔，不要直接断电
```

> 新镜像首次启动会自动把 rootfs 文件系统扩到整个分区（`openstick-growroot.service`，
> 日志见 `journalctl -u openstick-growroot`）。如果 `df -h /` 仍显示 1.5G，可手动补一次：
> `sudo resize2fs /dev/disk/by-partlabel/rootfs`。

## USB 角色切换（host / gadget）

USB 口默认是 **gadget** 角色：对电脑提供 RNDIS 网卡，`ssh user@192.168.5.1` 即可登录；
切成 **host** 后可以接 USB Hub、USB 网卡、U 盘等外设（此时 RNDIS 会断开）。

开机时 `openstick-usb-role.service` 按 `/etc/default/openstick-usb-role` 里的 `USB_ROLE` 执行
`/usr/local/sbin/usb-role.sh`：

- `USB_ROLE=auto`（默认）：开机先切 host，**15 秒内**检测到已连线的 USB 网卡（排除设备自身的
  `usb*`/`wlan*`）就自动配好 DHCP 并保持 host；否则切回 gadget。
  host 模式下 USB 网卡断开 30 秒会自动切回 gadget；**gadget 不会自动再切回 host**（需重启或手动切）。
- `USB_ROLE=host` / `gadget`：固定角色，不做探测。

手动切换（root）：

```bash
sudo usb-role.sh status    # 当前角色、USB 网卡与地址
sudo usb-role.sh host      # 切 host（接 USB Hub / USB 网卡 / U 盘）
sudo usb-role.sh gadget    # 切回 gadget（恢复 RNDIS）
sudo usb-role.sh auto      # 重新按 auto 逻辑判断
```

要改默认行为：编辑 `/etc/default/openstick-usb-role`（如 `USB_ROLE=host`）后重启，或直接
`sudo usb-role.sh host`。

## 自定义

- **加软件包**：在 `scripts/build-in-container.sh` 的补丁段之后加一行（apt 支持同一行多个包名）：

  ```bash
  sed -i 's/^    wpasupplicant zram-tools$/    wpasupplicant zram-tools curl htop/' scripts/setup.sh
  ```

  `zram-tools` 已内置，不用重复加。
- **换 Debian 版本 / 设备树 / 镜像大小 / 是否释放 modem 内存 / 是否发布 Release**：直接改 Run workflow 时的输入参数。
- **本地构建（不想用 Actions）**：在 Debian 13 或 WSL2 的 Debian 13 里克隆本仓库后执行
  `sudo bash scripts/build-in-container.sh`（路径按本地调整），流程等价。
- **修改本仓库后重新打包**：把改动 push 到 `master`，再到 Actions 页面手动 **Run workflow**
  （工作流是手动触发，push 不会自动构建）。

## 与旧刷机包的关系

本地工作区里与本仓库同级的 `../UFI001C`、`../ufi001c-debian超频版`、`../UFI003`、`../ufi003-debian超频版`
（不在本仓库内）是老底包/超频包（后两者是 HandsomeMod/OpenWrt 底子、标注为超频版），**不要把它们里面的
`gpt_both0.bin`、`aboot.bin`、`boot.img` 和新构建的产物混刷**。新镜像请整套使用本构建的
`gpt_both0.bin + aboot.mbn + hyp.mbn + rpm.mbn + sbl1.mbn + tz.mbn + boot.bin + rootfs.bin`。
旧包里的 `adb.exe`/`fastboot.exe` 可以继续用来执行刷机命令，旧包导出的基带分区备份可用于对照/恢复。
详见 `docs/legacy-packages.md`。

## 参考

- 上游构建器：<https://github.com/kinsamanka/OpenStick-Builder>
- Debian 13 适配 PR：<https://github.com/kinsamanka/OpenStick-Builder/pull/32>
- 社区项目：<https://github.com/OpenStick/OpenStick>
- 第三方已打包的 Debian 13 镜像（UFI003/UFI001C 同 dtb，可作对照/救急）：<https://github.com/joe12801/openstick-debian>
