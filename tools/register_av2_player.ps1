# Optional per-user Open With registration. No changes to UserChoice or other containers.
$ErrorActionPreference = 'Stop'
$exe = (Resolve-Path "$PSScriptRoot\..\build\av2-player\ffplay.exe").Path
$root = 'HKCU:\Software\Classes'
$id = 'AnyGPU.AV2.OBU'
New-Item -Path "$root\$id\shell\open\command" -Force | Out-Null
Set-Item -LiteralPath "$root\$id" -Value 'AnyGPU AV2 Player'
Set-Item -LiteralPath "$root\$id\shell\open\command" -Value ('"' + $exe + '" -autoexit -vcodec libdav2d -i "%1"')
if (!(Test-Path "$root\.obu")) { New-Item -Path "$root\.obu" | Out-Null }
if (!(Test-Path "$root\.obu\OpenWithProgids")) { New-Item -Path "$root\.obu\OpenWithProgids" | Out-Null }
New-ItemProperty -Path "$root\.obu\OpenWithProgids" -Name $id -PropertyType String -Value '' -Force | Out-Null
Set-Item -LiteralPath "$root\.obu" -Value $id
Write-Host 'Registered .obu. If Windows already has a default, choose AnyGPU AV2 Player via Open with > Always.'
