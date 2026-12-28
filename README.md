# cchouse

**在 Mac 上，给 Claude 一个独立的空间。安全、稳定、简单。** 首次启动会备好浏览器和 Claude Code，登录就能用。

**[下载 Mac 版](https://github.com/nana-fox/cchouse/releases/latest)** · [三步上手](#三步上手) · [使用文档](https://cchouse.app/docs/) · [官网](https://cchouse.app) · [交流群](#交流群) · [English](README.en.md)

免费开源，无需注册，无统计追踪。需要 M 系列芯片的 Mac、macOS 14 及以上，以及你自己的 Claude 账号。

<p align="center">
  <img src="docs/screenshots/overview.png" alt="cchouse 概览中的环境、登录状态、网络和项目文件夹" width="900">
</p>

## 为什么用 cchouse

- **安全**：登录资料与 Mac 分开，工具在环境里运行。共享哪些项目文件夹，由你决定。
- **稳定**：绑定自备线路后，环境只走这条线路。确认断线就暂停联网，不会改走 Mac 的网络。
- **简单**：浏览器和终端都在一个窗口里。关掉主窗口，任务继续在后台运行。

## 三步上手

1. **安装**：[下载 `.dmg`](https://github.com/nana-fox/cchouse/releases/latest)，把 cchouse 拖到「应用程序」，打开后等待首次准备完成。
2. **新建环境**：先试用就选「本机网络」。有自己的线路就选「独立网络」，粘贴网络链接。
3. **登录 Claude**：网页版先关掉创建窗口再到「浏览器」登录，Claude Code 在创建完成页点「登录 Claude」或在「终端」运行 `claude`。要处理项目，再到「概览」添加文件夹。

也可以用命令安装：

```bash
curl -fsSL https://cchouse.app/install.sh | bash
```

<p align="center">
  <img src="docs/screenshots/terminal.png" alt="cchouse 内置终端运行 Claude Code" width="900">
</p>

## 常见问题

**要花钱吗？**
cchouse 免费。Claude 订阅和自备线路的费用由各自的服务商收取。

**必须自备线路吗？**
不用。「本机网络」和 Mac 共用网络，不隔离出口 IP，也没有断线保护。「独立网络」有断线保护，出口 IP 由你的线路决定。[了解网络选择](https://cchouse.app/docs/network)

**Claude 会动我 Mac 上的文件吗？**
它默认能读写你共享的项目文件夹，改动会直接写回 Mac。其中的脚本和配置可能被 Mac 上的工具执行，请只共享信任的项目。[了解文件夹授权](https://cchouse.app/docs/workspace)

**能在我常用的终端里用吗？**
可以。在「设置」启用终端命令后，到已共享的项目目录运行 `cch claude`。[查看用法](https://cchouse.app/docs/cli)

**怎么升级和换 Mac？**
App 默认每天检查更新。换 Mac 时，可以导出加密备份再恢复，工作文件需另外拷贝。[查看备份范围](https://cchouse.app/docs/backup)

更多问题看[排查指南](https://cchouse.app/docs/troubleshooting)，或到 [Issues](https://github.com/nana-fox/cchouse/issues) 反馈。

## 交流群

安装、登录或使用时遇到问题，可以进微信群聊。发截图前，请遮住邮箱、IP 和网络链接。

<p align="center">
  <img src="https://cchouse.app/community/wechat.png" alt="cchouse 交流群的微信二维码" width="260">
</p>

二维码会定期更换，扫不了就到 [Issues](https://github.com/nana-fox/cchouse/issues) 留言。

## 参与开发

需要 Apple 芯片 Mac、Xcode、Python 3 和 Rust（rustup，stable）。

```bash
bash scripts/ci-native.sh test
bash app/scripts/build-app.sh
```

[技术与安全参考](https://cchouse.app/docs/reference) · [扩展开发](docs/plugins-dev-guide.md)

## 许可证

[MIT](LICENSE)。网关部分保留上游 [Apache 2.0](rust/cch-gateway/LICENSE)，详见[第三方声明](THIRD_PARTY_NOTICES.md)。
