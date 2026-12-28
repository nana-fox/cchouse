# cchouse 发布手册

## 日常自测与正式发版分工

日常本机自测跑 `scripts/dev-run.sh`。它把 debug 增量编译成 `app/build/cchouse-dev.app`，bundle id 为 `com.cchouse.app.dev`，Dock 和菜单栏标 `DEV`，然后直接拉起。只改 Swift 时增量编译加拉起约 10 秒。Rust 产物放在独立的 `rust/target/dev`。数据目录默认 `~/Library/Application Support/cchouse-dev`，脚本拒绝指向正式目录。首次运行时，若正式目录的 `base/` 与内置 `disk_id` 一致，就用 APFS 克隆它和 `claude-bin/`，不读账号、密钥和 `state.json`。签名优先用 `CCH_DEV_CODESIGN_IDENTITY`，其次钥匙串中的 `cchouse Local Dev` 或 Apple Development 证书，以免每次重建都重新触发隐私授权。都没有时回退 ad hoc 并给出提示。网络或性能改动可加 `--release`，即 Swift release 增量编译。`--no-launch` 只编译不拉起。Dev 包只留在本机，不打 DMG，不公证，也不上传 GitHub。

日常改动按风险分级合入 `main`：T1 轻量（纯文档/文案、CI 或测试脚本微调）自查且 CI 绿即可合并关单；T2 常规（普通 UI 交互/弹窗、一般功能与 Bug、普通 CLI）需 Issue、先红后绿测试、一次独立审查与 CI 绿（改界面布局或交互按 `docs/ux/README.md` 更新 L2 文本矩阵、通过离屏渲染校验，并在 PR 附 `scripts/ux-live-audit.sh` 浅色与深色截图），合并即关单，不再强制第二人合并后验收；T3 核心底线（网络隔离 `rust/`、凭据存储、数据布局守卫、VM 状态机、签名/公证/核心发布门禁脚本）须完整测试、跨模型合前复审、CI 绿，并在合并后由另一位独立验收（注明真机/真组件/替身证据）。

正式发版由总控按 GitHub Milestone 攒批统一收口：允许在合入前由总控统一提一个薄封板 PR（仅改 `app/Resources/Info.plist` 版本号，配合 CI `version-bump` 快速通道），待 `main` 的 `push` CI 全绿后，在独立的 `release/vX.Y.Z` worktree 里后台跑下文的 `scripts/release.sh`，不占用日常开发的工作区。门禁与验收一项不减。

`scripts/release-tier.sh` 比较最近一次交付 arm64 App 的公开 Release 与候选提交，判定 light 或 heavy。可用 `--tier heavy` 升档。

基线取与远端一致的注释 tag 所指提交，同时核对已发布 DMG 的摘要与 `SHA256SUMS`。发布说明或标签中的提交 marker 可选，存在时须与 tag 一致。

- 变动全部匹配 [light 白名单](../../scripts/release-tier-allowlist.txt) 时自动走 light。白名单含纯文档、测试、展示资源、纯 UI 界面文件，以及不改变 DMG 字节的 CI、发布门禁、审计与 `install.sh` 脚本。新增和删除的普通文件也按路径判断，`scripts/` 与 `install.sh` 允许可执行权限。App 的 `Info.plist` 仅限版本键变化。改动白名单本身不会自动走 light。
- 白名单外的变动默认走 heavy，例如节点、备份与底包设置弹窗和 `cli/`。维护者确认变动未触及硬底线后，可传 `--tier light --reason "理由"`，理由写入本地 `release-acceptance.json`。
- 改变交付字节或安全边界的路径强制 heavy，不可覆盖：`rust/`、`guest-image/`、`CCHCore`、`CCHGateway*`、`app/Sources/cchouse/`、非 UI 的 `CCHouseKit`、`app/Package.swift` 与各类锁文件、`runtime-manifest.json`、`cchouse.entitlements`、`Packages.gz`、`app/scripts/`、打包签名公证脚本，以及非版本号的 `Info.plist` 变更。符号链接、意外的文件权限或无法核验的基线也强制 heavy。

