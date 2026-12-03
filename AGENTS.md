# cchouse

Apple Silicon Mac 多账号 Claude 隔离客户端。

## 底线

- 固定节点和离线账号的唯一网卡走 `libcch_gateway.a`，绝不回退直连。显式选择本机网络才走 `VZNAT`，出口 IP 不隔离。暂停、换节点、代理退出、宿主换网或确认失联后 ≤1 秒撤流。静默故障的判定见[网络设计](docs/designs/41-silent-loss.md)。
- 无云端账号或遥测。代理凭据限存 `$CCHOUSE_HOME/secrets/<id>.json`（0600 原子写），不进入配置、日志、argv 或报告。
- 官方归档先验 SHA-256 再解包。不支持的数据布局（含老 `cchouse-cli`）及缺少 `layout-version` 的非空目录拒绝启动，保留原件。测试使用隔离的 `CCHOUSE_HOME` 与独立 App。

## 协作与验收

- 每单由一位处理人查证触发、问题与根因，选最小处置（修、删、归并或关闭），负责实施、CI、合流、合并和原单证据；审查分歧先与审稿人核证。主控只定归属、裁决真实阻塞并请求维护者授权，半小时复盘仅在有变化、阻塞或待裁决时简报。
- 独立 worker 用本仓可见的 Orca 会话与工作树，最多三条无文件冲突开发线。T3 子任务在当前会话完成。
- Bug 先红后绿。路径、网络或 VM 状态机改动及时跨模型复审。UI 按[规格](docs/ux/README.md)更新矩阵和快照，冻结项经作者批准。
- 合并前按当前 PR SHA 做一次独立审查，并以编译零警告、`scripts/privacy-audit.sh` 零发现和 CI 为准；合并后由另一位按实际合并 SHA 做一次验收，注明真机、真组件或替身再关单。实质变化或 P0/P1 修复只复核受影响部分。
- 发版只走 `scripts/release.sh`，按[发布手册](docs/releases/README.md)验收最终 DMG。盲审 P0/P1 修复后复审。
