# 开发流程：先审设计，再派实现

来源：issue #61（设计 v1 为底，叠加 v2、v3、v4 定稿）。规则的唯一实现是 `scripts/dev/devflow.py`，派工、合并、门禁和关闭兜底都调用它，不各写一套。

## 威胁模型与边界

所有 agent 共用维护者的 GitHub 账号，GitHub 无法区分是哪个 agent 发的评论。门禁防的是**遗漏和顺序错乱**：忘了审、审完又改设计、PR 没关联、外部 PR 绕过、未经验证就关闭。不防持有维护者令牌的故意伪造。

- 「授权账号」= 对本仓库有 write/maintain/admin 权限的账号，或本仓库工作流的 `github-actions[bot]`。外部账号贴的格式正确的评论一律不算数，包括撤销。
- 模型身份和「谁审谁」写在 Orca 派工记录里，由主控核对；GitHub 上只核对可从公开数据验证的内容（评论 ID、内容摘要、作者权限、时间顺序、SHA）。
- 摘要统一为评论原文（API 返回的 `body`，UTF-8）的 SHA-256。评论被编辑或删除，引用它的记录立即失效。

## 状态

状态标签只作看板用途，**不参与任何判定**。每个 issue 同一时间只挂一个 `status:*`，过渡瞬间出现零个或多个属正常，巡检时重读即可。

| 标签 | 负责 | 进入下一步前要有 |
| --- | --- | --- |
| `status:triage` | 主控 | 复现步骤、实际/预期结果；已做重复与归并判断 |
| `status:design` | 设计者 | 当前设计评论 |
| `status:design-review` | 审稿人（与设计者不同模型） | 绑定当前设计的审查评论，结论「通过」 |
| `status:approved` | 主控 | 有效的 `## 批准` |
| `status:implementing` | 实现者 | PR 正文 `Refs #N` |
| `status:verify` | 验证者（与实现者不同模型） | 由合并后处理自动打上；有效验证 |
| 关闭 | 主控 | `scripts/dev/devflow.py close <N>` 判定通过 |

另有 `decision-needed`、`blocked`、`hotfix`。标签由 `scripts/dev/ensure-labels.sh` 幂等创建。

## 流程

1. **分诊**：主控确认复现信息，判断重复与归并（见下文）。
2. **设计**：设计者在 issue 发设计评论。小档 5 行；中/大档回答 6 问：解决什么、改法、不改什么、可能怎么出错、怎么证明修好、代价。
3. **设计审查**：主控 `dispatch.sh <N> review --model <审稿模型> --author-model <设计者模型>` 派出审稿人。审稿人先跑 `devflow.py design-ref <N>` 拿到审查对象行。
4. **批准**：审查结论「通过」后，主控运行 `approve.sh <N> --review <审查评论 id> --review-dispatch <派工 id> --review-model <模型> --scope "<一句话>" --post`。
5. **实现派工**：`dispatch.sh <N> implement --model <模型>`。只有当前设计有有效批准才放行（初派、续派、换人都一样）。脚本输出一行 JSON 放行记录，主控写入 Orca 任务元数据。
6. **PR**：正文每个关联 issue 一行 `Refs #N`，**不写 Closes/Fixes/Resolves**。`design-gate` 给 PR 的 head SHA 发 commit status。
7. **代码审查**：由不同于实现者的模型完成，在 PR 留 `## 代码审查`，绑定最终待合并的 head SHA，并确认实际 diff 在批准的范围内。
8. **合并**：只走 `merge.sh <PR>`（见下文）。合并后引用的 issue 自动转 `status:verify` 并留 `## 待验证`。
9. **验证**：`dispatch.sh <N> verify --model <验证模型> --impl-model <实现模型>`，随后 `register-verify.sh` 留 `## 验证登记`；验证者发 `## 验证` 后，主控用 `--verify-comment <id>` 补登。
10. **关闭**：`devflow.py close <N>`，判定与 `verify-gate` 相同。

## 评论模板

