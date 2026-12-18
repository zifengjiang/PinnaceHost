# AGENTS.md

本文件面向在 `PinnaceHost-fork` 仓库中开展修改、排障与评审的 AI Agent 及开发者，定义不可破坏的仓库安全边界与并发/协议形式化验证规范。

## 1. 仓库约束与安全边界

改动任何代码前，必须遵守以下红线：

1. **v0.1.4 基线与官方客户端向后兼容**：本 fork 基于 v0.1.4，必须保持对官方 v0.1.1 / v0.1.4 客户端的严格线协议向后兼容（见 `Protocol/v1.md`）。`ControlResponse.hello` **只能**宣告 `HostFeature.baselineV1`（特征 ID `0..6`：`launcher`、`menuBar`、`touchBar`、`textInput`、`unlock`、`audio`、`camera`）；扩展能力通过 `hostFeatures` / extension bottle 单独协商，禁止塞进 `hello` 破坏旧客户端解码。
2. **禁止改动或提交本机签名与私有配置**：绝不修改或提交 `Config/Local.xcconfig`、`Config/Local.entitlements`，绝不在代码、文档或提交记录中写入个人绝对路径、个人邮箱、Apple Team ID、自定义 Bundle ID 前缀、Cloudflare Client ID 或任何签名凭据。
3. **保护纯黑隐私屏边界**：`Packages/PinnaceHostKit/Sources/PinnaceHostKit/Display/PrivacyScreen.swift` 中的 `Cover` 必须保持纯黑（`Color.black.ignoresSafeArea()`），不可破坏 `CGShieldingWindowLevel` 全屏遮罩、隐藏指针及 `.fullDesktop` 下的 `passThrough` 遮罩语义。
4. **保护 macOS 27.4 WindowServer 死锁安全边界**：`PinnaceHost/Session/DesktopModeController.swift` 中 `defaultAllowHardwareMirroring` 必须保持 `false`，默认禁用 Tier 1 硬件镜像（`CGConfigureDisplayMirrorOfDisplay` / `CGCompleteDisplayConfiguration`），防止触发 macOS 27.4 SkyLight 与 CoreAnimation `render-server` 死锁；全桌面模式默认走安全的 Tier 2 直接采集主屏（`CGMainDisplayID()`）。
5. **编码与跨层同步**：遵循 Swift 6 严格并发、两空格缩进（参考 `CONTRIBUTING.md`）。如修改线协议格式，需在同一变更中同步更新 `Protocol/v1.md`、`Packages/PinnaceProtocol`、测试向量（`Protocol/vectors/v1.json`）与 `Core/` Rust 实现。

常用校验命令：

```sh
(cd Packages/PinnaceProtocol && swift test)
(cd Packages/PinnaceHostKit && swift test)
(cd Core && cargo test)
```

---

## 2. 形式化验证规范（TLA+ / TLC）

对并发状态机、跨队列生命周期与双端传输通道，单测难以穷举调度交错；在合适时机应由 Agent 自动建模并运行 TLC 穷举验证。

### 2.1 何时必须用 vs 何时不用

**必须 / 优先运行 TLC 的场景**：
- 改动或排查 `PinnaceHost/Relay/RelaySession.swift`、`OrderedControlDispatcher.swift`（控制帧 FIFO 派发、连接生命周期、断连清理）。
- 改动或排查 `PinnaceHost/Session/HostModel.swift`、`HostStageLifecycle.swift`、`DesktopModeController.swift`（会话拆建串行化、桌面模式切换、隐私屏同步与卸载）。
- 改动或排查 `Packages/PinnaceHostKit/Sources/PinnaceHostKit/Capture/ScreenStreamer.swift`、`AudioPipeline.swift`、`SystemAudioTap.swift`（采集启停竞态、Tap 静音热切、音频代际切换与背压）。
- 改动或排查 `Core/src/transport/` 下 Rust QUIC 传输通道（如 `quic.rs`、`stream.rs` 中的 Datagram 与可靠单向流并发、队列背压与断连清理）。
- 新增或重构任何异步状态机、跨 Actor/跨队列锁（`@MainActor`、`DispatchQueue`、`Mutex`、Tokio task）或协议状态转换。
- 编写复杂并发模块前的**设计预演**（先用小模型验证关键安全不变量与无死锁性，再写实现）。

