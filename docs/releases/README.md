# cchouse 发布手册

`scripts/release-tier.sh` 比较最近一次交付 arm64 App 的公开 Release 与候选提交。白名单上已有的纯文档、展示资源或静态文案可走 light。可用 `--tier heavy` 升档。

| 档位 | 验收 | 预计耗时 |
| --- | --- | --- |
| light | 从最终 DMG 运行真实官方底包安装器和模型 smoke，验证空数据根以及上一版底包的保留或替换 | 12–25 分钟 |
| heavy | 最终 DMG 实体 Mac L2，附桌面首装与上一版旧账号升级各自的回执及截图 | 30–65 分钟 |

light 的专用入口在正常 App 启动前执行，覆盖归档安装和模型状态。双击首启、旧版真实账号迁移、VM 启动与登录态由 heavy 演练验证。heavy 的跨模型盲审只读代码，陌生人演练只从最终 DMG 和 [用户 README](../../README.md) 起步。网络或节点改动另跑真实节点 L1。

## 启动与提交证据

配置 Developer ID `CODESIGN_IDENTITY` 和钥匙串 `NOTARY_PROFILE`，准备版本 `VERSION`、发布说明 `NOTES` 和新的输出目录 `OUT`。heavy 先更新源码 plist 版本。开发演练用 `--dry-run`。

```bash
evidence="$(mktemp -d "${TMPDIR:-/tmp}/cchouse-release-evidence.XXXXXX")"
scripts/release.sh "$VERSION" --publish --wait-for-m1 --m1-evidence "$evidence" --notes-file "$NOTES" --out "$OUT"
```

light 在发布机的私有工作目录运行并生成 `release-smoke.json`。heavy 以脚本打印的候选 `DMG` 和证据子目录 `ROUND` 为准。在同提交的 Apple Silicon Mac 上，用隔离数据目录跑 L2 和两个桌面场景。若跨机器，先将本轮 `round.json` 放入权限为 0700 的证据目录。保留回执、报告及截图的修改时间再传回发布机。

```bash
CCH_GATE_DMG="$DMG" CCH_GATE_BASE_ARCHIVE="$ARCHIVE" CCH_GATE_NODES="$NODES" \
  CCH_GATE_REPORT_DIR="$ROUND" scripts/m1-gate.sh L2

python3 -I scripts/release-acceptance.py scene "$ROUND" fresh-install "$DMG"
python3 -I scripts/release-acceptance.py scene "$ROUND" previous-base-upgrade "$DMG"
```

`ARCHIVE` 是候选锁定的官方底包，`NODES` 是私有节点文件。升级演练使用分档日志中上一公开 App tag 固定的底包，其版本与 SHA-256 写在 `round.json`。每个桌面场景通过后执行对应的 `scene` 命令，选择候选 App 窗口截图。命令在本轮的 `fresh-install/` 或 `previous-base-upgrade/` 中生成图片与回执。发布机自动续跑，默认等 3600 秒，可用 `--evidence-timeout` 调整。公开附件只有 DMG 和 SHA256SUMS。其余验收材料留在私有目录。

## 中断恢复

- 保留 `OUT` 和本轮证据目录。回执迟到、GitHub 上传或回读中断时，从原候选提交运行 `scripts/release.sh "$VERSION" --resume --out "$OUT"`。未公开且仍归属本次的 tag 与草稿会先对账、回滚，再用原 DMG 继续。操作中止用同样参数换成 `--abort`，清理可确认归属的远端状态并保留本地产物。
- 如果公证提交结果不明，按日志中的上传文件名和候选 SHA-256 查 `notarytool history`，拿到 ID 后用 `notarytool info` 对账。此时尚未生成可续跑的已验证候选，重传由操作者决定。
- 清理演练目录和挂载。发布成功后提交脚本写入的 [耗时记录](耗时.md)，按各轮的私有 `release.log` 复盘超时环节。
