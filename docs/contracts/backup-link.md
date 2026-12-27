# 备份链接客户端接口契约

本文档定义 cchouse 客户端与备份链接服务之间的 HTTP 接口契约，仅涵盖客户端可见的请求、响应、状态码、语义约束与链接格式。备份文件容器格式见 [单账号备份容器 `CCHBK01`](backup-container.md)。

## 1. 隐私与传输约束

- **只传密文**：上传与下载的载荷均是本机已加密的 `CCHBK01`（`.cchbackup`）文件。备份密码严禁出现在请求头、请求体、查询参数、路径或链接中。
- **按需联网与无状态会话**：客户端仅在用户显式点击「生成备份链接」「撤销链接」或粘贴链接点击「继续 / 继续下载」时经宿主机联网发起请求，无后台轮询。`URLSession` 必须使用 `.ephemeral` 配置：
  - 禁用 Cookie（`httpShouldSetCookies = false`，`httpCookieStorage = nil`）；
  - 禁用缓存（`urlCache = nil`）；
  - 禁用凭据存储（`urlCredentialStorage = nil`）；
  - 不附加任何设备、账号、安装实例或统计标识头，不附带额外查询参数。
- **HTTPS 与禁止一切重定向**：
  - 协议端点基址固定为 `https://backup.cchouse.app/api/v1/backup-links`。
  - **所有接口均禁止跟随重定向**：控制接口、同源载荷接口及 `upload_url` 在收到任何 `3xx` 响应时一律不跟随并直接判失败。
  - `upload_url` 允许指向其他 `https://` 来源，但必须满足：协议为 `https`、主机小写、无 userinfo、无 fragment、路径无 `.`/`..` 段、长度 ≤ 2048 字节。
  - 载荷下载路径固定为同源的 `https://backup.cchouse.app/api/v1/backup-links/<link_id>/payload`，不接受外域下载地址。
- **不引入账号体系**：所有写操作与下载续传仅通过高熵令牌（`revoke_token`、`download_token`）鉴权，不要求注册或登录任何云端账号。

## 2. 链接文本格式

公开给用户的备份链接格式固定为：

```text
https://cchouse.app/b/<link_id>
```

- `<link_id>`：由服务端生成的 URL 安全高熵随机字符串（至少 128 位熵），严格匹配 `^[A-Za-z0-9_-]{16,64}$`。
- 链接不含查询参数（`?`）、不含 fragment（`#`）、不含用户名或显式端口、不含密码。
- 客户端在恢复输入框中解析用户输入时：
  1. 去除首尾空白与换行；
  2. 以 `https://` 或 `http://`（不区分大小写）开头即按链接候选处理，否则按本地文件路径处理；
  3. 仅当协议为 `https`、规范化主机严格等于 `cchouse.app`、无 userinfo、无显式端口、无 query/fragment、且路径严格匹配 `/b/<link_id>`（无尾随斜杠或 `.`/`..` 段）时视为合法链接；
  4. 格式不合法时**不发起任何联网请求**，直接按「链接不完整或有误」报错。

## 3. 通用约定

- 控制接口请求体与响应体均为 UTF-8 JSON（`Content-Type: application/json; charset=utf-8`）。
- 所有时间字段均为 RFC 3339 UTC 格式（以 `Z` 结尾，秒精度，例如 `2026-12-19T10:30:00Z`）。
- 客户端不得硬编码链接有效天数、空闲超时时长或会话硬截止时长，全部以服务端响应字段为准。
- 错误响应统一使用以下 JSON 结构：

```json
{
  "error": {
    "code": "payload_too_large",
    "message": "Optional diagnostic message in English",
    "max_size_bytes": 536870912,
    "retry_after_seconds": 30
  }
}
```

  - `error.code` 为机器可读的稳定错误码（见 §8）；客户端始终按 HTTP 状态码 + `error.code` 映射本机定稿文案，不直接向用户展示 `error.message`。
  - `max_size_bytes` 仅在 `payload_too_large` 时返回（uint64）。
  - `retry_after_seconds` 仅在 `rate_limited` / `service_unavailable` 时可选返回（亦可通过 HTTP `Retry-After` 头表达）。

