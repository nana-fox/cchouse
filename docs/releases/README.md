# cchouse 发布手册

`scripts/release-tier.sh` 比较最近一次交付 arm64 App 的公开 Release 与候选提交。白名单上已有的纯文档、展示资源或静态文案可走 light。可用 `--tier heavy` 升档。

基线取与远端一致的注释 tag 所指提交，同时核对已发布 DMG 的摘要与 `SHA256SUMS`。发布说明或标签中的提交 marker 可选，存在时须与 tag 一致。

- 变动全部匹配路径规则时自动走 light。新增和删除的普通文件也按路径判断。App 的 `Info.plist` 仅限版本键变化。 [light 白名单](../../scripts/release-tier-allowlist.txt)
- 白名单外的变动默认走 heavy。维护者确认变动未触及硬底线后，可传 `--tier light --reason "理由"`，理由写入本地 `release-acceptance.json`。
- 触及网络、VM、存储、凭据、运行环境清单、依赖锁文件或发布门禁等硬底线时强制 heavy。基线无法核验时也强制 heavy。

| 档位 | 验收 | 预计耗时 |
| --- | --- | --- |
| light | 从最终 DMG 启动真实 App，验证空目录冷启与布局 2 拒启 | 取决于组件下载速度 |
| heavy | 运行上述实测，加实体 Mac 的三网络模式 L2 | 取决于组件下载与 L2 用时 |

验收记录绑定最终 DMG SHA-256、App 与 guestd 提交及内置 `runtime-manifest.json` 的 `disk_id`。大版本或架构大改时按需抽查代码盲审和陌生人演练，演练从最终 DMG 和用户 README 起步。网络或节点改动另跑真实节点 L1。 [用户 README](../../README.md)

## 启动与提交证据

配置 Developer ID `CODESIGN_IDENTITY` 和钥匙串 `NOTARY_PROFILE`，准备版本 `VERSION`、发布说明 `NOTES` 和新的输出目录 `OUT`。heavy 先更新源码 plist 版本。开发演练用 `--dry-run`。构建需要当前 Rust 工具链装有 `aarch64-unknown-linux-musl` target 与 `rust-lld`。

两个档位的正式发布均要求候选等于 `origin/main`，且同一 SHA 的 GitHub `push` CI 已全量通过。发布脚本清理本地 Swift 构建产物并复用 CI 测试结果。需要再跑本地测试时传 `--run-tests`，`--dry-run` 默认执行测试。正式 DMG 仍需签名、公证、成品与发布说明隐私审计，以及对成品运行自动首启和布局 2 拒启 smoke。

```bash
evidence="$(mktemp -d "${TMPDIR:-/tmp}/cchouse-release-evidence.XXXXXX")"
scripts/release.sh "$VERSION" --publish --wait-for-m1 --m1-evidence "$evidence" --notes-file "$NOTES" --out "$OUT"
```

两个档位都在发布机生成 `release-smoke.json`。heavy 等待脚本打印候选 `DMG` 和证据子目录 `ROUND`，再在同提交的 Apple Silicon Mac 上用隔离数据目录跑 L2。若跨机器，先将本轮 `round.json` 放入权限为 0700 的证据目录。保留 `m1-result.json`、`m1-result.md` 的修改时间传回发布机。

```bash
CCH_GATE_DMG="$DMG" CCH_GATE_NODES="$NODES" \
  CCH_GATE_REPORT_DIR="$ROUND" scripts/m1-gate.sh L2
```

`NODES` 是私有节点文件。L2 从隔离数据目录验证固定节点、离线、本机网络的出口和隔离。默认复用 `~/Library/Caches/cchouse-gate/base/<disk_id>/` 下的公共盘。缓存缺失或校验失败时重新执行宿主首启准备，通过清单与 raw、EFI SHA-256 校验后才写入缓存。也可用 `CCH_GATE_BASE` 显式指定已匹配清单的公共盘目录，或用 `CCH_GATE_DL_CACHE` 提供已下载的 `downloads/` 目录。L2 拒绝使用 cchouse 用户数据目录。

发布机收到通过校验的 L2 回执后自动续跑，默认等待 3600 秒，可用 `--evidence-timeout` 调整。公开附件只有 DMG 和 SHA256SUMS。其余材料留在私有目录。

## 中断恢复

- 保留 `OUT` 和本轮证据目录。回执迟到、GitHub 上传或回读中断时，从原候选提交运行 `scripts/release.sh "$VERSION" --resume --out "$OUT"`。未公开且仍归属本次的 tag 与草稿会先对账、回滚，再用原 DMG 继续。操作中止用同样参数换成 `--abort`，清理可确认归属的远端状态并保留本地产物。
- 如果公证提交结果不明，按日志中的上传文件名和候选 SHA-256 查 `notarytool history`，拿到 ID 后用 `notarytool info` 对账。此时尚未生成可续跑的已验证候选，重传由操作者决定。
- 清理演练目录和挂载。各轮的阶段耗时写入私有输出目录的 `release.log`。
