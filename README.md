# Gua

面向 4～5 位好友的极简私有语音开黑与超低延时游戏直播应用。

没有账号体系、没有自建有状态业务服务器、没有冗余社区功能——打开即输房间号进麦，PC 端 OBS 直接推流，手机端边语音打字边看亚秒级游戏画面。

## 核心特性

- **极简 Serverless & 免登录**：打开首屏选好预设头像、昵称，和朋友约一个临时房间号即可进房；阿里云凭证签发与附件边缘加速全部托管于阿里云 ESA 边缘函数，客户端不内置任何阿里云永久密钥。
- **低延迟多人语音**：基于阿里云实时音视频（ARTC），支持多人同时开黑、说话状态指示、一键闭麦/闭耳与后台保活。
- **超低延时游戏直播**：PC 端 OBS（推荐 Enhanced-RTMP H.265 / H.264，同时兼容 WHIP）直推阿里云超低延时直播（RTS 2.0），端到端延迟约 200～400ms；支持多人同时开播，点击右侧带直播红标的头像秒切视角。
- **双轨独立音量 & 横屏弹幕**：竖屏边看边聊、横屏全屏沉浸观看；独立调节游戏直播音量与队友语音音量；横屏弹幕自动过滤图片/文件，只保留纯文字吐槽。
- **房内实时聊天 & ESA 边缘加速附件**：聊天消息纯内存实时收发（退房即清空）；支持纯文字、行内自定义表情（如 `::heart::`）以及经由阿里云 ESA 边缘缓存加速的私有 OSS 高清图/动图/视频/文件分享（支持大文件 5MB 并发分片与断点续传）。

## 整体架构

```mermaid
flowchart LR
    OBS["PC OBS Studio (30+ · eRTMP H.265 / WHIP)"] --> RTS["阿里云视频直播 RTS 2.0"]
    RTS -->|"artc:// 200~400ms"| Client["Gua 原生客户端 (Android / Windows / iOS / macOS)"]
    Client <-->|"语音流 + DataChannel 聊天/状态"| ARTC["阿里云实时音视频 ARTC"]
    Client <-->|"Token 签发 & 附件边缘加速/缓存"| ESA["阿里云 ESA 边缘函数 + 原生缓存"]
    ESA <-->|"私有 Bucket 回源 / 流式上传"| OSS["阿里云私有 OSS"]
```

- **语音与房内聊天**：阿里云 ARTC（媒体通道 `STREAM_MUSIC` 高音质混音 + DataChannel 实时收发消息与 3 秒周期在线状态）。
- **游戏画面直播**：阿里云视频直播 RTS 2.0（OBS eRTMP / WHIP 推流 → 客户端原生低延时拉流与硬件解码）。
- **边缘凭证与媒体加速**：阿里云 ESA 边缘函数（`edge/`，保管所有阿里云密钥，提供 ARTC/直播短期凭证签发、OSS 上传流式代理与下载旁路鉴权 + 边缘缓存加速，并支持可选 EdgeKV 热覆盖非敏感配置）。
- **媒体与文件附件存储**：阿里云私有 OSS Bucket（建议对 `gua/storage/` 前缀配置 7 天自动清理生命周期规则）。

## 平台支持与项目结构

项目采用多端 Monorepo 结构，包含 **ESA 边缘函数后端（`edge/`）** 与 **Android、Windows 11（.NET 10 + WinUI 3）、Apple（iOS 26.0+ / macOS 26.0+）** 四套全原生客户端，共用同一套协议与静态资产（`electron/` Electron 方案已预期废弃）：

```text
Gua/
├── README.md
├── specs/                  # 跨端共享协议、签名算法、边缘 API 与设计文档
├── shared/                 # 跨端共享预设头像、自定义表情与测试样例
├── edge/                   # 阿里云 ESA 边缘函数（凭证签发 + OSS 边缘加速代理/旁路鉴权）
├── android/                # Android 原生客户端 (Kotlin + Jetpack Compose)
├── windows/                # Windows 11 原生客户端 (.NET 10 WinUI 3 + C++ NativeBridge)
├── apple/                  # Apple 原生客户端 (Swift + SwiftUI · 同时构建 iOS 26.0+ 与 macOS 26.0+)
└── electron/               # [预期废弃] 早期 Electron 桌面端（仅历史保留）
```

## 阿里云前置准备

1. **实时音视频（ARTC）**：在阿里云控制台开通并创建应用，获取 `AppId` 与 `AppKey`（免域名备案，开通即用）。
2. **超低延时直播（RTS 2.0）**：准备中国内地已 ICP 备案的主域名，配置推流域名与播流域名（如 `push.example.com`、`play.example.com`）、绑定 HTTPS 证书、开启 RTS 2.0 与 URL 鉴权并获取 `AuthKey`。
3. **对象存储（OSS，可选）**：创建私有 Bucket 并对 `gua/storage/` 前缀配置生命周期自动清理策略。
4. **边缘安全加速（ESA）**：部署 `edge/` 边缘函数，在 ESA 控制台「加密函数变量」中填入上述阿里云密钥与自定义的 `GUA_APP_TOKEN`，并配置函数路由与私有 OSS 回源（详细步骤见 `edge/README.md`）。
5. **费用安全**：建议在阿里云费用中心配置月度余额/消费预警。

## 本地配置（编译期注入）

所有阿里云永久密钥均托管在 ESA 边缘函数加密变量中。客户端本地构建仅需在 `android/local.properties`、`windows/local.secrets.props` 或 `apple/Config/LocalSecrets.xcconfig`（参考对应 `.example` 模板，**切勿提交到 Git**）中填入 2 项配置：

```properties
GUA_API_BASE_URL=https://app.example.com/gua
GUA_APP_TOKEN=your_shared_app_token
```

## PC 主播端 OBS 推流推荐设置

1. 使用 **OBS Studio 30+**，推荐在「设置 → 直播」中将服务选为 **`自定义...`**（Enhanced-RTMP，支持 H.265 / H.264），分别填入 App 开播弹窗中的「服务器」与「推流码」；也兼容 `WHIP` 推流。
2. 编码器推荐硬件 **H.265 (HEVC)** 或 **H.264**（NVENC / QSV / AMF / VideoToolbox）：
   - 码率控制：`CBR`
   - 分辨率与码率：H.265 下 `1080p 60fps @ 3000~4500 Kbps` 即可获得清晰流畅画面（H.264 手机观看推荐 `720p 60fps @ 2500~3000 Kbps`）
   - 关键帧间隔：`1s` 或 `2s`
   - 调优：`Ultra Low Latency / Zero Latency`，**最大 B 帧设为 `0`**（避免触发云端转码与额外延迟）
3. **防回声隔离**：若主播在 PC 上同时开麦，请在 OBS 中静音全局「桌面音频」，改用「应用程序音频捕获」仅采集游戏进程音频。