## 4. 上传与获取链接

上传分为三步：**创建上传会话 → 上传密文 → 幂等激活链接**。在激活完成之前，链接不对外生效。

### 4.1 创建上传会话

```http
POST /api/v1/backup-links HTTP/1.1
Host: backup.cchouse.app
Content-Type: application/json

{
  "size": 123731968,
  "sha256": "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
}
```

- `size`：本机已加密 `.cchbackup` 文件的精确字节数（uint64，≥ 1）。超限时直接返回 `413`（`payload_too_large` + `max_size_bytes`），避免客户端无效上传。
- `sha256`：密文文件的 64 位小写十六进制 SHA-256 摘要，服务端在激活时核验，并在下载认领时原样返回给下载端做全文件完整性校验。

**响应 `201 Created`**：

```json
{
  "link_id": "AbCdEfGhIjKlMnOpQrStUv",
  "upload_url": "https://backup.cchouse.app/api/v1/backup-links/AbCdEfGhIjKlMnOpQrStUv/upload?token=<upload_token>",
  "upload_method": "PUT",
  "upload_headers": {
    "Content-Type": "application/octet-stream"
  },
  "upload_chunk_size": 8388608,
  "upload_expires_at": "2026-12-12T11:00:00Z",
  "revoke_token": "<high-entropy opaque token>",
  "max_size_bytes": 536870912
}
```

- `upload_url`：本次上传的目标 `https://` 地址，须满足 §1 约束，且不跟随重定向。客户端将其视为不透明的完整 URL 原样用于 `PUT` 与 `GET` 断点查询，不拆解也不修改其路径或查询参数（如 `?token=<upload_token>`）。
- `upload_method`：固定为 `"PUT"`。
- `upload_headers`：可选的字符串键值映射；客户端**仅接受严格白名单内的头**（`Content-Type`、`Content-Length`、`Content-MD5`），值不得含 CR/LF，出现任何非白名单头一律拒绝请求。
- `upload_chunk_size`（必返，uint64）：单块上传字节上限，服务端保证范围为 `1048576`（1 MiB）至 `67108864`（64 MiB），默认 `8388608`（8 MiB）。缺失或越界按协议错误处理。
- `upload_expires_at`：本次上传会话截止时间；超时未激活则作废。
- `revoke_token`：用于激活本次上传与后续撤销该链接的高熵不透明令牌（至少 128 位熵）。
- `max_size_bytes`：服务端当前的单文件大小上限（uint64）。

### 4.2 分块上传密文

所有文件（包括仅有一块的小文件）统一走单一路径分块上传，每块携带精确的 `Content-Range`：

```http
PUT <upload_url> HTTP/1.1
Content-Type: application/octet-stream
Content-Length: 8388608
Content-Range: bytes 0-8388607/123731968

<CCHBK01 密文分块字节流>
```

- 每块长度须在 `1` 至 `upload_chunk_size` 字节之间，允许小于上限（例如最后一块或降速后的分块）。
- 收到 `200 OK`（返回 `{"uploaded_bytes": N}`）或 `204 No Content` 视为本块上传成功；收到任何 `3xx` 直接失败（不跟随重定向）。上传未激活前，链接不可被下载端访问。
- **断点查询**：客户端可向 `GET <upload_url>` 查询服务端已接收字节数（断点仅在本次上传操作内存活，不做跨次或跨进程恢复）：
  - `200 OK` 返回 `{"uploaded_bytes": N, "size": S, "upload_expires_at": "..."}`；`uploaded_bytes` 若小于客户端已确认偏移或大于 `size`，按协议错误处理；
  - `403` 或 `410` 为明确拒绝：终止本次上传并清掉暂存，报上传中断，原有效链接不动；
  - 任何 `3xx` 直接失败；
  - `5xx` 或网络错误：在本次上传内保留断点并自动重试；本次上传最终放弃后不保留断点。