**不要滥用的场景**：
- 纯菜单栏 / 设置静态 UI（如 `PinnaceHost/Views/` 中的展示与布局）。
- 简单文案、日志或静态常量调整。
- 孤立纯函数或普通单步字段透传（走编译器类型检查 + 常规单元测试即可）。

### 2.2 四条实操铁律

1. **小作用域防状态爆炸**：将会话数、并发请求数、代际数（generation）严格控制在 `N = 2`（必要时至多 `3`）；用非确定性超时动作替代无界单调时钟；必须显式拆出真实并发边界——`await` 挂起点、`@MainActor` 与串行队列切换点、跨通道无序交错（如控制流 vs 音频 Datagram / 单向流）以及异步清理点。
2. **源码 1:1 映射、零误报**：每个 TLA+ Action 注释必须标注对应的真实 `file:line`；TLC 报出的每条反例都必须回读完整源码上下文，逐一核对是否已被现有锁、守卫条件或串行队列排除，杜绝把模型过度抽象产生的假阳性当作真实缺陷。
3. **先证修复模型归零，再改业务代码**：确认真实反例后，先将修复逻辑写入修复版 `.tla` 模型并运行 TLC，直到全状态空间遍历收敛（`queue = 0`、0 违例、无死锁），证明安全不变量成立后再落地 Swift / Rust 业务代码。
4. **反例转回归单测**：每条确认的最短反例路径都必须固化为可重复运行的自动化回归测试（如合入 `PinnaceHostTests/TLAFormalRegressionTests.swift`，通过注入 Hook / `CheckedContinuation` 精确锁定交错时序），防止后续迭代回退。

### 2.3 本地工具链与运行命令

- 依赖 **JDK 17+** 与 `tla2tools.jar`，路径优先读取 `${TLA2TOOLS_JAR:-$HOME/.local/share/tla/tla2tools.jar}`。
- 若本机缺失 `tla2tools.jar`，可拉取官方最新版到默认位置：

```sh
mkdir -p "$HOME/.local/share/tla"
curl -fsSL -o "$HOME/.local/share/tla/tla2tools.jar" \
  https://github.com/tlaplus/tlaplus/releases/latest/download/tla2tools.jar
```

- 推荐 TLC 运行命令：

```sh
java -XX:+UseParallelGC \
  -cp "${TLA2TOOLS_JAR:-$HOME/.local/share/tla/tla2tools.jar}" \
  tlc2.TLC -workers auto -deadlock -cleanup -metadir /tmp/tlc-meta \
  -config Model.cfg Model.tla
```

- 临时 `.tla` / `.cfg` 模型草稿与 TLC 元数据目录（`states/`、`/tmp/tlc-meta`）统一放在 `/tmp` 或仓库外 scratch 目录，**严禁将 `states/` 提交进仓库**（`.gitignore` 已忽略 `states/`）。

### 2.4 已有回归基线

改动会话、桌面模式、采集或音频模块前，应先阅读 `PinnaceHostTests/TLAFormalRegressionTests.swift`，熟悉已通过 TLA+ / TLC 沉淀的并发回归基线，并在新增反例时沿用同等模式补充测试：

- **控制帧保序**（`OrderedControlDispatcher`）：串行化 `setDesktopMode` / `resize` 派发、合并尾部连续 `resize` 且不越过模式切换、`stop()` 丢弃排队项。
- **拆/建串行防隐私屏脑裂**（`HostStageLifecycle` + `DesktopModeController`）：新会话 `beginSession` 必须等待进行中的末会话 `teardownOnLastSessionEnd()` 结束；等待期间取消抛 `CancellationError` 且不残留 `PrivacyScreen`；被 teardown 中止的 `enterFullDesktop` / `exitFullDesktop` / `performResize` 不得污染后续状态。
- **启动期停止防僵尸静音 Tap**（`ScreenStreamer` + `SystemAudioTap`）：`start()` 在 `shareableDisplay` 或 `stream.startCapture()` 挂起期间收到 `stop()` 或发生启动失败时，立即停止并释放已创建的 `SystemAudioTap` 与 `SCStream`，杜绝宿主机永久静音泄漏。
- **非 legacy 音频静音帧头与发包保序**（`AudioPipeline` + `ScreenStreamer`）：非 `legacyAACELD` 模式绝不发出无帧头空 `Data()` 静音标记；`setAudioConfig` 保证先通过 `onApplied` 发出控制回包，再发射新代际首包（`sequence == 0` 且带 `.discontinuity`）。
