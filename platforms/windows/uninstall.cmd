@echo off
REM 松萝输入法 (Liana) Windows 一键卸载与 TSF 反注册脚本
setlocal
chcp 65001 >nul 2>&1

net session >nul 2>&1
if errorlevel 1 (
    echo 正在请求管理员权限以卸载松萝输入法...
    powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b 0
)

set "DST=%ProgramFiles%\Liana"

echo ==^> 1/3 退出桌宠并反注册 TSF 文本服务
taskkill /F /IM liana-pet.exe >nul 2>&1
taskkill /F /IM liana-tools.exe >nul 2>&1
taskkill /F /IM liana-ai.exe >nul 2>&1
taskkill /F /IM liana-link.exe >nul 2>&1
if exist "%DST%\liana_tsf.dll" (
    regsvr32 /u /s "%DST%\liana_tsf.dll"
)

echo ==^> 2/3 移除开始菜单快捷方式
powershell -NoProfile -Command ^
    "$base = [Environment]::GetFolderPath('CommonPrograms');" ^
    "foreach ($n in @('Liana Settings.lnk','Liana Pet.lnk')) { $p = Join-Path $base $n; if (Test-Path $p) { Remove-Item $p -Force } }" >nul 2>&1

echo ==> 3/3 清理程序目录（保留 %%APPDATA%%\Liana 下的个人词库与设置）
if exist "%DST%" (
    rmdir /s /q "%DST%" 2>nul
)

echo.
echo 松萝输入法已卸载。若个别文件仍被正在运行的应用占用，注销或重启后可删除 "%DST%"。
pause
exit /b 0
