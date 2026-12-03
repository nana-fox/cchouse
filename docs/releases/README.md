# cchouse 发布手册

`scripts/release-tier.sh` 比较最近一次公开发版与候选提交的完整差异。只有白名单上已有的纯文档、展示资源或静态文案可走 light。可用 `--tier heavy` 升档。

| 档位 | 验收 | 预计耗时 |
| --- | --- | --- |
| light | 最终 DMG 自动跑空目录首装和上一版官方底包验证，生成 `release-smoke.json` | 12–25 分钟 |
| heavy | 最终 DMG 跑 Apple Silicon 真机 L2，附首装和上一版底包升级截图 | 30–65 分钟 |

heavy 发版前安排两道信息隔离检查。跨模型盲审只读代码，陌生人真机演练只从最终 DMG 和 [用户 README](../../README.md) 起步。用隔离数据目录验证既有账号升级、启动和 Claude Code 登录态。涉及网络或节点的改动另跑真实节点 L1。

## 启动与提交证据

在候选 checkout 配置 Developer ID `CODESIGN_IDENTITY` 和钥匙串 `NOTARY_PROFILE`，准备版本号 `VERSION` 和发布说明 `NOTES`。heavy 先更新源码 plist 版本。开发版演练用 `--dry-run`。

```bash
evidence="$(mktemp -d "${TMPDIR:-/tmp}/cchouse-release-evidence.XXXXXX")"
scripts/release.sh "$VERSION" --publish --wait-for-m1 --m1-evidence "$evidence" --notes-file "$NOTES"
```

light 自动产生回执。heavy 拿到脚本打印的 `DMG` 后，在同提交 checkout 的 Apple Silicon Mac 上执行下列命令。`ARCHIVE` 是候选锁定的官方底包，`NODES` 是私有节点文件。

```bash
CCH_GATE_DMG="$DMG" CCH_GATE_BASE_ARCHIVE="$ARCHIVE" CCH_GATE_NODES="$NODES" \
  CCH_GATE_REPORT_DIR="$evidence" scripts/m1-gate.sh L2
```

将 L2 JSON、报告和两组截图交到发布机的证据目录。截图放入 `fresh-install/` 和 `previous-base-upgrade/`。证据校验通过后自动续跑，默认等 3600 秒，可用 `--evidence-timeout` 调整。结束后清理演练目录和挂载。

发布成功后提交脚本写入的 [耗时记录](耗时.md)。对照预算和本地 `release.log` 复盘超时环节。