| 档位 | 最终 DMG 实启 | 实机 L2 | Swift 构建 | 预计耗时 |
| --- | --- | --- | --- | --- |
| light | `layout-only`：签名公证后的 App 启动并拒绝布局 2 目录，约 5–10 秒；加 `--with-smoke` 改跑 `full` | 不要求 | 正式包全量清理 | 视测试记录、构建与公证用时而定 |
| heavy | `full`：空目录首启并完整装盘，校验系统盘与 Claude Code 摘要，再验布局 2 拒启；组件来源见下文 | 实体 Mac 三网络模式 L2 | 全量清理 | 取决于全量构建、本地测试、组件下载与 L2 用时 |

验收记录绑定最终 DMG SHA-256、App 与 guestd 提交及内置 `runtime-manifest.json` 的 `disk_id`。`release-smoke.json` 记录 `mode`；heavy 只接受 `full`，light 接受 `layout-only` 或 `full`，且必须与本次构建要求的模式一致。

`full` 实启的组件来源记在回执的 `components` 与 `release.log` 中：

- `cache`：候选 DMG 内的 `runtime-manifest.json` 与上一公开版本 tag 中的逐字节相同，且本机 `~/Library/Caches/cchouse-gate/smoke-components/` 中每个组件的大小和 SHA-256 都与清单一致。App 先在空目录中首启并建立布局，确认仍正常运行后由脚本退出（崩溃、报错或异常退出即失败），再放入组件，再次启动走完整的解压、装盘与校验。省去的只有下载。
- `download`：清单有变化、无法核验，或缓存缺失、不符、权限不安全时，从空目录冷下载全部组件。通过后更新缓存。

只要有一个组件用了缓存就记 `cache`，全部重新下载才记 `download`。清单有变化而回执写 `cache` 时验收拒绝。换一台发布机或首次使用时必然是冷下载。每日 macOS 验证从真实来源冷下载全部锁定组件并核对摘要；托管 runner 不能启动安装用虚拟机，装盘仍由发版实启覆盖。

大版本或架构大改时按需抽查代码盲审和陌生人演练，演练从最终 DMG 和用户 README 起步。发版前核对 [用户 README](../../README.md)、[英文 README](../../README.en.md)、`docs/screenshots/` 与官方网站，确保截图与文案已覆盖本版本全部用户可见变更。网络或节点改动另跑真实节点 L1。

## 启动与提交证据

配置 Developer ID `CODESIGN_IDENTITY` 和钥匙串 `NOTARY_PROFILE`，准备版本 `VERSION`、发布说明 `NOTES` 和新的输出目录 `OUT`。两个档位都先通过薄封板 PR 仅把 `app/Resources/Info.plist` 版本号改为 `VERSION` 并合入 `main`；脚本要求 `CFBundleShortVersionString` 等于 `VERSION`，不再在构建时注入版本。开发演练用 `--dry-run`。构建需要当前 Rust 工具链装有 `aarch64-unknown-linux-musl` target 与 `rust-lld`。

两个档位的正式发布都要求干净工作区、候选等于 `origin/main`、同一 SHA 的 GitHub `main` 分支 `push` Linux CI 已通过，并对工作区、发布说明和 DMG 内 App 各跑一次隐私审计。宿主与客机 Rust 每次都在私有目录并行全新编译，任一失败立即中止另一个。

两个档位新构建（含 `--dry-run`）默认在打包前运行全部本地测试。宿主 Rust 先在独立目录跑 Clippy 和 release 测试，随后编译 Swift 的 App 和 CLI 测试，编译完再让 App（区分大小写的 APFS）和 CLI 测试与 `guest-image/tests/`、`scripts/tests/` 的 shell 测试并行，shell 测试以 `nice -n 10` 让出 CPU，M1 门禁类测试共用清理范围仍彼此串行。任一方失败或中途取消即中止另一方并回收其进程组，两方都通过后再跑隐私审计。

