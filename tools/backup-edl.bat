@echo off
chcp 65001 >nul
setlocal EnableDelayedExpansion
title OpenStick 基带备份 (EDL 9008)
cd /d "%~dp0"

echo ============================================================
echo   OpenStick 基带分区备份 (EDL / 9008)
echo   输出到 backup\ : fsc.bin fsg.bin modemst1.bin modemst2.bin sec.bin
echo   参考: cdt.bin devinfo.bin (不可回写) / orig_fw.bin (全盘, 可选)
echo ============================================================
echo.

rem ---------- 1. 找 edl 工具 ----------
set "EDL_MODE="
where edl >nul 2>nul
if not errorlevel 1 set "EDL_MODE=path"
if not defined EDL_MODE if exist "%~dp0edl\edl.bat" set "EDL_MODE=bat"
if not defined EDL_MODE if exist "%~dp0edl\edl.py" set "EDL_MODE=py"

if not defined EDL_MODE goto no_edl

if "%EDL_MODE%"=="py" (
    where python >nul 2>nul
    if errorlevel 1 goto no_python
)

echo [1/4] edl 工具: %EDL_MODE%
echo.
echo [2/4] 请让设备进入 9008 (EDL) 模式:
echo       - 设备管理器里应出现 "Qualcomm HS-USB QDLoader 9008"
echo       - 没出现就断电后按住按键插入 USB (或短接测试点)
echo       - 若提示找不到设备/权限错误, 请右键以管理员身份运行本脚本
echo.
pause

rem ---------- 2. 准备 backup 目录 ----------
if not exist "backup" mkdir "backup"
if exist "backup\fsc.bin" goto ask_overwrite
goto after_overwrite

:ask_overwrite
set "OVR="
set /p "OVR=backup\ 里已有旧备份, 是否覆盖? [y/N]: "
if /i "!OVR!"=="y" goto after_overwrite
echo 已取消, 保留原有备份。
pause
exit /b 0

:after_overwrite
echo.
echo [3/4] 开始读取分区 ...
echo.

set "FULL=Y"
set /p "FULL=是否先做全盘备份 backup\orig_fw.bin (~3.8GB, 需几分钟)? [Y/n]: "
if /i "!FULL!"=="n" goto skip_full
echo   全盘备份中, 请勿拔线 ...
call :edl rf "%~dp0backup\orig_fw.bin"
if errorlevel 1 goto fail_full
goto part_reads

:skip_full
echo   已跳过全盘备份 (只备关键分区)
echo.

:part_reads
for %%P in (fsc fsg modemst1 modemst2 sec) do (
    set "CUR=%%P"
    echo   读取 %%P ...
    call :edl r %%P "%~dp0backup\%%P.bin"
    if errorlevel 1 goto fail_part
)

rem cdt / devinfo 仅作参考 (新 GPT 里没有这两个分区, 不需要回写)
for %%P in (cdt devinfo) do (
    call :edl r %%P "%~dp0backup\%%P.bin" >nul 2>nul
)

echo.
echo [4/4] 校验文件大小 ...
set "BAD=0"
call :check fsc 1024
call :check fsg 2097152
call :check modemst1 2097152
call :check modemst2 2097152
call :check sec 16384

if "%BAD%"=="1" goto fail_size

echo.
echo 备份完成! 文件在: %~dp0backup\
dir /b "%~dp0backup\*.bin"
echo.
echo 接下来:
echo   1) 保留 backup\ 目录, flash-debian13.ps1 会自动读取 fsc/fsg/modemst1/modemst2/sec
echo   2) 按 README 第 2 步写入 aboot 和 zeros.bin, 让设备进 fastboot
echo   3) 运行 flash-debian13.ps1 刷入 Debian 13
echo 注意: UFI003 必须用它自己的备份, 不能拿 UFI001C 的顶替!
pause
exit /b 0

rem ============================================================
rem 子过程
rem ============================================================

:edl
if "%EDL_MODE%"=="path" edl %*
if "%EDL_MODE%"=="bat" call "%~dp0edl\edl.bat" %*
if "%EDL_MODE%"=="py" python "%~dp0edl\edl.py" %*
exit /b %errorlevel%

:check
for %%F in ("%~dp0backup\%~1.bin") do set "SZ=%%~zF"
if not defined SZ set "SZ=0"
if "%SZ%"=="%~2" goto check_ok
echo   [X] %~1.bin 大小 %SZ% 字节, 期望 %~2 字节
set "BAD=1"
exit /b 0
:check_ok
echo   OK  %~1.bin  %SZ% 字节
exit /b 0

rem ============================================================
rem 错误处理
rem ============================================================

:no_edl
echo [X] 没找到 edl 命令。
echo     请先安装: pip install edlclient
echo     或者把 edl 源码目录复制到本目录下并命名为 edl\ (含 edl.bat 或 edl.py)
pause
exit /b 1

:no_python
echo [X] 找到 edl\edl.py 但没找到 python, 请安装 Python 或改用 edl.bat。
pause
exit /b 1

:fail_full
echo [X] 全盘备份失败。请确认设备仍在 9008 模式 (可重插 USB 再试)。
pause
exit /b 1

:fail_part
echo [X] 读取 %CUR% 失败。请确认设备仍在 9008 模式 (可重插 USB 再试), 并检查 edl 驱动。
pause
exit /b 1

:fail_size
echo.
echo [X] 有文件大小不对, 备份不完整, 不要继续刷机!
echo     请检查上面的报错后重新运行本脚本。
pause
exit /b 1
