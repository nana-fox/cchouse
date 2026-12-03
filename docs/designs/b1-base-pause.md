# B1 · 底包下载暂停与报错（#24 / #52 / #37）

档位 M。基线 `96190e8`；实现见分支 `ddnio/v018-b1-base-pause`（draft PR #60）。

## 1. 要解决什么
- **#24**：用户点「取消」下载后重开 App，首屏又自动开始下载。复现步骤：空目录首次启动 → 下载中点「取消」→ 退出再打开 → 下载自动开始。
- **#52**：取消后标题仍是「正在准备 cchouse」，按钮写「下载」或「继续」，看不出下载已经暂停，也看不出点了会续传还是从头下载。
- **#37**：下载失败（404/410、连不上主机）的提示仍指向已经不存在的「高级选项」。

## 2. 改法
- **`BaseSetup.swift`**
  - 新增 `@Published private(set) var downloadPaused`，`init` 时从标记文件读入。
  - 新增 `BaseDownloadPause` 结构，负责读写 `run/base-paused.plist`：0600 原子写，按数据根各存一份，不用 UserDefaults。文件名不以 `base-download-` 或 `base-staging-` 开头，所以启动时的 `cleanLeftovers` 不会把它清掉。
  - 何时置位：`cancel()` 时如果有正在进行的下载（`download != nil`），立即置位，不等断点数据回来。如果取消的是安装（`installer`），那是回滚，不置位。
  - 何时清除：用户点「继续下载」或「重新下载」，即 `startDownload` 时；或者 `install` 成功时。`discardResume` 时不清除，暂停保持，按钮变为「重新下载」。
  - 怎么区分主动取消和意外中断：只有 `cancel()` 会写标记。断网走下载的 failure 回调，崩溃根本不经过 `cancel()`，这两种情况都没有标记，所以照旧自动续传。
  - 怎么挡迟到回调：新增 `downloadGeneration`，每次 `startDownload` 和每次 `discardResume` 都加 1。断点回调带着发起时的代际，统一走 `resumeDataArrived(_:generation:)`，代际不等于当前值就丢弃。这样取消后才到的当代断点仍然保存，而重新下载或丢弃断点之后才到的旧断点不会被写回去。
  - #37（来自 #38）：失败文案统一改为指向「其他来源」和「从文件导入…」。
- **`UI/Specs/SetupScreenSpec.swift`**
  - `SetupSnapshot` 增加 `downloadPaused` 输入。
  - `derive` 计算暂停态，条件是：用户已暂停、没有底包、当前没在工作、没有失败。暂停态下：
    - 标题为「运行环境下载已暂停」，排在「需要更新运行环境」和「更新运行环境」之后；
    - `autoAction` 不再是 `downloadBase`；
    - spec 带出 `downloadPaused`。
  - `primaryTitle` 的按钮文字：有断点时为「继续下载」（原来是「继续」）；失败时为「重试」；暂停且无断点时为「重新下载」；其余情况不变。
- **`UI/BaseSetupView.swift`**：`Facts` 增加 `downloadPaused`，`liveFacts` 从 `setup` 读取。View 本身不加任何分支判断。「其他来源」里的「重新下载」只调 `discardResume()`：丢弃断点、保持暂停，由用户再点主按钮开始（R1 P2）。
- **测试钩子**：`BaseSetup.allowsLoopbackHTTPForTesting`（实例级，`#if DEBUG`，Release 产物里没有）只放行 `http://127.0.0.1`，让测试用本地 Range 源跑真实 URLSession 续传；其他 http 地址照旧拒绝。`app/scripts/build-app.sh` 每次打包都跑 `scripts/check-release-test-hooks.sh`，Release 二进制里出现 cchouse 自己的 `*ForTesting` 符号就失败。
- **重定向（R2）**：`BaseDownload` 实现 `willPerformHTTPRedirection`，每一跳只放行 https（官方资产 GitHub → https 对象存储照常）；非 https 跳转不跟随，取消传输，提示「下载地址跳转到了不安全的地址（非 HTTPS）」，不留断点、不置暂停。
- **部分下载文件（R2 复核后）**：不主动删除。URLSession 的临时文件 `CFNetworkDownload_*.tmp` 位于同一用户所有进程共享的临时目录，文件名只出现在系统私有的续传数据里，无法证明归属；R2 一度按文件名删除，复核指出可能删到其他应用的文件，已整段去掉。丢弃断点只清 `run/base-resume.plist`，下次从头下载；已下载部分由系统回收。与此前 L1 表述「只清除已下载数据」的行为差异已在 `docs/ux/README.md` 单列并标明待维护者裁决（未作为已冻结决定）。`testIssue24DiscardNeverDeletesFilesInTheSharedTempDirectory` 锁定：仅出现在无关字段、显式键以及迟到回调里的同目录诱饵文件在丢弃后都还在。
- **退出等待（R2）**：`cancel()` 记下尚未回调完成的传输；`AppModel.finishQuit` 通过 `whenCancelledTransfersSettle(timeout: 1)` 最多等 1 秒让断点落盘，超时照常退出；没有待定传输时同步完成，与原行为一致。
- **布局守卫（R2）**：`setDownloadPaused` 写入或删除标记前调用 `AccountStore.ensureLayout()`；被拒时上报 `onLayoutRefusal`（弹「本次操作未保存」），不落盘，`downloadPaused` 保持与磁盘一致。
- **docs/ux**
  - 矩阵加第 11 位 `downloadPaused`，每个 surface 2048 行，由测试生成；
  - 新增快照 `setup-page-paused`、`setup-sheet-paused`；
  - `gen-ux-preview.py` 加入这两张图，并重新生成 preview；
  - README 决策表加一行。