新构建可加 `--test-record FILE`，只接受可信本机测试流程写出的本人所有、权限 0600 的普通文件。脚本按 Git 对象核对完整源码树，唯一允许的差异是 `Info.plist` 的两个版本键。记录须包含受测提交、树、结束时间、日志摘要、完整测试范围、每个测试包和脚本的通过记录、零失败和内容摘要。Xcode、Swift、Rust 和 Cargo 版本必须一致。缺失、损坏、范围变化或无法核实时运行全部测试。记录摘要只能发现意外损坏，勿使用外部提供的文件。可用 `--run-tests` 明确要求全跑，两参数互斥。

复用时仍执行隐私审计。两档正式包都在打包构建前清理 App 和 CLI，重新编译，不使用预跑产物。light 演练可加 `--clean` 清理测试构建。复用时单测用的是预跑的 Rust 库和 helper，无法覆盖本次构建参数或环境特有的差异。heavy 另验最终 DMG 的完整 smoke 和实机 L2。light 默认只验布局拒启，未实测正式 Rust 产物的联网行为。

正式 DMG 须通过 Developer ID 签名与 `-R` 要求校验、Apple 公证、`stapler` 与 `spctl`，并核对 plist 版本、提交、bundle id、`runtime-manifest.json` 与 guestd。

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

也可在同机 heavy 发布或续发时加上 `--auto-l2`（需提前设置权限为 `0600` 的私有普通文件 `CCH_GATE_NODES`，非符号链接且属主为当前用户；`light`、`--dry-run` 与 `--abort` 拒绝 `--auto-l2`）：

```bash
CCH_GATE_NODES="$NODES" scripts/release.sh "$VERSION" --publish --wait-for-m1 \
  --m1-evidence "$evidence" --notes-file "$NOTES" --out "$OUT" --auto-l2
```

启用 `--auto-l2` 后，脚本在 preflight 阶段及启动 L2 前各校验一次 `CCH_GATE_NODES`，公证完成并打印 `Evidence dir` 后立即在私有工作目录克隆一份候选 DMG（优先 APFS `cp -c`，非 APFS 回退 `cp -p`），以独立进程组与 `env -i` 最小环境变量白名单（仅透传 `PATH HOME TMPDIR USER LOGNAME LANG` 及显式 `CCH_BACKGROUND=1`、`CCH_GATE_DMG`、`CCH_GATE_NODES`、`CCH_GATE_REPORT_DIR`，刻意过滤构建、签名、公证、Sparkle 密钥变量以及 `CCH_GATE_BASE`、`CCH_GATE_DL_CACHE`、`CCH_GATE_LABEL`）并行拉起 `scripts/m1-gate.sh L2`。L2 日志以 `0600` 写入私有目录 `$ROUND/m1-gate-l2.log`（绝不进入候选发布目录）。`runtime-smoke` 结束后如 L2 已非 0 退出则立即打印日志末尾并快速失败，不再等待 `--evidence-timeout`；若仍在运行则最多等待至启动后 `--evidence-timeout` 秒，超时后按 60 秒优雅停机宽限期中止 L2 并失败退出；退出码为 0 后仍交由 `release-acceptance.py` 完整核验 JSON 与 Markdown 报告摘要。`scripts/m1-gate.sh` 默认在未显式设置时以 `CCH_BACKGROUND=1` 无感后台启动测试 App（可显式设 `CCH_BACKGROUND=0` 覆盖）。不传 `--auto-l2` 时仍保留原手动 L2 流程。

`NODES` 是私有节点文件。L2 从隔离数据目录验证固定节点、离线、本机网络的出口和隔离。默认复用 `~/Library/Caches/cchouse-gate/base/<disk_id>/` 下的公共盘。缓存缺失或校验失败时重新执行宿主首启准备，通过清单与 raw、EFI SHA-256 校验后才写入缓存。也可用 `CCH_GATE_BASE` 显式指定已匹配清单的公共盘目录，或用 `CCH_GATE_DL_CACHE` 提供已下载的 `downloads/` 目录。L2 拒绝使用 cchouse 用户数据目录。跨机器时只把 `m1-result.json` 与 `m1-result.md` 传回发布机的 `ROUND`，两份文件权限均为 0600。raw 与 EFI 的实盘哈希由验收机核验。

