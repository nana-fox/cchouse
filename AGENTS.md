# cchouse · 项目协作与交付规矩

Apple Silicon Mac 原生多账号 Claude 隔离客户端（SwiftUI/AppKit + Virtualization.framework + Rust 零直连网关 + Debian 13 ARM64）。

## 核心底线

- 客机唯一网卡走 `VZFileHandleNetworkDeviceAttachment` 接入 `libcch_gateway.a`。断网或换节点 ≤1 秒撤流，绝不直连回退。
- 无云端账号或遥测。代理凭据只在 `$CCHOUSE_HOME/secrets/<id>.json` 以 `0600` 原子写入。严禁进入配置、日志、argv 或测试报告。
- 官方归档先校验 SHA-256 再解包。默认数据目录为 `~/Library/Application Support/cchouse/`，遇到无 `layout-version` 的非空目录或旧 `cchouse-cli` 布局拒绝启动，禁止覆盖。

## 协作与交付门禁

- 独立 worker 一律由 `orca orchestration worker-start` 在本仓启动。测试使用隔离 `CCHOUSE_HOME`，收尾清理临时目录和挂载。
- 开工冻结接口、产物格式和安全隐私不变量。先列依赖和预计用时，互不依赖的步骤并行，最多 3 条无文件冲突的开发线。每个候选只做一次正式 Release App 构建。
- 新发现当场标「本版」或「下一版」。冻结后只收 P0/P1，其余开 GitHub Issue 并挂下一版 milestone。
- Bug 先写当前失败的自动断言，修完留存转绿证据。门禁改动先在开发版运行。新增门禁写明防的故障和耗时（分钟）。
- 每条开发线交付要求 0 warning、`privacy-audit.sh` 0 finding 和 GitHub Actions 干净环境 CI 全绿。报告区分真机与替身。网络或节点相关 heavy 另跑真实节点 L1。
- 改路径策略、网络隔离或 VM 状态机时立即做跨模型对抗审查。盲审只拦 P0/P1，同类问题一次查全，最多两轮，最后一轮审全量 diff。P0/P1 当场修复并复审。

## UI 规格与发布硬红线

- UI 和流程以 `docs/ux/README.md`、`docs/ux/matrix/` 和 `docs/ux/shots/` + `docs/ux/preview.html` 为准。先落矩阵或离屏回归，改动同步更新矩阵及快照。冻结默认项须作者批准。
- 主页面与弹窗区分 `surface: .page | .sheet`，主页面禁用「关闭此窗口」等文案。下载显示「已下载 / 总量 MB · 速度 MB/s」。准备或下载时禁用「+ 新建账号」和 ⌘N。
- 唯一发布口 `scripts/release.sh`。以 `scripts/release-tier.sh` 的整段 diff 判定为准。两档都清理重编，核验版本、提交、签名和公证，草稿回读一致后公开。
- light 在最终 DMG 上执行空目录首装及上一版官方底包验证，机器回执绑定 DMG、提交和底包。heavy 保留最终 DMG 的 `m1-gate.sh L2`（含 `CCH_HOSTILE=1` 验证）和双场景截图。
- heavy 发版前安排两道信息隔离检查。跨模型盲审只读代码，陌生人真机演练只从最终 DMG 和 README 起步，附关键截图。
- 发版后检查 [发版耗时](docs/releases/耗时.md)。超预算就复盘并精简流程。
