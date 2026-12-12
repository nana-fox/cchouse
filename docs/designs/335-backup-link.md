# #335 · 备份链接（导出生成链接，其他设备粘贴恢复）

档位 T3（涉及凭据存储、宿主按需联网、备份恢复状态机与隐私边界）。接口契约见 [备份链接客户端接口契约](../contracts/backup-link.md)；备份容器格式沿用 [单账号备份容器 `CCHBK01`](../contracts/backup-container.md)。

> 前置依赖：实现阶段须等待 #334（用语统一：「口令 → 密码」「代理 → 网络」）合并后再开工，避免在 `BackupSheets.swift` 与 `BackupSheetSpec.swift` 产生文案冲突。

## 1. 解决什么

现有「导出账号备份」只能将 `.cchbackup` 保存到本机文件。用户在多台 Mac 之间或重装后恢复带 Claude Code / Chromium 登录态的账号时，备份文件通常在数十到数百 MB，只能自行借助网盘、聊天工具或 U 盘中转，传完后密文仍残留在第三方中转处。

本功能在现有导出弹窗中增加第二个去处「生成备份链接」，将本机已加密的 `.cchbackup` 上传并换取一条一次性链接；在另一台设备的「恢复账号」弹窗中，同一个输入框既可粘贴链接，也可选择或拖入本地文件，恢复预览与后续流程完全不变。

### 必答题：这个功能该不该存在？范围还能不能再小？

- **该存在**：跨设备恢复单个完整账号是高频刚需，而手动搬运数百 MB 加密文件并事后清理中转渠道的摩擦很高。把「加密 → 临时中转 → 恢复 → 阅后即焚」收口为一条只传密文、不引入账号体系的一次性链接，在不触碰任何隐私底线的前提下显著降低跨设备恢复成本。
- **范围已经接近最小可用集，以下能力明确不做**：
  - 不做 URL Scheme 唤起 App；
  - 不做「我的链接」历史列表（每账号同时仅保留一个有效链接，仅在成功页提供「撤销链接」）；
  - 不做用户自定义第三方存储配置（自存文件已有「保存到本机…」与「选择文件…」）；
  - 不做云端账号或跨设备同步；
  - 不改 `CCHBK01` 容器格式，也不改新建账号、账号菜单、欢迎页、恢复预览和完成页；
  - 不做**上传端**断点续传：导出端本机已有完整数据且随时可改点「保存到本机…」，上传中断直接回退到导出失败页重试即可；
  - 不设单独的元数据查询接口：认领下载会话时一并返回 `size`、`etag`、`sha256` 与超时参数。
- **不能再砍的两项**：
  - **提前验证密码**：没有它，用户在百 MB 备份上输错一次密码就会白等下载。`CCHBK01` 本身就是 1 MiB 分块 AEAD，在 `BackupContainer` 上补一个首块校验函数成本很低。
  - **下载端断点续传与本机完整副本**：一次性链接配合百 MB 文件，必须保证断线/关弹窗/重启后可续传，且下载完成后在恢复成功前绝不丢失这份已消耗链接的密文副本。

## 2. 改法

### 2.1 联网与隐私边界

