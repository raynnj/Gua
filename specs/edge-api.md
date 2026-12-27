# Gua ESA 边缘函数 API 与存储加速协议规范（v1）

本规范是 `edge/`（阿里云 ESA 边缘函数）与 Android、Windows、iOS、macOS 四端客户端之间的唯一接口契约。所有阿里云永久密钥均托管于 ESA 加密函数变量，客户端仅持有 `GUA_API_BASE_URL`（如 `https://app.example.com/gua`）与共享访问令牌 `GUA_APP_TOKEN`。

---

## 1. 基础路径与鉴权约定

设客户端配置的归一化基础地址为 `BASE = trimEnd(GUA_API_BASE_URL, '/')`（例如 `https://app.example.com/gua` 或根挂载 `https://gua-api.example.com`）。

- **JSON 接口与存储写接口**：必须携带请求头 `X-Gua-Token: <GUA_APP_TOKEN>`（服务端恒定时间比对）。
- **存储读接口（`GET` / `HEAD`）**：携带查询参数 `?exp=<unixSec>&sig=<hmacHex>`（亦可兼容 `X-Gua-Token` Header），不将 `GUA_APP_TOKEN` 暴露在 URL 中。
- **错误响应格式**（JSON）：
  ```json
  {
    "error": "UNAUTHORIZED | BAD_REQUEST | FORBIDDEN | NOT_FOUND | METHOD_NOT_ALLOWED | FEATURE_DISABLED | UPSTREAM_ERROR | INTERNAL_ERROR",
    "message": "面向排障的简短说明"
  }
  ```
  客户端不得将服务端错误码或原文直接暴露给用户，应映射为符合 [design.md](./design.md) 的简洁中文提示。

---

## 2. 凭证签发接口（`{BASE}/api/*`）

### 2.1 获取 ARTC 入会 Token：`POST {BASE}/api/artc/token`
- **Request JSON**：
  ```json
  {
    "channelId": "room01",
    "userId": "u_8f3a2c"
  }
  ```
  - 校验：`channelId` 匹配 `^[a-zA-Z0-9_-]{1,32}$`；`userId` 非空且长度 `<= 64`。
- **Response `200 OK`**：
  ```json
  {
    "token": "<base64Token>",
    "expireAt": 1765886400
  }
  ```
- Token 算法严格遵循 [signing.md](./signing.md) §1，默认有效期 `24 * 3600` 秒。

### 2.2 获取 OBS 开播推流凭证：`POST {BASE}/api/live/push`
- **Request JSON**：
  ```json
  {
    "streamName": "u_8f3a2c"
  }
  ```
  - 校验：`streamName` 匹配 `^[a-zA-Z0-9_-]{1,64}$`。
- **Response `200 OK`**：
  ```json
  {
    "ertmp": {
      "server": "rtmp://push.example.com/gua",
      "streamKey": "u_8f3a2c?auth_key=1765803600-0-0-<md5>",
      "fullUrl": "rtmp://push.example.com/gua/u_8f3a2c?auth_key=1765803600-0-0-<md5>"
    },
    "whipUrl": "https://push.example.com/gua/u_8f3a2c?auth_key=1765803600-0-0-<md5>",
    "expireAt": 1765803600
  }
  ```
- 鉴权算法严格遵循 [signing.md](./signing.md) §2，默认有效期 `3600` 秒。

### 2.3 获取 RTS 2.0 拉流地址：`POST {BASE}/api/live/play`
- **Request JSON**：
  ```json
  {
    "streamName": "u_8f3a2c"
  }
  ```
- **Response `200 OK`**：
  ```json
  {
    "playUrl": "artc://play.example.com/gua/u_8f3a2c?auth_key=1765803600-0-0-<md5>",
    "expireAt": 1765803600
  }
  ```

---

## 3. OSS 边缘加速存储接口（`{BASE}/storage/*`）

