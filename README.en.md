# cchouse

**Give Claude its own space on your Mac. Secure, stable and simple.** You choose which project folders on your Mac to share with it. Once you bind your own proxy link, a disconnect takes the environment offline instead of switching to your Mac’s network. The browser and Claude Code are set up on first launch, so you just sign in.

**[Download for Mac](https://github.com/nana-fox/cchouse/releases/latest)** · [Three steps to start](#three-steps-to-start) · [Documentation (Chinese)](https://cchouse.app/docs/) · [Website](https://cchouse.app) · [中文](README.md)

Free and open source. No sign-up or telemetry. You need a Mac with an M-series chip, macOS 14 or later, and your own Claude account. The app interface is in Chinese.

<p align="center">
  <img src="docs/screenshots/overview.png" alt="Environment overview with sign-in status, network and shared project folders" width="900">
</p>

## Why cchouse

- **Secure**: sign-in data and installed tools live in the environment, separate from your Mac. You decide which project folders to share.
- **Stable**: once you bind your own proxy link, the environment uses only that route. When a disconnect is confirmed, it goes offline instead of switching to your Mac’s network.
- **Simple**: the browser and terminal share one window, ready once you sign in. Close the main window and your tasks keep running in the background.

## Three steps to start

1. **Install**: [download the `.dmg`](https://github.com/nana-fox/cchouse/releases/latest), drag cchouse into **Applications**, open it and wait for first-time setup to finish.
2. **Create an environment**: choose **Local Network** (本机网络) to try it out. If you have your own proxy link, choose **Dedicated network** (独立网络) and paste it.
3. **Sign in to Claude**: use **Browser** (浏览器) for the web app, or click **Sign in to Claude** (登录 Claude) for Claude Code. To work on a project, add its folder in **Overview** (概览).

You can also install from the command line:

```bash
curl -fsSL https://cchouse.app/install.sh | bash
```

<p align="center">
  <img src="docs/screenshots/terminal.png" alt="Claude Code running inside the built-in terminal" width="900">
</p>

## Common questions

The linked guides are in Chinese.

**Does it cost anything?**
cchouse is free. Your Claude subscription and proxy service are billed by their own providers.

**Do I need my own proxy link?**
No. Local Network shares your Mac’s connection. It does not isolate your exit IP and has no disconnect protection. For a separate exit or disconnect protection, use a dedicated network. [Network options](https://cchouse.app/docs/network)

**Can Claude change files on my Mac?**
It can read and write the project folders you share, and changes are saved straight to your Mac. Scripts and settings in those folders may be run by tools on your Mac, so share only projects you trust. [Project folders](https://cchouse.app/docs/workspace)

**Can I use my usual terminal?**
Yes. Enable the terminal command in **Settings** (设置), then run `cch claude` in a shared project folder. [Terminal guide](https://cchouse.app/docs/cli)

**How do I update or move to a new Mac?**
The app checks for updates daily by default. To move, export an encrypted backup and restore it on the new Mac. Copy project files separately. [What backups include](https://cchouse.app/docs/backup)

For anything else, see [Troubleshooting](https://cchouse.app/docs/troubleshooting) or open an [issue](https://github.com/nana-fox/cchouse/issues).

## Development

You need an Apple silicon Mac, Xcode, Python 3 and Rust (rustup, stable).

```bash
bash scripts/ci-native.sh test
bash app/scripts/build-app.sh
```

[Technical and security reference](https://cchouse.app/docs/reference) · [Extension development](docs/plugins-dev-guide.md) (both in Chinese)

## License

[MIT](LICENSE). The gateway keeps its upstream [Apache 2.0 license](rust/cch-gateway/LICENSE). See [third-party notices](THIRD_PARTY_NOTICES.md).
