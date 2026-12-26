$ErrorActionPreference='Stop'
Set-Location -LiteralPath (Split-Path -Parent $PSScriptRoot)
if (-not $env:VULKAN_SDK) { throw 'VULKAN_SDK is not set: install the Vulkan SDK first' }
if (-not (Get-Command cl.exe -ErrorAction SilentlyContinue)) {
    $vsRoot = "${env:ProgramFiles(x86)}\Microsoft Visual Studio"
    $vcvars = "$vsRoot\2019\BuildTools\VC\Auxiliary\Build\vcvars64.bat"
    $vswhere = "$vsRoot\Installer\vswhere.exe"
    if (!(Test-Path -LiteralPath $vcvars) -and (Test-Path -LiteralPath $vswhere)) {
        $install = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
        $vcvars = "$install\VC\Auxiliary\Build\vcvars64.bat"
    }
    if (!(Test-Path -LiteralPath $vcvars)) { throw 'MSVC x64 build tools not found' }
    if (Test-Path -LiteralPath $vswhere) { $env:Path = "$vsRoot\Installer;$env:Path" }
    $vars = & $env:ComSpec /d /s /c "call `"$vcvars`" >nul && set"
    if ($LASTEXITCODE) { throw 'vcvars64.bat failed' }
    foreach ($line in $vars) {
        if ($line -match '^([^=]+)=(.*)$') { [Environment]::SetEnvironmentVariable($Matches[1],$Matches[2],'Process') }
    }
}
# Tables and shader: build/av2_tables.bin and build/solo_av2.spv. Extra arguments
# go to the generator, for example --snapshot-only.
python tools/solo_av2_tables.py @args
if ($LASTEXITCODE) { exit $LASTEXITCODE }
cl.exe /nologo /utf-8 /std:c++17 /O2 /W4 /WX /EHsc /MD /D_CRT_SECURE_NO_WARNINGS /external:W0 /external:I"$env:VULKAN_SDK\Include" tools/solo_av2.cpp /Fo:build/solo_av2.obj /Fe:build/solo_av2.exe /link /LIBPATH:"$env:VULKAN_SDK\Lib" vulkan-1.lib
$code = $LASTEXITCODE
Remove-Item -LiteralPath build/solo_av2.obj -ErrorAction SilentlyContinue
exit $code
