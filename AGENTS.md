# cchouse · 项目协作与交付规矩

Apple Silicon Mac 原生多账号 Claude 隔离客户端（SwiftUI/AppKit + Virtualization.framework + Rust 零直连网关 + Debian 13 ARM64）。

## 核心底线
1. **零直连隔离**：客机唯一网卡走 `VZFileHandleNetworkDeviceAttachment` 接入进程内 `libcch_gateway.a`，断网/换节点 ≤1 秒撤流，绝不直连回退。
2. **零云端 & 零明文泄漏**：无云端账号/遥测；代理凭据只存 `$CCHOUSE_HOME/secrets/<id>.json`（`0600` 原子写），严禁写入 `config.json`、日志、命令行 `argv` 或测试报告。
3. **老数据守卫**：默认数据目录为 `~/Library/Application Support/cchouse/`，自带 `layout-version` 标记；遇到无标记的非空目录或老 `cchouse-cli` 布局直接拒绝启动，绝不覆盖。

## 协作与交付门禁（不靠口头提醒）
1. **可见会话与仓隔离**：所有独立 worker（含 `antigravity`、`claude`、`codex`）一律用 `orca orchestration worker-start` 开在本仓根目录，不在其他项目里混开，不藏在黑盒 subagent 里。
2. **能并行就并行**：只读 Code Review、UI 视觉对齐、真机 QA 与互不冲突的代码修改同步推进。
3. **无打扰 GUI 测试**：操控 macOS 界面默认走 `orca-computer-use` 后台模式，用隔离 `CCHOUSE_HOME` 与非隐藏临时目录，绝不碰用户真实项目目录。
4. **过关标准（单测全绿 ≠ 完成）**：
   - 跨模型交叉 Code Review（同时查功能、架构、单一事实来源与安全）；
   - 无 mock 真组件集成测试（`scripts/m1-gate.sh` + 真实节点/真 VM 验证）；
   - 凡涉及 UI 改动，必须对照 `docs/design-demo.html` 核验实机截图。