- **超时、预算与服务端临时错误处理**：
  - 遇到 `524`、其他 `5xx`（含 `503` 及 `Retry-After`）、超时或断连时，先执行 `GET <upload_url>` 查断点再从服务端断点续传；同一块连续失败时块大小减半，下限为 `1 MiB`（`1048576` 字节）；若 `1 MiB` 仍无法上传，则按上传中断处理。
  - 上传总时长以 `upload_expires_at` 为硬截止（`Retry-After` 等待不得超过该截止时间），并受总失败次数预算约束；到达截止时间或预算耗尽即终止。
- **`409 Conflict` 分流**：
  - `upload_offset_mismatch`（附带 `uploaded_bytes`）：仅当 `uploaded_bytes` 不小于客户端已确认偏移且不超过 `size` 时对齐继续上传；否则按协议错误处理；
  - `upload_in_progress`：退避后通过 `GET <upload_url>` 查询断点再续传；
  - `upload_conflict`：不可修复终态，终止上传。
- **最终失败清理**：本次上传因预算耗尽、达到 `upload_expires_at`、明确拒绝、`upload_conflict` 或协议错误而最终放弃时，客户端使用本次会话的 `revoke_token` 尽力发送一次 `DELETE /api/v1/backup-links/<link_id>` 作废未激活链接（`DELETE` 失败不影响后续），清理上传暂存，不保留断点，并按上传中断处理。

### 4.3 幂等激活并替换旧链接

```http
POST /api/v1/backup-links/<link_id>/complete HTTP/1.1
Host: backup.cchouse.app
Authorization: Bearer <revoke_token>
Content-Type: application/json

{
  "replaces_revoke_token": "<optional old revoke_token>"
}
```

- `replaces_revoke_token`（可选）：同一账号原有有效链接的 `revoke_token`。服务端先校验新上传，校验通过后先让旧链接不可再读（包括终止其续传宽限期），再激活新链接；任何时刻新旧两条链接不会同时可读。若新上传校验失败或旧令牌不匹配（返回 `403 invalid_revoke_token`），旧链接不受影响、保持有效，客户端清除 `activation_pending` 并按上传中断处理。若服务端已撤销旧链接但激活尚未确认（返回 `5xx` 或响应丢失），客户端保留 `activation_pending` 并按本节幂等重放，直到返回 `200`。旧链接已使用且宽限期已结束、已过期或已撤销，不影响新链接激活。
- **严格幂等**：若激活已成功但响应在传输中丢失，客户端用相同的 `link_id`、`revoke_token` 与 `replaces_revoke_token` 重试本请求时，服务端必须返回与首次成功相同的 `200 OK` 响应体。

**响应 `200 OK`**：

```json
{
  "link_id": "AbCdEfGhIjKlMnOpQrStUv",
  "url": "https://cchouse.app/b/AbCdEfGhIjKlMnOpQrStUv",
  "size": 123731968,
  "expires_at": "2026-12-19T10:30:00Z",
  "max_downloads": 1
}
```

- `url` 必须符合 §2 格式且 `<link_id>` 与本次会话一致，否则客户端拒绝接受。
- `max_downloads` 固定为 `1`。
- 若上传不完整或摘要不符，返回 `400`（`upload_incomplete` / `checksum_mismatch`）；若上传会话已过期，返回 `410`（`upload_expired`）。

## 5. 下载、提前验密与断点续传

**核心约束**：

1. **「一次性」的单位是一次认领得到的下载会话**：并发互斥以「认领成功」为分界点。
2. **禁止无令牌读取载荷**：所有载荷读取请求（包括提前验密的首次 Range 预读）都必须携带有效的 `download_token`。无令牌或令牌无效的载荷请求一律返回 `403`（`invalid_download_token`）。
3. **一次性判定以服务端为准**：同一会话内，服务端一旦送出密文的最后一个字节（`end == size - 1`），立即将链接标记为 `used`，此后所有新的认领一律返回 `410`（`link_used`）。`used` 用于拒绝新认领；原会话在续传宽限期内（未超过空闲超时与会话硬截止，且未被确认完成或撤销）仍可用同一 `download_token` 继续 Range 续传。