发布机仅在 heavy 正式发布时等待 L2 回执。发布机重算 Markdown 报告的 SHA-256，与 JSON 的 `report_sha256` 比对，并核对 `base_disk_sha256` 与报告中唯一的「公共盘 SHA-256」记录。两项摘要均须为 64 位十六进制。JSON 中的 DMG 摘要、App 提交、运行环境须与候选一致，且 `verdict` 为 `PASS`、失败与阻塞均为 0。默认等待 3600 秒，可用 `--evidence-timeout` 调整。

通过验收后脚本推送注释 tag，创建只含 DMG 与 `SHA256SUMS` 的草稿，核对 GitHub 计算的附件 SHA-256 与发布说明回读，确认候选版本仍新于当前 Latest 后再公开。其余材料留在私有目录。

## 中断恢复

### 公证预检和续发

`--publish` 在编译前用 `notarytool history` 只读预检一次。凭据不可用、断网或响应异常时立即停止。断网时无法确认凭据有效，恢复后重新运行发布命令即可，避免花时间构建一个可能无法上传的包。

若预检后钥匙串又锁定，首次上传时工具明确报告本地找不到指定凭据，脚本会在私有目录 `$OUT/notary/` 记录未提交状态。恢复凭据后用普通 `--resume` 提交原包。脚本在上传前先消耗这条记录，中断或丢失响应后不会凭旧记录再次上传。只有输入和测试回执、缺少提交记录的旧目录不能据此续发。

候选仍须等于 `origin/main`。保留原输出目录和证据目录，在原提交上设置 `NOTARY_PROFILE` 和 `SPARKLE_ED_KEY_FILE`。拿到公证提交 ID 后，脚本会保存该 ID 和装订前的检查点。heavy 需要自动跑 L2 时仍加 `--auto-l2`。

```bash
# 已有 ID 就继续查询，明确记录未提交时才首次上传
scripts/release.sh "$VERSION" --resume --out "$OUT"

# 原提交长时间没结果时，明确要求再提交一次
scripts/release.sh "$VERSION" --resume --resubmit-notary --out "$OUT"
```

两条命令都会核对原版本、提交、档位、发布说明、装订前的 DMG 摘要、测试回执和公证记录，无需重新编译或重跑构建前测试。只有显式要求重提且 Apple 确认原提交仍为 `In Progress` 时，脚本才会把同一个已签名 DMG 再上传一次，改查新 ID。原提交已通过就直接装订。Apple 明确返回 `Invalid` 或 `Rejected` 时停止，不能续等或重提该记录。

上传结果不明且无法从历史中唯一确认 ID 时，脚本停止。按日志中的上传文件名和 SHA-256 核对候选，用 `notarytool history` 和 `notarytool info` 对账。脚本不接受手填 ID。

- 首次上传没有拿到 ID 时，只有上文明确记录本地缺凭据的情况可以续发。遇到 HTTP 401、403 或其他错误，先查明结果、解决问题，再重新构建。
- 重提前会先把原 ID 标为只能续等。若重提中断或结果不明，用普通 `--resume` 仍可查原 ID，脚本拒绝再次上传。若重提时明确缺少本地凭据或被拒绝授权（HTTP 401 或 403），原 ID 仍可续等，修复授权后也可再次明确要求重提。

要放弃本轮，运行 `scripts/release.sh "$VERSION" --abort --out "$OUT"`，保留本地 DMG，不取消 Apple 已收到的提交。

### 装订后的候选

装订会改变 DMG 字节。装订完成后，脚本重新计算最终摘要，用它生成输出目录顶层的测试回执和 `release-state`，再执行签名与公证票据校验、appcast、实启、相应档位的 L2 和发布检查。

