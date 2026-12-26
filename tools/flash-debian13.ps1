#requires -Version 5.1
<#
.SYNOPSIS
    一键刷入 OpenStick Debian 13 (UFI001C / UFI003 / MSM8916) 到已进入 fastboot 的设备。

.DESCRIPTION
    顺序: 换 GPT -> 刷引导(aboot/hyp/rpm/sbl1/tz) -> 刷 boot -> 刷 rootfs
          -> 回写基带备份(fsc/fsg/modemst1/modemst2/sec) -> 重启。
    运行前请确认:
      1. 设备已进入 fastboot (.\platform-tools\fastboot.exe devices 能看到序列号);
      2. 当前目录下已有解压好的新包镜像和 backup\ 里的基带备份;
      3. 不要在刷写过程中断电或拔线。

.PARAMETER Yes
    跳过交互确认，直接开始刷写。

.PARAMETER NoReboot
    全部刷完后不自动 reboot，停留在 fastboot。

.PARAMETER SkipChecksum
    跳过镜像 SHA256 校验（不建议）。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\flash-debian13.ps1
#>
param(
    [switch]$Yes,
    [switch]$NoReboot,
    [switch]$SkipChecksum
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location $root

$fastboot = Join-Path $root 'platform-tools\fastboot.exe'
if (-not (Test-Path $fastboot)) {
    Write-Host "[X] 找不到 $fastboot，请确认 platform-tools\fastboot.exe 存在（新包 zip 已自带）" -ForegroundColor Red
    exit 1
}

$images = @(
    'gpt_both0.bin',
    'aboot.mbn',
    'hyp.mbn',
    'rpm.mbn',
    'sbl1.mbn',
    'tz.mbn',
    'boot.bin',
    'rootfs.bin'
)

# 分区备份 -> 期望大小（字节）
$backups = [ordered]@{
    'fsc'      = @('backup\fsc.bin',      1024)
    'fsg'      = @('backup\fsg.bin',      2097152)
    'modemst1' = @('backup\modemst1.bin', 2097152)
    'modemst2' = @('backup\modemst2.bin', 2097152)
    'sec'      = @('backup\sec.bin',      16384)
}

function Write-Step([string]$msg) {
    Write-Host ""
    Write-Host "=== $msg ===" -ForegroundColor Cyan
}

function Invoke-Fastboot {
    param([Parameter(Mandatory)][string[]]$Arguments)
    # 注意: 不能用全局 $ErrorActionPreference='Stop' 直接跑 native 命令，
    # 否则 fastboot 往 stderr 打一行无害警告就会被 PowerShell 当成终止错误提前中断。
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $out = & $fastboot @Arguments 2>&1
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prevEap
    $text = ($out | ForEach-Object { "$_" }) -join "`n"
    # 进度行用 \r 刷新，统一压成可读文本
    $text = $text -replace "`r", "`n"
    $text = ($text -split "`n" | Where-Object { $_.Trim() -ne '' }) -join "`n"
    Write-Host $text
    # 新版 fastboot(37.x) 执行 flash 前会探测设备的 super 分区(动态分区)；
    # 本机没有 super 分区，会打印下面两行无害告警，不能当成刷写失败：
    #   Fetching super (offset=0, size=100000)   FAILED (fetch:super:... remote: 'partition not found')
    #   Failed to fetch first 1048576 bytes of super partition
    $benign = '(?im)^\s*Fetching \S+ \(offset=.*FAILED \(fetch:.*\)\s*$|^\s*Failed to fetch first \d+ bytes of super partition\s*$'
    $check = [regex]::Replace($text, $benign, '')
    if ($code -ne 0 -or $check -match '(?im)\bFAILED\s*\(|^\s*(fastboot: error|error:)') {
        throw "fastboot $($Arguments -join ' ') 失败 (exit=$code)"
    }
}

function Get-FastbootDevices {
    $out = & $fastboot devices 2>$null
    return @($out | Where-Object { $_ -match '\S' })
}

function Wait-Fastboot {
    param([int]$TimeoutSeconds = 40)
    for ($i = 0; $i -lt $TimeoutSeconds; $i++) {
        $devs = Get-FastbootDevices
        if ($devs.Count -ge 1) { return $devs }
        Start-Sleep -Seconds 1
    }
    return @()
}

function Invoke-Edl {
    param([Parameter(Mandatory)][string[]]$Arguments)
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $out = & edl @Arguments 2>&1
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prevEap
    $text = ($out | ForEach-Object { "$_" }) -join "`n"
    $text = $text -replace "`r", "`n"
    $text = ($text -split "`n" | Where-Object { $_.Trim() -ne '' }) -join "`n"
    Write-Host $text
    if ($code -ne 0) { throw "edl $($Arguments -join ' ') 失败 (exit=$code)" }
}

function Enter-FastbootViaEdl {
    # 换 GPT 后新表偏移全变，旧 SBL1 已失效，reboot-bootloader 会掉回 9008(EDL)；
    # 必须经 EDL 把引导链写到新偏移，再 edl reset 进 fastboot。
    $edlCmd = Get-Command edl -ErrorAction SilentlyContinue
    if (-not $edlCmd) {
        Write-Host "[X] 找不到 edl 命令（pip install edlclient）。请在设备 9008 下手动执行：" -ForegroundColor Red
        Write-Host "    edl w sbl1 sbl1.mbn ; edl w rpm rpm.mbn ; edl w tz tz.mbn" -ForegroundColor Yellow
        Write-Host "    edl w hyp hyp.mbn ; edl w aboot aboot.mbn ; edl w boot zeros.bin ; edl reset" -ForegroundColor Yellow
        Write-Host "    然后重新运行本脚本（会自动识别新 GPT 并跳过 GPT 步骤）。" -ForegroundColor Yellow
        exit 1
    }
    Write-Host "设备在 9008(EDL) 模式，开始写入引导链到新分区表偏移 ..."
    foreach ($pair in @(@('sbl1','sbl1.mbn'), @('rpm','rpm.mbn'), @('tz','tz.mbn'), @('hyp','hyp.mbn'), @('aboot','aboot.mbn'), @('boot','zeros.bin'))) {
        Invoke-Edl -Arguments @('w', $pair[0], $pair[1])
    }
    try { Invoke-Edl -Arguments @('reset') } catch { }
    $devs = Wait-Fastboot -TimeoutSeconds 60
    if ($devs.Count -eq 0) {
        Write-Host "[X] edl reset 后 60 秒内未发现 fastboot 设备。" -ForegroundColor Red
        exit 1
    }
    Write-Host "设备已重新连接: $($devs[0])"
}

# ---------- 1. 前置检查 ----------
Write-Step "检查文件"

foreach ($f in $images) {
    if (-not (Test-Path (Join-Path $root $f))) {
        Write-Host "[X] 缺少镜像文件: $f" -ForegroundColor Red
        exit 1
    }
}

foreach ($name in $backups.Keys) {
    $path = Join-Path $root $backups[$name][0]
    $expect = $backups[$name][1]
    if (-not (Test-Path $path)) {
        Write-Host "[X] 缺少基带备份: $path" -ForegroundColor Red
        Write-Host "    请先在 EDL 下执行 edl r $name $name.bin 并把文件放进 backup\" -ForegroundColor Yellow
        exit 1
    }
    $actual = (Get-Item $path).Length
    if ($actual -ne $expect) {
        Write-Host "[X] $path 大小不对: $actual 字节, 期望 $expect 字节" -ForegroundColor Red
        exit 1
    }
}

if (-not $SkipChecksum) {
    $sumFile = Join-Path $root 'SHA256SUMS.txt'
    if (Test-Path $sumFile) {
        Write-Host "校验 SHA256 ..."
        foreach ($line in Get-Content $sumFile) {
            if ($line -match '^([0-9a-fA-F]{64})\s+\.?[\\/]*(.+?)\s*$') {
                $expectHash = $Matches[1].ToLower()
                $name = $Matches[2]
                $path = Join-Path $root $name
                if (-not (Test-Path $path)) { continue }
                $actualHash = (Get-FileHash -Algorithm SHA256 -Path $path).Hash.ToLower()
                if ($actualHash -ne $expectHash) {
                    Write-Host "[X] SHA256 不匹配: $name" -ForegroundColor Red
                    Write-Host "    期望 $expectHash" -ForegroundColor Red
                    Write-Host "    实际 $actualHash" -ForegroundColor Red
                    exit 1
                }
                Write-Host "  OK  $name"
            }
        }
    } else {
        Write-Host "[!] 没找到 SHA256SUMS.txt，跳过镜像哈希校验" -ForegroundColor Yellow
    }
}

Write-Step "检查 fastboot 设备"
$devs = Get-FastbootDevices
if ($devs.Count -eq 0) {
    Write-Host "[X] 没有检测到 fastboot 设备。" -ForegroundColor Red
    Write-Host "    请确认设备已在 fastboot 模式（设备管理器里是 18D1:D001 / Android Bootloader 之类），" -ForegroundColor Yellow
    Write-Host "    并且 .\platform-tools\fastboot.exe devices 能看到序列号。" -ForegroundColor Yellow
    exit 1
}
if ($devs.Count -gt 1) {
    Write-Host "[X] 检测到多个 fastboot 设备，请只保留一台：" -ForegroundColor Red
    $devs | ForEach-Object { Write-Host "    $_" }
    exit 1
}
Write-Host "设备: $($devs[0])"

# 探测设备当前是否已是新 GPT（modem 分区 64MiB 只存在于新表）。
# 换 GPT 后旧 SBL1 不在新偏移上，reboot-bootloader 会掉回 9008(EDL)，
# 必须先用 edl 把 sbl1/rpm/tz/hyp/aboot 写到新偏移再 reset 进 fastboot；
# 这种“已换表”的情况下再次执行本脚本要跳过 GPT 步骤。
function Test-NewGpt {
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $out = & $fastboot getvar partition-size:modem 2>&1
    $ErrorActionPreference = $prevEap
    $t = ($out | ForEach-Object { "$_" }) -join "`n"
    return ($t -match 'partition-size:modem:\s*0x4000000')
}
$gptReady = Test-NewGpt

# ---------- 2. 确认 ----------
Write-Step "即将执行的操作"
if ($gptReady) {
    Write-Host " 0) 检测到设备已是新 GPT（modem 64MiB），跳过 GPT 替换" -ForegroundColor Yellow
} else {
    Write-Host " 1) flash partition gpt_both0.bin   (替换分区表并清空原分区内容)"
}
Write-Host " 2) flash aboot/hyp/rpm/sbl1/tz"
Write-Host " 3) flash boot boot.bin"
Write-Host " 4) flash rootfs rootfs.bin         (约 337 MiB，需要一两分钟)"
Write-Host " 5) 回写基带备份: fsc fsg modemst1 modemst2 sec"
if (-not $NoReboot) { Write-Host " 6) reboot" }
Write-Host ""
Write-Host "警告: 此操作会覆盖设备原有系统，刷写过程中请勿断电或拔线！" -ForegroundColor Yellow

if (-not $Yes) {
    $ans = Read-Host "确认继续请输入 YES"
    if ($ans -ne 'YES') {
        Write-Host "已取消。"
        exit 0
    }
}

# ---------- 3. 刷写 ----------
$steps = @()
if (-not $gptReady) {
    $steps += @{ Desc = '刷入 GPT (gpt_both0.bin)'; Args = @('flash', 'partition', 'gpt_both0.bin') }
}
$steps += @(
    @{ Desc = '刷入 aboot';              Args = @('flash', 'aboot', 'aboot.mbn') },
    @{ Desc = '刷入 hyp';                Args = @('flash', 'hyp', 'hyp.mbn') },
    @{ Desc = '刷入 rpm';                Args = @('flash', 'rpm', 'rpm.mbn') },
    @{ Desc = '刷入 sbl1';               Args = @('flash', 'sbl1', 'sbl1.mbn') },
    @{ Desc = '刷入 tz';                 Args = @('flash', 'tz', 'tz.mbn') },
    @{ Desc = '刷入 boot';               Args = @('flash', 'boot', 'boot.bin') },
    @{ Desc = '刷入 rootfs (较慢，请耐心等待)'; Args = @('flash', 'rootfs', 'rootfs.bin') }
)

foreach ($s in $steps) {
    Write-Step $s.Desc
    try {
        Invoke-Fastboot -Arguments $s.Args
    } catch {
        Write-Host "[X] $_" -ForegroundColor Red
        Write-Host "    刷写中断。若设备掉到 9008(EDL)，先执行 edl w sbl1/rpm/tz/hyp/aboot + boot zeros.bin + edl reset，" -ForegroundColor Yellow
        Write-Host "    回到 fastboot 后重跑本脚本（会自动识别新 GPT 并跳过 GPT 步骤）。" -ForegroundColor Yellow
        exit 1
    }
    if ($s.Args[1] -eq 'partition') {
        # 让新分区表生效后再继续
        Write-Host "重启到 bootloader 以加载新分区表 ..."
        try { Invoke-Fastboot -Arguments @('reboot-bootloader') } catch { }
        $devs = Wait-Fastboot -TimeoutSeconds 8
        if ($devs.Count -eq 0) {
            Write-Host "设备未回到 fastboot（换 GPT 后旧 SBL1 失效，会掉回 9008），改走 EDL 写入引导链 ..." -ForegroundColor Yellow
            Enter-FastbootViaEdl
        } else {
            Write-Host "设备已重新连接: $($devs[0])"
        }
    }
}

# 新 GPT 里这些分区比原厂表小(fsg/modemst1/modemst2 为 1.5MiB, 原厂 2MiB),
# 直接刷会报 remote: 'size too large', 需要先截断到分区大小。
$partSizes = @{ 'fsc' = 1024; 'fsg' = 1572864; 'modemst1' = 1572864; 'modemst2' = 1572864; 'sec' = 16384 }

foreach ($name in $backups.Keys) {
    Write-Step "回写基带分区 $name"
    $rel = $backups[$name][0]
    $src = Join-Path $root $rel
    $limit = $partSizes[$name]
    if ((Get-Item $src).Length -gt $limit) {
        $rel = "backup\$name-trunc.bin"
        $dst = Join-Path $root $rel
        $buf = New-Object byte[] $limit
        $fs = [IO.File]::OpenRead($src)
        try {
            $read = 0
            while ($read -lt $limit) {
                $n = $fs.Read($buf, $read, $limit - $read)
                if ($n -le 0) { break }
                $read += $n
            }
        } finally { $fs.Close() }
        [IO.File]::WriteAllBytes($dst, $buf)
        Write-Host "  $name 备份 $($backups[$name][1]) 字节 > 分区 $limit 字节，已截断为 $rel"
    }
    try {
        Invoke-Fastboot -Arguments @('flash', $name, $rel)
    } catch {
        Write-Host "[X] 回写 $name 失败: $_" -ForegroundColor Red
        Write-Host "    系统分区已刷好，可稍后单独执行: .\platform-tools\fastboot.exe flash $name $rel" -ForegroundColor Yellow
        exit 1
    }
}

# ---------- 4. 完成 ----------
if (-not $NoReboot) {
    Write-Step "重启设备"
    try { Invoke-Fastboot -Arguments @('reboot') } catch { Write-Host "[!] reboot 命令返回异常: $_" -ForegroundColor Yellow }
}

Write-Host ""
Write-Host "全部完成！首次启动需要 1~2 分钟（首次启动会自动扩容 rootfs）。" -ForegroundColor Green
Write-Host "连接方式: USB 网卡 ssh user@192.168.5.1 (密码 1) 或 WiFi Openstick / openstick (网关 192.168.4.1)"
Write-Host "首次登录后建议: passwd; df -h / (应约 3.3G，自动扩容失败时手动 sudo resize2fs /dev/disk/by-partlabel/rootfs); free -h; swapon --show"
Write-Host "注意: UFI003 同样可用本脚本，但 backup\ 里的 fsc/fsg/modemst1/modemst2 必须是 UFI003 自己的备份！"
