# 阿里云签名算法规范与跨端测试向量

阿里云 ARTC Token 与视频直播 A 类 URL 鉴权现统一由 `edge/`（ESA 边缘函数）执行；ESA 边缘媒体读链接的 HMAC-SHA256 签名由 `edge/` 与 Android（Kotlin）、Windows（C#）、iOS / macOS（Swift）共同实现并通过相同测试向量，确保跨端 100% 互通。

---

## 1. ARTC 单参数 Base64 Token

### 1.1 算法
1. 取过期时间戳 `timestamp`（Unix 秒级，默认当前时间 `+ 24 * 3600`），`nonce = ""`。
2. 拼接原始串：`raw = appId + appKey + channelId + userId + nonce + timestamp`。
3. 计算 SHA-256 并转为 64 位小写十六进制字符串 `token = sha256Hex(raw)`。
4. 构造 JSON（字段名全部小写）：
   ```json
   {"appid":"<appId>","channelid":"<channelId>","userid":"<userId>","nonce":"","timestamp":1699423634,"token":"<token>"}
   ```
5. 对 JSON UTF-8 字节做标准 Base64（无换行）得到 `base64Token`。

### 1.2 标准测试向量（阿里云官方文档验证）
- 输入：
  - `appId = "abc"`
  - `appKey = "abckey"`
  - `channelId = "abcChannel"`
  - `userId = "abcUser"`
  - `nonce = ""`
  - `timestamp = 1699423634L`
- 预期 `token`（SHA-256 hex）：
  - `3c9ee8d9f8734f0b7560ed8022a0590659113955819724fc9345ab8eedf84f31`

---

## 2. 阿里云视频直播 A 类 URL 鉴权（OBS eRTMP / WHIP 推流 & RTS 拉流）

### 2.1 算法
1. 路径：`uri = "/<appName>/<streamName>"`（不含协议、域名与查询参数）。
2. 取过期时间戳 `timestamp`（Unix 秒级，默认当前时间 `+ 3600`），`rand = "0"`（或不含 `-` 的随机字母数字串），`uid = "0"`。
3. 拼接签名原文：`sstring = "<uri>-<timestamp>-<rand>-<uid>-<authKey>"`。
4. 计算 MD5 并转为 32 位小写十六进制：`md5hash = md5Hex(sstring)`。
5. 鉴权参数：`auth_key = "<timestamp>-<rand>-<uid>-<md5hash>"`。
6. 拼装最终地址：
   - **OBS eRTMP 推流地址（推荐，支持 H.265 / 高码率 TCP）**：
     - 完整地址：`rtmp://<pushDomain>/<appName>/<streamName>?auth_key=<auth_key>`
     - OBS Studio 29.1+ 中：服务选 `自定义...`
       - 服务器：`rtmp://<pushDomain>/<appName>`
       - 推流码：`<streamName>?auth_key=<auth_key>`
   - **OBS WHIP 推流地址**：`https://<pushDomain>/<appName>/<streamName>?auth_key=<auth_key>`
     - OBS Studio 30+ 中：服务选 `WHIP`，服务器填此地址，Bearer Token 留空。
   - **RTS 2.0 拉流地址**：`artc://<playDomain>/<appName>/<streamName>?auth_key=<auth_key>`

### 2.2 标准测试向量
- 输入：
  - `uri = "/gua/laowang"`
  - `timestamp = 1765803600L`
  - `rand = "0"`
  - `uid = "0"`
  - `authKey = "testLiveKey123"`
- 签名原文：`/gua/laowang-1765803600-0-0-testLiveKey123`
- 预期 `md5hash`：`d80048402a2d30483ff53814d0d479b8`
- 预期 eRTMP 拆分（假设 `pushDomain = "push.example.com"`）：
  - `server = "rtmp://push.example.com/gua"`
  - `streamKey = "laowang?auth_key=1765803600-0-0-d80048402a2d30483ff53814d0d479b8"`
  - `fullUrl = "rtmp://push.example.com/gua/laowang?auth_key=1765803600-0-0-d80048402a2d30483ff53814d0d479b8"`

---

## 3. ESA 边缘存储读链接 HMAC-SHA256 签名（跨端一致）

### 3.1 算法
1. 相对存储路径：`storagePath = "<yyyyMMdd>/<file>"`（不含前缀 `/gua/storage/`）。
2. 取 30 分钟窗口对齐过期时间戳：`exp = ((nowSec / 1800) + 2) * 1800`（整数除法，保证 30～60 分钟有效且窗口内稳定命中缓存）。
3. 拼接待签原文：`payload = "storage/" + storagePath + ":" + exp`。
4. 计算 `HMAC-SHA256(key = GUA_APP_TOKEN, data = payload)` 并转为 64 位小写十六进制字符串 `sig`。
5. 最终访问地址：`{GUA_API_BASE_URL}/storage/<storagePath>?exp=<exp>&sig=<sig>`。

### 3.2 标准测试向量
- 输入：
  - `appToken = "test-app-token"`
  - `storagePath = "20261226/a1b2c3d4e5f6.webp"`
  - `exp = 1766709000L`
- 待签原文：`storage/20261226/a1b2c3d4e5f6.webp:1766709000`
- 预期 `sig`（64 位小写十六进制）：
  - `a7a99eb36e81a4308403d1bb974c9fe698b4deca392cc3633153c61abda01670`