下载流程分为三步：**幂等认领下载会话 → 同源带令牌 Range 预读验密与续传 → 可选幂等确认**。

### 5.1 幂等认领下载会话

```http
POST /api/v1/backup-links/<link_id>/download-session HTTP/1.1
Host: backup.cchouse.app
Content-Type: application/json

{
  "claim_id": "9f86d081884c7d659a2feaa0c55ad015"
}
```

- `claim_id`：由客户端在发起认领前生成的随机高熵标识（如 32 位小写十六进制，16–64 位 `[A-Za-z0-9_-]`），并提前持久化到本机断点状态文件。
- **幂等性与状态优先级**：
  - 链接一旦置为 `used`（已送出末字节或已确认完成），任何新的不同 `claim_id` 认领一律返回 `410`（`link_used`），**`410` 优先于 `409`**。
  - 在原会话仍有效（未撤销、未确认完成、未超时，含 `used` 后的原会话宽限期内）时，使用相同的 `link_id` 与 `claim_id` 重复认领必须保持幂等，返回同一个会话（`200 OK` 与同一个 `download_token`），避免回包丢失或重启后同机收到 `409`。
  - 并发互斥：在链接尚未 `used` 且已有活跃会话期间，不同 `claim_id` 认领返回 `409 Conflict`（`link_in_use`）。

**响应 `200 OK`**：

```json
{
  "download_token": "<high-entropy opaque token>",
  "size": 123731968,
  "etag": "\"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\"",
  "sha256": "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
  "expires_at": "2026-12-19T10:30:00Z",
  "session_idle_timeout_seconds": 1800,
  "session_hard_expires_at": "2026-12-12T20:30:00Z"
}
```

- `size`：密文总字节数（uint64）。
- `etag`：强 ETag（双引号包裹，不接受弱 ETag `W/`），用于后续 `If-Range` 校验。
- `sha256`：上传时声明的密文全文件 64 位小写十六进制 SHA-256，供客户端收齐全部字节后做完整性校验。
- `expires_at`：链接自身到期时间。
- `session_idle_timeout_seconds`（正整数，单位秒）：会话空闲超时。只要连接上仍有字节在持续传输，就不算空闲（按传输进展刷新计时）。
- `session_hard_expires_at`（RFC 3339 UTC）：会话硬截止时间（不超过 `expires_at`）。到达硬截止后，无论是否空闲，会话及续传宽限期一律终止，令牌不可再读。
- 若链接不存在返回 `404`（`link_not_found`）；若已被使用、已过期或已撤销返回 `410`（`link_used` / `link_expired` / `link_revoked`）。
- 若会话在**尚未送出最后一个字节**前因空闲超时或硬截止结束，服务端释放该会话；若已送出最后一个字节，链接已永久为 `used`，宽限期结束后链接不可再读，**绝不恢复为 `active`**。

### 5.2 同源带令牌 Range 预读验密与断点续传

载荷地址固定为同源路径 `https://backup.cchouse.app/api/v1/backup-links/<link_id>/payload`，禁止跟随重定向：

```http
GET /api/v1/backup-links/<link_id>/payload HTTP/1.1
Host: backup.cchouse.app
Authorization: Bearer <download_token>
Range: bytes=0-1114143
If-Range: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
```

- **必须返回 `206 Partial Content`**，包含：
  - `Content-Range: bytes <start>-<end>/<size>`（`<start>` 须等于请求偏移、`<size>` 须等于认领响应 `size`）；
  - 强 `ETag`（须与认领响应 `etag` 完全一致，拒绝弱 ETag `W/`）；
  - `Accept-Ranges: bytes`。
