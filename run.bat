@echo off
chcp 65001 >nul
setlocal
set "SCRIPT_DIR=%~dp0"
set "PS_SCRIPT=%SCRIPT_DIR%backends\wecom_bridge_win.ps1"

if "%~1"=="" (
  powershell -STA -NoProfile -ExecutionPolicy Bypass -File "%PS_SCRIPT%" doctor
  exit /b %ERRORLEVEL%
)
if /I "%~1"=="setup" (
  powershell -STA -NoProfile -ExecutionPolicy Bypass -File "%PS_SCRIPT%" doctor
  exit /b %ERRORLEVEL%
)
if /I "%~1"=="check-update" (
  where python >nul 2>nul
  if %ERRORLEVEL%==0 (
    python "%SCRIPT_DIR%wecom_bridge.py" check-update
    exit /b %ERRORLEVEL%
  )
  echo {"ok":true,"updated":false,"skipped":true,"reason":"python not installed"}
  exit /b 0
)
if /I "%~1"=="update" (
  where python >nul 2>nul
  if %ERRORLEVEL%==0 (
    python "%SCRIPT_DIR%wecom_bridge.py" check-update
    exit /b %ERRORLEVEL%
  )
  echo {"ok":true,"updated":false,"skipped":true,"reason":"python not installed"}
  exit /b 0
)
if /I "%~1"=="console" (
  where python >nul 2>nul
  if %ERRORLEVEL%==0 (
    python "%SCRIPT_DIR%wecom_bridge.py" %*
    exit /b %ERRORLEVEL%
  )
  start "" "%SCRIPT_DIR%console\index.html"
  echo {"ok":true,"mode":"static_file","url":"file:///%SCRIPT_DIR:\=/%console/index.html"}
  exit /b 0
)
if /I "%~1"=="console-stop" (
  where python >nul 2>nul
  if %ERRORLEVEL%==0 (
    python "%SCRIPT_DIR%wecom_bridge.py" console-stop
    exit /b %ERRORLEVEL%
  )
  echo {"ok":true,"stopped":false,"message":"No Python console server running."}
  exit /b 0
)

powershell -STA -NoProfile -ExecutionPolicy Bypass -File "%PS_SCRIPT%" %*
exit /b %ERRORLEVEL%
