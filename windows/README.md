# Gua Windows 11 原生客户端 (.NET 10 + WinUI 3 + C++ NativeBridge)

基于 **C# 14 / .NET 10 (LTS) + WinUI 3 (Windows App SDK 1.8)** 与 **C++20 `Gua.NativeBridge.dll`** 实现的 Windows 11 x64 原生客户端，主打超低延时观看（支持 OBS eRTMP H.265/H.264 推流 + 阿里云原生 RTS `artc://` 亚秒级拉流 + D3D11VA 硬件解码）以及与 Android / iOS / macOS 端 100% 协议互通。

安装程序已内置 **.NET 10 Runtime + Windows App SDK Runtime + VC++ x64 运行库 + 全部音视频动态库**，全新 Windows 11 电脑双击安装即可使用，无需预装任何运行环境。

## 目录结构

```text
windows/
├── Gua.Windows.sln           # Visual Studio 解决方案
├── Gua.Core/                 # 纯 C# 14 / .NET 10 核心层（签名、协议编解码、限速队列、历史同步、SQLite、OSS 上传）
├── Gua.Core.Tests/           # xUnit 单元测试（可在 Windows / Linux / macOS 直接运行）
├── Gua.NativeBridge/         # C++20 x64 原生桥接 DLL（ARTC 语音/DataChannel + Native RTS + FFmpeg D3D11VA + WASAPI）
├── Gua.App/                  # WinUI 3 桌面应用（Windows App SDK 1.8，面向 Windows 11 x64）
├── installer/
│   └── Gua.iss               # Inno Setup 6 单文件安装程序脚本（输出 Gua-v*-win11-x64-setup.exe）
├── scripts/
│   ├── fetch-third-party.ps1 # 自动匿名拉取 ARTC 7.6.0、Native RTS 2.5.0 与 FFmpeg 7.1 共享库
│   └── copy-vc-redist.ps1    # 打包期自动补齐 x64 VC++ CRT 运行库 DLL
└── local.secrets.props.example
```

## 运行库依赖说明（无需打包 `ffmpeg.exe`）

播放管线直接通过 C/C++ API 调用 FFmpeg 共享库实现 D3D11VA 硬件解码与音频重采样，**不打包 `ffmpeg.exe`、`ffprobe.exe` 或 `ffplay.exe`**。安装包仅携带 4 个 FFmpeg DLL：

- `avcodec-*.dll`（H.265 / H.264 硬解与软解回退）
- `avutil-*.dll`（D3D11 硬件帧上下文与内存管理）
- `swscale-*.dll`（像素格式转换至 D3D11 BGRA 纹理）
- `swresample-*.dll`（PCM 重采样送 WASAPI 混音）

## 本地构建步骤（Windows 11 x64）

### 1. 前置环境
- **.NET 10 SDK (LTS)**
- **Visual Studio 2022 / 2026**（勾选「使用 C++ 的桌面开发」与 Windows 11 SDK）
- **CMake 3.22+**
- **Inno Setup 6**（用于生成单文件 `.exe` 安装包）

### 2. 配置本地云密钥（构建期注入，不入库）
复制模板并填入阿里云 ARTC / RTS / OSS 参数：

```powershell
Copy-Item windows\local.secrets.props.example windows\local.secrets.props
```

### 3. 自动下载第三方原生库（`windows/third_party/`）
运行脚本即可**一键匿名直下**所需的 3 组官方 x64 运行库（自动清理多余 `ffmpeg.exe`、32 位库与 `.pdb`）：

```powershell
.\windows\scripts\fetch-third-party.ps1
```

默认拉取内容：
- **阿里云 Windows ARTC SDK `v7.6.0`**（`AliVCSDK_ARTC-7.6.0.zip`）
- **阿里云 Windows Native RTS SDK `v2.5.0`**（`Windows_rts_sdk_version2.5.0_date22.0901.zip`）
- **FFmpeg 7.1 LGPL 共享库**（仅保留 `avcodec` / `avutil` / `swscale` / `swresample` 4 个 DLL）

### 4. 编译并生成安装包

```powershell
# 1. 运行核心单元测试
dotnet test windows\Gua.Core.Tests\Gua.Core.Tests.csproj -c Release

# 2. 编译 C++ 原生桥接 DLL
cmake -S windows\Gua.NativeBridge -B windows\build\native -A x64
cmake --build windows\build\native --config Release

# 3. 发布自包含应用并补齐 VC++ 运行库
$publishDir = "$PWD\windows\dist\Gua-win-x64"
dotnet publish windows\Gua.App\Gua.App.csproj -c Release -r win-x64 --self-contained true -p:Platform=x64 -p:WindowsAppSDKSelfContained=true -p:PublishDir="$publishDir\"
.\windows\scripts\copy-vc-redist.ps1 -TargetDir $publishDir

# 4. 生成单文件安装程序（输出 windows\dist\Gua-v0.1.0-win11-x64-setup.exe）
iscc /DAppVersion=0.1.0 "/DSourceDir=$publishDir" "/DOutputDir=$PWD\windows\dist" windows\installer\Gua.iss
```

## GitHub Actions 自动构建

工作流位于 `.github/workflows/windows-app.yml`，自动拉取阿里云 ARTC / Native RTS / FFmpeg 共享库，复用仓库现有 `GUA_ARTC_*`、`GUA_LIVE_*`、`GUA_OSS_*` Secrets，最终仅输出并发布单文件安装包 `Gua-v<version>-win11-x64-setup.exe`。

## OBS 推流推荐配置（eRTMP + H.265）

1. 在 Gua 房内点击左下角 `+ → 开播`，选择**方式一：自定义推流（推荐）**，分别复制「服务器」与「推流码」到 OBS「设置 → 直播 → 服务：自定义...」。
2. 在「设置 → 输出」中选择硬件 **H.265 (HEVC)** 编码器（NVENC HEVC / QSV HEVC / AMF HEVC）：
   - 码率控制：`CBR`（1080p 60fps 建议 `3000~4500 Kbps`）
   - 关键帧间隔：`1s` 或 `2s`
   - 预设 / 调优：低延迟 / 超低延迟，**最大 B 帧设为 `0`**
3. 若同时在 PC 上开麦，请在 OBS 中静音全局「桌面音频」，改用「应用程序音频捕获」仅采集游戏进程音频。
