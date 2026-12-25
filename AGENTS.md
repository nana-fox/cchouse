# cchouse

Apple Silicon Mac 上的 Claude 独立环境客户端。对外介绍主打安全、稳定、简单，单个账号也要成立，不以多账号为主线。README 只写多数用户关心的内容，操作细节、边界和参考资料写进教程。

## 底线

- 固定节点和离线账号的唯一网卡走 `libcch_gateway.a`，绝不回退直连。显式选择本机网络才走 `VZNAT`，出口 IP 不隔离。暂停、换节点、代理退出、宿主换网或确认失联后 ≤1 秒撤流。静默故障的判定见[网络设计](docs/designs/41-silent-loss.md)。
- 无云端账号或遥测。代理凭据限存 `$CCHOUSE_HOME/secrets/<id>.json`（0600 原子写），不进入配置、日志、argv 或报告。
- 官方归档先验 SHA-256 再解包。不支持的数据布局（含老 `cchouse-cli`）及缺少 `layout-version` 的非空目录拒绝启动，保留原件。测试使用隔离的 `CCHOUSE_HOME` 与独立 App。

## 协作与验收

- `main` 主工作区仅用于只读排查、调研、复盘和发版，禁止直接修改代码或提交。所有改动都在本仓可见的独立 Orca worktree 与分支（`fix/...`、`feat/...`、`docs/...`、`release/...`）实施。不设硬性并行条数上限，按文件边界无冲突及本机资源余量灵活并行，子任务仅在当前独立任务分支内完成，PR 合并或关闭后立即清理对应 worktree 与分支。
- 每单由一位处理人查证根因，选最小处置（修、删、归并或关闭），负责实施、CI、合流和原单证据；审查分歧先与审稿人核证。同一版本只设一位总控定归属、划文件边界、排合流顺序、裁决真实阻塞并请求维护者授权，有阻塞或待裁决时再简报。
- 采用主干合流：PR 直接合入 `main`，每次合并保持 `main` 可编译且 CI 绿；不建长期 release 集成分支（紧急补丁确需时可从发布 tag 临时拉分支），版本范围由 GitHub Milestone 管理。
- 分级验收：
  - **T1 轻量**（纯文档/文案、CI 或测试脚本微调）：免建单，独立分支 + PR + `scripts/privacy-audit.sh` 零发现 + CI 绿 + 自查后即可合并关单。
  - **T2 常规**（普通 UI 交互/弹窗、一般功能与 Bug、普通 CLI）：建/关联 Issue（挂目标 Milestone）+ 先红后绿测试（本地默认只跑零警告编译与受影响单测，整改复跑原失败及受影响路径，全量回归留给 CI 或发版门禁）+ PR + 按当前 PR SHA 一次独立审查 + 编译零警告、`scripts/privacy-audit.sh` 零发现、CI 绿（改界面布局或交互时按[规格](docs/ux/README.md)确认设计、更新 L2 文本矩阵 golden 并通过离屏渲染校验（不在 `docs/ux/` 提交渲染 PNG），在 PR 附 `scripts/ux-live-audit.sh` 浅色与深色截图；冻结项经作者批准），合并即关单，不再强制第二人合并后验收。
  - **T3 核心底线**（网络隔离 `rust/`、凭据存储、数据布局守卫、VM 状态机、签名/公证/核心发布门禁脚本）：建/关联 Issue（挂目标 Milestone）+ 完整测试 + 跨模型合前复审 + CI 绿 + 合并后由另一位按实际合并 SHA 独立验收（注明真机、真组件或替身证据）再关单；拆成多个 PR 的大单，验收集中到最后一个 PR。P0/P1 修复后只复核受影响部分。
- 文档与官网同步：凡新增、修改或删除用户可见功能、交互路径、界面外观、网络/安全边界或支持的平台能力且与对外文档不一致时，须同步检查并更新 `README.md`、`README.en.md`、`docs/screenshots/{overview,terminal}.png`（可用 `scripts/capture-showcase.sh` 重拍）及官方网站文案与视觉素材，不在发版后再补。
- 发版：日常本机自测使用 `scripts/dev-run.sh`；正式发版由总控按 Milestone 攒批统一收口，允许在合入前由总控统一提一个薄封板 PR（仅改 `app/Resources/Info.plist` 版本号，配合 CI `version-bump` 快速通道），待 `main` 的 `push` CI 全绿后再走 `scripts/release.sh`，按[发布手册](docs/releases/README.md)验收最终 DMG。
