param(
    [string]$ArtcSdkUrl = $env:GUA_WIN_ARTC_SDK_URL,
    [string]$RtsSdkUrl = $env:GUA_WIN_RTS_SDK_URL,
    [string]$FfmpegSdkUrl = $env:GUA_WIN_FFMPEG_SDK_URL
)

$ErrorActionPreference = 'Stop'
$Root = Resolve-Path (Join-Path $PSScriptRoot "..")
$ThirdParty = Join-Path $Root "third_party"
New-Item -ItemType Directory -Force -Path $ThirdParty | Out-Null

# 1. 阿里云官方直链默认地址（均可匿名直下，无需登录；也可通过环境变量覆盖版本）
if ([string]::IsNullOrWhiteSpace($ArtcSdkUrl)) {
    $ArtcSdkUrl = "https://alivc-demo-cms.alicdn.com/versionProduct/sdk/rtc/windows/AliVCSDK_ARTC-7.6.0.zip"
}
if ([string]::IsNullOrWhiteSpace($RtsSdkUrl)) {
    $RtsSdkUrl = "https://alivc-demo-cms.alicdn.com/versionProduct/sourceCode/rts/2.5.0/Windows_rts_sdk_version2.5.0_date22.0901.zip"
}
# 2. 仅需 FFmpeg 共享开发库（avcodec/avutil/swscale/swresample 的头文件、.lib 与 .dll），无需打包 ffmpeg.exe
$FfmpegFallbackUrl = "https://github.com/BtbN/FFmpeg-Builds/releases/download/latest/ffmpeg-master-latest-win64-lgpl-shared.zip"
if ([string]::IsNullOrWhiteSpace($FfmpegSdkUrl)) {
    $FfmpegSdkUrl = "https://github.com/BtbN/FFmpeg-Builds/releases/download/latest/ffmpeg-n8.1-latest-win64-lgpl-shared-8.1.zip"
}

function Fetch-And-Extract([string]$Name, [string]$Url, [string]$DestDir, [string]$FallbackUrl = "") {
    if ([string]::IsNullOrWhiteSpace($Url)) {
        Write-Host "[$Name] URL 未配置，跳过下载。"
        return
    }
    $tmpZip = Join-Path $env:TEMP "gua_${Name}.zip"
    $tmpDir = Join-Path $env:TEMP "gua_${Name}_extract"
    if (Test-Path $tmpDir) { Remove-Item -Recurse -Force $tmpDir }
    if (Test-Path $DestDir) { Remove-Item -Recurse -Force $DestDir }

    Write-Host "[$Name] Downloading $Url ..."
    try {
        Invoke-WebRequest -Uri $Url -OutFile $tmpZip -UseBasicParsing
    } catch {
        if (-not [string]::IsNullOrWhiteSpace($FallbackUrl) -and $FallbackUrl -ne $Url) {
            Write-Warning "[$Name] Primary URL failed ($($_.Exception.Message)), trying fallback $FallbackUrl ..."
            Invoke-WebRequest -Uri $FallbackUrl -OutFile $tmpZip -UseBasicParsing
        } else {
            throw
        }
    }
    Expand-Archive -Path $tmpZip -DestinationPath $tmpDir -Force
    New-Item -ItemType Directory -Force -Path $DestDir | Out-Null

    # 过滤 macOS 打包残留的 __MACOSX 目录后再展开唯一顶层目录
    $subDirs = Get-ChildItem -Path $tmpDir -Directory | Where-Object { $_.Name -ne "__MACOSX" }
    $topFiles = Get-ChildItem -Path $tmpDir -File | Where-Object { $_.Name -ne ".DS_Store" }
    if ($subDirs.Count -eq 1 -and $topFiles.Count -eq 0) {
        Copy-Item -Path (Join-Path $subDirs[0].FullName "*") -Destination $DestDir -Recurse -Force
    } else {
        Get-ChildItem -Path $tmpDir | Where-Object { $_.Name -ne "__MACOSX" } | ForEach-Object {
            Copy-Item -Path $_.FullName -Destination $DestDir -Recurse -Force
        }
    }

    Remove-Item -Force $tmpZip -ErrorAction SilentlyContinue
    Remove-Item -Recurse -Force $tmpDir -ErrorAction SilentlyContinue
    Write-Host "[$Name] Ready at $DestDir"
}

Fetch-And-Extract -Name "ffmpeg" -Url $FfmpegSdkUrl -DestDir (Join-Path $ThirdParty "ffmpeg") -FallbackUrl $FfmpegFallbackUrl
Fetch-And-Extract -Name "artc"   -Url $ArtcSdkUrl   -DestDir (Join-Path $ThirdParty "artc")
Fetch-And-Extract -Name "rts"    -Url $RtsSdkUrl    -DestDir (Join-Path $ThirdParty "rts")

# 清理不需要的 CLI 可执行文件、32 位库与调试符号，仅保留 x64 运行与编译所需文件
$ffmpegBin = Join-Path $ThirdParty "ffmpeg\bin"
if (Test-Path $ffmpegBin) {
    Get-ChildItem -Path $ffmpegBin -Filter "*.exe" | Remove-Item -Force -ErrorAction SilentlyContinue
}
$artcX86 = Join-Path $ThirdParty "artc\x86"
if (Test-Path $artcX86) { Remove-Item -Recurse -Force $artcX86 -ErrorAction SilentlyContinue }
$rtsX86 = Join-Path $ThirdParty "rts\lib\i386"
if (Test-Path $rtsX86) { Remove-Item -Recurse -Force $rtsX86 -ErrorAction SilentlyContinue }
Get-ChildItem -Path $ThirdParty -Recurse -Filter "*.pdb" -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
