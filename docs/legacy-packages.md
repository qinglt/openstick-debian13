# 旧刷机包分析（2026-12-25 检查）

目录外 `../UFI001C/` 与 `../ufi001c-debian超频版/` 都是 2022 年的 Debian 11（bullseye）老包，
不能直接用于 Debian 13，但里面有可复用的工具/数据。以下结论来自实际解包与解析。

## 1. `../UFI001C/` —— OpenStick 老底包（Debian 11，2022-06）

| 文件 | 说明 |
| --- | --- |
| `rootfs.img` (1.17 GB) | Debian 11 arm64 根文件系统 |
| `boot.img` (13.6 MB) | boot 分区镜像（老内核 + dtb + extlinux.conf，`root=PARTUUID=a7ab80e8-...`） |
| `gpt_both0.bin` (34,304 B) | 旧分区表（与超频版里的完全一致，sha256 前缀 `fd046fb9171493e4`） |
| `aboot.bin` (287,488 B) | 旧版 OpenStick aboot，与超频版相同（`683f464ff0295d46`） |
| `hyp.mbn` `rpm.mbn` `sbl1.mbn` `tz.mbn` | 高通引导固件 |
| `lk2nd.img` (342 KB) | 临时刷到 boot 分区，用来提供 `fastboot oem dump` 能力 |
| `sbc_1.0_8016.bin` | CDT（旧 GPT 有 `cdt` 分区，新 builder GPT 已去掉） |
| `fsc.bin` `fsg.bin` `modemst1.bin` `modemst2.bin` | 2022-06-08 导出的基带相关分区备份（**来源不明，未必是你这台机器的**） |
| `flash.bat` / `flash.sh` | 刷机脚本 |
| `adb.exe` `fastboot.exe` `AdbWinApi.dll` `AdbWinUsbApi.dll` | Windows 刷机工具，可直接复用 |

### 老刷机流程（无 EDL）

1. 安卓/旧系统 fastboot 下：`fastboot erase boot` → `flash boot lk2nd.img` → 重启
2. 再次 fastboot：`fastboot oem dump fsc/fsg/modemst1/modemst2` + `get_staged` 把分区导出来（**不需要 9008 的备份技巧**）
3. 回 fastboot：刷 `gpt_both0.bin` → `hyp/rpm/sbl1/tz` → 回写 4 个导出的分区 → `aboot.bin` → `cdt` → 清空 boot/rootfs
4. 刷 `boot.img` → `fastboot -S 200m flash rootfs rootfs.img`

新版构建（EDL 流程）用 test-signed 的 lk1st/qhypstub，首次刷入按新 README 走 EDL；
老包的 `fastboot oem dump` 思路可以在还处于旧 aboot 时用来备份。

### 旧 GPT 布局（解析 `gpt_both0.bin` 得出）

```
cdt 0.5M | sbl1 0.5M | rpm 0.5M | tz 1M | hyp 0.5M | sec | modemst1 2M | modemst2 2M
fsc | fsg 2M | aboot 1M @524288 | boot 64M @526336 | devinfo 1M @657408 | rootfs @659456
```

- 磁盘 GUID `db708acf-2e04-8de2-bafe-30c9b26444c5`、boot/rootfs 的 PARTUUID 与上游 builder 新 GPT 一致；
  但**两者分区布局不同**（新 builder：`fsc fsg modem modemst1 modemst2 persist sec hyp rpm sbl1 tz aboot boot rootfs`，
  rootfs 起点 348194）——**绝对不能拿旧 gpt 配新镜像，反之亦然**，整套用同一份产物。
- 注意：旧 GPT 里 `fsg/modemst1/modemst2` 各 4096 扇区（2 MiB），导出文件也是 2 MiB；
  上游 builder GPT 里这三个是 3072 扇区（1.5 MiB）。刷回自己的备份时若 fastboot 报 `data too large`，
  优先保留原始 2 MiB 文件，改用 EDL 写入或核对分区表，不要直接截断后长期使用。

## 2. `../ufi001c-debian超频版/` —— 酷安 jsbsbxjxh66 的超频包（2022-12）

- `jsbsbxjxh66-boot/`：12 个 boot 镜像，`1.2 / 1.4 / 1.6 / 1.8 / 2.0 / 2.1` GHz，
  以及对应 `v` 版（说明为“释放内存版”）。都是 15.4 MB 的 boot 分区镜像，cmdline 同样 `root=PARTUUID=a7ab80e8-...`。
