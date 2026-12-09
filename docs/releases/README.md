# cchouse 发布手册

## 日常自测与正式发版分工

日常本机自测跑 `scripts/dev-run.sh`。它把 debug 增量编译成 `app/build/cchouse-dev.app`，bundle id 为 `com.cchouse.app.dev`，Dock 和菜单栏标 `DEV`，然后直接拉起。只改 Swift 时增量编译加拉起约 10 秒。Rust 产物放在独立的 `rust/target/dev`。数据目录默认 `~/Library/Application Support/cchouse-dev`，脚本拒绝指向正式目录。首次运行时，若正式目录的 `base/` 与内置 `disk_id` 一致，就用 APFS 克隆它和 `claude-bin/`，不读账号、密钥和 `state.json`。签名优先用 `CCH_DEV_CODESIGN_IDENTITY`，其次钥匙串中的 `cchouse Local Dev` 或 Apple Development 证书，以免每次重建都重新触发隐私授权。都没有时回退 ad hoc 并给出提示。网络或性能改动可加 `--release`，即 Swift release 增量编译。`--no-launch` 只编译不拉起。Dev 包只留在本机，不打 DMG，不公证，也不上传 GitHub。

日常改动按风险分级合入 `main`：T1 轻量（纯文档/文案、CI 或测试脚本微调）自查且 CI 绿即可合并关单；T2 常规（普通 UI 交互/弹窗、一般功能与 Bug、普通 CLI）需 Issue、先红后绿测试、一次独立审查与 CI 绿（改界面布局按 `docs/ux/README.md` 更新快照），合并即关单，不再强制第二人合并后验收；T3 核心底线（网络隔离 `rust/`、凭据存储、数据布局守卫、VM 状态机、签名/公证/核心发布门禁脚本）须完整测试、跨模型合前复审、CI 绿，并在合并后由另一位独立验收（注明真机/真组件/替身证据）。

正式发版由总控按 GitHub Milestone 攒批统一收口：允许在合入前由总控统一提一个薄封板 PR（仅改 `app/Resources/Info.plist` 版本号，配合 CI `version-bump` 快速通道），待 `main` 的 `push` CI 全绿后，在独立的 `release/vX.Y.Z` worktree 里后台跑下文的 `scripts/release.sh`，不占用日常开发的工作区。门禁与验收一项不减。

`scripts/release-tier.sh` 比较最近一次交付 arm64 App 的公开 Release 与候选提交，判定 light 或 heavy。可用 `--tier heavy` 升档。

基线取与远端一致的注释 tag 所指提交，同时核对已发布 DMG 的摘要与 `SHA256SUMS`。发布说明或标签中的提交 marker 可选，存在时须与 tag 一致。

- 变动全部匹配 [light 白名单](../../scripts/release-tier-allowlist.txt) 时自动走 light。白名单含纯文档、测试、展示资源、纯 UI 界面文件，以及不改变 DMG 字节的 CI、发布门禁、审计与 `install.sh` 脚本。新增和删除的普通文件也按路径判断，`scripts/` 与 `install.sh` 允许可执行权限。App 的 `Info.plist` 仅限版本键变化。改动白名单本身不会自动走 light。
- 白名单外的变动默认走 heavy，例如节点、备份与底包设置弹窗和 `cli/`。维护者确认变动未触及硬底线后，可传 `--tier light --reason "理由"`，理由写入本地 `release-acceptance.json`。
- 改变交付字节或安全边界的路径强制 heavy，不可覆盖：`rust/`、`guest-image/`、`CCHCore`、`CCHGateway*`、`app/Sources/cchouse/`、非 UI 的 `CCHouseKit`、`app/Package.swift` 与各类锁文件、`runtime-manifest.json`、`cchouse.entitlements`、`Packages.gz`、`app/scripts/`、打包签名公证脚本，以及非版本号的 `Info.plist` 变更。符号链接、意外的文件权限或无法核验的基线也强制 heavy。

| 档位 | 最终 DMG 实启 | 实机 L2 | Swift 构建 | 预计耗时 |
| --- | --- | --- | --- | --- |
| light | `layout-only`：签名公证后的 App 启动并拒绝布局 2 目录，约 5–10 秒；加 `--with-smoke` 改跑 `full` | 不要求 | 增量，加 `--clean` 全量清理 | 约 5 分钟 |
| heavy | `full`：无缓存空目录真冷启，校验系统盘与 Claude Code 摘要，再验布局 2 拒启 | 实体 Mac 三网络模式 L2 | 全量清理 | 取决于组件下载与 L2 用时 |

验收记录绑定最终 DMG SHA-256、App 与 guestd 提交及内置 `runtime-manifest.json` 的 `disk_id`。`release-smoke.json` 记录 `mode`；heavy 只接受 `full`，light 接受 `layout-only` 或 `full`。大版本或架构大改时按需抽查代码盲审和陌生人演练，演练从最终 DMG 和用户 README 起步。发版前核对 [用户 README](../../README.md)、[英文 README](../../README.en.md)、`docs/screenshots/` 与官方网站，确保截图与文案已覆盖本版本全部用户可见变更。网络或节点改动另跑真实节点 L1。

