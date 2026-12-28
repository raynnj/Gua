# Gua H5 小游戏框架与跨端宿主管控规范（v1）

本规范定义 Gua 四大原生客户端（Android、Windows 11 WinUI 3、iOS 26、macOS 26）与跨端共享静态小游戏包（`shared/games/`）之间的目录契约、JS Bridge 协议、子房间语音/聊天隔离规则及 SDK 接口。

---

## 1. 核心架构原则

1. **纯本地离线静态包**：所有小游戏均作为零构建依赖的静态 ES Module 文件存放在 `shared/games/`，随各端安装包本地分发（不依赖 `edge/` 或远程服务器），点击 `< 50ms` 秒开且四端版本严格一致。
2. **薄原生壳 + 厚共享 JS 框架**：
   - 原生端仅负责：`presence.game` 与 `k = "game"` 透传及 `<= 900 B` 拦截、按 `sid` 聚合活跃桌列表、单 ARTC 频道内 `voiceGroup` 单人静音隔离、子房间三段式壳 UI（顶栏 + WebView + 底部原生紧凑聊天框）。
   - `shared/games/sdk/gua-game-sdk.js` 统一承载：大厅入座/准备/规则配置/开局/观战/连局 UI 与状态机、房主权威规则调度、动作 `aid` 幂等重试、版本号 `rev` 丢包追帧与四端 Bridge 适配。
3. **独立子房间与单房多桌并行**：
   - 同一语音房内允许同时存活任意多桌小游戏（各自拥有唯一 `sid`），每位成员同一时刻至多处于 1 桌。
   - 语音与聊天按 `voiceGroup = activeSid ?? "MAIN"` 彻底隔离：子房间成员仅听到同桌语音、仅收发本桌底部紧凑聊天框消息（纯内存，不混入外房消息流）。

---

## 2. `shared/games/` 目录与 `manifest.json` 契约

```text
shared/games/
├── manifest.json                 # 游戏目录清单（四端原生选择器动态读取）
├── dev-sandbox.html              # 仅本地开发用 2-5 人多开联调器（打包时排除）
├── sdk/
│   ├── gua-game-sdk.js           # 零依赖 ES Module 开发者 SDK
│   └── gua-game-theme.css        # 对齐 specs/design.md 的暗黑主题变量
└── <gid>/                        # 每个小游戏一个独立目录
    ├── index.html                # 游戏入口页（加载 sdk 与 game.js）
    ├── icon.svg                  # 游戏大厅图标
    ├── game.js                   # 游戏逻辑（房主规则 + 2D 渲染）
    └── style.css                 # 游戏样式
```

### `manifest.json` 结构

```json
{
  "version": 1,
  "games": [
    {
      "id": "liars_dice",
      "name": "大话骰",
      "subtitle": "经典吹牛摇骰子，暗盅博弈",
      "category": "dice",
      "minPlayers": 2,
      "maxPlayers": 5,
      "entry": "liars_dice/index.html",
      "icon": "liars_dice/icon.svg"
    }
  ]
}
```

---

## 3. 四端 Web 容器与本地虚拟主机映射

各端均将 `shared/` 根目录（包含 `games/` 与 `avatars/`）映射为统一相对目录结构，使任意游戏内 `../../avatars/avatar_<id>.svg` 与 `../sdk/gua-game-sdk.js` 在四端表现 100% 一致：

| 平台 | 容器 | 打包方式 | 虚拟主机 / Scheme |
| :--- | :--- | :--- | :--- |
| **Android** (`minSdk 33`) | `WebView` + `androidx.webkit` | `assets.srcDirs` 已含 `../../shared`（排除 `dev-sandbox.html`） | `WebViewAssetLoader` 映射 `https://games.gua.local/` → APK `assets/` |
| **Windows 11** (`WinUI 3`) | 内置 `WebView2` + 进程级共享 `GuaWebView2Environment`（`%LOCALAPPDATA%\Gua\WebView2`） | `Gua.App.csproj` 复制 `shared/games/**`（排除 `dev-sandbox.html`）至 `Assets/shared/games/` | `SetVirtualHostNameToFolderMapping("games.gua.local", sharedDir, Allow)`（避开直播占用的 `gua.local`） |
| **iOS 26 & macOS 26** (`apple/Shared`) | 共用 `WKWebView` | `sync_shared_assets.sh` 复制 `shared/games/`（排除 `dev-sandbox.html`）与 `shared/avatars/*.svg` 至 `Generated/SharedWeb/` | 自定义 `WKURLSchemeHandler` 映射 `gua-local://app/` → `Bundle.main` `SharedWeb/` |

---

## 4. 统一原生 ↔ H5 JS Bridge 协议