- **“释放内存版”到底改了什么**（2026-12-25 补测）：把 `1.8.img` 和 `1.8v.img` 内嵌的 DTB（紧跟内核存放，
  各 ~50 KB）提取出来逐节点反编译对比后，差异只有两处，**与超频无关**：
  - `reserved-memory` 里的 `mpss@86800000`（`reg = <0 0x86800000 0 0x5500000>`，`no-map`，**85 MiB**）被删掉；
  - 根节点下的 `mpss@0`（含 `qcom,qrtr-node` 和 `gps@0`，即老内核的 modem 节点）被删掉。
  - cmdline、CPU OPP、wcnss（6 MiB）/venus（5 MiB）/mba（1 MiB）等均未变。也就是说旧包 `v` 版 =
    “砍掉 4G 调制解调器保留内存换 85 MiB RAM”，WiFi 不受影响、LTE 不可用。
  - 新构建的等价实现是 `free_mpss` 开关（见 `scripts/patch-dtb.py` 与 README「内存优化」）：
    6.6 主线的节点名/层级不同（`reserved-memory/mpss@86800000` + `mba`，
    modem 驱动节点是 `remoteproc@4080000`，`compatible = "qcom,msm8916-mss-pil"`），共释放 86 MiB，
    并额外屏蔽 `ModemManager`/`rmtfs` 服务；另外两种变体都默认装了 `zram-tools`（lz4 压缩 swap）兜底。
- `jsbsbxjxh66/rootfs.img` (1.07 GB)：配套 Debian 11 根文件系统。
- **旧包超频的真正机制**（2026-12-25 补测）：1.2～2.1 各版 boot 解压后**内核二进制完全相同**
  （5.15.0-jsbsbxjxh66+，sha256 前缀 `98fb0939c61e`），只有 appended DTB 的 CPU OPP 表不同
  （2.1 版多出 `opp-1300000000`～`opp-2100000000` 共 9 个节点、无电压属性）。内核 `.rodata` 里的
  `a53pll_freq[]` 表被扩展到了 1.0～2.1 GHz（1.0G→l=52、1.3G→l=69、1.8G→l=96、2.1G→l=115，
  对应实际 998.4 MHz～2208 MHz），即**旧包 = 改内核 PLL 表 + DTB 选档**，不是纯 DTB 就能做的。
  新 6.6 内核的 a53pll 静态表只到 1401.6 MHz（l=73），因此当前构建的 `oc14` 实验版只做到
  1.4016 GHz（纯 DTB 追加 OPP），没有重编内核；再往上要像旧包一样改内核频率表。
- `bin/`：与 `../UFI001C/` 完全相同的 GPT/固件/aboot（hash 已核对一致）。
- 辅助脚本：`一键只刷boot`（`fastboot erase boot; flash boot boot.img`）、`一键只刷rootfs`
  （`fastboot erase rootfs; fastboot -S 200m flash rootfs rootfs.img`）——以后只更新系统时可直接照搬这两条命令。
- `一键替换基带文件/modem/`：`modem.mdt/b*`、`wcnss.mdt/b*`、`mba.mbn`（约 46 MB），是从原厂固件拆出的
  **Modem/WiFi 固件 blob**，通过 adb 推到 `/lib/firmware` 使用。新系统由 `msm-firmware-loader`
  开机从本机原分区加载固件，通常不需要；若遇到固件加载失败，可作为兜底（不要覆盖 `msm-firmware-loader` 目录）。

## 3. 对 Debian 13 构建的实际帮助

能复用：
- Windows 端 `adb.exe` / `fastboot.exe`（省装 platform-tools）；`-S 200m` 的分段刷写参数。
- 旧 `flash.bat` 的 `fastboot oem dump` 备份思路；`.bat` 里“只刷 boot / 只刷 rootfs”的极简更新方式。
- `modem/` 固件 blob 与 4 个基带分区备份作对照/应急。

不能复用（会出问题）：
- 旧 `gpt_both0.bin`、`aboot.bin`、`lk2nd.img`、`boot.img`、`rootfs.img`、超频 boot：与 builder 新 GPT/新
  aboot（lk1st + qhypstub，新 hyp 分区）/新内核不配套。
- 超频 boot 里的内核与老 rootfs 的 `/lib/modules` 是同一套；想超频要自己重编 6.6 内核，
  直接把它配到 Debian 13 rootfs 上会因模块版本不匹配起不来。旧 boot 全部不能直接复用；
  但 `v` 版“删 modem 保留内存”的思路已在 6.6 DTB 上复刻为 `free_mpss` 开关。
- 旧包里的 `fsc/fsg/modemst1/modemst2.bin` 不一定对应你这台机器，新系统首次刷入前仍应按 README
  用 EDL 自己备份 `fsc fsg modem modemst1 modemst2 persist sec`。