## 启动与提交证据

配置 Developer ID `CODESIGN_IDENTITY` 和钥匙串 `NOTARY_PROFILE`，准备版本 `VERSION`、发布说明 `NOTES` 和新的输出目录 `OUT`。两个档位都先通过薄封板 PR 仅把 `app/Resources/Info.plist` 版本号改为 `VERSION` 并合入 `main`；脚本要求 `CFBundleShortVersionString` 等于 `VERSION`，不再在构建时注入版本。开发演练用 `--dry-run`。构建需要当前 Rust 工具链装有 `aarch64-unknown-linux-musl` target 与 `rust-lld`。

`full` smoke 与 L2 的首次运行环境准备需要已登录的 macOS 桌面，并为运行门禁的终端或自动化宿主授予「系统设置 → 隐私与安全性 → 辅助功能」权限。`scripts/confirm-runtime.swift` 仅在本轮隔离测试 App 的 PID 中点击「恢复备份」和准备确认，沿用正式引导的明确确认路径；它不会创建账号。缺少权限、按钮不可用或确认失败时门禁失败并清理测试 App，不生成通过回执。中断门禁也会终止确认助手。`layout-only` 不执行此准备步骤。

两个档位的正式发布都要求干净工作区、候选等于 `origin/main`、同一 SHA 的 GitHub `push` CI 已全量通过，并对工作区、发布说明和 DMG 内 App 各跑一次隐私审计。脚本复用 CI 测试结果，需要再跑本地测试时传 `--run-tests`，`--dry-run` 默认执行测试。宿主与客机 Rust 每次都在私有目录并行全新编译，任一失败立即中止另一个。正式 DMG 须通过 Developer ID 签名与 `-R` 要求校验、Apple 公证、`stapler` 与 `spctl`，并核对 plist 版本、提交、bundle id、`runtime-manifest.json` 与 guestd。

light：

```bash
scripts/release.sh "$VERSION" --publish --notes-file "$NOTES" --out "$OUT"
```

heavy：

```bash
evidence="$(mktemp -d "${TMPDIR:-/tmp}/cchouse-release-evidence.XXXXXX")"
scripts/release.sh "$VERSION" --publish --wait-for-m1 --m1-evidence "$evidence" --notes-file "$NOTES" --out "$OUT"
```

heavy 在公证通过后打印 `Candidate`、`SHA-256` 与证据子目录 `Evidence dir`（下称 `ROUND`），随后在本机跑 `full` smoke。L2 可在另一台 Mac 上立即并行启动；在同一台 Mac 上，同一 DMG 不能同时挂载两次，可等 smoke 结束，或先用 `cp -c "$DMG" "$ROUND/candidate.dmg"` 克隆一份再指向克隆：

```bash
CCH_GATE_DMG="$DMG" CCH_GATE_NODES="$NODES" \
  CCH_GATE_REPORT_DIR="$ROUND" scripts/m1-gate.sh L2
```

`NODES` 是私有节点文件。L2 从隔离数据目录验证固定节点、离线、本机网络的出口和隔离。默认复用 `~/Library/Caches/cchouse-gate/base/<disk_id>/` 下的公共盘。缓存缺失或校验失败时重新执行宿主首启准备，通过清单与 raw、EFI SHA-256 校验后才写入缓存。也可用 `CCH_GATE_BASE` 显式指定已匹配清单的公共盘目录，或用 `CCH_GATE_DL_CACHE` 提供已下载的 `downloads/` 目录。L2 拒绝使用 cchouse 用户数据目录。跨机器时把 `m1-result.json`（权限 0600）与 `m1-result.md` 传回发布机的 `ROUND`。

发布机等待 `m1-result.json`：其 DMG 摘要、App 提交、运行环境须与候选一致，且 `verdict` 为 `PASS`、失败与阻塞均为 0。默认等待 3600 秒，可用 `--evidence-timeout` 调整。

通过验收后脚本推送注释 tag，创建只含 DMG 与 `SHA256SUMS` 的草稿，核对 GitHub 计算的附件 SHA-256 与发布说明回读，确认候选版本仍新于当前 Latest 后再公开。其余材料留在私有目录。

## 中断恢复

- 保留 `OUT` 和本轮证据目录。回执迟到、GitHub 上传或核对中断时，从原候选提交运行 `scripts/release.sh "$VERSION" --resume --out "$OUT"`。未公开且仍归属本次的 tag 与草稿会先对账、回滚，再用原 DMG 继续。操作中止用同样参数换成 `--abort`，清理可确认归属的远端状态并保留本地产物。
- 如果公证提交结果不明，按日志中的上传文件名和候选 SHA-256 查 `notarytool history`，拿到 ID 后用 `notarytool info` 对账。此时尚未生成可续跑的已验证候选，重传由操作者决定。
- 清理演练目录和挂载。各轮的阶段耗时写入私有输出目录的 `release.log`。