每条评论的**第一行**决定类型，字段写成 `名称: 值`（全角或半角冒号都可以）。

### 设计

```
## 设计 v2
（6 问或 5 行）
```

标题是 `## 设计`，可带 `vN` 和括号说明，如 `## 设计 v4（定稿）`。授权账号发的**最新一条**就是当前设计；issue 正文不算设计。发布新设计后，旧批准自动失效。

### 设计审查

```
## 设计审查 · 审查对象: <设计评论 id> sha256:<设计摘要>

- P1 …

结论：通过
```

`审查对象` 写在标题行或紧接的第一行；末行结论只能是 `通过 / 改了再审 / 方向不对`。

### 批准（`approve.sh` 生成）

```
## 批准

设计评论: <id> sha256:<摘要>
审查评论: <id> sha256:<摘要>
审查派工: <dispatch id> 模型: <审稿模型>
范围: <一句话>
```

有效批准 = 最新一条批准，且：设计评论就是当前设计、摘要一致；审查评论存在、由授权账号发布、摘要一致、审查对象是当前设计及其摘要、结论「通过」；时间顺序为设计 → 审查 → 批准；之后没有授权账号的 `## 撤销批准`。

### 撤销批准

```
## 撤销批准

原因: …
```

撤销后需要新的 `## 批准` 才能恢复。

### 代码审查（PR 评论）

```
## 代码审查

Head SHA: <40 位 SHA>
审查派工: <dispatch id> 模型: <模型>
- 范围：实际 diff 在批准范围内
- P1 …

结论：通过
```

`merge.sh` 只认绑定当前 head 的最新一条，且结论必须是「通过」。

### 待验证（合并后处理自动发布）

```
## 待验证

PR: #<PR>
合并 SHA: <sha>
```

这是本轮合并的锚点。没有它，就不存在可验证的合并。

### 验证

```
## 验证

合并 SHA: <本轮合并 SHA>
设计: <当前设计评论 id>

- [通过] 条目描述（真机）
- [通过] 条目描述（替身） 覆盖: #12
- [未测] 条目描述：原因

结论：通过
```

条目只能是 `[通过]`、`[失败]`、`[未测]`，并标明真机还是替身。有 `[失败]` 条目，或结论不是「通过」，都不算有效验证。母 issue 的验证用 `覆盖: #子` 标出每个子 issue 由哪条通过的条目覆盖。

### 验证登记（`register-verify.sh` 生成）

```
## 验证登记

验证派工: <dispatch id> 模型: <验证模型>
实现模型: <实现模型>
合并 SHA: <本轮合并 SHA>
验证评论: <id> sha256:<摘要>     ← 验证完成后补登
```

**有效验证**的条件：登记由授权账号发布，验证模型与实现模型不同，登记的合并 SHA 是本轮合并（最新 `## 待验证`），并已补登验证评论。验证评论由授权账号发布，摘要与登记一致，合并 SHA 与设计 ID 都对得上，晚于本轮合并和最近一次重开，结论「通过」且没有失败条目。登记晚于验证评论。

### 验证覆盖（子 issue，`devflow.py cover` 生成）

```
## 验证覆盖

母 issue: #<M>
验证评论: <M 上的验证评论 id>
合并 SHA: <M 本轮合并 SHA>
覆盖条目: <条目描述>
```

有效覆盖要同时满足四项：本 issue 是 M 的 sub-issue；验证评论是 M 当前有效的验证；合并 SHA 一致；验证里有一条**通过**条目写明 `覆盖: #本 issue`。覆盖评论还须晚于本 issue 最近一次重开。

## 三道卡口

### `scripts/dev/dispatch.sh`

| 角色 | 放行条件 |
| --- | --- |
| `design` | issue 开放 |
| `review` | 有当前设计；`--author-model` 与审稿模型不同 |
| `implement` | 当前设计有有效批准。`hotfix` 标签的 issue 可在批准前派出（与审查并行），但合并仍需有效批准 |
| `verify` | 已有 `## 待验证`；`--impl-model` 与验证模型不同 |

