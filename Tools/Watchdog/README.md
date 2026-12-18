# PinnaceHost Watchdog (`com.pinnace.host.watchdog`)

独立于 `PinnaceHost` 进程之外的轻量 macOS `LaunchAgent` 守护哨兵。即使 `PinnaceHost` 发生崩溃、异常退出或被系统意外终止，也能在 **15 秒内**自动从固定路径拉起恢复，不依赖挂死的 Host 本身。

## 关键约束（Keychain ACL 路径保护）

- **严格仅从 `/Applications/PinnaceHost.app` 启动**（`/usr/bin/open -g /Applications/PinnaceHost.app`）。
- 绝不回退到 `DerivedData` 或工作区临时构建产物，防止 macOS 钥匙串条目访问控制（ACL）因可执行路径/签名漂移而弹窗或丢失 `DeviceIdentity`。
- 若 `/Applications/PinnaceHost.app` 不存在（例如尚未安装或正在替换），哨兵会记录日志并跳过本次拉起。

## 安装（每台 Mac 一键执行）

```sh
./Tools/Watchdog/install.sh
```

可以先预览不改系统状态：

```sh
./Tools/Watchdog/install.sh --dry-run
```

## 卸载

```sh
./Tools/Watchdog/uninstall.sh
```

## 运维操作（暂停 / 恢复 / 查看日志）

- **临时暂停自动拉起**（例如手动升级 `/Applications/PinnaceHost.app` 或调试）：
  ```sh
  mkdir -p "$HOME/Library/Application Support/PinnaceWatchdog"
  touch "$HOME/Library/Application Support/PinnaceWatchdog/paused"
  ```
- **恢复自动拉起**：
  ```sh
  rm -f "$HOME/Library/Application Support/PinnaceWatchdog/paused"
  ```
- **查看状态与日志**：
  ```sh
  launchctl print "gui/$(id -u)/com.pinnace.host.watchdog"
  tail -n 50 "$HOME/Library/Logs/PinnaceWatchdog/watchdog.log"
  ```

## 防崩溃死循环保护

- 300 秒滚动窗口内最多自动拉起 **5 次**；超过后自动进入退避冷却并写入 `BACKOFF` 日志，避免损坏的二进制反复闪退占满 CPU。
- 支持原子目录锁（120 秒过期自动清理），防止并发重复执行。
- 日志文件超过 `1 MiB` 自动滚动为 `watchdog.log.1`。
