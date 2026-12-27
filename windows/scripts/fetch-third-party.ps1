param(
    [string]$ArtcSdkUrl = $env:GUA_WIN_ARTC_SDK_URL,
    [string]$RtsWebSdkUrl = $env:GUA_WIN_RTS_WEB_SDK_URL
)

$ErrorActionPreference = 'Stop'
$Root = Resolve-Path (Join-Path $PSScriptRoot "..")
$ThirdParty = Join-Path $Root "third_party"
New-Item -ItemType Directory -Force -Path $ThirdParty | Out-Null

# 1. 阿里云官方 Windows ARTC SDK（匿名直下，也可通过环境变量覆盖版本）
if ([string]::IsNullOrWhiteSpace($ArtcSdkUrl)) {
    $ArtcSdkUrl = "https://alivc-demo-cms.alicdn.com/versionProduct/sdk/rtc/windows/AliVCSDK_ARTC-7.6.0.zip"
}

# 2. 阿里云 RTS 2.0 Web SDK（与 macOS 端同版本，供 WinUI 3 内置 WebView2 离线拉流）
$RtsWebSdkVersion = "2.15.0"
$RtsWebSdkFallbackUrl = "https://unpkg.com/aliyun-rts-sdk@${RtsWebSdkVersion}/dist/aliyun-rts-sdk.js"
if ([string]::IsNullOrWhiteSpace($RtsWebSdkUrl)) {
    $RtsWebSdkUrl = "https://g.alicdn.com/apsara-media-box/imp-web-rts-sdk/${RtsWebSdkVersion}/aliyun-rts-sdk.js"
}

function Fetch-And-Extract([string]$Name, [string]$Url, [string]$DestDir, [string]$FallbackUrl = "") {
    if ([string]::IsNullOrWhiteSpace($Url)) {
        Write-Host "[$Name] URL 未配置，跳过下载。"
        return
    }
    $tmpZip = Join-Path $env:TEMP "gua_${Name}_$([guid]::NewGuid().ToString('N')).zip"
    $tmpDir = Join-Path $env:TEMP "gua_${Name}_extract_$([guid]::NewGuid().ToString('N'))"
    $stageDir = "${DestDir}.staging_$([guid]::NewGuid().ToString('N'))"

    try {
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
        New-Item -ItemType Directory -Force -Path $stageDir | Out-Null

        # 过滤 macOS 打包残留的 __MACOSX 目录后再展开唯一顶层目录
        $subDirs = Get-ChildItem -Path $tmpDir -Directory | Where-Object { $_.Name -ne "__MACOSX" }
        $topFiles = Get-ChildItem -Path $tmpDir -File | Where-Object { $_.Name -ne ".DS_Store" }
        if ($subDirs.Count -eq 1 -and $topFiles.Count -eq 0) {
            Copy-Item -Path (Join-Path $subDirs[0].FullName "*") -Destination $stageDir -Recurse -Force
        } else {
            Get-ChildItem -Path $tmpDir | Where-Object { $_.Name -ne "__MACOSX" } | ForEach-Object {
                Copy-Item -Path $_.FullName -Destination $stageDir -Recurse -Force
            }
        }

        if (Test-Path $DestDir) { Remove-Item -Recurse -Force $DestDir }
        Move-Item -Path $stageDir -Destination $DestDir -Force
        Write-Host "[$Name] Ready at $DestDir"
    } finally {
        if (Test-Path $tmpZip) { Remove-Item -Force $tmpZip -ErrorAction SilentlyContinue }
        if (Test-Path $tmpDir) { Remove-Item -Recurse -Force $tmpDir -ErrorAction SilentlyContinue }
        if (Test-Path $stageDir) { Remove-Item -Recurse -Force $stageDir -ErrorAction SilentlyContinue }
    }
}

function Fetch-Single-File([string]$Name, [string]$Url, [string]$DestFile, [string]$FallbackUrl = "", [int]$MinBytes = 50000) {
    $destDir = Split-Path -Parent $DestFile
    New-Item -ItemType Directory -Force -Path $destDir | Out-Null
    $tmpFile = "${DestFile}.tmp_$([guid]::NewGuid().ToString('N'))"

    try {
        Write-Host "[$Name] Downloading $Url ..."
        try {
            Invoke-WebRequest -Uri $Url -OutFile $tmpFile -UseBasicParsing
        } catch {
            if (-not [string]::IsNullOrWhiteSpace($FallbackUrl) -and $FallbackUrl -ne $Url) {
                Write-Warning "[$Name] Primary URL failed ($($_.Exception.Message)), trying fallback $FallbackUrl ..."
                Invoke-WebRequest -Uri $FallbackUrl -OutFile $tmpFile -UseBasicParsing
            } else {
                throw
            }
        }

        $size = (Get-Item $tmpFile).Length
        if ($size -lt $MinBytes) {
            throw "[$Name] Downloaded file looks too small ($size bytes): $tmpFile"
        }
        Move-Item -Path $tmpFile -Destination $DestFile -Force
        Write-Host "[$Name] Ready at $DestFile ($size bytes)"
    } finally {
        if (Test-Path $tmpFile) { Remove-Item -Force $tmpFile -ErrorAction SilentlyContinue }
    }
}

Fetch-And-Extract -Name "artc" -Url $ArtcSdkUrl -DestDir (Join-Path $ThirdParty "artc")
Fetch-Single-File -Name "rts-web" -Url $RtsWebSdkUrl -DestFile (Join-Path $ThirdParty "rts-web\aliyun-rts-sdk.js") -FallbackUrl $RtsWebSdkFallbackUrl

# 清理不需要的 32 位库与调试符号，仅保留 x64 运行与编译所需文件
$artcX86 = Join-Path $ThirdParty "artc\x86"
if (Test-Path $artcX86) { Remove-Item -Recurse -Force $artcX86 -ErrorAction SilentlyContinue }
Get-ChildItem -Path $ThirdParty -Recurse -Filter "*.pdb" -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
