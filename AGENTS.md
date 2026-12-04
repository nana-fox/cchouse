# cchouse

Apple Silicon Mac 多账号 Claude 隔离客户端。

## 底线

- 固定节点和离线账号的唯一网卡走 `libcch_gateway.a`，绝不回退直连。显式选择本机网络才走 `VZNAT`，出口 IP 不隔离。暂停、换节点、代理退出、宿主换网或确认失联后 ≤1 秒撤流。静默故障的判定见[网络设计](docs/designs/41-silent-loss.md)。
- 无云端账号或遥测。代理凭据限存 `$CCHOUSE_HOME/secrets/<id>.json`（0600 原子写），不进入配置、日志、argv 或报告。
- 官方归档先验 SHA-256 再解包。不支持的数据布局（含老 `cchouse-cli`）及缺少 `layout-version` 的非空目录拒绝启动，保留原件。测试使用隔离的 `CCHOUSE_HOME` 与独立 App。

## 协作与验收

- `main` 主工作区仅用于只读排查、调研、复盘和发版，禁止直接修改代码或提交。反馈先只读查证并对齐方案；功能、Bug 或架构改动须先建/关联 Issue（挂目标 Milestone），并在本仓可见的独立 Orca worktree 与分支（`fix/...`、`feat/...`、`docs/...`、`release/...`）实施（几行纯文案/错别字可直接小 PR）。
- 每单由一位处理人查证触发、问题与根因，选最小处置（修、删、归并或关闭），负责实施、CI、合流、合并和原单证据；审查分歧先与审稿人核证。同一版本只设一位总控定归属、划文件边界、排合流顺序、裁决真实阻塞并请求维护者授权，半小时复盘仅在有变化、阻塞或待裁决时简报。
- 最多三条无文件冲突并行开发线；T3 子任务仅在当前独立任务分支内完成，不在 `main` 主工作区直接改动。PR 合并或关闭后立即清理对应 Orca worktree 与分支。
- 采用主干合流：所有功能与修复 PR 直接合入 `main`（每次合并保持 `main` 可编译且 CI 绿），不建长期 release 集成分支（紧急补丁确需时可从发布 tag 临时拉分支），版本范围由 GitHub Milestone 管理。
- Bug 先红后绿。路径、网络或 VM 状态机改动及时跨模型复审。UI 按[规格](docs/ux/README.md)更新矩阵和快照，冻结项经作者批准。
- 合并前按当前 PR SHA 做一次独立审查，并以编译零警告、`scripts/privacy-audit.sh` 零发现和 CI 为准；合并后由另一位按实际合并 SHA 做一次验收，注明真机、真组件或替身再关单（拆成多个 PR 的大单，中间底座 PR 完成合前独立审查与 PR CI 转绿即可合入，合并后验收集中到最后一个 PR 统一完成）。实质变化或 P0/P1 修复只复核受影响部分。
- 封板时只提一个薄 `release/vX.Y.Z -> main`（或 `vX.Y.Z-release-candidate -> main`）PR 更新版本号、清单与文档，合入且 `main` `push` CI 绿后再走 `scripts/release.sh`，按[发布手册](docs/releases/README.md)验收最终 DMG。盲审 P0/P1 修复后复审。
