#Requires -Version 7.0
# Builds the Windows half of the kit from source, inside the WinBoat VM.
# Setup.ps1 runs it (elevated, in PowerShell 7) after installing the toolchain
# with Helios' ci\windows\local\Install-LocalToolchain.ps1.
#
# Output ($Out):
#   HeliosSetup.exe            Helios GPU driver + Mesa, packed by winboat-devenv's installer
#   LookingGlass\              Looking Glass display driver (IDD), helper, installer, IVSHMEM driver
#   flipshim\{x64,x86}\dxgi.dll  optional flip-model shim for older DirectX 11 games
#
# Sources (pins.txt): Coletronix/helios at HELIOS_REF, which pins DXVK,
# vkd3d-proton, Mesa, venus-protocol and winboat-devenv; Coletronix/LookingGlass
# at LOOKINGGLASS_REF. Every step can be re-run; finished work is reused.
param(
    [Parameter(Mandatory)][string]$Out,
    [string]$Root = 'C:\hb',
    # Optional OpenCL driver (CLVK) to include, for example from the
    # clvk-helios CI artifact. Without it the kit has no OpenCL.
    [string]$ClvkDll = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$pins = @{}
# install.sh stages pins.txt next to this script; in a kit checkout it is one level up.
$pinsPath = Join-Path $PSScriptRoot 'pins.txt'
if (-not (Test-Path -LiteralPath $pinsPath)) { $pinsPath = Join-Path (Split-Path $PSScriptRoot) 'pins.txt' }
foreach ($line in Get-Content -LiteralPath $pinsPath) {
    if ($line -match '^\s*([A-Z0-9_]+)=(.*)$') { $pins[$Matches[1]] = $Matches[2].Trim() }
}
$Src = Join-Path $Root 'src'
$BuildRoot = Join-Path $Root 'build'
$Helios = Join-Path $Src 'helios'
$Mesa = Join-Path $Src 'mesa'
$Devenv = Join-Path $Src 'winboat-devenv'
$Lg = Join-Path $Src 'lg'
$DriverOut = Join-Path $Root 'out\driver'
$Bundle = Join-Path $Root 'bundle'
$Jobs = [Math]::Max(2, [Environment]::ProcessorCount)
New-Item -ItemType Directory -Force $Src, $BuildRoot, $Out | Out-Null
$Out = (Resolve-Path -LiteralPath $Out).Path

function Step([string]$Name) {
    Write-Host ''
    Write-Host ("==> {0}  [{1}]" -f $Name, (Get-Date -Format 'HH:mm:ss')) -ForegroundColor Cyan
}

function Invoke-Checked([string]$Exe, [string[]]$Arguments) {
    & $Exe @Arguments
    if ($LASTEXITCODE) { throw "$Exe $($Arguments -join ' ') failed (exit $LASTEXITCODE)" }
}

function Invoke-Script([string]$Script, [string[]]$Arguments = @()) {
    # Each Helios build script in its own pwsh, as its CI runs them.
    $pwsh = (Get-Command pwsh.exe).Source
    Invoke-Checked $pwsh (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Script) + $Arguments)
}

function Get-Checkout([string]$Url, [string]$Ref, [string]$Destination) {
    if (-not (Test-Path -LiteralPath (Join-Path $Destination '.git'))) {
        Invoke-Checked git @('init', '-q', $Destination)
        Invoke-Checked git @('-C', $Destination, 'remote', 'add', 'origin', $Url)
    } else {
        # pins.txt may point somewhere else than when this checkout was made.
        Invoke-Checked git @('-C', $Destination, 'remote', 'set-url', 'origin', $Url)
    }
    Invoke-Checked git @('-C', $Destination, 'fetch', '-q', '--depth', '1', 'origin', $Ref)
    # --force drops earlier local patches, so they apply cleanly again.
    Invoke-Checked git @('-C', $Destination, 'checkout', '-q', '--force', '--detach', 'FETCH_HEAD')
    # A file an earlier patch added stays behind untracked, and the patch then
    # refuses to apply again ("already exists in working directory"). -fd
    # without -x keeps ignored build output; without -ff it keeps nested
    # checkouts (DXVK, vkd3d-proton inside the Helios tree).
    Invoke-Checked git @('-C', $Destination, 'clean', '-fdq')
    Invoke-Checked git @('-C', $Destination, 'submodule', 'update', '-q', '--init', '--recursive', '--depth', '1')
    Write-Host "$Destination at $(git -C $Destination rev-parse --short HEAD)"
}

