# AGENTS.md — Gua 项目开发指南与硬约束

本文件面向 AI 编程助手，定义了 Gua 项目的架构红线、通信协议契约、UI 原则及多端 Monorepo 协作规范。所有代码修改必须严格遵守以下约束，不得擅自引入超出需求范围的复杂度。

---

## 1. 项目定位与架构红线

- **用户规模**：4～5 名完全受信任的好友，打开即进房语音与看游戏直播，不用于日常全天挂机文字聊天。
- **可信环境假设**：本应用仅为熟人小圈子自用，默认房间内所有成员与所发内容完全可信，**故意不做复杂的安全性验证**（如好友消息防篡改/签名校验、附件 URL/协议强风控、反恶意构造报文加固、ATS/SRI 严格锁定等）；除非明确要求，不要擅自引入面向不可信公网用户的复杂安全防御逻辑，仅需守住下方「密钥管理」红线即可。
- **无自建有状态业务服务器**：严禁引入有状态业务服务器、数据库服务、商业 IM SDK 或 Webhook 回调服务；仅允许使用无状态的**阿里云 ESA 边缘函数（`edge/`）** 负责云凭证签发、可选 EdgeKV 配置读取与 OSS 边缘加速代理。
- **免登录 / 端侧身份**：无账号、无密码、无登录注册流程。身份信息仅存于端侧本地（本地生成的短 `uid`、昵称、预设头像编号 `0..35`）。
- **消息纯内存实时收发**：聊天消息仅存于当前房间会话内存，退房即清空，不做本地聊天数据库持久化也不做端对端历史消息同步；端侧本地仅轻量保存用户配置（`uid`、昵称、头像、音量、默认开麦：Android 用 DataStore，Windows 用 JSON 配置文件，Apple 用 UserDefaults）。
- **密钥管理**：阿里云 ARTC / RTS / OSS 永久密钥**统一托管在 ESA 控制台加密函数变量中**，严禁写入客户端二进制或提交到 Git；客户端仅通过本地未追踪配置文件（`android/local.properties`、`windows/local.secrets.props`、`apple/Config/LocalSecrets.xcconfig`）在构建期注入 `GUA_API_BASE_URL` 与 `GUA_APP_TOKEN`，严禁硬编码到源码，也严禁在面向用户的 App 界面中提供云配置页面。

---

## 2. 多端 Monorepo 目录边界与演进原则

项目采用多端 Monorepo 结构，包含 **ESA 边缘函数后端**（`edge/`）与**四大活跃原生客户端**：`android/`、`windows/`、`apple/`（同时构建 iOS 26.0+ 与 macOS 26.0+），各端在同一房间内**必须 100% 协议互通**；`electron/`（Electron 桌面端）已作为**预期废弃方案**冻结，不再作为新特性开发目标：

```text
Gua/
├── README.md                 # 面向人类的项目简介（禁止写入给 AI 的规则）
├── AGENTS.md                 # 本文件：AI 协作规范与项目硬约束
├── specs/                    # 跨端唯一真理源（协议、签名算法、边缘 API、UI 规范）
│   ├── protocol.md           # ARTC DataChannel 通信协议契约
│   ├── signing.md            # ARTC Token、直播 A 类鉴权与边缘媒体签名算法及测试向量
│   ├── edge-api.md           # ESA 边缘函数 HTTP 接口与 OSS 边缘加速代理契约
│   └── design.md             # 跨端界面交互与视觉规范
├── shared/                   # 跨端共享静态资源与协议测试样例
│   ├── avatars/              # 36 套多元预设头像 SVG 源与 manifest.json (id: 0..35)
│   ├── emojis/               # 68 套自定义动图 WebP 行内表情资源与 manifest.json (::code::)
│   └── protocol-fixtures/    # 合法/边界报文 JSON 测试样例（各端单测共用）
├── edge/                     # 阿里云 ESA 边缘函数（零依赖 ESM：凭证签发 + OSS 边缘代理/旁路鉴权 + 可选 EdgeKV）
├── android/                  # Android 原生客户端 (Kotlin + Jetpack Compose + DataStore)
├── windows/                  # Windows 原生客户端 (C# WinUI 3 + C++ NativeBridge: ARTC + 内置 WebView2 RTS WebSDK)
├── apple/                    # Apple 原生客户端 (Swift + SwiftUI，同时构建 iOS 26.0+ 与 macOS 26.0+)
└── electron/                 # [预期废弃 / Deprecated] Electron 桌面客户端（仅历史参考，不再跟进新特性）
```

**跨端约束**：
1. 任何协议字段、签名算法、头像编号或表情编码的修改，必须先更新 `specs/` 与 `shared/`，再同步各活跃原生端实现。
2. 序列化层应抽象为 `PacketCodec` 接口（`encode`/`decode`），当前默认使用 JSON（`ignoreUnknownKeys = true`），保留无痛切换二进制（如 Protobuf）的扩展点。
3. **ARTC 房间配置统一**：全原生端统一使用 `Communication`（通话模式，无主播/观众角色切换，不开启历史遗留的 `H5CompatibleMode`），音频固定 `HighQualityMode` + `SceneMusicMode`。

---

## 3. 通信协议硬约束（基于阿里云 ARTC DataChannel）

### 3.1 底层限制与发包控制
- ARTC DataChannel 硬上限：单包 `1024 B`、`60 包/秒`、`30 KB/s`，且依赖推流端有音频流（闭麦必须使用 `muteLocalMic(true)` 推静音帧，禁止停止推流导致 DataChannel 失效）。
- **禁止消息分片**：不实现任何分片/重组状态机。通过输入校验硬限制单条文本 UTF-8 字节数 `<= 680 B`（发送前统一 `trim()`，按 UTF-8 字节而非 `String.length` 计算，防止多字节 Unicode / Emoji 截断或超包），确保整包序列化体积 `<= 900 B`。
- **优先级限速队列**：所有发包经过单一队列，限速保守设为 `20 KB/s`、`30 包/秒`；优先级 `chat (HIGH)` > `presence (NORMAL)`。

