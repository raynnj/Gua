# Gua DataChannel 通信协议规范（v1）

本规范是 Android / Windows / iOS / macOS 原生四端互通的唯一真理源（`electron/` Electron 端已作为预期废弃方案冻结）。所有报文均通过阿里云 ARTC `DataChannel` 传输，无自建后端。

---

## 1. 底层硬约束与发送控制

- **ARTC 频道与音频模式**：全原生端统一使用 `Communication`（通话模式，无主播/观众角色切换，不启用历史遗留的 `H5CompatibleMode`），音频配置固定 `HighQualityMode` + `SceneMusicMode`。
- **ARTC DataChannel 上限**：单包 `1024 B`、`60 包/秒`、`30 KB/s`。
- **依赖音频流**：闭麦必须使用 `muteLocalMic(true)` 推静音帧，禁止停止音频推流导致 DataChannel 断链。
- **禁止消息分片**：协议不含分片层。单条 `text` 正文发送前统一去除首尾空白（`trim()`）并硬限制 UTF-8 字节数 **`<= 680 B`**，确保整包序列化体积 **`<= 900 B`**。
- **优先级限速队列**：客户端所有发包统一走单一发送队列，限速上限 **`20 KB/s`、`30 包/秒`**：
  - `HIGH`：`chat`、`game`
  - `NORMAL`：`presence`（队列内只保留最新一条，旧心跳覆盖丢弃）
- **编解码扩展**：序列化抽象为 `PacketCodec`，默认 JSON UTF-8（解析端必须开启 `ignoreUnknownKeys = true`，遇到未知 `k` 报文直接忽略以保持前向兼容）。

---

## 2. 统一信封（DcPacket）

```json
{
  "v": 1,
  "k": "presence | chat | game",
  "uid": "u_8f3a2c",
  "ts": 1765800000000,
  "d": {}
}
```

| 字段 | 类型 | 说明 |
| :--- | :--- | :--- |
| `v` | `Int` | 协议版本号，当前固定 `1` |
| `k` | `String` | 报文类型：`presence` / `chat` / `game`（未知类型静默忽略） |
| `uid` | `String` | 发送端唯一短 ID（与 ARTC `userId` 一致） |
| `ts` | `Long` | 发送端毫秒级 Unix 时间戳 |
| `d` | `Object` | 具体载荷 |

---

## 3. 三类报文契约

### 3.1 `presence`（3 秒纯定时心跳）

- 单一 **3 秒定时器**持续广播，不做改名/开播额外事件触发。
- 超过 **10 秒**未收到某 `uid` 的心跳，或收到 `onRemoteUserOffLineNotify(uid)`，立即清理其在线、直播与游戏子房间状态。

```json
{
  "v": 1,
  "k": "presence",
  "uid": "u_8f3a",
  "ts": 1765800000000,
  "d": {
    "name": "老王",
    "avatar": 0,
    "joinedAt": 1765799100000,
    "liveStream": "u_8f3a",
    "game": {
      "sid": "g_a1b2c3",
      "gid": "liars_dice",
      "role": "host",
      "phase": "playing",
      "rev": 12
    }
  }
}
```

- `avatar`：预设头像索引 `0..35`（共 36 套，涵盖萌宠、人物、奇幻、美食、潮玩等多元风格，见 `shared/avatars/manifest.json`）。
- `liveStream`：可选字符串；非空即表示正在直播（无标题字段，各端默认使用自身 `uid`），观众端持该 `streamName` 向边缘函数 `POST {BASE}/api/live/play` 请求短期鉴权 RTS 拉流地址。
- `game`：可选对象；未进入小游戏子房间时为 `null` 或省略。非空表示发送方当前处于某小游戏子房间（支持单房同时存活多桌，各端按 `sid` 分组聚合）：
  - `sid`：子房间短会话 ID（如 `g_a1b2c3`）；
  - `gid`：游戏 ID（对应 `shared/games/manifest.json`）；
  - `role`：`"host"` | `"player"` | `"spec"`；
  - `phase`：`"lobby"` | `"playing"` | `"ended"`；
  - `rev`：可选整数（仅房主携带），用于子房间内客户端静默核对丢包追帧；端侧外房 UI 判等时不得因 `rev` 变化触发外房重绘。

### 3.2 `chat`（仅 2 种消息类型，纯内存实时收发）

> 实时聊天报文（`k = "chat"`）的 `d` 仅含 `id`, `name`, `avatar`, `type`, `body`，**不得在 `d` 中重复写入外层信封已有的 `uid` 与 `ts`**，以免挤压 900 B 单包空间。