退出码：0 放行（stdout 为 JSON 放行记录），1 拒绝（stderr 写原因），2 用法或 GitHub 读取失败。

### `design-gate`（`.github/workflows/design-gate.yml`）

- 触发：PR `opened / edited / reopened / synchronize / ready_for_review`（`pull_request_target`）；issue `labeled / unlabeled / edited / closed / reopened`；评论 `created / edited / deleted`。issue 侧事件会为所有 `Refs` 该 issue 的开放 PR 重算。
- 每次运行都读当前快照，把 `design-gate` status 发到 PR **当前** head SHA，描述以 `PR #<号>:` 开头。
- 判定：至少一行 `Refs #N`，且无关闭关键字；每个 N 是本仓库开放的 issue（不是 PR），并有有效批准；同一 head SHA 没有其他开放 PR（否则两条都失败）。
- 安全：只从默认分支运行，只 checkout 默认分支的 `scripts/dev`，不 checkout、不执行 PR 代码；PR 正文和评论只在 Python 里当数据处理，shell 只拿到事件里的数字。权限为 `contents: read`、`issues: read`、`pull-requests: read`、`statuses: write`。原生 fork CI（`ci.yml`）不变。
- **观察模式**：目前只发布 status，不设为必需检查。观察期跑通后，征得维护者同意，再启用 main ruleset：只经 PR 合并、禁强推和删除、覆盖管理员与自动化、必需检查 `design-gate` 且来源限定 GitHub Actions。

### `scripts/dev/merge.sh <PR>`

最后一步现场授权，读取的是当前快照：

1. PR 正文 `Refs` 合法，每个 issue 的批准当前有效（含撤销）；
2. 同 head SHA 没有其他开放 PR；
3. 有绑定当前 head 的 `## 代码审查`，结论「通过」；
4. head 上的 CI check run 全部完成且成功（`design-gate` status 不计，已由第 1、2 项现场重算）。

全部通过后，立即执行 `gh pr merge --merge --match-head-commit <head>`，再执行合并后处理。`--dry-run` 只做授权。PR 已合并时跳过授权，直接补做合并后处理。

### 合并后处理（幂等）

`merge.sh` 和 `verify-gate` 的 `pull_request_target: closed (merged)` 都调用 `devflow.py post-merge <PR>`。按已合并 PR、实际合并 SHA 和正文 `Refs`，给每个 issue 打 `status:verify`、去掉其他 `status:*`，并留一条带隐藏标记的 `## 待验证`。重复执行不会重复留言；写入中途失败时，重跑会从已合并状态继续。

### `verify-gate`（`.github/workflows/verify-gate.yml`）

- `issues: closed`：关闭原因是 `not_planned` 或 `duplicate` 时不处理。以「已完成」关闭的，要有本 issue 的有效验证或有效验证覆盖，否则重开并留言说明原因。按关闭事件 ID 去重，同一次关闭重复投递只留一条言。提交信息里的关闭关键字导致的关闭也会被兜住。
- 权限：`contents: read`、`issues: write`、`pull-requests: read`。
- GitHub 读写失败会按退避重试 3 次，仍失败则 job 失败（Actions 里可见）。用 Actions 令牌做的写操作不会触发其他工作流，流程也不依赖这种链式触发。

## 分歧与异常

