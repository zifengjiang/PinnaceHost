# Window Settled Signal (`subscribeWindowSettled` / `windowSettled`)

宿主侧「窗口已稳定」信号说明，供客户端在窗口切换、应用启动与显示器旋转后精确撤除加载遮罩，同时保持对未订阅客户端（如官方 `0.1.1` 客户端）的向后兼容。

---

## 1. 协议字段与线上编码

协议定义位于 `Packages/PinnaceProtocol/Sources/PinnaceProtocol/Messages/` 与 `Protocol/v1.md` 第 5.1 / 5.2 节，遵循「枚举 case 位置即外层 CBOR key、字段位置即内层 CBOR key」的既有约定，追加在各自末尾，不改动任何已有消息的顺序或字段。

### 1.1 请求：`ControlRequest.subscribeWindowSettled`（Client → Host）

| 属性 | 值 |
| --- | --- |
| Case 序号（外层 key） | `29` (`0x1D`) |
| 允许阶段（`RelayPhase`） | `session`（`sessionReady` 之后） |
| 字段 | 无（内层为空 map `{}`） |
| CBOR 十六进制 | `a1 18 1d a0` |

- 客户端在收到 `sessionReady` 后发送一次 `subscribeWindowSettled`。
- 宿主按连接（`UUID`）记录订阅状态；**只有发送过 `subscribeWindowSettled` 的连接才会收到 `windowSettled`**，未订阅连接不会收到该响应。

### 1.2 响应：`ControlResponse.windowSettled`（Host → Client）

| 属性 | 值 |
| --- | --- |
| Case 序号（外层 key） | `34` (`0x22`) |
| 字段 `0` (`id`) | `UInt32` —— 目标窗口的 `CGWindowID` |
| 字段 `1` (`width`) | `UInt32` —— 会话显示器上目标窗口宽度（**物理像素**） |
| 字段 `2` (`height`) | `UInt32` —— 会话显示器上目标窗口高度（**物理像素**） |
| CBOR 示例（`id=4242, 1180×2556`） | `a1 18 22 a3 00 19 10 92 01 19 04 9c 02 19 09 fc` |

物理像素尺寸由窗口在会话虚拟显示器上的点尺寸乘以当前显示模式的像素缩放倍率（`mode.pixelWidth / mode.width`，HiDPI 下为 `2`）四舍五入得到。

---

## 2. 目标窗口来源与生命周期

实现位于 `PinnaceHost/Session/WindowSettler.swift`，并由 `HostModel` 与 `StageWindows` 驱动：

1. **`showWindow(id:pid:)`**：目标窗口移入会话显示器并发出 `.launched` 后，将该 `CGWindowID` 设为待稳定目标。
2. **`openApp(path:)` / `awaitingWindow`**：应用冷启动、复用已有窗口、焦点切向其他常规应用（发出 `.awaitingWindow` 后捕获窗口）或 `pressDockMenuItem` 将窗口放到舞台并发出 `.launched` 后，将该窗口 `CGWindowID` 设为待稳定目标。
3. **`resizeDisplay`**：虚拟显示器完成尺寸切换、`StageWindows.stageResized()` 重新铺满当前窗口并发出 `.display` 后，将当前舞台窗口 `currentWindowID` 设为待稳定目标。
4. **取消与清理**：
   - 新一轮 `openApp`、`showWindow`、`awaitingWindow`、`stageWillResize` 或舞台窗口关闭时，立即取消上一轮未完成的采样，防止旧窗口的信号在新过渡期间误触发。
   - 连接断开时自动移除该连接的订阅；最后一个会话结束（`endSession` / `stageClosed`）时立即取消后台采样定时器并清空状态。

---

## 3. 后台采样与 A–D 判定条件

采样运行在独立后台串行队列 `PinnaceHost.windowSettler`（`DispatchSourceTimer`），**每 60 ms 采样一次**，不阻塞主线程或控制通道。每次采样通过：

```swift
CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
```

读取当前在屏窗口列表，并对目标窗口依次检查四个条件：

- **条件 A（在屏）**：目标窗口存在于在屏窗口列表中且 `kCGWindowIsOnscreen == true`（若不在屏则清空上一轮尺寸记录）。
- **条件 B（尺寸稳定）**：目标窗口 `kCGWindowBounds` 的 `width` 与 `height` **连续两次采样完全相同**（首次观测到某尺寸不触发，至少第二次连续相同才触发）。
- **条件 C（贴合会话显示器）**：目标窗口的 `bounds` 与会话显示器的可用窗口区域（`VirtualDisplay.area`）或全屏区域（`CGDisplayBounds` / 菜单栏下全屏区域）基本一致，`minX`、`minY`、`width`、`height` 容差均为 **±2 pt**。
- **条件 D（前台应用）**：目标窗口的 `kCGWindowOwnerPID` 与当前前台应用 `NSWorkspace.shared.frontmostApplication?.processIdentifier` 一致。

当 **A–D 同时满足** 时：
1. 立即停止本轮采样；
2. 对同一目标 `CGWindowID` 执行 **500 ms 去重冷却**（500 ms 内同一目标已发过则不再重复发送）；
3. 向所有已订阅连接发送一次 `.windowSettled(id:width:height:)`。

---

## 4. 3 秒上限与超时日志

- 单次目标等待稳定的硬上限为 **3 秒**（`3000 ms`）。
- 若 3 秒内未能同时满足 A–D（例如固定小尺寸弹窗、应用被切到后台等），宿主**不发送** `windowSettled`（客户端侧保留 1.5 s 兜底撤遮罩），停止采样，并通过 `OSLog.Logger` 输出一行 `notice` 级别日志：

```text
[settle] give up id=<CGWindowID> lastSize=<WxH|none> frontmost=<pid|none>
```

窗口稳定触发时也会输出对应日志：

```text
[settle] settled id=<CGWindowID> size=<width>x<height>
```

---

## 5. 使用 `log stream` 观察

宿主的 `Logger` `subsystem` 取自应用的 `CFBundleIdentifier`（配置了 `Config/Local.xcconfig` 的 `PINNACE_BUNDLE_ID_PREFIX = cn.bitnil` 时为 `cn.bitnil.pinnace.host`；未配置本地覆盖时默认为 `com.example.pinnace.host`），日志分类 `category` 为 `WindowSettler`。

在终端实时观察窗口稳定与超时日志：

```sh
# 正式 / Local.xcconfig 构建（cn.bitnil.pinnace.host）
log stream --predicate 'subsystem == "cn.bitnil.pinnace.host" AND category == "WindowSettler"'

# 或按日志前缀过滤该 subsystem 下所有 [settle] 事件
log stream --predicate 'subsystem == "cn.bitnil.pinnace.host" AND eventMessage BEGINSWITH "[settle]"'
```

如果使用未配置 `Config/Local.xcconfig` 的默认占位 Bundle ID 构建：

```sh
log stream --predicate 'subsystem == "com.example.pinnace.host" AND category == "WindowSettler"'
```

回看最近 10 分钟内的历史记录可使用 `log show`：

```sh
log show --last 10m --predicate 'subsystem == "cn.bitnil.pinnace.host" AND category == "WindowSettler"'
```