- **错误分流**：断网、超时、流提前结束、`429`、`5xx`、`206` 中途断开均视为临时错误，保留已落盘进度并进入「下载中断」态；仅当强 `ETag` 变化、`size` 不符、或 `206` 响应起点不等于请求偏移时，客户端才将偏移归零。
- **提前验密**：首轮请求 `Range: bytes=0-min(size-1, 1114143)`；若容器 `chunk_size > 1 MiB` 则追加一次 Range 补齐第 0 块。密码输错时，客户端复用本机已缓存字节重试，不重新认领也不重新下载。
- **续传放行**：在会话未超空闲超时、未达 `session_hard_expires_at`、且未被撤销或确认完成前，携带同一 `download_token` 的任意多次 `Range: bytes=<offset>-` 续传请求都必须放行（包括服务端已送出末字节将链接置为 `used` 后的宽限续传）。
- 收到 `complete-download` 或 `DELETE` 撤销后，宽限期**立即结束**，后续载荷请求返回 `410`。

### 5.3 可选幂等确认下载完成

客户端收齐全部 `size` 字节、校验全文件 `sha256` 一致并原子保存为本机完整副本后，发送可选幂等确认以提前结束宽限期：

```http
POST /api/v1/backup-links/<link_id>/complete-download HTTP/1.1
Host: backup.cchouse.app
Authorization: Bearer <download_token>
Content-Type: application/json

{}
```

- **响应 `204 No Content`**（幂等：重复提交或链接已不可读均视为成功）。
- 服务端收到后立即结束该会话的续传宽限期，该链接此后不可再读（任何请求返回 `410 link_used`）。
- 本机恢复完全不依赖此确认成功；即使确认因断线失败，本机完整副本仍照常用于解密恢复。
- 本机完整副本不自动过期。仅在用它完整恢复成功或用户在设置中确认删除后，核对目录和文件未变再删除。恢复后的清理、启动清扫和链接失效时的清理都保留另一份完整备份，包括以断点文件名保存的备份。目录里另有文件时，设置不列出该目录。下载记录属于其他链接，或只有非空断点却没有记录时，不联网，提示先移走。点「继续」续传本链接时，断点若大于记录大小或等长但摘要不符，会按下载损坏处理，清空后尝试重下。设置会列出这两类断点，删除前须确认。有备份正在下载或恢复时不能手动删除。恢复本地文件或其他链接、取消（含新环境正在创建或关闭时）、失败，以及跳过浏览器资料或备份节点时都保留，之后不联网也能用原链接和密码恢复。

## 6. 撤销链接

```http
DELETE /api/v1/backup-links/<link_id> HTTP/1.1
Host: backup.cchouse.app
Authorization: Bearer <revoke_token>
```

- **撤销后的读取边界**：撤销或替换成功后（`204 No Content`），新的 `/payload` 请求立即返回 `410`（`link_revoked`），续传宽限期随即终止。对于撤销发生时已经在传输中的响应流，服务端最多再输出到当前块结束，上界为 8 MiB 或 10 秒（以先到者为准），随后取消该传输流。
- **已使用不可撤销**：若该链接的最后一个字节已经送出（状态已为 `used`），服务端必须返回 `410 Gone` 且 `error.code = "link_used"`；客户端据此提示「这个链接已经被使用，无法撤销。」，不得显示「链接已撤销。」。
- 若链接已过期返回 `410`（`link_expired`），若已被撤销返回 `410`（`link_revoked`），若不存在返回 `404`（`link_not_found`），若令牌无效返回 `403`（`invalid_revoke_token`）。

## 7. 大小上限表达