## 3. 不改什么
- 不改 `BaseDownload`、`BaseInstaller`、`AppModel`。
- 不改 ⌘N 和新建账号的门禁逻辑：没有底包时本来就禁用。
- 已有底包时，可选更新被取消的情况沿用「更新运行环境」页面，不显示暂停文案。
- 不碰 #42 的已有账号分支和 B2 的版本来源。

## 4. 可能怎么出错
- **标记写入失败**（磁盘满或权限问题）→ 本进程内仍显示暂停，但重启后会自动下载。防范：写入失败时记 NSLog，退化为旧行为，不会丢数据。
- **断网被误当成暂停** → 不会自动续传。防范：只有 `cancel()` 写标记；有测试覆盖真实的连接被拒，断言此时没有标记，且仍会自动下载。
- **取消安装被标成暂停** → 文案错误。防范：只在存在 `download` 时置位；有测试覆盖。
- **旧回调写回断点** → 用户丢弃断点后，「继续下载」又出现，或者新下载的断点被旧数据覆盖。防范：代际检查；有两条测试覆盖。
- **标记一直残留** → 底包装好之后再丢失，会误显示暂停。防范：安装成功时清除；暂停态还要求没有底包。
- **重启后 `self` 已释放才收到回调** → 断点照旧保存，和旧行为一致；这时不存在之后的丢弃操作，不会冲突。

## 5. 怎么证明修好了
所有测试都是 XCTest 替身，或用真实组件跑在本机；没有做真机演练。R1 后续传类用例改为真实 URLSession + 本地 Range 源（`RangeOrigin`，隔离数据根），不再手写断点 plist。
- 连接中取消 → 显示暂停，按钮「重新下载」，标记权限 0600，启动清理后标记还在，重启仍是暂停，换一个数据根不受影响。
- 收到 1 MB 后取消 → 系统回调产生的真实断点在取消后落盘，按钮「继续下载」；重启后仍暂停，点继续以非零 `Range: bytes=N-` 续传到底，整包 SHA-256 通过。
- 收到 1 MB 后源断开连接 → 不是暂停，失败回调的真实断点落盘；重启后自动续传，同样带非零 Range。
- 取消后立即丢弃断点 → 系统迟到的真实断点回调不写回；仍是暂停，按钮「重新下载」，源只收到一次请求。
- 取消后立即重开传输 → 旧传输的迟到断点不落盘；再取消新传输，保存的是新断点。
- 连接被拒（`127.0.0.1:9`）→ 不是暂停，重启仍自动准备。
- 合法隔离根导入 1 GiB 稀疏测试底包，校验中取消 → `.cancelling → .idle`、无底包提交、无 staging 残留、不建暂停标记。
- 安装成功（真实目录导入一个小底包）→ 清除暂停。
- 主页面和弹窗两种 surface 的文案一致；只有主页面会自动下载。
- 矩阵不变式覆盖 4096 行；离屏布局测试和 L3 快照。
- 红绿证据：修前编译失败；另有一个探针失败 4 条，`V012HostTests` 失败 15 条。修后全量测试 407 条通过，0 warning，`privacy-audit` 0 finding。
- 待做：用 Release `.app` 真机演练，走「取消 → 重启 → 继续」。

## 6. 代价
- 用时：约 40 分钟墙钟（编码加本地测试）。
- 兼容性：只新增一个 run/ 文件，旧版本会忽略它。「继续」改为「继续下载」是可见文案的变化，和失败提示里的说法保持一致。
- R2 证据：重定向、丢弃删文件、退出等待、布局守卫各有先红后绿的 XCTest（真实 URLSession + 本地 Range 源，替身层面，非真机）；Release 符号检查先红（字段偏移在产物中）后绿。
- 已知遗留：用「其他来源」下载后暂停并重启（#63），会恢复官方 URL，镜像断点不参与按钮判断（R1 P2，另开 issue，本 PR 不修）。`BaseResume.receivedBytes` 读不出真实断点数据里的已下载字节（基线 `8f361ff` 起即如此，只影响续传首帧进度文字），同样另议。
- 已拍板（主控确认，写入 L1 冻结表与 `testFrozenDefaults`）：
  1. 丢弃断点时是否保持暂停（当前设计：保持，按钮「重新下载」）；
  2. 弹窗里同样显示「运行环境下载已暂停」，这是新增的冻结项。