- **改了再审**：设计者发新版设计（新的 `## 设计` 评论），同一审稿人只审改动，最多两轮。
- **设计者不同意审查意见**：在 issue 逐条回应。主控按「是否有真实用户触发步骤」裁决并写明理由。
- **两轮仍不一致，或涉及产品取舍、安全底线、兼容性、成本**：打 `decision-needed`。主控把双方观点各压成 ≤5 行并给出建议，交维护者选择，决定记在 issue。
- **方向不对**：退回 `status:design`，可以换设计者或缩小范围。
- **实现中发现设计行不通**：停下，在 issue 说明，出新版设计重审。旧批准随新设计自动失效，续派会被 `dispatch.sh` 拒绝。
- **验证不通过**：实现错 → `status:implementing` 并修复，重新合并后会生成新一轮 `## 待验证`；设计错 → `status:design`。
- **agent 额度用完或卡住**：换模型接手。续派仍走 `dispatch.sh`，审稿人和验证者仍须与作者不同模型。
- **紧急修复（发版阻塞、安全问题）**：打 `hotfix`。主控写 5 行设计，审查与实现并行派出，合并仍须等待有效批准，**不暂停 ruleset**。确需例外时，由维护者本人只针对单个 PR 操作，事后在 issue 记录授权和恢复条件。
- **问题已修好或不成立**：附证据，以 `not planned` 或 `duplicate` 关闭。
- **范围外的新问题**：另开 issue，不扩大本次范围。
- **超时**：主控巡检时列出在某状态停留过久的 issue。读到零个或多个状态标签时重读，不覆盖新状态。
- **小档**：纯文案、注释、测试补洞，且不碰 AGENTS.md 的 UI 冻结项、安全边界或发布路径。仍需不同模型审查，可在同一条 issue 评论串里用 5 行设计。

## 同类 issue 归并

- 标准：同一根因，或同一个可验证的修复。只是改同一批文件不算。
- 重复：以 `duplicate` 关闭，并指向原 issue。
- 归并：用 GitHub sub-issue 建母子关系。母 issue 唯一、同仓、不嵌套。设计、审查、批准都只在母 issue 上；PR 只 `Refs` 母 issue，门禁只校验母 issue。直接 `Refs` 子 issue 会因为子 issue 没有批准而失败。
- 关闭子 issue：母 issue 验证通过后，主控对每个被覆盖的子 issue 运行 `devflow.py cover <子> --parent <母> --verify-comment <id> --item "<条目>" --post`，再 `close`。没被覆盖的子 issue 移出母 issue，保持开放。

## 上线

1. 合入默认分支后，主控运行 `scripts/dev/ensure-labels.sh`。
2. 观察模式：`design-gate` 对开放 PR 出结果，但不设为必需。存量 PR（如 #53）补 `Refs`，或由维护者手动合并并在 issue 记录。
3. 观察期验收：一个真实 fork PR 和一个小 issue 跑完整流程，包括撤销后重检、同 SHA 双 PR、手动合并补偿和关闭重开；同时确认 fork PR 合并框里的 status 来源，以及首次贡献者运行审批策略的影响。
4. 征得维护者同意后，再改仓库设置（ruleset、必需检查）。

## 已知限制

- **合并授权的残余窗口**（v4 P1-4）：`merge.sh` 现场授权到 GitHub 执行合并请求之间，若并发撤销批准或修改 `Refs`，合并仍可能完成。`--match-head-commit` 只能挡住 head 变化。主控接受这一窗口：维护者已授权主控合并，主控是唯一常规合并方，并发撤销只可能来自主控自己派出的 agent。
- **维护者手动合并**：不经过 `merge.sh` 时，只有必需检查兜底，而 `design-gate` 是事件驱动的异步重算，撤销到重算完成之间存在窗口。合并后处理仍会由事件补偿。
- **同一 issue 的并发重算**：PR 事件与 issue 事件的运行属于不同并发组。每次都读当前快照，但两条运行几乎同时结束时，后写入的不一定是更新的快照；下一次事件会纠正。合并以 `merge.sh` 的现场授权为准。
- **共用账号**：GitHub 上无法区分 agent。模型不同的约束依赖派工记录和登记评论里的模型字段，由主控如实填写，门禁不能独立证明。
- **权限读取回退**：如果工作流令牌读不到协作者权限接口，会退回 `author_association`（OWNER/MEMBER/COLLABORATOR），其中 MEMBER 不一定有写权限。观察期需要确认实际返回。
- **开工顺序**：只约束「经 `dispatch.sh` 的实现派工」。Git 提交时间可以伪造，不作为证据。
- **PR 是否超出批准范围**：门禁不能自动判断，由代码审查者在绑定 head 的审查里确认。
