# Gua

面向 4～5 位好友的极简私有语音开黑与超低延时游戏直播应用。

没有账号体系、没有自建后端、没有冗余社区功能——打开即输房间号进麦，PC 端 OBS 直接推流，手机端边语音打字边看亚秒级游戏画面。

## 核心特性

- **彻底零后端 & 免登录**：打开首屏选好预设头像、昵称，和朋友约一个临时房间号即可进房。
- **低延迟多人语音**：基于阿里云实时音视频（ARTC），支持多人同时开黑、说话状态指示、一键闭麦/闭耳与后台保活。
- **超低延时游戏直播**：PC 端 OBS（推荐 Enhanced-RTMP H.265 / H.264，同时兼容 WHIP）直推阿里云超低延时直播（RTS 2.0），端到端延迟约 200～400ms；支持多人同时开播，点击右侧带直播红标的头像秒切视角。
- **双轨独立音量 & 横屏弹幕**：竖屏边看边聊、横屏全屏沉浸观看；独立调节游戏直播音量与队友语音音量；横屏弹幕自动过滤图片/文件，只保留纯文字吐槽。
- **房内结构化聊天**：消息全部保存在各自设备本地，不经后端落盘；支持纯文字、行内自定义表情（如 `::heart::`）、基于阿里云 OSS 的高清图/动图/视频/文件分享，以及进房自动向在线好友同步最近 10 分钟（上限 100 条）历史消息。

## 整体架构

```mermaid
flowchart LR
    OBS["PC OBS Studio (30+ · eRTMP H.265 / WHIP)"] --> RTS["阿里云视频直播 RTS 2.0"]
    RTS -->|"artc:// 200~400ms"| Client["Gua 原生客户端 (Android / Windows / iOS / macOS)"]
    Client <-->|"语音流 + DataChannel 聊天/状态"| ARTC["阿里云实时音视频 ARTC"]
    Client -. "图片 / 动图 / 视频 / 文件" .-> OSS["阿里云 OSS"]
```

- **语音与房内聊天**：阿里云 ARTC（媒体通道 `STREAM_MUSIC` 高音质混音 + DataChannel 实时收发消息与 3 秒周期在线状态）。
- **游戏画面直播**：阿里云视频直播 RTS 2.0（OBS eRTMP / WHIP 推流 → 客户端原生低延时拉流与硬件解码）。
- **媒体与文件附件**：阿里云 OSS（建议配置 7 天自动清理生命周期规则以节省存储费用）。

## 平台支持与项目结构

项目采用多端 Monorepo 结构，包含 **Android 原生端**、**Windows 11 原生端（.NET 10 + WinUI 3）** 与 **Apple 原生端（iOS 26.0+ / macOS 26.0+）** 四套全原生客户端，共用同一套协议与静态资产（`electron/` Electron 方案已预期废弃）：

```text
Gua/
├── README.md
├── specs/                  # 跨端共享协议、签名算法与设计文档
├── shared/                 # 跨端共享预设头像、自定义表情与测试样例
├── android/                # Android 原生客户端 (Kotlin + Jetpack Compose)
├── windows/                # Windows 11 原生客户端 (.NET 10 WinUI 3 + C++ NativeBridge)
├── apple/                  # Apple 原生客户端 (Swift + SwiftUI · 同时构建 iOS 26.0+ 与 macOS 26.0+)
└── electron/               # [预期废弃] 早期 Electron 桌面端（仅历史保留）
```

## 阿里云前置准备

1. **实时音视频（ARTC）**：在阿里云控制台开通并创建应用，获取 `AppId` 与 `AppKey`（免域名备案，开通即用）。
2. **超低延时直播（RTS 2.0）**：准备中国内地已 ICP 备案的主域名，配置推流域名与播流域名（如 `push.example.com`、`play.example.com`）、绑定 HTTPS 证书、开启 RTS 2.0 与 URL 鉴权并获取 `AuthKey`。
3. **对象存储（OSS，可选）**：如需发送图片/动图/视频/文件，创建 Bucket 并配置生命周期自动清理策略。
4. **费用安全**：建议在阿里云费用中心配置月度余额/消费预警。

## 本地配置（编译期注入）

为避免在 App 界面暴露配置入口且防止密钥泄露，阿里云相关配置通过本地配置文件在构建时注入，**切勿提交到 Git 仓库**。分别在 `android/local.properties`、`windows/local.secrets.props` 或 `apple/Config/LocalSecrets.xcconfig`（参考对应 `.example` 模板）中填入：

```properties
GUA_ARTC_APP_ID=your_artc_app_id
GUA_ARTC_APP_KEY=your_artc_app_key
GUA_LIVE_PUSH_DOMAIN=push.example.com
GUA_LIVE_PLAY_DOMAIN=play.example.com
GUA_LIVE_APP_NAME=gua
GUA_LIVE_AUTH_KEY=your_live_auth_key
GUA_OSS_ENDPOINT=https://oss-cn-hangzhou.aliyuncs.com
GUA_OSS_BUCKET=your_bucket
```

## PC 主播端 OBS 推流推荐设置

1. 使用 **OBS Studio 30+**，推荐在「设置 → 直播」中将服务选为 **`自定义...`**（Enhanced-RTMP，支持 H.265 / H.264），分别填入 App 开播弹窗中的「服务器」与「推流码」；也兼容 `WHIP` 推流。
2. 编码器推荐硬件 **H.265 (HEVC)** 或 **H.264**（NVENC / QSV / AMF / VideoToolbox）：
   - 码率控制：`CBR`
   - 分辨率与码率：H.265 下 `1080p 60fps @ 3000~4500 Kbps` 即可获得清晰流畅画面（H.264 手机观看推荐 `720p 60fps @ 2500~3000 Kbps`）
   - 关键帧间隔：`1s` 或 `2s`
   - 调优：`Ultra Low Latency / Zero Latency`，**最大 B 帧设为 `0`**（避免触发云端转码与额外延迟）
3. **防回声隔离**：若主播在 PC 上同时开麦，请在 OBS 中静音全局「桌面音频」，改用「应用程序音频捕获」仅采集游戏进程音频。
