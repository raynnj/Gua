# Gua ESA 边缘函数后端（`edge/`）

面向阿里云 **ESA（边缘安全加速）边缘函数** 的零依赖 ESM 后端，负责保管全部阿里云永久密钥、签发短期 ARTC/直播凭证、代理 OSS 流式上传以及对私有 OSS 下载做边缘旁路鉴权/缓存加速。

---

## 1. ESA 函数变量配置清单

在 ESA 控制台进入该函数的 **构建信息 → 函数变量**，按生产环境录入以下变量（敏感项务必勾选 **「加密存储」**，修改后需重新发布版本生效）：

| 变量名 | 加密存储 | 必填 | 说明 |
| :--- | :---: | :---: | :--- |
| `GUA_APP_TOKEN` | 是 | **必填** | 自定义高熵共享口令（例如 `openssl rand -hex 24`），与客户端 `GUA_APP_TOKEN` 一致 |
| `GUA_BASE_PATH` | 否 | 可选 | 挂载路径前缀，默认 `/gua`（适配 `https://app.example.com/gua`；根域名挂载填 `/` 或留空） |
| `GUA_ARTC_APP_ID` | 否 | 语音必填 | 阿里云 ARTC `AppId` |
| `GUA_ARTC_APP_KEY` | 是 | 语音必填 | 阿里云 ARTC `AppKey` |
| `GUA_LIVE_PUSH_DOMAIN` | 否 | 直播必填 | 视频直播推流域名（如 `push.example.com`） |
| `GUA_LIVE_PLAY_DOMAIN` | 否 | 直播必填 | 视频直播播流域名（如 `play.example.com`） |
| `GUA_LIVE_APP_NAME` | 否 | 可选 | 直播 AppName，默认 `gua` |
| `GUA_LIVE_AUTH_KEY` | 是 | 直播必填 | 视频直播 A 类鉴权 `AuthKey` |
| `GUA_OSS_ENDPOINT` | 否 | 附件必填 | OSS Endpoint（如 `https://oss-cn-shanghai.aliyuncs.com`） |
| `GUA_OSS_BUCKET` | 否 | 附件必填 | 私有 OSS Bucket 名称 |
| `GUA_OSS_ACCESS_KEY_ID` | 是 | 附件必填 | 仅授权目标 Bucket 的子账号 `AccessKeyId` |
| `GUA_OSS_ACCESS_KEY_SECRET` | 是 | 附件必填 | 对应 `AccessKeySecret` |
| `GUA_OSS_KEY_PREFIX` | 否 | 可选 | OSS 对象键前缀，默认 `gua/storage/`（与 `/gua/storage/*` 1:1 对齐，免配 URL 重写） |
| `GUA_STORAGE_READ_MODE` | 否 | 可选 | 读取模式：`bypass`（默认，配合 ESA 旁路模式 + 原生私有 OSS 回源）或 `proxy`（单函数内嵌 Cache API 回源） |
| `GUA_EDGE_KV_NAMESPACE` | 否 | 可选 | 如需用 EdgeKV 热覆盖非敏感配置，填写命名空间名；留空则零 KV 依赖运行 |
| `GUA_EDGE_KV_CONFIG_KEY` | 否 | 可选 | EdgeKV 配置键名，默认 `runtime_config` |

### 可选 EdgeKV JSON 结构（仅放非敏感配置）

```json
{
  "livePushDomain": "push.example.com",
  "livePlayDomain": "play.example.com",
  "liveAppName": "gua",
  "ossEndpoint": "https://oss-cn-shanghai.aliyuncs.com",
  "ossBucket": "your-private-bucket",
  "storageReadMode": "bypass",
  "features": {
    "artc": true,
    "live": true,
    "oss": true
  }
}
```

---

## 2. 推荐 ESA 路由配置（同域名子路径分流，例如 `app.example.com/gua`）

### 步骤 A：站点 DNS 与私有 OSS 回源
1. 在 ESA 站点（如 `app.example.com`）的 **DNS → 记录** 中，将记录指向你的私有 OSS Bucket，开启 **代理加速** 与 **私有访问（同账号 STS 自动授权）**（若 `app.example.com` 还要给其他业务用，可在 **规则 → 回源规则** 中仅对路径前缀 `/gua/storage/` 切至 OSS 源站）。
2. **重要安全规则**：在 **安全防护 → 自定义规则（WAF）** 中添加拦截规则——禁止外网直接访问同 Bucket 内非 `/gua/storage/` 的敏感路径（如 `/downloads/` 或根目录 `/`），防止开启私有 Bucket 回源后暴露其他目录。

### 步骤 B：函数路由（3 条自定义条件规则）
在函数 **域名 → 路由** 中添加以下 3 条规则：

1. **凭证接口（普通模式）**：
   - 条件：`主机名 == app.example.com` 且 `URI 路径前缀 == /gua/api/`
   - 模式：普通模式
2. **附件上传代理（普通模式）**：
   - 条件：`主机名 == app.example.com` 且 `URI 路径前缀 == /gua/storage/` 且 `请求方法 属于 [PUT, POST, DELETE]`
   - 模式：普通模式（单文件 `< 10MB` 与 5MB 分片流式转发，远低于 ESA 300MB 单请求上限）
3. **附件下载旁路鉴权（旁路模式 Bypass）**：
   - 条件：`主机名 == app.example.com` 且 `URI 路径前缀 == /gua/storage/` 且 `请求方法 属于 [GET, HEAD]`
   - 模式：**开启旁路模式**（边缘函数仅验 `?exp=&sig=` 返回 `200`/`403`，零大文件 CPU 消耗；放行后走 ESA 原生边缘缓存与私有 OSS 低价回源）

### 步骤 C：缓存规则（强烈建议）
在 **缓存 → 缓存规则** 中对 `URI 路径前缀 == /gua/storage/` 配置：
- 缓存键（Cache Key）：**忽略查询参数 `exp`、`sig`**（让同房间多名好友及不同 30 分钟签名窗口命中同一份边缘缓存）；
- 边缘缓存 TTL：7 天（与 OSS `gua/storage/` 7 天自动清理生命周期对齐）。

> **提示**：如果你不想配置私有 OSS 回源，只需把第 3 条路由也改为普通模式并将 `GUA_STORAGE_READ_MODE` 设为 `proxy`，边缘函数会自动使用 ESA 内置 `Cache API` 回源缓存。

---

## 3. 本地单元测试

```bash
cd edge
npm test
```
