# cchouse 发布手册

`scripts/release-tier.sh` 比较最近一次交付 arm64 App 的公开 Release 与候选提交。白名单上已有的纯文档、展示资源或静态文案可走 light。可用 `--tier heavy` 升档。

| 档位 | 验收 | 预计耗时 |
| --- | --- | --- |
| light | 从最终 DMG 启动真实 App，验证空目录冷启与布局 2 拒启 | 取决于组件下载速度 |
| heavy | 运行上述实测，加实体 Mac 的三网络模式 L2，以及两份桌面场景回执 | 30–65 分钟 |

验收记录绑定最终 DMG SHA-256、App 与 guestd 提交及内置 `runtime-manifest.json` 的 `disk_id`。heavy 的跨模型盲审只读代码，陌生人演练从最终 DMG 和 [用户 README](../../README.md) 起步。网络或节点改动另跑真实节点 L1。

## 启动与提交证据

配置 Developer ID `CODESIGN_IDENTITY` 和钥匙串 `NOTARY_PROFILE`，准备版本 `VERSION`、发布说明 `NOTES` 和新的输出目录 `OUT`。heavy 先更新源码 plist 版本。开发演练用 `--dry-run`。构建需要当前 Rust 工具链装有 `aarch64-unknown-linux-musl` target 与 `rust-lld`。

```bash
evidence="$(mktemp -d "${TMPDIR:-/tmp}/cchouse-release-evidence.XXXXXX")"
scripts/release.sh "$VERSION" --publish --wait-for-m1 --m1-evidence "$evidence" --notes-file "$NOTES" --out "$OUT"
```

light 在发布机的私有工作目录运行并生成 `release-smoke.json`。heavy 以脚本打印的候选 `DMG` 和证据子目录 `ROUND` 为准。在同提交的 Apple Silicon Mac 上，用隔离数据目录跑 L2 和两个桌面场景。若跨机器，先将本轮 `round.json` 放入权限为 0700 的证据目录。保留回执、报告及截图的修改时间再传回发布机。

```bash
CCH_GATE_DMG="$DMG" CCH_GATE_NODES="$NODES" \
  CCH_GATE_REPORT_DIR="$ROUND" scripts/m1-gate.sh L2

python3 -I scripts/release-acceptance.py scene "$ROUND" fresh-install "$DMG"
python3 -I scripts/release-acceptance.py scene "$ROUND" layout-2-refusal "$DMG"
```

`NODES` 是私有节点文件。L2 从隔离数据目录验证固定节点、离线、本机网络的出口和隔离。可通过 `CCH_GATE_DL_CACHE` 给出已下载完成的 `downloads/` 目录，用 APFS 克隆临时缓存后实测装盘。可用 `CCH_GATE_BASE` 指定来自同一清单的公共盘目录，直接克隆验证账号、网络与 CLI。

桌面验收使用最终 DMG 的 App。先以全新的私有 `CCHOUSE_HOME` 启动，确认下载、离线安装、欢迎页和布局 3，再以另一个私有目录写入 `layout-version=2` 和哨兵文件，确认 App 显示拒启且目录内容、标记与哨兵未变化。每次通过后执行对应的 `scene` 命令选择候选 App 窗口截图。发布机自动续跑，默认等 3600 秒，可用 `--evidence-timeout` 调整。公开附件只有 DMG 和 SHA256SUMS。其余材料留在私有目录。

## 中断恢复

- 保留 `OUT` 和本轮证据目录。回执迟到、GitHub 上传或回读中断时，从原候选提交运行 `scripts/release.sh "$VERSION" --resume --out "$OUT"`。未公开且仍归属本次的 tag 与草稿会先对账、回滚，再用原 DMG 继续。操作中止用同样参数换成 `--abort`，清理可确认归属的远端状态并保留本地产物。
- 如果公证提交结果不明，按日志中的上传文件名和候选 SHA-256 查 `notarytool history`，拿到 ID 后用 `notarytool info` 对账。此时尚未生成可续跑的已验证候选，重传由操作者决定。
- 清理演练目录和挂载。发布成功后提交脚本写入的 [耗时记录](耗时.md)，按各轮的私有 `release.log` 复盘超时环节。
