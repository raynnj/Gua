param(
    [Parameter(Mandatory = $true)]
    [string]$TargetDir
)

$ErrorActionPreference = 'Stop'
if (-not (Test-Path $TargetDir)) {
    throw "Target directory not found: $TargetDir"
}

$dllNames = @(
    "vcruntime140.dll",
    "vcruntime140_1.dll",
    "msvcp140.dll",
    "msvcp140_1.dll",
    "msvcp140_2.dll",
    "concrt140.dll"
)

$crtDir = $null

# 1. 优先通过 vswhere 定位 Visual Studio 安装目录下的 VC++ x64 CRT redist
$vswhere = Join-Path ${env:ProgramFiles(x86)} "Microsoft Visual Studio\Installer\vswhere.exe"
if (Test-Path $vswhere) {
    $vsPath = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath 2>$null
    if (-not [string]::IsNullOrWhiteSpace($vsPath)) {
        $redistRoot = Join-Path $vsPath "VC\Redist\MSVC"
        if (Test-Path $redistRoot) {
            $crtCandidate = Get-ChildItem -Path $redistRoot -Directory |
                Sort-Object Name -Descending |
                ForEach-Object { Get-ChildItem -Path (Join-Path $_.FullName "x64") -Directory -Filter "Microsoft.VC14*.CRT" -ErrorAction SilentlyContinue } |
                Select-Object -First 1
            if ($crtCandidate) {
                $crtDir = $crtCandidate.FullName
            }
        }
    }
}

# 2. 回退：直接从系统 System32 读取 x64 VC++ CRT DLL
if (-not $crtDir) {
    $sys32 = Join-Path $env:WINDIR "System32"
    if (Test-Path (Join-Path $sys32 "vcruntime140.dll")) {
        $crtDir = $sys32
    }
}

if (-not $crtDir) {
    Write-Warning "未找到 VC++ x64 运行库目录，跳过复制。"
    exit 0
}

Write-Host "[vc-redist] Copying x64 CRT DLLs from $crtDir -> $TargetDir"
foreach ($dll in $dllNames) {
    $src = Join-Path $crtDir $dll
    if (Test-Path $src) {
        Copy-Item -Path $src -Destination (Join-Path $TargetDir $dll) -Force
        Write-Host "  + $dll"
    }
}