#### 类型 A：`text`（纯文字 + 行内自定义表情）

```json
{
  "v": 1,
  "k": "chat",
  "uid": "u_8f3a",
  "ts": 1765800012345,
  "d": {
    "id": "01JEXX9K2M8F3A001",
    "name": "老王",
    "avatar": 0,
    "type": "text",
    "body": {
      "text": "快上线::heart::"
    }
  }
}
```

- 行内自定义表情正则：`::([a-zA-Z0-9_-]{1,24})::`（共 68 套动图 WebP 表情，含 64 套常用小黄脸与 4 套经典编码，编码定义见 `shared/emojis/manifest.json`）。
- 若去首尾空白后仅含单个 `::code::`，UI 自动放大渲染；未识别的编码原样显示文本。
- 横屏/全屏弹幕**仅消费 `type == "text"`**，严格过滤所有 `file` 类型，且弹幕中禁用单表情放大。

#### 类型 B：`file`（通用阿里云 OSS 附件）

```json
{
  "v": 1,
  "k": "chat",
  "uid": "u_8f3a",
  "ts": 1765800023456,
  "d": {
    "id": "01JEXX9K2M8F3A002",
    "name": "老王",
    "avatar": 0,
    "type": "file",
    "body": {
      "kind": "image",
      "url": "https://app.example.com/gua/storage/20261215/a1b2c3d4e5f6.webp",
      "fileName": "boss.webp",
      "mime": "image/webp",
      "size": 524280,
      "w": 1920,
      "h": 1080,
      "dur": 0
    }
  }
}
```

- `kind`：`image` | `gif` | `video` | `file`。
- `mime`、`w`、`h`、`dur` 为可选元数据字段，序列化可输出 `null` 或省略，各端解析必须同时兼容 `null`、省略或 `0`。
- 若因超长文件名导致整包超过 `900 B`，发送端应按 UTF-8 字节安全截断文件名主干（保留后缀）后再入队。
- 每条消息 `id` 全局唯一，客户端在当前房间会话内存列表中按 `id` 幂等去重；退房即清空内存消息，不落盘且不做历史同步。

### 3.3 `game`（小游戏子房间实时通信与桌内聊天）

> 小游戏子房间协议详解见 [minigames.md](./minigames.md)。所有 `game` 报文同样遵守单包 `<= 900 B`（UTF-8）与禁止分片硬约束。

```json
{
  "v": 1,
  "k": "game",
  "uid": "u_8f3a",
  "ts": 1765800050000,
  "d": {
    "sid": "g_a1b2c3",
    "gid": "liars_dice",
    "t": "state",
    "to": null,
    "rev": 12,
    "aid": "a_9f21",
    "p": {}
  }
}
```

| 字段 | 类型 | 必填 | 说明 |
| :--- | :--- | :--- | :--- |
| `sid` | `String` | 是 | 子房间短会话 ID，隔离房间内多桌并行与历史残留包 |
| `gid` | `String` | 是 | 游戏 ID（对应 `shared/games/manifest.json`） |
| `t` | `String` | 是 | 子类型：大厅 `open`/`join`/`leave`/`ready`/`start`/`close`；子房间聊天 `chat`；对局 `act`/`state`/`priv`/`evt`/`sync_req`；不可靠瞬时流 `stream` |
| `to` | `String?` | 否 | 目标 `uid`；非空时非目标端在宿主层直接拦截丢弃（用于定向暗牌 `priv` 或向房主提交 `act`/`sync_req`） |
| `rev` | `Int?` | 否 | 房主单调递增的状态版本号 |
| `aid` | `String?` | 否 | 客户端动作幂等 ID（用于 `act` 1.2s 未确认重发与房主去重） |
| `p` | `Object?` | 否 | 业务载荷 JSON 对象 |

- **子房间聊天（`t = "chat"`）**：`p` 包含 `{ "id": String, "name": String, "avatar": Int, "text": String }`；正文发送前 `trim()` 且硬限制 UTF-8 `<= 500 B`，仅渲染在当前 `sid` 子房间底部紧凑聊天框内（纯内存，退出子房间即清空），严禁混入外房聊天流或横屏直播弹幕。
- **即时语音分组切换**：收到远端 `open` / `join` / `leave` / `close` 时，客户端立即刷新发送方所在 `voiceGroup` 静音状态，无需等待 3 秒 `presence` 心跳。