- 客户端不硬编码服务端的上传大小上限。上传前与本地文件共用[导出与恢复上限](backup-container.md#导出与恢复上限)，超限不创建上传会话。
- 服务端通过两种方式向客户端表达上限：
  1. §4.1 创建上传会话成功时返回 `max_size_bytes`（uint64）；
  2. §4.1 提交的 `size` 超过上限时返回 HTTP `413 Payload Too Large` 且错误体包含 `code: "payload_too_large"` 与 `max_size_bytes`。

## 8. 错误码汇总

| HTTP 状态码 | `error.code` | 含义 | 客户端处理 |
| --- | --- | --- | --- |
| `400` | `invalid_request` | 请求参数格式错误 | 视为调用失败，提示重试 |
| `400` | `upload_incomplete` | 激活时密文尚未上传完整 | 按上传中断处理 |
| `400` | `checksum_mismatch` | 上传密文 SHA-256 与声明不符 | 按上传中断处理 |
| `403` | `invalid_revoke_token` | 撤销令牌、激活令牌或 `replaces_revoke_token` 无效/不匹配 | 撤销失败；激活时清除 `activation_pending`、保留原 `active` 并按上传中断处理 |
| `403` | `invalid_download_token` | 缺少或无效/已超时的下载会话令牌 | 丢弃失效令牌；**例外**：若本机状态含 `corrupt: true`（已损坏重下），直接提示「下载的备份已损坏，请在原设备上重新生成链接。」（优先于通用处理）；否则未收齐时尝试重新认领，若返回 `410` 按失效处理 |
| `404` | `link_not_found` | 链接 ID 不存在 | 若本机状态含 `corrupt: true`，提示「下载的备份已损坏，请在原设备上重新生成链接。」；否则恢复页报「链接不完整或有误，请重新复制。」 |
| `409` | `link_in_use` | 另一活跃下载会话正在进行（仅用于尚未 `used` 的链接；`used` 后新认领优先返回 `410`） | 恢复页报「这个链接正在其他设备上下载，请稍后再试。」 |
| `409` | `upload_offset_mismatch` | 分块上传起始偏移与服务端已接收字节数不一致（附带 `uploaded_bytes`） | 对齐到服务端返回的 `uploaded_bytes` 后继续上传 |
| `409` | `upload_in_progress` | 同一上传会话已有并发分块写入进行中 | 退避后通过 `GET upload_url` 查询断点再续传 |
| `409` | `upload_conflict` | 上传会话状态冲突，无法修复 | 停止上传，使用本次 `revoke_token` 尽力发送 `DELETE` 作废未激活链接，清理暂存，按上传中断处理 |
| `410` | `link_used` | 链接已被使用（已送出末字节或已确认；新认领 `410` 优先于 `409`） | **例外**：若本机状态含 `corrupt: true`，直接提示「下载的备份已损坏，请在原设备上重新生成链接。」；否则恢复页报「链接已被使用、已过期或已撤销，请在原设备上重新生成。」；撤销页报「这个链接已经被使用，无法撤销。」 |
| `410` | `link_expired` | 链接已过期 | 若本机状态含 `corrupt: true`，提示「下载的备份已损坏，请在原设备上重新生成链接。」；否则恢复页报「链接已被使用、已过期或已撤销，请在原设备上重新生成。」；清理未完成断点 |
| `410` | `link_revoked` | 链接已被撤销 | 若本机状态含 `corrupt: true`，提示「下载的备份已损坏，请在原设备上重新生成链接。」；否则恢复页报「链接已被使用、已过期或已撤销，请在原设备上重新生成。」；撤销页视为已撤销 |
| `410` | `upload_expired` | 上传会话已超时 | 按上传中断处理 |
| `413` | `payload_too_large` | 备份文件超过 `max_size_bytes` 上限 | 导出失败，提示「备份有 X GB，超过 Y GB 的上限，请改为保存到本机。」 |
| `416` | `range_not_satisfiable` | Range 偏移越界或与文件大小不符 | 重置未完成断点偏移为 0，提示重试 |
| `429` | `rate_limited` | 触发服务端频率限制 | 导出或认领阶段提示「暂时连不上备份服务，请稍后再试。」；正式下载阶段进入下载中断态保留断点 |
| `5xx` | `service_unavailable` / 其他 | 服务端暂时不可用 | 同上 |
