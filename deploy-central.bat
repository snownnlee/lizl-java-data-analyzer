@echo off
rem 统一 UTF-8（无 BOM）存储，运行时切到 65001 代码页保证中文正常显示
chcp 65001 >nul
setlocal
cd /d "%~dp0"

echo ==========================================
echo  lizl-java-data-analyzer 一键发布 Maven Central
echo ==========================================
echo  流程：前置校验 -^> 隔离构建 -^> GPG 签名 -^> 上传 Central Portal
echo  上传后仍需到 central.sonatype.com 点 Publish 才会公开
echo.
echo  参数：-DryRun        只做校验并打印将执行的命令，不签名不上传
echo        -Tag vX.Y.Z    指定版本，省略时取最高版本标签
echo.

if not exist "%~dp0tools\deploy-central.ps1" (
  echo [错误] 未找到 tools\deploy-central.ps1
  pause
  exit /b 1
)

where powershell >nul 2>&1
if errorlevel 1 (
  echo [错误] 未找到 PowerShell，无法执行发布流程
  pause
  exit /b 1
)

powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0tools\deploy-central.ps1" %*
set "CODE=%ERRORLEVEL%"
rem 极端情形（powershell 未正常执行完）下 %ERRORLEVEL% 可能为空，兜底按失败处理
if not defined CODE set "CODE=1"

echo.
if "%CODE%"=="2" (
  rem 取消原因已由 PS 脚本打印，这里只做收尾
  pause
  exit /b 0
)

if not "%CODE%"=="0" (
  echo [失败] 流程已中断，退出码 %CODE%。请按上方报告处理后重跑。
  pause
  exit /b %CODE%
)

echo [完成] 流程成功结束。若为正式上传，请到 Central Portal 点 Publish 才会公开。
pause
exit /b 0