function Add-Patch([string]$Repo, [string]$Patch) {
    $name = Split-Path -Leaf $Patch
    & git -C $Repo apply --reverse --check $Patch 2>$null
    if (-not $LASTEXITCODE) { Write-Host "$name already applied"; return }
    Invoke-Checked git @('-C', $Repo, 'apply', '--whitespace=nowarn', $Patch)
    Write-Host "applied $name"
}

& git config --global core.longpaths true

# ------------------------------------------------------------------ sources
Step 'Sources'
Get-Checkout $pins.HELIOS_REPO $pins.HELIOS_REF $Helios
# DXVK, vkd3d-proton (inside the Helios tree), Mesa, venus-protocol, winboat-devenv.
# Reset DXVK first: a plain checkout keeps the previous run's patch.
$dxvk = Join-Path $Helios 'dxvk-helios'
# Same for Mesa, which Get-PinnedSources checks out without --force and without
# checking the result: an untracked file left by an earlier patch that the new
# pin adds would make that checkout fail silently and build the old commit.
foreach ($repo in $dxvk, $Mesa) {
    if (Test-Path -LiteralPath (Join-Path $repo '.git')) {
        Invoke-Checked git @('-C', $repo, 'checkout', '-q', '--force', 'HEAD')
        Invoke-Checked git @('-C', $repo, 'clean', '-fdq')
    }
}
Invoke-Script (Join-Path $Helios 'ci\windows\local\Get-PinnedSources.ps1') @('-HeliosRoot', $Helios, '-SourceRoot', $Src)
# The kit's driver changes: D3D11 present pacing in the UMD forwarder and DXVK,
# and Mesa unmapping adopted (exportable) memory on free - without it every
# D3D12 upload buffer leaked a KMD mapping-table slot until the 8192 cap.
Add-Patch $Helios (Join-Path $PSScriptRoot 'patches\helios-umd.diff')
# Kernel driver: shorter lock holds and waits on the display/flip paths (desktop hitches).
Add-Patch $Helios (Join-Path $PSScriptRoot 'patches\helios-kmd.diff')
Add-Patch $dxvk (Join-Path $PSScriptRoot 'patches\dxvk-helios.diff')
Add-Patch $Mesa (Join-Path $PSScriptRoot 'patches\mesa-helios.diff')

# ------------------------------------------------------------------ Helios driver
Step 'Helios driver: kernel driver, D3D11/D3D12 user-mode drivers, DXVK and vkd3d-proton (x64 + x86)'
Invoke-Script (Join-Path $Helios 'ci\windows\Build-Driver.ps1') @(
    '-RepoRoot', $Helios, '-OutputDir', $DriverOut, '-BuildRoot', $BuildRoot, '-ReuseEngines')

Step 'Mesa: Venus Vulkan driver and Zink OpenGL (x64 + x86)'
Invoke-Script (Join-Path $Helios 'ci\windows\local\Build-Mesa.ps1') @(
    '-MesaRoot', $Mesa, '-VenusProtocolRoot', (Join-Path $Src 'venus-protocol'), '-BuildRoot', $BuildRoot, '-Jobs', "$Jobs")

