@echo off
setlocal DisableDelayedExpansion
set "AV2_PLAYER=%~dp0ffplay.exe"
if not exist "%AV2_PLAYER%" set "AV2_PLAYER=%~dp0..\build\av2-player\ffplay.exe"
if not exist "%AV2_PLAYER%" (
  echo Run tools\install_av2_player.ps1 first.
  pause
  exit /b 1
)
if "%~1"=="" (
  powershell.exe -NoProfile -STA -Command "Add-Type -AssemblyName System.Windows.Forms; $d=New-Object System.Windows.Forms.OpenFileDialog; $d.Filter='AV2 video|*.obu;*.ivf;*.mkv;*.mp4|All files|*.*'; if ($d.ShowDialog() -eq 'OK') { & $env:AV2_PLAYER -hide_banner -autoexit -vcodec libdav2d -i $d.FileName; exit $LASTEXITCODE }"
) else (
  "%AV2_PLAYER%" -hide_banner -autoexit -vcodec libdav2d -i "%~f1"
)
if errorlevel 1 (
  pause
  exit /b 1
)