- 两档均须保留私有的 `release-tests.json`。它记录本地测试结果、Swift 清理模式、档位、候选提交和最终 DMG 摘要，复用时内嵌已核对的记录。续发不接受新的测试记录，按已保存的快照核对提交、测试范围和摘要，无需重新探测工具版本。文件摘要写入 `release-state`。续发会复核这份回执，旧检查点缺少证明、文件缺失或内容不符时须重新构建，仍可用 `--abort` 清理。
- 正式发布在公证票据装订完成、测试回执写好后立即写入检查点 `release-state`，早于镜像检查、appcast、实启和 L2。之后任何一步中断都保留候选，不必重新编译、测试、签名或公证。
- 续发每次都从头复核候选：提交、版本、DMG 摘要、测试回执、签名、公证票据、Gatekeeper、内置运行环境和 CI。没有 `appcast.xml` 就补做，此时须重新提供 `SPARKLE_ED_KEY_FILE`；已有的 `appcast.xml` 用候选 App 内置的公钥核对签名，并核对最新一项的版本、构建号、DMG 大小与 DMG 签名，不需要私钥。没有 `release-smoke.json` 就按检查点记下的模式补跑实启。已有的回执只核对、不重跑，不符即停止。检查点存在只说明候选可以续发，不代表检查已通过。
- 脚本只对下列明确的短暂错误自动重试，每次都写入 `release.log`。次数用完或遇到其他错误即停止，不会放行：

  | 步骤 | 重试条件 | 上限 |
  | --- | --- | --- |
  | 装订与校验公证票据 | `stapler` 返回 68（票据服务异常）或单次超时；刚公证完、装订时票据尚查不到 | 6 次，约 10 分钟 |
  | 只读的 GitHub 查询、`git ls-remote`、`git fetch`（含分档） | 明确的网络错误：连接中断、超时、域名解析失败、TLS 握手中断，或 HTTP 502、503、504。认证失败、404、限流、证书错误等不重试 | 4 次，间隔 5、15、30 秒 |
  | 推送 tag | 网络错误，且随后查到远端没有这个 tag。已有本次的 tag 就继续，是别的对象就停止 | 3 次，间隔 5、10 秒 |
  | 公开草稿 | 网络错误，且随后查到仍是本次的草稿，并重新确认版本新于 Latest。已公开就继续 | 3 次，间隔 5、10 秒 |
  | 卸载候选镜像 | `hdiutil` 返回 16（卷正忙） | 10 次，共等待 45 秒 |
  | 最终 DMG 实启 | App 报告的下载错误全部是网络中断、超时、TLS 连接失败，或 HTTP 408、429、5xx，且 App 随后以 0 正常退出 | 3 次，每次都从空目录完整重跑；15 分钟后不再安排新的重试 |

- 创建草稿与上传附件不自动重做，因为 GitHub 允许同一 tag 有多份草稿，无法保证不重复。遇到网络错误时，只有草稿完整且通过全部核对才继续，否则回滚，再用原候选续发。回滚中的删除也不自动重做，未完成时由下一次续发或 `--abort` 对账。
- 脚本被强杀后候选镜像可能仍挂载，续发会停下并写明卷路径和 `hdiutil detach` 命令。卸载后再续发。
- 实启因其他原因失败时，先查 `release-smoke.log` 与 `release.log` 中各次的退出码，确认原因后再续发，不要靠反复续发碰运气。
- 卸载一直失败时，先用 `hdiutil detach` 手动卸下日志中的卷，再续发。
- 装订失败时，如果 DMG 字节未变且公证检查点仍完整，可用普通 `--resume` 再查原 ID 并装订。若 DMG 已变但尚未写入 `release-state`，须重新构建。
- 保留 `OUT` 和本轮证据目录。实启或下载中断、回执迟到、GitHub 上传或核对中断时，从原候选提交运行 `scripts/release.sh "$VERSION" --resume --out "$OUT"`。heavy 续发会在 `--evidence-timeout` 内等待原 L2 目录和两份回执就绪；若续发时传入 `--auto-l2` 且原私有证据目录中尚无通过校验的 L2 回执，脚本会用已验证摘要的原候选 DMG 克隆副本自动重新拉起 L2，已有合格回执则不重复启动。未公开且仍归属本次的 tag 与草稿会先对账、回滚，再用原 DMG 继续。操作中止用同样参数换成 `--abort`，清理可确认归属的远端状态并保留本地产物。
- 清理演练目录和挂载。各轮的阶段耗时写入私有输出目录的 `release.log`。
