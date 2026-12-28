param(
    [string]$Bash = 'C:\msys64\usr\bin\bash.exe',
    [switch]$Configure,
    [switch]$KeepSrc
)
$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath (Split-Path -Parent $PSScriptRoot)

if (git -C deps/FFmpeg status --porcelain) {
    throw 'deps/FFmpeg must be git-clean before building'
}

if (-not $env:VULKAN_SDK) {
    $sdk = Get-ChildItem 'C:\VulkanSDK' -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 1
    if ($sdk) { $env:VULKAN_SDK = $sdk.FullName }
}

& .\tools\build_solo_av2_core.ps1
if ($LASTEXITCODE) { exit $LASTEXITCODE }
foreach ($asset in 'solo_v2.spv','solo_v2_dp4a.spv','solo_v2_ext.spv','av1_tables_v2_ext.bin','av1_tables_v2.bin') {
    if (!(Test-Path -LiteralPath "build/$asset")) {
        python tools/solo_v2_tables.py
        if ($LASTEXITCODE) { exit $LASTEXITCODE }
        break
    }
}

$srcCopy = 'build/ffmpeg-solo-src'
$created = -not (Test-Path "$srcCopy/configure")
if ($created) {
    Write-Host "Cloning clean FFmpeg working copy to $srcCopy..."
    git clone --quiet --shared --no-hardlinks deps/FFmpeg $srcCopy
    if ($LASTEXITCODE) { exit $LASTEXITCODE }
}

python integrations/ffmpeg/apply_ffmpeg_patch.py $srcCopy --av2
if ($LASTEXITCODE) { exit $LASTEXITCODE }

$arg = if ($Configure) { 'configure' } else { 'build' }
& $Bash --noprofile --norc tools/ffmpeg_solo.sh $arg
if ($LASTEXITCODE) { exit $LASTEXITCODE }

if ($created -and -not $KeepSrc) {
    $copyPath = (Resolve-Path -LiteralPath $srcCopy).Path
    $expected = Join-Path $PWD.Path 'build\ffmpeg-solo-src'
    if ($copyPath -ne $expected) { throw "Unexpected FFmpeg source path: $copyPath" }
    Remove-Item -LiteralPath $copyPath -Recurse -Force
}
Write-Host 'Built build/ffmpeg-solo/ffmpeg.exe, ffprobe.exe and ffplay.exe successfully.'
