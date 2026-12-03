# cchouse

Apple Silicon Mac 原生多账号 Claude 隔离客户端（SwiftUI/AppKit + Virtualization.framework + Rust 零直连网关 + Debian 13 ARM64）。

## 底线（任何改动不得降级）

- 客机唯一网卡走进程内 `libcch_gateway.a`。断网或换节点 ≤1 秒撤流，绝不直连回退。
- 无云端账号或遥测。代理凭据只存 `$CCHOUSE_HOME/secrets/<id>.json`（0600 原子写），不进配置、日志、argv、测试报告。
- 官方归档先验 SHA-256 再解包。遇到无 `layout-version` 的非空数据目录或旧布局，拒绝启动，不覆盖。
- 测试只用隔离的 `CCHOUSE_HOME`，不碰真实数据目录和 `/Applications` 里的 App。

## 改代码

- Bug 先写一个当前失败的测试，修完转绿。
- 交付前要求 0 warning、`scripts/privacy-audit.sh` 0 finding 和 CI 绿。
- 改路径策略、网络隔离或 VM 状态机，要做一次跨模型审查。
- UI 和流程以 `docs/ux/` 为准，改 UI 同步更新矩阵和快照。
- 发版只走 `scripts/release.sh`，流程见 [发布手册](docs/releases/README.md)。
- 先设计、审查、批准，再派实现与合并，流程见 [开发流程](docs/dev-process.md)。