### 3.1 对象路径规范
- 客户端生成的相对存储路径 `storagePath` 格式为：`<yyyyMMdd>/<12位小写十六进制>[.<ext>]`（例如 `20261226/a1b2c3d4e5f6.webp`）。
- 严格校验正则：`^[0-9]{8}/[a-zA-Z0-9._-]{1,64}$`（禁止 `..`、双斜杠或越权访问其他目录如根目录安装包 `/`、版本目录 `/v*`）。
- 聊天 `FileBody.url` 中广播干净无签名的访问地址：`{BASE}/storage/<storagePath>`（例如 `https://app.example.com/gua/storage/20261226/a1b2c3d4e5f6.webp`）。
- 服务端映射到私有 OSS 的 ObjectKey 为 `${GUA_OSS_KEY_PREFIX}${storagePath}`，默认按 `GUA_BASE_PATH` 自动推导（默认 `/gua` 对应 `gua/storage/`，根域名挂载 `/` 或空串对应 `storage/`），从而与 `{BASE}/storage/...` 路径 **1:1 精确对齐**，ESA 原生回源私有 OSS 时**无需配置 URL 重写规则**。

### 3.2 上传代理（边缘函数普通模式，需 `X-Gua-Token`）
支持单文件直传及 5 MB 分片并发上传/断点续传，边缘函数校验令牌与路径白名单后现场加 OSS V1 `Authorization` 流式转发至 OSS 并将状态码、`ETag`、响应体原样返回：

| 操作 | 方法与路径 | 说明 |
| :--- | :--- | :--- |
| 单文件上传（`< 10MB`） | `PUT {BASE}/storage/<storagePath>` | 携带 `Content-Type`、`Content-Length` |
| 初始化分片 | `POST {BASE}/storage/<storagePath>?uploads` | 返回 OSS XML `<UploadId>` |
| 上传分片（默认 5MB/片） | `PUT {BASE}/storage/<storagePath>?partNumber=<n>&uploadId=<id>` | 返回 `ETag` 响应头 |
| 合并分片 | `POST {BASE}/storage/<storagePath>?uploadId=<id>` | 请求体为 `application/xml` |
| 中止分片 | `DELETE {BASE}/storage/<storagePath>?uploadId=<id>` | 清理云端未合并碎片 |

### 3.3 下载加速与边缘缓存（`GET` / `HEAD {BASE}/storage/<storagePath>?exp=<unixSec>&sig=<hmacHex>`）

1. **客户端同步签名（无需网络请求，30 分钟窗口稳定）**：
   - 取当前 Unix 秒级时间戳 `nowSec`；
   - 计算窗口过期时间：`exp = ((nowSec / 1800) + 2) * 1800`（整数除法，保证 30～60 分钟有效，窗口内 URL 恒定以命中客户端本地缓存）；
   - 拼接待签串：`payload = "storage/" + storagePath + ":" + exp`；
   - 计算签名：`sig = hexLower(HMAC-SHA256(GUA_APP_TOKEN, payload))`；
   - 最终地址：`{BASE}/storage/<storagePath>?exp=<exp>&sig=<sig>`。
2. **服务端校验**：
   - 校验 `exp` 为合法整数且 `nowSec <= exp <= nowSec + 7200`；
   - 恒定时间校验 `sig`（或回退校验 `X-Gua-Token` Header）。
3. **两种服务端读取模式（环境变量 `GUA_STORAGE_READ_MODE`）**：
   - **`bypass`（默认，推荐）**：配合 ESA 函数路由「旁路模式（Bypass）」用于 `GET/HEAD {BASE}/storage/*`。验签通过返回 `200 OK`（空响应体），失败返回 `403 Forbidden`；通过后交由 ESA 原生边缘缓存（缓存规则忽略 `exp,sig` 参数）与同账号私有 OSS 原生回源，支持 500GB 大文件缓存、原生 `Range` 视频拖拽与低价 CDN 回源流量，且零大文件边缘函数 CPU 消耗。
   - **`proxy`（单函数兜底模式）**：未配置 ESA 私有 OSS 源站时可开启。验签通过后由边缘函数使用 `http://` 规范 Key 访问 ESA `Cache API`（非 Range 的 `<= 50MB` `200` 响应自动缓存），缓存未命中或 `Range` 请求签名回源 OSS 透传。