参照 [扩展契约 §4.1](../contracts/plugin.md#41-索引来源) 的宿主按需联网规范：

- 仅在用户显式点击「生成备份链接」「撤销链接」或粘贴链接点击「继续 / 继续下载」时经 Mac 本机联网，无任何后台轮询或自动上传。
- 客户端模块 `BackupLinkClient` 使用独立的 `URLSessionConfiguration.ephemeral`：
  - `httpShouldSetCookies = false`、`httpCookieStorage = nil`；
  - `urlCache = nil`、`urlCredentialStorage = nil`；
  - `requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData`；
  - 不附加设备 ID、账号名、版本统计等任何标识头或查询参数。
- **禁止一切重定向**：控制接口、同源载荷接口及 `upload_url` 一律禁止跟随重定向（`willPerformHTTPRedirection` 返回 `nil` 并判失败）。`upload_url` 允许指向其他 `https://` 来源（须无 userinfo、无 fragment、路径无 `.`/`..`、长度 ≤ 2048 字节），`upload_headers` 仅接受白名单内的头（`Content-Type`、`Content-Length`、`Content-MD5`）。载荷下载路径固定为同源 `/api/v1/backup-links/<link_id>/payload`。
- 密码严格留在宿主机内存中；链接页上的链接和随机密码仅通过按钮复制，均走 `BackupPassphraseClipboard` 私有标记路径（不同步到客机；60 秒自动清理的前提是进程仍然存活，且剪贴板的私有标记与 `changeCount` 均未变化，外部剪贴板历史管理器不保证被清除）。密码**绝不**进入请求体、请求头、URL、日志、暂存文件或撤销凭据文件。
- **错误与日志脱敏**：新增的联网错误在日志和诊断包中仅记录有限的本机类别码（如 `unreachable`、`timeout`、`tls_error`、`http_status(code)`、`redirect_rejected`、`protocol_violation`、`corrupt_download`），严禁将完整 URL、`link_id`、令牌或底层 `URLError` 原文写入日志或诊断包。
- 公开链接路径统一为 `https://cchouse.app/b/<link_id>`（`<link_id>` 为 16–64 位 URL 安全高熵随机串）。
- 测试钩子：与 `BaseSetup` 一致，仅在 `#if DEBUG` 下提供实例级 `allowsLoopbackHTTPForTesting` + 可注入基址，供本地 `127.0.0.1` 替身服务做真实 `URLSession` 端到端测试；`scripts/check-release-test-hooks.sh` 保证 Release 二进制不含任何测试符号。

### 2.2 威胁模型（现状说明）

- **离线密码猜测面**：任何拿到备份链接的人在认领下载会话后，都可以取回文件头（含盐值与 PBKDF2 迭代次数）和第 0 块加密数据，进而在本机对备份密码执行离线字典或暴力猜测。加密强度完全取决于密码本身的熵，不依赖服务端保密。
- **现有缓解手段**：
  1. 导出表单默认提供高熵随机密码（120 位熵，6 组 Crockford Base32）；
  2. 自设密码强制不少于 8 个字符，并配合 `PBKDF2-HMAC-SHA256`（600,000 次迭代）提高单次猜测代价；
  3. 链接严格一次性且具有短时效，先认领的一方立即占住链接，若发生泄露，原主打开链接时会立即看到已失效或正在其他设备上下载，从而察觉异常。
- 本节仅作设计侧现状陈述，不在界面上追加额外安全说教文案。

### 2.3 提前验证密码的精确字节范围

依据 `CCHBK01` 容器规范（[backup-container.md](../contracts/backup-container.md) 与 `BackupContainer.swift`）：

| 段 | 字节偏移 | 长度 | 说明 |
| --- | --- | --- | --- |
| 魔数 `CCHBK01\0` | `0 ... 7` | `8` | 固定魔数 |
| 头部长度 `headerLen` | `8 ... 11` | `4`（大端 UInt32） | 合法范围 `1 ... 65,536` |
| JSON 头部 `headerData` | `12 ... (12 + headerLen - 1)` | `headerLen` | 含 `format_version`、`kdf`、`cipher`、`chunk_size` |
| 第 0 块明文长度 `plainLen` | `H ... (H + 3)` | `4`（大端 UInt32） | `H = 12 + headerLen`，合法范围 `0 ... chunk_size` |
| 第 0 块密文 | `(H + 4) ... (H + 4 + plainLen - 1)` | `plainLen` | AES-256-GCM 密文 |
| 第 0 块认证标签 | `(H + 4 + plainLen) ... (H + 4 + plainLen + 15)` | `16` | GCM Tag |

记第 0 块总长为 `F0 = 4 + plainLen + 16 = plainLen + 20`，第 0 块末字节闭区间偏移为 `E0 = 12 + headerLen + plainLen + 19`。

**客户端带令牌预读与验密步骤**：

1. **启动与打开链接时的严格处理顺序**：计算 `sha256(link_id)` 前 16 位十六进制，定位 `run/backup-link-dl-<hash>/`：
   - **第一步（先核对本机完整文件）**：先检查是否存在已改名的完整副本 `payload.cchbackup`，或 `fstat` 实际长度等于 `size` 的 `payload.cchbackup.part`；若有，立即用 `state.json` 中持久化的 `sha256` 校验，校验通过即原子转为完整副本并从 `state.json` 中删除 `download_token`。命中完整副本后**不发起任何联网请求**，直接在本机解密校验密码与进入预览。
   - **第二步（再处理会话过期与联网）**：若仅有 `state.json` 但尚无 `.part`，按 0 字节重建 `.part`（`0600`）；若 `.part` 实际长度 `> size`，直接视为损坏（写入 `corrupt: true` 并截断 `.part`）；若 `state.json` 含 `corrupt: true`，见 §2.4 损坏状态优先规则；若已有未过期 `download_token`，直接以 `.part` 的 `fstat` 实际长度作为续传偏移复用；若仅有已持久化的 `claim_id`（上次认领回包丢失），用同一 `claim_id` 幂等重试认领。
2. **幂等认领下载会话（所有载荷读取前必经）**：
   - 认领前先生成随机 `claim_id` 并原子写入 `state.json`。
   - 调用 `POST /api/v1/backup-links/<link_id>/download-session`（携带 `claim_id`），获得 `download_token`、`size`、`etag`、`sha256`、`expires_at`、`session_idle_timeout_seconds` 与 `session_hard_expires_at`。
   - 若 `size` 超出本地允许范围或小于最小合法容器长度（`33` 字节），直接报错。
   - 拿到 `download_token` 后原子更新 `state.json`；**仅当本地尚无断点文件时**才创建并 `fsync` 0 字节 `payload.cchbackup.part`（`0600`）；若重新认领到同一版本（`etag` 与 `sha256` 相同）且本地已有断点，**绝不覆盖**已有 `.part`。
3. **同源带令牌首轮 Range 预读**：
   - 计算 `probeEnd = min(size - 1, 1_114_143)`，携带 `Authorization: Bearer <download_token>` 与 `If-Range: <etag>` 请求同源 `/api/v1/backup-links/<link_id>/payload` 的 `Range: bytes=0-<probeEnd>`。
   - 常量 `1_114_144 = 8 + 4 + 65_536 + 4 + 1_048_576 + 16`（约 **1.0625 MiB**）。对当前导出器（默认 `chunk_size = 1 MiB`）的所有备份，无论 JSON 头部多长（直到 64 KiB 上限），**一次 Range 请求即可取齐完整头部与第 0 块**，实际下载量严格 `< 1.07 MiB`（满足 `< 2 MiB` 验收门槛）。
   - 校验响应状态必须为 `206 Partial Content`，按 §2.4 错误分流规则处理异常。
4. **整文件在首轮已收齐时的优先级**：
   - 若本轮（或后续任意一轮）写入后 `.part` 的 `fstat` 实际长度等于 `size`，立即执行全文件 `sha256` 校验：
     - **摘要不一致**：在 `state.json` 写入 `corrupt: true` 并截断 `.part`（保留同一会话 `download_token`），报定稿文案「下载的备份已损坏，请重新下载。」；下次点「继续」用同一令牌从 0 重下，若此时令牌失效或链接不可读则提示「下载的备份已损坏，请在原设备上重新生成链接。」（绝不报成「密码不正确」）。
     - **摘要一致**：原子改名为本机完整副本 `payload.cchbackup`（`0600`），从 `state.json` 中删除 `download_token`，可选调用幂等 `POST /complete-download` 提前结束宽限期，随后直接在本地校验密码与解密。此后无论密码输错重试还是令牌过期，均直接走本机完整副本，不再发送任何越过文件末尾的 Range 请求。
5. **兼容更大 `chunk_size`（可选二轮 Range）**：
   - 解析魔数、`headerLen`、JSON 头部与第 0 块 `plainLen` 后，计算出精确的 `E0`。
   - 若 `header.chunkSize > 1 MiB` 导致 `E0 > probeEnd`（最多至 `4 MiB + 64 KiB + 32 B`），携带同一 `download_token` 补发一次 `Range: bytes=<probeEnd + 1>-<E0>`（此为兼容逻辑，不纳入 1 MiB 导出器的 `< 2 MiB` 验收门槛）；若 `E0 + 1 > size`，直接判格式损坏。
6. **严格确定 `isFinal` 并认证第 0 块**：
   - `CCHBK01` 将 `isFinal` 编入第 0 块 AAD（`headerHash || uint64_be(0) || uint8(isFinal ? 1 : 0)`）。
   - 比较 `UInt64(E0 + 1) == size` 即可确定 `isFinal`，同时执行与 `BackupContainer.open` 相同的帧长检查（`isFinal` 时 `plainLen < header.chunkSize`，否则 `plainLen == header.chunkSize`）。
   - 在 `BackupContainer` 新增公开方法 `verifyPassphrase(prefixData:totalFileSize:passphrase:)` 认证第 0 块；失败报 `corruptOrWrongPassphrase`（界面提示「密码不正确」）。
   - 若密码错误且文件尚未收齐：保留已 `fsync` 的 `.part` 与 `download_token`，用户改密码重试时直接从本机 `.part` 复验，**不重新认领会话，也不重新下载**。

### 2.4 断点续传、完整性与「一次性」语义的配合

1. **「一次性」的单位是一次认领得到的下载会话**：
   - 并发互斥以「认领成功」为分界点；同一次有效认领（同 `claim_id`）重复请求保持幂等；链接尚未 `used` 时，不同 `claim_id` 并发认领返回 `409 link_in_use`。
   - 所有载荷读取（含预读）都必须携带 `download_token`。
   - 一次会话内，服务端一旦送出密文的最后一个字节，立即将链接标记为 `used`；**`used` 之后的新认领一律返回 `410 link_used`，`410` 优先于 `409`**。
   - `used` 后，原会话的同一个 `download_token` 在续传宽限期内（未超过按传输进展刷新的空闲超时 `session_idle_timeout_seconds`，且未到达硬截止 `session_hard_expires_at`）仍可继续 Range 续传；一旦收到 `complete-download` 或 `DELETE` 撤销，宽限期立即终止，之后不可再读。
2. **进度事实源与断点错误分流**：
   - **进度以 `.part` 实际文件长度为准**：`state.json` **不再记录 `received_bytes`**，只保存 `link_id`、`claim_id`、`download_token`（转成完整副本后删除）、`size`、`sha256`、`etag`、会话期限及可选 `corrupt` 标记。续传偏移一律取 `.part` 经 `fstat` 得到的实际长度；实际长度 `> size` 时视为损坏；写入过程中崩溃导致的尾部脏数据由全文件 `sha256` 摘要兜底，按损坏处理。下载文件权限一律 `0600`。
   - **① 临时错误保留进度**：断网、超时、流提前结束、`429`、`5xx`、`206` 中途断开均保留 `.part` 已有进度，进入「下载中断」态。**只有以下三种情况才将偏移归零**（截断 `.part`）：强 `ETag` 变了、`size` 对不上、或 `206` 的起点（`Content-Range` 的 `<start>`）不等于请求的偏移。重新认领到同一版本（`etag` 与 `sha256` 相同）时，**不得覆盖**已有断点。
   - **② 损坏状态优先**：全文件 `sha256` 摘要校验失败后，立即在 `state.json` 写入 `corrupt: true` 并截断 `.part`（保留同一 `download_token`），提示「下载的备份已损坏，请重新下载。」；下次点「继续」时用同一令牌从 0 重新下载；若该令牌失效（`403`）或链接不可读（`410`/`404`），直接提示「下载的备份已损坏，请在原设备上重新生成链接。」——**该规则优先于通用的 `403`/`410` 处理**。校验通过后清除 `corrupt`、原子转为本机完整副本并删除 `download_token`，再发可选的幂等 `complete-download`。
   - **磁盘写满**：写 `.part` 遇 `ENOSPC` / `NSFileWriteOutOfSpaceError` 时保留当前 `.part` 断点与令牌，使用现有磁盘空间不足文案提示，不删断点。

### 2.5 撤销凭据、原子替换与删除事务

- **存放路径**：`$CCHOUSE_HOME/secrets/backup-links/<account-id>.json`。
  - 目录 `0700`（`isExcludedFromBackup = true`），文件 `0600` 原子写，写入前执行 `AccountStore.ensureLayout()` 与 `requireWritesOpen()`。
  - 保持 `layout-version = 3` 不变，绝不存储备份密码。
- **内容结构（`version: 1`）**：
  - `account_instance_uuid`（或账号代次）：供删号事务按实例/代次比对归属；
  - `active`：`{ link_id, url, revoke_token, created_at, expires_at }`（可选）；
  - `activation_pending`：`{ link_id, revoke_token, replaces_revoke_token?, upload_expires_at }`（可选，在发出 `POST /complete` 之前原子写入）。
- **幂等激活、防取消错账与服务端原子替换旧链接**：
  1. PUT 上传完成后、**发出 `POST /complete` 之前**，先原子写入 `activation_pending`（携带本次 `link_id`、`revoke_token`、可选旧链接 `replaces_revoke_token`、`upload_expires_at`）。
  2. 调用 `POST /api/v1/backup-links/<link_id>/complete`，服务端在激活新链接的同时原子撤销旧链接；若激活失败，旧链接不受影响继续保留。
  3. **`complete` 一旦发出，不得再当作普通取消**：发出后用户点「取消」仅关闭界面，**绝不清理 `activation_pending`**；界面**不得报「未生成」**（若用户重新打开时尚未核实，按「上传中断」的文案处理，重试时先做核实）。
  4. 在核实完成之前，**禁止覆盖 `activation_pending`，也禁止按 `upload_expires_at` 清掉它**。
  5. 下一次该账号的**任何显式联网操作（生成或撤销）之前**，必须先用原参数幂等重放 `POST /complete` 核实结果并据此更新 `active`（核实成功则晋升为 `active` 并清除 `activation_pending`；核实明确返回未激活/上传失败如 `400 upload_incomplete` / `checksum_mismatch` / `410 upload_expired` 才清除 `activation_pending`，保留原 `active`）。
  6. 若 PUT 阶段（尚未发出 `complete`）被用户取消或失败，直接清理 `backup-link-up-*`，不写入 `activation_pending`，保留原有 `active`。
- **撤销与清理时机**：
  1. 用户在「备份链接已生成」页点击「撤销链接」：
     - 收到 `204` 或 `410 link_revoked`：显示「链接已撤销。」，清空 `active` 并删除空凭据文件；
     - 收到 `410 link_used`：显示「这个链接已经被使用，无法撤销。」（**绝不**显示「链接已撤销。」），清空 `active` 并删除空凭据文件；
     - 收到 `410 link_expired` / `404`：提示链接已过期或失效，清空 `active` 并删除空凭据文件；
     - 断线或 `5xx`：提示「撤销失败，请连上网后再试。」，保留 `active` 与「撤销链接」按钮可重试。
  2. 条目 `now >= expires_at`：App 启动清扫或下次读取时清理过期项，无剩余项则删除文件。
  3. **账号删除**：纳入现有 `AccountStore` 账号删除事务，按 `account_instance_uuid`（或账号代次）比对后删除对应凭据文件，不按账号名盲删，且删号绝不联网。

### 2.6 导出上传暂存与本机完整副本生命周期

- **导出上传暂存（仅宿主可访问）**：
  - 新增 `$CCHOUSE_HOME/run/backup-link-up-<uuid>/`（`0700`，`isExcludedFromBackup = true`），绝不挂载给客机，避免客机在上传前篡改密文（绝不复用可写挂载给客机的 `backup-stage-export-*`）。
  - 加密产出的待上传 `archive.cchbackup`（`0600`）写在此目录；上传成功、失败或取消后在 `defer` 中立即删除，App 启动清扫同步清扫全部残留 `run/backup-link-up-*`。
- **恢复下载暂存与本机完整副本**：
  - 目录：`$CCHOUSE_HOME/run/backup-link-dl-<sha256(link_id) 前 16 位十六进制>/`（`0700`，`isExcludedFromBackup = true`），独立于解密明文暂存 `run/backup-stage-restore-<uuid>/`。
  - 两种状态、不同清理规则：
    1. **未完成断点（`payload.cchbackup.part` + `state.json`，均为 `0600`）**：
       - 关闭弹窗或重启 App **不删除**；
       - 启动清扫时必须先按 §2.3 第一步检查长度等于 `size` 的 `.part` 能否通过 `sha256` 校验晋升为完整副本；之后再清理已超过 `expires_at` 或 `state.json` 损坏的未完成目录；
       - 服务端返回 `410` / `404` 时删除未完成断点（若 `corrupt: true` 则按损坏优先文案提示后再清理）。
    2. **本机完整副本（`payload.cchbackup`，权限 `0600`，已收齐且 `sha256` 校验通过，已删除 `download_token`）**：
       - **不做任何按天数的启动清扫**；
       - **仅在以下两种情况下删除**：
         1. 本份副本恢复成功（进入 `.ready`）；
         2. 用户在恢复页明确换成另一个来源后，又恢复成功（恢复成功后顺带清理旧的完整副本）；
       - 建号未完成（`.createdIncomplete`）、恢复失败、预览返回、关闭弹窗、App 重启、切换输入（尚未完成新恢复前）**均必须保留**，再次粘贴同一链接时零联网直接复用，确保「删号后重新恢复」指引完整可用。

### 2.7 UI 与状态机改动（按定稿交互）

UI 与文案全部按 Issue #335 与审稿定稿实施，不重设视觉布局：

1. **导出表单（`ExportBackupSheet` / `ExportSheetSpec`）**：
   - 底栏改为「取消 | 生成备份链接 | 保存到本机…」；主按钮保持「保存到本机…」（`.ccPrimary`，绑定回车），**按回车绝不触发上传**。
   - 表单阶段不显示已有链接提示。
   - 新增「上传中」阶段（扩展 `ExportBackupSheet.Phase.working` 携带目标类型 `.file / .link`）：显示打包/加密/上传进度，底部附提示「上传的是加密后的文件，没有密码无法打开。」。
   - 新增 `ExportBackupSheet.Phase.linkCreated(BackupLinkReceipt, randomPassword: String?)`：
     - **链接与随机密码均显示为不可选中的文本**，只能通过各自的「复制」按钮复制；**两个复制按钮均走 `BackupPassphraseClipboard` 私有标记路径**（不同步到客机；60 秒自动清理前提为进程存活且私有标记与 `changeCount` 未变，外部剪贴板历史不保证清除）；
     - 展示「只能使用一次，<到期日>前有效。」（到期日按本机地区格式化服务端 `expires_at`）；
     - 若密码为随机生成，显示琥珀色提示「关闭后将无法再查看密码，请先保存。」；
     - 展示指引「在其他设备的 cchouse 中选择「从备份恢复」，粘贴链接并输入密码。」；
     - 底栏左侧「撤销链接」，右侧主按钮沿用现有导出完成页文案「完成」。
2. **恢复选择页与下载页（`RestoreBackupSheet` / `RestoreFlow` / `RestoreSheetSpec`）**：
   - 原灰色文件条替换为单一「备份」输入框（占位「粘贴备份链接，或选择备份文件」），右侧保留「选择文件…」，输入框区域支持拖入 `.cchbackup` 文件。密码框占位改为「输入备份时设置的密码」。
   - 输入框下方与密码框下方支持行内红色错误文案。
   - `RestoreFlow.Phase` 新增 `.verifyingLink`、`.downloading(receivedBytes:totalBytes:)`（底部显示「密码正确。中途断开也能接着下载。」）和 `.downloadInterrupted(receivedBytes:totalBytes:)`（显示「下载中断，已下载 X MB / Y MB。连上网后点「继续下载」，不用从头开始。」，底栏「取消」+ 主按钮「继续下载」）。
   - 下载完成并通过全文件 `sha256` 校验后，复用现有 `AccountBackupCoordinator.inspectBackup` 进入 `.preview`，后续页面不变。

## 3. 不改什么

- 不改 `CCHBK01` 容器格式、TLV 标签、KDF/AEAD 参数与客机白名单脚本。
- 不改新建账号弹窗、账号菜单、欢迎页、恢复预览页、网络探活逻辑、恢复完成页。
- 不改导出表单中随机密码可选中的既有行为。
- 不改 `layout-version`（保持为 `3`），不改 `config.json` 结构，不改代理凭据和扩展令牌存储路径。
- 不改客机网络隔离架构：备份链接的上传和下载全部在宿主机完成，绝不经过客机或账号网络，也不影响运行中账号的 `libcch_gateway.a` 隔离底线。
- 不改开源底线说明（无云端账号、无遥测）。

## 4. 怎么出错（失败路径与定稿文案对照）

| 失败场景 | 触发条件 | 所在界面与交互 | 定稿文案 |
| --- | --- | --- | --- |
| **密码不正确** | 第 0 块 AES-GCM 认证失败（`corruptOrWrongPassphrase`），或本机完整副本解密失败 | 恢复选择页，密码框下方行内红色错误；保留已预读字节或本机完整副本，重试不重新认领也不重下 | `密码不正确` |
| **链接不完整** | 链接格式校验不通过（非 `https://cchouse.app/b/<id>`、截断、含多余字符），或认领返回 `404 link_not_found` | 恢复选择页，备份输入框下方行内红色错误；格式错误时不发请求 | `链接不完整或有误，请重新复制。` |
| **链接已使用或已过期** | 认领或续传返回 `410`（`link_used` / `link_expired` / `link_revoked`） | 恢复选择页，备份输入框下方行内红色错误；清理未完成断点（**不删**已存在的本机完整副本） | `链接已被使用或已过期，请在原设备上重新生成。` |
| **链接正在其他设备上下载** | 认领返回 `409`（`link_in_use`） | 恢复选择页，备份输入框下方行内红色错误 | `这个链接正在其他设备上下载，请稍后再试。` |
| **下载中断** | 正式下载阶段（持有 `download_token`）遇断网、超时、流提前结束、`429`、`5xx`、`206` 中途断开 | 恢复页进入「下载中断」态；保留 `.part` 已有进度与 `download_token`（跨关弹窗与重启保留），底栏「取消」+ 主按钮「继续下载」 | `下载中断，已下载 X MB / Y MB。连上网后点「继续下载」，不用从头开始。` |
| **下载的备份已损坏** | 收齐全部 `size` 字节后全文件 SHA-256 不一致，或 `.part` 实际长度 `> size` | 写入 `corrupt: true` 并截断 `.part`（保留同一 `download_token`），恢复选择页行内红色错误；点「继续」用同一令牌从 0 重下；若令牌失效（`403`）或链接不可读（`410`/`404`），优先提示后一句文案 | `下载的备份已损坏，请重新下载。` / 令牌失效或链接不可读时：`下载的备份已损坏，请在原设备上重新生成链接。` |
| **磁盘空间不足** | 写 `.part` 遇 `ENOSPC` / `NSFileWriteOutOfSpaceError` | 保留当前 `.part` 断点与令牌，提示沿用现有磁盘空间不足文案 | 沿用现有磁盘空间文案 |
| **上传中断** | PUT 阶段断线/超时/连接重置；或 `complete` 发出后回包未到/激活返回未完成（`complete` 发出后取消不清理 `activation_pending`，界面不得报「未生成」，重试及下次显式联网前先幂等重放核实） | 导出失败页（提供「返回」「取消」）；立即清理 `backup-link-up-*`，**不影响该账号原有有效链接**；PUT 阶段用户主动取消则回到表单并 toast「已取消导出」 | `上传中断，没有生成链接。可以重试，或改为保存到本机。` |
| **备份超出大小上限** | 创建上传会话返回 `413`（`payload_too_large` + `max_size_bytes`） | 导出失败页（提供「返回」「取消」）；不发起 PUT 上传 | `备份有 X GB，超过 Y GB 的上限，请改为保存到本机。` |
| **服务不可用** | DNS/TLS/连接被拒、收到任何 `3xx` 重定向、`429`、`5xx`（导出阶段或恢复认领阶段） | 导出侧进导出失败页；恢复侧在备份输入框下方行内红色错误 | `暂时连不上备份服务，请稍后再试。` |
| **撤销时链接已被使用** | 「备份链接已生成」页点「撤销链接」收到 `410 link_used` | 留在「备份链接已生成」页行内提示，禁用链接与「撤销链接」按钮，清理本机凭据；**不得**显示「链接已撤销。」 | `这个链接已经被使用，无法撤销。` |
| **撤销失败** | 「备份链接已生成」页点「撤销链接」时断线或 `5xx` | 留在「备份链接已生成」页行内提示错误，不标记为已撤销，保留「撤销链接」按钮可重试 | `撤销失败，请连上网后再试。` |
| **撤销成功** | 「备份链接已生成」页点「撤销链接」收到 `204` 或 `410 link_revoked` | 留在「备份链接已生成」页，禁用并灰显链接与「撤销链接」按钮，清理本机凭据 | `链接已撤销。` |

**边界与并发故障防范**：

- **续传时令牌失效（`403 invalid_download_token`）**：先检查 `state.json` 是否含 `corrupt: true`（若是则直接提示「下载的备份已损坏，请在原设备上重新生成链接。」）；否则仅当本机尚无完整副本时丢弃旧令牌并尝试重新认领；若链接已 `used`/`expired`/`revoked` 返回 `410`，清理未完成断点并提示失效；若重新认领到同一版本（`etag` 与 `sha256` 一致），保留已有 `.part` 断点从 `fstat` 实际长度续传。
- **206 响应错误分流**：断网、超时、流提前结束、`429`、`5xx`、`206` 中途断开一律保留进度进「下载中断」；仅强 `ETag` 变化、`size` 不符、或 `206` 起点不等于请求偏移时重置偏移为 0。
- **启动与崩溃恢复**：启动及打开链接时先校验已改名完整副本或长度等于 `size` 的 `.part` 能否晋升为完整副本，再处理会话过期与联网；写入崩溃导致的尾部脏数据由全文件 `sha256` 兜底按损坏处理。

## 5. 怎么证明

### 5.1 实现阶段测试清单

1. **容器层（`app/Tests/CCHCoreTests/BackupContainerTests.swift`）**：
   - `verifyPassphrase(prefixData:totalFileSize:passphrase:)` 覆盖：
     - 多块备份（> 1 MiB）正确密码通过、错误密码报 `corruptOrWrongPassphrase`；
     - 单块小备份（< 1 MiB，`isFinal == true`）正确密码通过、错误密码拒绝；
     - 整块数据 + 0 字节空末帧（`isFinal == false`）验证通过；
     - 头部截断、魔数错误、非法 `chunk_size`、`totalFileSize` 伪造导致 `isFinal` 不匹配均拒绝。
2. **协议与客户端层（新增 `app/Tests/CCHouseKitTests/BackupLinkClientTests.swift`）**：
   - 使用本地 `127.0.0.1` 真实 HTTP 替身服务 + 真实 `URLSession.ephemeral`：
     - URL 解析与严格校验：接受 `https://cchouse.app/b/<id>`，拒绝 `http://`、非 `/b/` 路径、非 `cchouse.app` 域名、带 query/fragment/userinfo/端口、截断短 ID、路径穿越 `..`，被拒时不产生联网请求；
     - 隐私与脱敏断言：替身校验无 `Cookie`/多余标识头/查询参数，上传体首 8 字节为 `CCHBK01\0` 且不含密码；错误日志仅含类别码，不含 URL、令牌或 `URLError` 原文；
     - 禁止一切重定向：控制接口、同源载荷接口、`upload_url` 收到任意 `3xx` 均不跟随并直接失败；`upload_headers` 含非白名单头直接拒绝；
     - 禁止无令牌读载荷：不带 `Authorization` 的 `GET /payload` 返回 `403`；
     - 上传三步与幂等激活：发出 `complete` 前原子写入 `activation_pending`；`complete` 携带 `replaces_revoke_token` 原子替换旧链接（替换失败旧链接保留）；`complete` 发出后取消仅关界面不清理 `activation_pending`、不按上传期限清除、禁止覆盖，下次显式联网操作（生成/撤销）前先幂等重放核实；`413` 在 PUT 前中止并格式化上限文案；待上传密文仅写入 `run/backup-link-up-<uuid>/`（不进 `backup-stage-export-*`）且结束后清理；
     - 幂等认领与同源载荷：同 `claim_id` 重复认领保持幂等不报 `409`；尚未 `used` 时不同 `claim_id` 返回 `409`（文案「这个链接正在其他设备上下载，请稍后再试。」）；`used` 后新认领返回 `410` 优先于 `409`；本地无断点时先落盘 0 字节 `.part`，重新认领到同版本时不覆盖已有断点；
     - 提前验密与验收范围：针对 1 MiB 分块导出器，多块（3 MiB）备份输错密码时替身记录的下发总字节严格 `< 2 MiB`（`≤ 1,114,144` 字节）；改输正确密码重试不重新认领也不重拉首块；
     - 首轮收齐与空末帧：覆盖「整块数据 + 0 字节空末帧在首轮就全部收齐」的情形，收齐即转为本机完整副本并删除 `download_token`，后续输错密码或令牌过期均在本机处理，不再发越界 Range；
     - 一次性以服务端为准与宽限期终止：送出末字节后新认领返回 `410`（优先于 `409`）；原 `download_token` 在宽限期内可续传；`complete-download` 或 `DELETE` 撤销后宽限期立即终止（原令牌亦返回 `410`）；
     - 撤销分场景独立测试：`DELETE` 返回 `204`（提示「链接已撤销。」）与 `DELETE` 返回 `410 link_used`（提示「这个链接已经被使用，无法撤销。」）分别独立用例覆盖；
     - 断点进度与错误分流：`state.json` 不存 `received_bytes`，偏移取 `.part` 的 `fstat` 实际长度（`> size` 判损坏；只有 `state` 无 `.part` 按 0 字节重建）；断网/超时/流提前结束/`429`/`5xx`/`206` 中途断开保留进度；强 ETag 变更/`size` 不符/`206` 起点错位归零偏移；全文件 `sha256` 不一致写 `corrupt: true` 并截断 `.part`，提示「下载的备份已损坏，请重新下载。」且点「继续」用同一令牌从 0 重下，令牌失效或链接不可读时优先提示「下载的备份已损坏，请在原设备上重新生成链接。」；启动/打开链接时先校验长度等于 `size` 的 `.part` 晋升为完整副本再处理过期；模拟 `ENOSPC` 保留当前断点；
     - 跨关弹窗与重启续传：断线后销毁并重建 `RestoreFlow` 再粘贴同一链接，复用本地 `.part` 与 `download_token` 续传完成，不报 `409`。
3. **本机完整副本、剪贴板与删除事务测试（`AccountBackupTests.swift` / `BackupLinkStoreTests.swift` / `BackupPassphraseClipboardTests.swift`）**：
   - 本机完整副本不做按天数清扫，在 `.createdIncomplete`、恢复失败、关闭弹窗、重启、切换输入（未完成新恢复前）后**全部保留**；再次粘贴原链接零联网走通「删号后重新恢复」；仅在本份恢复成功（`.ready`）或切换另一来源并恢复成功后删除；
   - 链接页复制链接与复制随机密码均走 `BackupPassphraseClipboard` 私有标记，**覆盖「复制内容不进入客机剪贴板同步」**，并验证 60 秒清理仅在私有标记与 `changeCount` 未变化时执行；
   - 删号事务按 `account_instance_uuid` / 代次比对清理 `secrets/backup-links/<id>.json`，不按账号名盲删且不联网。
4. **UI 状态机、矩阵与快照测试（`UXMatrixTests.swift` / `UXSnapshotTests.swift`）**：
   - `ExportSheetSpec` 断言：表单主按钮始终为「保存到本机…」，回车绝不触发上传；表单不出现已有链接提示；成功页主按钮为「完成」；链接页链接与密码文本不可选中；
   - `RestoreSheetSpec` 覆盖：空态、已填链接、密码错、链接失效、链接被其他设备占用（409）、下载已损坏、下载中、下载中断、本地文件；
   - `testSourceLintGlossary` 通过（包含新名词「备份文件 / 备份链接」）；
   - 新增 L3 浅色 + 深色渲染快照（全后台离屏渲染）：`export-form`、`export-uploading`、`export-link-random`、`export-link-custom`、`restore-pick`、`restore-link-wrong-password`、`restore-link-expired`、`restore-downloading`、`restore-download-interrupted`。
5. **隐私与发布门禁**：
   - `scripts/privacy-audit.sh` 零发现；
   - `scripts/check-release-test-hooks.sh` 通过；
   - 诊断包导出与日志检查不包含链接、令牌、密码或底层 URL 错误原文。

### 5.2 T3 合并后独立验收步骤（双 `CCHOUSE_HOME` 替身）

由实现者之外的另一位成员按实际合并 SHA 执行，所有 GUI 检查在后台完成，不抢占前台焦点与键鼠：

1. **环境准备**：准备两个隔离数据根 `CCHOUSE_HOME=/tmp/cch-verify-src`（原设备，含一个已绑定独立网络的账号）与 `CCHOUSE_HOME=/tmp/cch-verify-dst`（替身「其他设备」，空账号列表），均已完成底包准备。
2. **回车安全与剪贴板隔离验证**：
   - 在 `src` 打开「导出账号备份」，填好密码后按回车，确认弹出的是本机「保存」面板，未发出上传请求。
   - 点击「生成备份链接」，在成功页确认链接与随机密码无法框选、只能点「复制」按钮；分别点复制并验证剪贴板带私有标记且不同步进客机。
3. **跨根恢复与提前验密（1 MiB 分块导出器范围）**：
   - 检查 `src` 的 `$CCHOUSE_HOME/secrets/backup-links/<id>.json` 权限为 `0600` 且不含密码，`run/backup-link-up-*` 上传后已清空。
   - 在 `dst` 打开「从备份恢复」，先故意输错一次密码点击「继续」，确认提示「密码不正确」，核对已下载字节数 `< 2 MiB`（针对当前 1 MiB 分块导出器）。
   - 输入正确密码点击「继续」，确认显示「密码正确。中途断开也能接着下载。」并完成下载、全文件 SHA-256 校验、预览与恢复；恢复出的账号可正常开机且网络出口检测通过；确认 `dst` 的 `run/backup-link-dl-*` 在恢复成功后已清空。
4. **一次性语义与已使用不可撤销验证**：
   - 在 `dst` 再次粘贴同一链接尝试恢复，确认提示「链接已被使用或已过期，请在原设备上重新生成。」；
   - 另测一条下载完但尚未点「完成」的链接：在 `src` 点击「撤销链接」，确认提示「这个链接已经被使用，无法撤销。」（绝不显示「链接已撤销。」）；
   - 用不含逻辑态的小备份重复验证一次性。
5. **撤销、过期与原子替换验证**：
   - 在 `src` 生成新链接并立即点「撤销链接」，确认提示「链接已撤销。」、本机凭据已清理、`dst` 粘贴报失效；
   - 验证过期链接在 `dst` 报失效；
   - 验证同账号再生成新链接时旧链接被服务端原子撤销。
6. **跨重启断点续传与本机完整副本保留验证**：
   - 在下载中途触发断线，确认提示「下载中断，已下载 X MB / Y MB。连上网后点「继续下载」，不用从头开始。」；关闭弹窗并重启 `dst` 后粘贴同一链接，确认直接复用本地断点与令牌续传成功、不报 `409`。
   - 模拟下载完成后恢复失败或建号未完成，确认本机完整副本仍保留，关闭弹窗或切换输入后再粘贴同一链接可直接在本机零联网重试恢复，直到恢复成功才删除。
7. **隐私与日志证据**：跑 `scripts/privacy-audit.sh` 零发现；检查 `src` 与 `dst` 的日志与诊断包，确认不出现备份链接、令牌、密码或底层错误 URL 原文；核对全部新增浅色/深色快照文件齐全。

## 6. 代价与改动范围

### 6.1 实现阶段文件改动清单

| 类别 | 文件路径 | 改动内容 |
| --- | --- | --- |
| 容器校验 | `app/Sources/CCHCore/BackupContainer.swift` | 新增 `verifyPassphrase(prefixData:totalFileSize:passphrase:)`，复用于首块提前验密 |
| 链接客户端（新增） | `app/Sources/CCHouseKit/BackupLinkClient.swift` | `URLSession.ephemeral` 协议客户端：上传三步（含幂等 `complete` 与 `replaces_revoke_token`）、幂等认领（`claim_id`）、同源带令牌 Range 预读与续传、全文件 SHA-256 校验、可选 `complete-download`、撤销、零重定向与白名单头守卫、类别码错误脱敏 |
| 撤销凭据存储（新增） | `app/Sources/CCHouseKit/BackupLinkStore.swift` | 读写 `secrets/backup-links/<id>.json`（`0600` 原子写，含 `account_instance_uuid`、`active`、`activation_pending`）与过期清理（核实前不清理 `activation_pending`） |
| 协调与暂存 | `app/Sources/CCHouseKit/AccountBackupCoordinator.swift`、`app/Sources/CCHouseKit/AccountStore.swift` | 编排导出上传与链接下载恢复；管理宿主私有 `run/backup-link-up-<uuid>/` 与 `run/backup-link-dl-<hash>/`（进度以 `.part` 实际长度为准，完整副本仅恢复成功后删除）；将凭据清理纳入现有账号删除事务（按实例/代次比对） |
| UI 与规格 | `app/Sources/CCHouseKit/UI/BackupSheets.swift`、`app/Sources/CCHouseKit/UI/Specs/BackupSheetSpec.swift` | 导出三按钮底栏、上传中/链接已生成页（不可选中文本 + 私有剪贴板复制）；恢复统一输入框、行内错误、下载中/下载中断态 |
| 文档与契约 | `docs/contracts/backup-container.md`、`docs/contracts/storage-layout.md`、`docs/ux/README.md`、`README.md`、`README.en.md` | 容器契约加指向链接契约；存储布局补充 `secrets/backup-links/`、`run/backup-link-up-*` 与 `run/backup-link-dl-*`；UX §8/恢复/§9 更新；README 快速开始/备份/安全联网说明同步更新 |
| 测试与快照 | `BackupContainerTests.swift`、`BackupLinkClientTests.swift`、`AccountBackupTests.swift`、`BackupPassphraseClipboardTests.swift`、`UXMatrixTests.swift`、`UXSnapshotTests.swift`、`docs/ux/shots/*.png` | 覆盖首块验密、首轮收齐空末帧、本地替身协议与断点完整性、本机完整副本保留、剪贴板不进客机、删除事务与浅/深色快照 |

### 6.2 兼容性与取舍

- **向后兼容**：不改 `layout-version`、不改 `config.json`、不改 `CCHBK01` 格式；旧版本 App 可照常打开数据根并忽略 `secrets/backup-links/`，也可解密由新版导出的 `.cchbackup` 文件。
- **本机完整副本磁盘占用**：因一次性链接在下载完成后即 `used`，本机完整副本不做按天数的自动清扫；若恢复一直不成功且用户未换成其他来源恢复成功，这份副本会一直占用磁盘空间。
- **删号不隐蔽联网**：账号删除事务按实例/代次清理本机 `secrets/backup-links/<id>.json`，不发起联网撤销，保持「删除账号为纯本地操作」的预期；未撤销的旧链接仍会在到期后自动失效且无密码无法打开。
- **协调前置条件**：服务端接口须先按 [docs/contracts/backup-link.md](../contracts/backup-link.md) 上线就绪，客户端实现在 #334 合并后启动。