### 3.2 两类报文（信封字段：`v`, `k`, `uid`, `ts`, `d`）
1. **`presence`（3 秒纯定时心跳）**：
   - 仅运行单一 3 秒定时器持续广播自身状态，**不要做**改名/开播额外事件补发逻辑。
   - 载荷：`{ "name": String, "avatar": Int (0..35), "joinedAt": Long, "liveStream": String? }`。
   - **无直播标题字段**；`liveStream != null` 即表示正在直播（默认值为发送方本地 `uid`），支持多人同时开播。
   - 超过 10 秒未收到心跳或收到 `onRemoteUserOffLineNotify` 时清理在线与直播状态。
2. **`chat`（仅 2 种消息类型）**：
   - 载荷 `d` 仅包含 `id`, `name`, `avatar`, `type`, `body`（**不要**在 `k="chat"` 的 `d` 中重复塞入外层已有的 `uid` 与 `ts`）。
   - `type = "text"`：纯文字，支持行内自定义表情语法 `::([a-zA-Z0-9_-]{1,24})::`（如 `你好::heart::`）；若去空格后仅含单个表情编码，UI 可自动放大渲染。
   - `type = "file"`：通用阿里云 OSS 附件，统一覆盖 `kind` 为 `image` / `gif` / `video` / `file`，报文只传 OSS 链接与元数据（`url`, `fileName`, `mime`, `size`, `w`, `h`, `dur`）。
   - 每条消息带全局唯一 `id`（ULID/UUID），当前房间内存列表按 `id` 幂等去重；解析端忽略未知 `k` 报文以保持前向兼容。

---

## 4. Android 音频与原生实现规范

- **固定媒体音频通道**：**放弃蓝牙耳机自带麦克风采集**，进房前固定设置 `setAudioProfile(AliRtcEngineHighQualityMode, AliRtcSceneMusicMode)`，使 ARTC 语音与 RTS 播放器统一输出至 Android `STREAM_MUSIC` 通道（蓝牙耳机保持 A2DP 立体声高音质，麦克风用手机机身麦 + 软件 3A）。
- **防焦点抢占**：禁止 AliPlayer 申请独占 `AUDIOFOCUS_GAIN`，防止 Android 12+ 在开播瞬间压低或静音 ARTC 语音。
- **双轨独立音量**：软件层独立调节 ARTC 语音音量（`setPlayoutVolume`）与 AliPlayer 直播音量（`setVolume`），不做系统扬声器/听筒切换按钮。
- **后台保活**：进房成功后启动 Android `Foreground Service`（`microphone` + `mediaPlayback`）并在通知栏提供闭麦/退房操作；退房或进房失败时务必彻底 `leaveChannel()` 并停止前台服务，避免后台空跑 ARTC 计费。

---

## 5. UI / UX 极简硬约束

- **禁止开发术语泄露到成品 UI**：界面上不得出现 `ARTC`、`RTS`、`OSS`、`WHIP`（OBS 推流弹窗内复制地址处除外）、`H.264`、`Room`、计费提示或延迟调试角标等开发期文案，也不得将底层网络异常原文或 SDK 原始数字错误码直接弹给用户。
- **首屏（进房入口）**：仅包含 36 套本地多元预设头像选择（`0..35`）、昵称输入、空白临时房间号输入框（支持随机生成，**不保存最近访问房间历史**）、进房默认开麦开关、「进入房间」按钮；进房准备期间锁定交互并展示转圈提示（如「正在进入…」）。
- **房间主屏**：
  - **顶栏**：左上 `←` 返回键退出房间（退房清理期间锁定交互并展示转圈提示「正在退出…」，清理完成后平稳返回首屏）；房间号文本 + 在线人数（**不显示房间 `#` 头像图标**）；移动端右侧仅放「麦克风」与「闭耳」图标按钮，原生桌面端允许提供外接音频输入/输出设备选择入口（Windows 右键菜单 / macOS 独立音频设备 Popover）。
  - **无顶部直播横幅、无底部语音控制栏、移动端无扬声器/听筒切换**。
  - **消息流**：所有消息（含自己发送的消息）**统一左对齐**展示。
  - **右侧浮动语音列**：紧凑小头像竖排悬浮，严格限定在消息列表区域内，**绝不可遮挡底部输入框**；带直播红标的头像点击直接拉流或切换主播视角，支持折叠/展开。
  - **输入栏与 `+` 折叠面板**：左侧 `+` 展开包含「图片/视频」「文件」「开播」（点击「开播」展示 OBS 推流弹窗，支持 eRTMP 自定义推流与 WHIP 推流复制以及直播开关）；表情面板仅展示纯动图表情网格，不在表情后添加文字说明。
- **看播与横屏弹幕**：
  - 竖屏顶部 16:9 画面 + 双轨音量抽屉 + 静音 + 全屏按钮，下方继续聊天。
  - 横屏全屏弹幕层**必须严格过滤非文字消息**（仅消费 `type == "text"`，忽略所有 `file` 类型），右侧保留迷你浮动头像供快速切主播。

---

## 6. 代码与协作纪律

- 优先保持代码简洁直接，避免不必要的抽象层和第三方重型依赖。
- 修改核心签名、协议编解码、UTF-8 长度校验、发包限速或在线状态逻辑时必须补充单元测试。
- 不要在 `README.md` 中写入面向 AI 的指令；所有给 AI 的规则统一维护在 `AGENTS.md`。
