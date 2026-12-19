@echo off
REM 松萝输入法 (Liana) Windows 一键安装与 TSF 注册脚本
setlocal
chcp 65001 >nul 2>&1

REM 自动提权（regsvr32 与 Program Files 写入需要管理员权限）
net session >nul 2>&1
if errorlevel 1 (
    echo 正在请求管理员权限以安装松萝输入法...
    powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b 0
)

set "SRC=%~dp0"
set "DST=%ProgramFiles%\Liana"

echo ==> 1/4 复制程序与词库到 "%DST%"
if not exist "%DST%" mkdir "%DST%"
if not exist "%DST%\DictPacks" mkdir "%DST%\DictPacks"

for %%F in (liana_tsf.dll liana-settings.exe liana-pet.exe liana-tools.exe liana-ai.exe liana-link.exe base.ifd base.lm uninstall.cmd README.md) do (
    if exist "%SRC%%%F" (
        copy /y "%SRC%%%F" "%DST%\%%F" >nul
        if errorlevel 1 (
            echo [错误] 无法复制 %%F（如果正在使用旧版松萝，请先切换为系统自带输入法或注销后再装）
            pause
            exit /b 1
        )
    )
)
if exist "%SRC%liana-peer.exe" copy /y "%SRC%liana-peer.exe" "%DST%\liana-peer.exe" >nul
if exist "%SRC%DictPacks\*.tsv" copy /y "%SRC%DictPacks\*.tsv" "%DST%\DictPacks\" >nul

echo ==> 2/4 注册 TSF 文本服务 (liana_tsf.dll)
regsvr32 /s "%DST%\liana_tsf.dll"
if errorlevel 1 (
    echo [错误] regsvr32 注册失败，请确认以 64 位管理员权限运行。
    pause
    exit /b 1
)

echo ==> 3/4 创建开始菜单「松萝输入法设置」与「松萝桌宠」快捷方式
powershell -NoProfile -Command ^
    "$sh = New-Object -ComObject WScript.Shell;" ^
    "$p = [Environment]::GetFolderPath('CommonPrograms');" ^
    "$s = $sh.CreateShortcut($p + '\Liana Settings.lnk'); $s.TargetPath = '%DST%\liana-settings.exe'; $s.WorkingDirectory = '%DST%'; $s.Description = 'Liana IME Settings & Dictionary Manager'; $s.Save();" ^
    "if (Test-Path '%DST%\liana-pet.exe') { $s2 = $sh.CreateShortcut($p + '\Liana Pet.lnk'); $s2.TargetPath = '%DST%\liana-pet.exe'; $s2.WorkingDirectory = '%DST%'; $s2.Description = 'Liana Desktop Pet'; $s2.Save() }" >nul 2>&1

echo ==> 4/4 完成！
echo.
echo 松萝输入法已安装到：%DST%
echo 使用方式：
echo   1. 按 Win + Space 切换到「松萝输入法」（或在 Windows 设置 - 时间和语言 - 语言 - 中文 - 键盘中添加）。
echo   2. 可随时从任务栏语言栏右键或开始菜单「Liana Settings」打开设置与词库管理中心。
echo.
pause
exit /b 0
