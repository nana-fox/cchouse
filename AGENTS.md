# cchouse · 项目协作与交付规矩

Apple Silicon Mac 原生多账号 Claude 隔离客户端（SwiftUI/AppKit + Virtualization.framework + Rust 零直连网关 + Debian 13 ARM64）。

## 核心底线
1. **零直连隔离**：客机唯一网卡走 `VZFileHandleNetworkDeviceAttachment` 接入进程内 `libcch_gateway.a`，断网/换节点 ≤1 秒撤流，绝不直连回退。
2. **零云端 & 零明文泄漏**：无云端账号/遥测；代理凭据只存 `$CCHOUSE_HOME/secrets/<id>.json`（`0600` 原子写），严禁写入 `config.json`、日志、命令行 `argv` 或测试报告。
3. **老数据守卫**：默认数据目录为 `~/Library/Application Support/cchouse/`，自带 `layout-version` 标记；遇到无标记的非空目录或老 `cchouse-cli` 布局直接拒绝启动，绝不覆盖。

## 协作与交付门禁（不靠口头提醒）
1. **可见会话与仓隔离**：所有独立 worker（含 `antigravity`、`claude`、`codex`）一律用 `orca orchestration worker-start` 开在本仓根目录，不在其他项目里混开，不藏在黑盒 subagent 里。
2. **Day 0 契约三件套**：每个版本开工前一次冻死接口协议、产物格式与安全/隐私不变量；每条开发线交卷必跑 0 warning 与 `privacy-audit.sh`，并明确标注哪些是真机实测、哪些仅是 mock 单测。
3. **三线并行 + 流水线验收**：最多 3 条零文件冲突开发线并行；每波合拢后只编 1 次 Release `.app`，并行拉起不带开发记忆的全新外部盲审 + 后台 `orca-computer-use` 真机演练（用隔离 `CCHOUSE_HOME` 与非隐藏临时目录，绝不碰用户真实项目目录）。
4. **过关标准（单测全绿 ≠ 完成）**：
   - **先复现再修 Loop**：所有 bug/Issue 先写一个当前失败的自动测试或脚本断言，修完转绿并附「修前失败 → 修后通过」证据；
   - **安全边界即刻对抗审**：改动路径策略、网络隔离或 VM 状态机时，立即做一次跨模型对抗审查，不拖到发版前；
   - **发版前两道信息隔离一次性检查**（不带开发记忆）：① 只读代码的跨模型盲审（功能/架构/隐私/安全）；② 禁读代码的陌生人真机演练（从最终 `.dmg` 与 README 起步，附关键截图链）；
   - 无 mock 真组件集成测试（`scripts/m1-gate.sh` + `CCH_HOSTILE=1` 恶劣环境检查）与 GitHub Actions 干净环境 CI 全绿。

## UI 规格与发布硬红线
1. **先锁矩阵再改 UI**：所有交互与界面真相在 `docs/ux/README.md`（L1 意图与冻结项）、`docs/ux/matrix/*.md|json`（L2 测试生成的全状态矩阵）与 `docs/ux/shots/*.png` + `docs/ux/preview.html`（L3 真实渲染快照）；改 UI/流程必须同步更新矩阵与快照，改冻结默认项须经作者明确批准。
2. **先复现红灯再修绿**：UI/流程类 bug 必须先落成矩阵不变式、冻结项或离屏布局测试，严禁只在 View 里打临时补丁。
3. **页面与弹窗文案强分离 + 进度带量纲**：主页面与弹窗按 `surface: .page | .sheet` 分开，主页面禁用「关闭此窗口」类文案；所有下载统一显示 `已下载 / 总量 MB · 速度 MB/s`；准备/下载期间全局禁用 `+ 新建账号` 与 `⌘N`。
4. **跨模型盲审 P0 / P1 零豁免**：盲审报出的 P0/P1 必须当场修完复审，禁止口头解释绕过或拖到下版。
5. **唯一发布口 `scripts/release.sh`**：强制清理重编、核验 `CFBundleShortVersionString` + `CCHGitCommit` + 签名，并对最终 DMG 跑「全新空目录 + 上一版旧底包升级」双场景验证留痕后才准发 Release。
