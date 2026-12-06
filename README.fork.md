# Pinnace Host（纯黑隐私屏自用 Fork 说明）

本仓库 fork 自上游 [`hiouttime/PinnaceHost`](https://github.com/hiouttime/PinnaceHost)，在保持远程桌面连接、虚拟显示器、指针隐藏与防休眠逻辑完全不变的前提下，将远程会话期间覆盖在 Mac 本地物理显示器上的「隐私屏」默认改为**纯黑无字画面**，避免屏幕常亮显示「这台 Mac 正在由其他设备远程使用」的图标与提示文案。

---

## 本 Fork 改了什么

1. **隐私屏默认纯黑 + 样式切换开关**（`Packages/PinnaceHostKit/Sources/PinnaceHostKit/Display/PrivacyScreen.swift`）
   - 新增 `PrivacyCoverStyle`（绑定 `@AppStorage("host.privacyCover.style")`）：
     - `plain`（**默认**）：渲染纯黑 `Color.black`，不绘制任何图标或文字。
     - `message`：恢复上游原有的远程控制图标与说明文案，方便对照或按需切回。
   - **未改动的核心行为**：`ClearPointerView`（手机移动指针时隐藏本机光标）、`CGSSetConnectionProperty("SetsCursorInBackground")`、`cover(keeping:)` 显示器集合语义、`uncover()` 恢复逻辑，以及 `HostModel.swift` 中的 `IOPMAssertionTypePreventUserIdleDisplaySleep` 防息屏/防屏保断言均保持原样。

2. **设置面板开关与「预览隐私屏（3 秒）」入口**
   - `PinnaceHost/Views/HostPanel.swift`：在菜单栏弹窗「设置 → 通用」中增加「隐私屏样式：纯黑 / 显示提示」下拉选择与右侧眼睛预览按钮。
   - `PinnaceHost/App/PinnaceHostApp.swift` & `StatusBarController.swift` & `HostModel.swift`：
     - 在应用主菜单（`PinnaceHost → 预览隐私屏（3 秒）`）与**菜单栏图标右键菜单**中增加「预览隐私屏（3 秒）」（Debug / Release 均保留）。
     - 触发后遮盖本机屏幕 3 秒并自动 `uncover()` 恢复；若期间已有真实手机会话连接，不会误解除远程会话的隐私屏。
   - `PinnaceHost/Localization/Panel.xcstrings`：按上游规范补齐 6 种语言词条，通过 `python3 scripts/check-localization.py` 校验。

3. **像素级自动化测试**（`Packages/PinnaceHostKit/Tests/PinnaceHostKitTests/PrivacyScreenTests.swift`）
   - 使用 SwiftUI `ImageRenderer` 渲染 `Cover`，逐像素校验默认 `plain` 模式下 1x / 2x 所有像素严格为 `RGB = (0, 0, 0)`、`alpha = 255`，并校验切换到 `message` 模式时正常渲染提示图文。

4. **上游构建问题修复**（`PinnaceHost.xcodeproj/project.pbxproj`）
   - 为 `PinnaceCamera` target 补上缺失的 `PBXResourcesBuildPhase`（上游提交引入 `VirtualCamera.xcstrings` 时遗漏 Resources 构建阶段，会导致全新克隆构建报 `type 'String.LocalizationValue' has no member 'VirtualCamera'`）。

---

## 如何切换隐私屏样式（纯黑 / 显示提示）

### 方式一：菜单栏界面切换
1. 左键点击屏幕右上角菜单栏中的 **Pinnace Host** 图标，切到 **「设置」** 标签页。
2. 在 **「通用」** 分组中找到 **「隐私屏样式」**，切换为 **「纯黑」** 或 **「显示提示」**。
3. 点击右侧眼睛图标（或**右键点击菜单栏 Pinnace Host 图标 →「预览隐私屏（3 秒）」**）即可原地预览 3 秒。

### 方式二：终端 `defaults` 命令切换
```sh
# 切换为原版图标 + 提示文案
defaults write cn.bitnil.pinnace.host host.privacyCover.style -string message

# 切回默认纯黑无字模式
defaults write cn.bitnil.pinnace.host host.privacyCover.style -string plain
```

---

## 编译、测试与安装

### 1. 构建前置条件
- macOS 26+（Apple Silicon）、Xcode 27.2+
- Rust stable 工具链及 Apple 目标（`aarch64-apple-darwin`、`aarch64-apple-ios`、`aarch64-apple-ios-sim`）：
  ```sh
  # 若系统全局已安装 rustup：
  rustup target add aarch64-apple-darwin aarch64-apple-ios aarch64-apple-ios-sim
  ./Core/ffi/build-apple.sh

  # 若使用仓库内 .build/ 隔离的 Rust 工具链：
  RUSTUP_HOME="$PWD/.build/rustup" CARGO_HOME="$PWD/.build/cargo" \
    PATH="$PWD/.build/cargo/bin:$PATH" ./Core/ffi/build-apple.sh
  ```

### 2. 配置 `Config/Local.xcconfig`（已被 gitignore，不入库）
为保持与官方版相同的 `CFBundleIdentifier`（`cn.bitnil.pinnace.host`，从而复用 `UserDefaults` 配对记录与钥匙串密钥）及 Cloudflare 远程连接配置，在 `Config/Local.xcconfig` 中写入：
```xcconfig
PINNACE_BUNDLE_ID_PREFIX = cn.bitnil
PINNACE_CLOUDFLARE_CLIENT_ID = 8fec6fca692ab28b5fd46478c438b3b9
```

### 3. 运行测试与本地化检查
```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
python3 scripts/check-localization.py
(cd Packages/PinnaceHostKit && swift test)
(cd Packages/PinnaceProtocol && swift test)
```

### 4. 编译 Release 并替换安装到 `/Applications/PinnaceHost.app`
使用本机 `Apple Development` 证书手动签名（保持固定 Designated Requirement，后续重编无需反复重授 TCC 权限）：
```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer

# 1) 编译 Release
xcodebuild -project PinnaceHost.xcodeproj -scheme PinnaceHost -configuration Release \
  -destination 'platform=macOS,arch=arm64' \
  CODE_SIGN_STYLE=Manual \
  DEVELOPMENT_TEAM=2ST3TQ6FXT \
  "CODE_SIGN_IDENTITY=Apple Development: jf6666666@icloud.com (RC83PZ4GX8)" \
  PROVISIONING_PROFILE_SPECIFIER="" \
  build

# 2) 备份当前版本、退出进程并覆盖安装
mkdir -p ~/Documents/backups
ditto "/Applications/PinnaceHost.app" "$HOME/Documents/backups/PinnaceHost-backup-$(date +%Y%m%d-%H%M).app"
osascript -e 'quit app "PinnaceHost"' || pkill -f PinnaceHost || true

products=$(xcodebuild -project PinnaceHost.xcodeproj -scheme PinnaceHost -configuration Release \
  -destination 'platform=macOS,arch=arm64' -showBuildSettings 2>/dev/null \
  | sed -n 's/^[[:space:]]*BUILT_PRODUCTS_DIR = //p' | head -n 1)
rm -rf /Applications/PinnaceHost.app
ditto "$products/PinnaceHost.app" /Applications/PinnaceHost.app
open /Applications/PinnaceHost.app
```

> **换签名后的首次启动说明**：
> - **钥匙串（Keychain）**：由于代码签名从官方 Developer ID 变为你自己的本地开发证书，首次启动读取官方版创建的 `cn.bitnil.pinnace.host.approved` 与 `cn.bitnil.pinnace.host.identity` 时，macOS 会弹出登录钥匙串密码框，输入本机密码并点击 **「始终允许」** 即可无缝继承原有设备密钥和已配对手机。
> - **TCC 权限（辅助功能 / 屏幕录制 / 系统音频）**：macOS TCC 绑定签名团队，首次替换后需在 Pinnace Host「设置」面板（或「系统设置 → 隐私与安全性」）中重新勾选开启一次；此后使用同一张本地开发证书重编升级会自动保留权限。
> - **受限能力说明**：自编译不含官方团队私有的 `iCloud.cn.bitnil.pinnace.host` CloudKit 容器与 System Extension 描述文件，因此不走 iCloud 免配对自动发现，局域网、手动已配对设备、Tailscale 与 Cloudflare 远程连接均正常可用。

---

## 如何与上游同步

```sh
git fetch upstream
git checkout fork/plain-black-privacy-screen
git rebase upstream/main
```

若同步的上游提交修改了 `Core/` 下的 Rust 代码，请在 rebase 后重新执行 `./Core/ffi/build-apple.sh` 再编译安装。

---

## 许可证与归属声明（Apache-2.0）

- 上游项目：[Pinnace Host (`hiouttime/PinnaceHost`)](https://github.com/hiouttime/PinnaceHost)
- 许可证：[Apache License, Version 2.0](LICENSE)（`Core/vendor/` 下引入的第三方 crate 保留其各自原有许可证）。
- 根据 Apache License 2.0 第 4 条说明：本分支为基于上游源码的修改版本（Derivative Work），主要修改见上文「本 Fork 改了什么」及 Git 提交记录；如需对外分发源码或二进制产物，请一并保留本仓库根目录下的 [`LICENSE`](LICENSE) 及本修改说明。