# ------------------------------------------------------------------ HeliosSetup.exe
Step 'Helios installer (HeliosSetup.exe)'
# Same layout as Helios' New-LocalBundle.ps1, with OpenCL optional.
if (Test-Path -LiteralPath $Bundle) { Remove-Item -LiteralPath $Bundle -Recurse -Force }
$payload = Join-Path $Bundle 'payload'
foreach ($dir in 'driver', 'mesa\x86', 'opencl', 'loaders\x86') { New-Item -ItemType Directory -Force (Join-Path $payload $dir) | Out-Null }
New-Item -ItemType Directory -Force (Join-Path $Bundle 'licenses') | Out-Null
$packaging = Join-Path $Devenv 'packaging\windows'
foreach ($script in 'Install-Helios.ps1', 'Helios-PackageCommon.ps1', 'Uninstall-Helios.ps1', 'Verify-Helios.ps1') {
    Copy-Item (Join-Path $packaging $script) $Bundle
}
foreach ($name in 'helios_kmd_render.inf', 'helios_kmd_render.sys', 'helios_kmd_render.cat',
    'helios_umd.dll', 'helios_umd12.dll', 'helios_umd32.dll', 'helios_umd12_32.dll') {
    Copy-Item (Join-Path $DriverOut $name) (Join-Path $payload 'driver')
}
Copy-Item (Join-Path $DriverOut 'helios-dev-test.cer') $Bundle
if (Test-Path (Join-Path $DriverOut 'licenses')) { Copy-Item (Join-Path $DriverOut 'licenses\*') (Join-Path $Bundle 'licenses') -Recurse }
foreach ($pair in @(@('x64', (Join-Path $payload 'mesa')), @('x86', (Join-Path $payload 'mesa\x86')))) {
    $mesaBuild = Join-Path $BuildRoot "mesa-$($pair[0])"
    Copy-Item (Join-Path $mesaBuild 'src\virtio\vulkan\vulkan_virtio.dll') $pair[1]
    Copy-Item (Join-Path $mesaBuild 'src\gallium\targets\wgl\libgallium_wgl.dll') $pair[1]
}
if ($ClvkDll) { Copy-Item $ClvkDll (Join-Path $payload 'opencl\clvk.dll') }
# Install-Helios copies these only when Windows has no loader of its own.
foreach ($loader in @(@('System32\vulkan-1.dll', 'loaders'), @('System32\OpenCL.dll', 'loaders'), @('SysWOW64\vulkan-1.dll', 'loaders\x86'))) {
    $source = Join-Path $env:windir $loader[0]
    if (Test-Path -LiteralPath $source) { Copy-Item $source (Join-Path $payload $loader[1]) }
}
$icd = Get-Content (Join-Path $BuildRoot 'mesa-x64\src\virtio\vulkan\virtio_icd.json') -Raw | ConvertFrom-Json
$version = (Select-String -Path (Join-Path $payload 'driver\helios_kmd_render.inf') -Pattern '^DriverVer\s*=\s*[^,]+,\s*(\S+)').Matches[0].Groups[1].Value
$files = Get-ChildItem $Bundle -Recurse -File | ForEach-Object {
    [ordered]@{ path = $_.FullName.Substring($Bundle.Length + 1).Replace('\', '/'); sha256 = (Get-FileHash $_.FullName -Algorithm SHA256).Hash; size = $_.Length }
}
# The package id names the install folder (Program Files\Helios\<id>), and the installer
# only replaces Mesa when the id changes: the driver version alone stays the same when
# just the kit's patches change, so include a hash of this build's files.
$sha = [Security.Cryptography.SHA256]::Create()
$digest = $sha.ComputeHash([Text.Encoding]::ASCII.GetBytes((@($files | ForEach-Object { "$($_.path)=$($_.sha256)" }) -join "`n")))
$packageId = "helios-$version-kit-" + ([BitConverter]::ToString($digest, 0, 4) -replace '-', '').ToLower()
[ordered]@{
    schemaVersion = 1
    architecture = 'x64'
    packageId = $packageId
    version = $version
    publisher = 'WinBoat'   # must equal the INF provider
    signing = [ordered]@{ mode = 'test'; certificate = 'helios-dev-test.cer' }
    components = [ordered]@{ mesa = [ordered]@{ vulkanApiVersion = [string]$icd.ICD.api_version } }
    files = @($files)
} | ConvertTo-Json -Depth 6 | Set-Content (Join-Path $Bundle 'manifest.json') -Encoding UTF8
Write-Host "bundle $version, $(@($files).Count) files"

$installerOut = Join-Path $Root 'out\installer'
Invoke-Script (Join-Path $Devenv 'ci\windows\Build-Installer.ps1') @('-RepoRoot', $Devenv, '-OutputDir', $installerOut)
$setupExe = Join-Path $Out 'HeliosSetup.exe'
Remove-Item -LiteralPath $setupExe -ErrorAction SilentlyContinue
# HeliosSetup.exe is a GUI program: wait for it explicitly.
$p = Start-Process -FilePath (Join-Path $installerOut 'HeliosSetup.exe') -ArgumentList '--bundle', "`"$Bundle`"", "`"$setupExe`"" -Wait -PassThru -NoNewWindow
if ($p.ExitCode -or -not (Test-Path -LiteralPath $setupExe)) { throw "HeliosSetup.exe --bundle failed (exit $($p.ExitCode))" }
Write-Host "$setupExe ($([Math]::Round((Get-Item $setupExe).Length / 1MB)) MB)"

# ------------------------------------------------------------------ Looking Glass
Step 'Looking Glass display driver (IDD)'
Get-Checkout $pins.LOOKINGGLASS_REPO $pins.LOOKINGGLASS_REF $Lg
# The IDD logged four lines per frame (megabytes an hour); the patch keeps the periodic stats only.
Add-Patch $Lg (Join-Path $PSScriptRoot 'patches\lookingglass-idd.diff')
# The IDD includes the Vulkan headers from <source>\..\icd\mesa\include.
$icdMesa = Join-Path $Src 'icd\mesa'
if (-not (Test-Path -LiteralPath (Join-Path $icdMesa 'include\vulkan\vulkan.h'))) {
    New-Item -ItemType Directory -Force (Join-Path $Src 'icd') | Out-Null
    if (Test-Path -LiteralPath $icdMesa) { Remove-Item -LiteralPath $icdMesa -Recurse -Force }
    New-Item -ItemType Junction -Path $icdMesa -Target $Mesa | Out-Null
}
$bt = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\2022\BuildTools"
$toolset = "$bt\MSBuild\Microsoft\VC\v170\Platforms\x64\PlatformToolsets\WindowsUserModeDriver10.0"
$spectre = Get-ChildItem "$bt\VC\Tools\MSVC\*\lib\spectre\x64" -ErrorAction SilentlyContinue
if (-not (Test-Path -LiteralPath $toolset) -or -not $spectre) {
    Write-Host 'Adding the WDK build integration and Spectre libraries to VS Build Tools'
    Get-Process MSBuild, vctip, mspdbsrv, VBCSCompiler -ErrorAction SilentlyContinue | Stop-Process -Force
    $vsInstaller = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\setup.exe"
    $p = Start-Process $vsInstaller -ArgumentList "modify --installPath `"$bt`" --add Component.Microsoft.Windows.DriverKit.BuildTools --add Microsoft.VisualStudio.Component.VC.Runtimes.x86.x64.Spectre --quiet --norestart --nocache" -Wait -PassThru
    if ($p.ExitCode -notin 0, 3010) { throw "Visual Studio Installer exited with $($p.ExitCode)" }
    if (-not (Test-Path -LiteralPath $toolset)) { throw 'The WindowsUserModeDriver10.0 toolset is still missing' }
}
$msbuild = "$bt\MSBuild\Current\Bin\amd64\MSBuild.exe"
# LGIddHelper stamps its version with `$(Git) describe`.
$git = (Get-Command git.exe).Source
Invoke-Checked $msbuild @((Join-Path $Lg 'idd\LGIdd.sln'), "/p:Git=$git", '/t:Build', '/p:Configuration=Release', '/p:Platform=x64', "/m:$Jobs", '/nodeReuse:false', '/v:m', '/nologo')
$release = Join-Path $Lg 'idd\x64\Release'
$lgOut = Join-Path $Out 'LookingGlass'
if (Test-Path -LiteralPath $lgOut) { Remove-Item -LiteralPath $lgOut -Recurse -Force }
New-Item -ItemType Directory -Force $lgOut | Out-Null
foreach ($name in 'LGIdd.dll', 'LGIdd.inf', 'lgidd.cat', 'LGIddHelper.exe', 'LGIddInstall.exe') {
    # The driver package folder (LGIdd\) has the signed catalog; prefer its copies.
    $file = @(Get-ChildItem -LiteralPath (Join-Path $release 'LGIdd') -Filter $name -File -ErrorAction SilentlyContinue) +
        @(Get-ChildItem -LiteralPath $release -Filter $name -File -Recurse) | Select-Object -First 1
    if (-not $file) { throw "The Looking Glass build has no $name" }
    Copy-Item -LiteralPath $file.FullName $lgOut
}
Copy-Item (Join-Path $Lg 'resources\icon.ico') $lgOut
Copy-Item (Join-Path $Lg 'LICENSE') (Join-Path $lgOut 'LICENSE.txt')
Set-Content (Join-Path $lgOut 'VERSION') $pins.LOOKINGGLASS_REF

Step 'IVSHMEM driver (shared memory for Looking Glass; Red Hat-signed)'
$ivDir = Join-Path $Root 'dl\ivshmem'
New-Item -ItemType Directory -Force $ivDir | Out-Null
$ivTar = Join-Path $ivDir 'ivshmem.tar.gz'
function Get-Ivshmem {
    # Download to a .part file first: an interrupted download must not look finished.
    $part = "$ivTar.part"
    Remove-Item -LiteralPath $part -ErrorAction SilentlyContinue
    Invoke-WebRequest $pins.IVSHMEM_URL -OutFile $part -UseBasicParsing
    Move-Item -LiteralPath $part $ivTar -Force
}
if (-not (Test-Path -LiteralPath $ivTar)) { Get-Ivshmem }
& tar.exe -xzf $ivTar -C $ivDir
if ($LASTEXITCODE) {
    Write-Host 'The saved IVSHMEM download is damaged; downloading it again'
    Get-Ivshmem
    Invoke-Checked tar.exe @('-xzf', $ivTar, '-C', $ivDir)
}
$ivOut = Join-Path $lgOut 'ivshmem'
New-Item -ItemType Directory -Force $ivOut | Out-Null
$ivRefreshed = $false
foreach ($ext in 'sys', 'cat', 'inf') {
    $file = Join-Path $ivDir "ivshmem\ivshmem.$ext"
    $expected = $pins["IVSHMEM_$($ext.ToUpper())_SHA256"]
    $actual = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash
    if ($actual -ne $expected -and -not $ivRefreshed) {
        # pins.txt may have moved to a newer IVSHMEM release than the saved download.
        Write-Host 'The saved IVSHMEM download does not match pins.txt; downloading it again'
        Get-Ivshmem
        Invoke-Checked tar.exe @('-xzf', $ivTar, '-C', $ivDir)
        $ivRefreshed = $true
        $actual = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash
    }
    if ($actual -ne $expected) { throw "ivshmem.$ext does not match pins.txt (got $actual); the download changed" }
    Copy-Item -LiteralPath $file $ivOut
}
Copy-Item (Join-Path $PSScriptRoot 'ivshmem-LICENSE.txt') (Join-Path $ivOut 'LICENSE')

# ------------------------------------------------------------------ flipshim
Step 'flipshim (dxgi.dll for older DirectX 11 games, x64 + x86)'
. (Join-Path $Helios 'ci\windows\Initialize-HeliosBuild.ps1')
$flipSrc = Join-Path $PSScriptRoot 'flipshim\flipshim.cpp'
$flipOut = Join-Path $Out 'flipshim'
foreach ($arch in 'x64', 'x86') {
    Import-VisualStudioEnvironment -Architecture $arch
    $dir = Join-Path $flipOut $arch
    $obj = Join-Path $BuildRoot "flipshim-$arch"
    New-Item -ItemType Directory -Force $dir, $obj | Out-Null
    Invoke-Checked cl.exe @('/nologo', '/O2', '/EHsc', '/MT', '/W3', '/LD', $flipSrc, "/Fo$obj\flipshim.obj", "/Fe$dir\dxgi.dll", '/link', 'dxguid.lib')
    Remove-Item (Join-Path $dir 'dxgi.exp'), (Join-Path $dir 'dxgi.lib') -ErrorAction SilentlyContinue
}
Copy-Item (Join-Path $PSScriptRoot 'flipshim\README.txt') $flipOut

Step 'Done'
Get-ChildItem -LiteralPath $Out -Recurse -File | ForEach-Object {
    '{0,12:N0}  {1}' -f $_.Length, $_.FullName.Substring($Out.Length + 1)
}
