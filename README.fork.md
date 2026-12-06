# 个人 Fork：隐私屏纯黑（基于 v0.1.4）

把远程会话时的「这台 Mac 正在由其他设备远程使用」提示页换成**纯黑**。

## 改动
`Packages/PinnaceHostKit/Sources/PinnaceHostKit/Display/PrivacyScreen.swift`：`Cover` 的 body 换成 `Color.black.ignoresSafeArea()`（原先的画中画图标与两行说明文案删掉）。其余逻辑（`CGShieldingWindowLevel` 全屏遮罩、`ClearPointerView` 隐藏指针）未动。

## 为什么基于 v0.1.4 而不是 main
上游在 0.1.4 之后把协议搬进 Rust 核心并改了线上编码（`Protocol/v1.md`：`resizeDisplay` 的 CBOR 从 `a1 08 a2 00 …` 变成 `a1 08 a1 00 a2 00 …`），文档写明「Peers of different versions don't talk」。基于 main 构建的宿主和 TestFlight 上的 0.1.1 客户端连不通，所以纯黑补丁必须落在 v0.1.4 上。

## 构建（三个坑）
1. **必须有 `Config/Local.xcconfig`**（gitignored，worktree 里没有）。缺了它 bundle id 会退回 `com.example.pinnace.host` —— 那等于换了一个 App：配对列表、TCC 权限、Cloudflare 中继全废。内容至少要有：
   ```
   PINNACE_BUNDLE_ID_PREFIX = cn.bitnil
   PINNACE_CLOUDFLARE_CLIENT_ID = <你的 OAuth client id>
   ```
2. **先编 Rust 核心**：`Core/ffi/build-apple.sh`（**这是 zsh 脚本**，用 bash 跑会 `line 13: A: unbound variable`）。它编 `aarch64-apple-darwin` / `-ios` / `-ios-sim` 三个 target，再用 uniffi-bindgen 生成 Swift 绑定与 `pinnace_ffiFFI.xcframework`（都不在 git 里）。
3. **别在 `~/Documents` 里构建**：launchd 后台作业受 TCC 限制读不了 Documents（`Operation not permitted`）。拷到 `/tmp` 或家目录其它位置再编。

## 装
`xcodebuild … -derivedDataPath /tmp/p014-dd DEVELOPMENT_TEAM=<你的team> PINNACE_BUNDLE_ID_PREFIX` 由 xcconfig 提供 → 用生成的 `PinnaceHost.app` 替换 `/Applications/PinnaceHost.app`（**只能从 `/Applications` 启动**：钥匙串身份项的 ACL 里绑了这个路径，从别处启动会重新生成身份密钥，手机端配对全部失效）。

本机验证：`0.1.4 (5)`、`cn.bitnil.pinnace.host`、`Apple Development (2ST3TQ6FXT)`，`5988` 在听、Cloudflare 中继登记 201。