### 4.1 传输通道适配（内置于 `gua-game-sdk.js`）
- **Windows `WebView2`**：H5 → Native `window.chrome.webview.postMessage(jsonStr)`；Native → H5 `CoreWebView2.PostWebMessageAsJson(jsonStr)`（H5 监听 `window.chrome.webview` `message` 事件）。
- **Apple `WKWebView`（iOS & macOS）**：H5 → Native `window.webkit.messageHandlers.guaGame.postMessage(jsonStr)`；Native → H5 调用 `window.__guaOnNativeMessage(obj)`。
- **Android `WebView`**：H5 → Native `window.guaAndroidBridge.postMessage(jsonStr)`（`WebViewCompat.addWebMessageListener`）；Native → H5 通过 `replyProxy.postMessage(jsonStr)` 或 `window.__guaOnNativeMessage(obj)`。
- **本地开发沙盒**：`BroadcastChannel("gua-game-dev")`。

### 4.2 消息类型清单

所有消息均为统一 JSON 信封 `{ "type": "<string>", "payload": { ... } }`：

#### H5 → Native
| `type` | `payload` | 说明 |
| :--- | :--- | :--- |
| `game_ready` | `{ "gid": string }` | H5 页面与 SDK 就绪，请求宿主注入 `host_init` |
| `game_send` | `{ "t": string, "to"?: string\|null, "rev"?: number\|null, "aid"?: string\|null, "p"?: object\|null }` | 请求宿主封装为 `DcPacket(k="game")` 校验 `<= 900 B` 并通过 `DataChannelSender` 发送 |
| `game_meta` | `{ "role": "host"\|"player"\|"spec", "phase": "lobby"\|"playing"\|"ended", "rev"?: number }` | 同步当前我在子房间内的角色、阶段与版本号给宿主更新 `presence.game` |
| `game_sfx` | `{ "name": "click"\|"dice"\|"card"\|"turn"\|"win"\|"lose" }` | 播放轻量标准音效（受宿主静音开关控制；Android 走 `SoundPool` 零音频焦点抢占） |
| `game_haptic` | `{ "style": "light"\|"medium"\|"heavy" }` | 移动端轻触感反馈（桌面端无操作） |
| `game_leave_request` | `{ "reason"?: string }` | 游戏内点击返回/结束，请求宿主退出子房间回到外房 |

#### Native → H5
| `type` | `payload` | 说明 |
| :--- | :--- | :--- |
| `host_init` | `{ "sid": string, "gid": string, "hostUid": string, "myUid": string, "myName": string, "myAvatar": number, "initialRole": "host"\|"player"\|"spec", "sfxMuted": boolean, "avatarBaseUrl": string, "members": MemberInfo[] }` | 子房间初始化上下文 |
| `host_members` | `{ "members": MemberInfo[], "subRoomUids": string[] }` | 房间成员列表、说话状态或在线变化推送（`MemberInfo = { uid, name, avatar, speaking, role? }`） |
| `host_packet` | `{ "fromUid": string, "ts": number, "d": GameData }` | 收到同 `sid` 且过滤过 `to` 的远端 `k="game"` 报文（不含 `t="chat"`） |
| `host_presence_rev` | `{ "hostUid": string, "rev": number }` | 来自房主 3 秒 `presence.game.rev` 的静默丢包核对信号 |
| `host_sfx_muted` | `{ "muted": boolean }` | 宿主顶栏切换音效静音时同步给 H5 |
| `host_peer_offline` | `{ "uid": string }` | 成员掉线或离开语音房通知（房主据此清理座位，普通玩家据此感知房主离线） |
| `host_send_error` | `{ "code": "PACKET_TOO_LARGE"\|"RATE_LIMITED", "aid"?: string }` | 发送校验失败回调 |

---

## 5. 子房间语音隔离契约

三套原生 `RtcVoiceEngine` 统一实现串行化声明式隔离方法：
- **接口语义**：`setVoiceIsolation(mutedUids: Set<String>, muteUnlistedPeers: Boolean)`（或等价参数 `allowedUids`）。
- **外房态（`activeSid == null`）**：`muteUnlistedPeers = false`，仅静音所有已知处于任意游戏子房间的 `peer.uid`。
- **子房间态（`activeSid != null`）**：`muteUnlistedPeers = true`，仅解除与自己同 `sid` 的 `peer.uid` 的静音；新上线尚未确认分组的成员默认先静音，杜绝瞬间漏音。
- **生命周期复位**：`joinRoom()`、`leaveRoom()`、重连恢复及取消闭耳时严格在引擎串行队列内重放/复位隔离策略；Windows `SetDeafened` 仅使用 `SetPlayoutVolume(0)` 而不调用 `MuteAllRemoteAudio`，避免误冲掉单人静音状态。
