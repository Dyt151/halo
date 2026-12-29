# Halo 审计修复进度（交接文档）

基线提交：`bcff2bb`（main）。所有改动均在工作区未提交。macOS 专属代码（ObjC / Swift / `cfg(target_os="macos")`）无法在 Linux 上编译，只做过静态审阅。

## 执行顺序与状态

| # | 步骤 | 状态 |
|---|------|------|
| 1 | URL Scheme 鉴权与路径注入安全漏洞 | ✅ 完成 |
| 2 | 钥匙串、模块安全与 PrefPane 验签 | ✅ 完成 |
| 3 | 剪贴板链路、富文本与面板交互 Bug | ✅ 完成 |
| 4 | iCloud、收藏保护与存储一致性 | ✅ 完成 |
| 5 | 状态栏、语音指令、热键与窗口核心 Bug | ✅ 完成 |
| 6 | 原生 ObjC/Swift 崩溃与并发死锁 | ✅ 完成（静态修复，未编译验证） |
| 7 | 构建脚本、配置默认值与僵尸入口 | ✅ 完成 |
| 8 | `cargo check/test`、`tsc` 验证 | 🟡 前端全过；Rust Linux 受 macOS 专属 crate 门控所限，见下 |

## 已完成要点

### 1. 安全
- `core/services/bridge.rs`：256 位 `ipc_token` + 常量时间校验，`halo-finder://config|open|command` 需带 token；PrefPane 配置补丁白名单；`action` 限制 id/paths/时间戳/控制字符；`drain()` 加锁。
- `core/services/mod.rs`、`macos.rs`：AppleScript/终端 cd 去除控制字符（`try_terminal_cd_script`）。
- `commands/config.rs`：`write_settings_bridge` 加锁、唯一临时文件、`0600`、写入 `ipc_token`。
- `tauri.conf.json`：assetProtocol scope 收窄。
- `sync/webdav.rs`：拒绝 `%`。`statusbar/macos/input_source.rs`：路径约束 + 空数组越界。
- `history/maintenance.rs`：仅删除 `files_dir()` 内图片；容量淘汰保护收藏；负 size 防护。
- `history/write.rs`：clear/重建时清 undo；OCR 预览保留。
- `native/capture/halo_ai_popup.m`、`halo_selection_bar.m`、`native/snap/halo_notch_shelf.m`：删除路径约束到 `~/.halo/pins` / shelf 目录，`@autoreleasepool`，读文件移出主线程。
- `prefpane/HaloPrefPane.swift`：动态定位 Halo.app、带 token、定时器清理；`finder-extension/FinderSync.swift`：日志串行化。

### 2. 钥匙串/模块
- `secrets.rs`：区分 Found/NotFound/Error，锁定钥匙串时不覆盖主密钥；`security -i` 通过 stdin 写入；清理旧 `ClipBase` 项。
- `config/settings/sync.rs`：密码/口令不序列化到磁盘。`commands/sync.rs`：校验同源后才注入密码。
- `modules/host.rs`：启用回滚、`stop_all`、拒绝符号链接；`modules/sidecar.rs`：JSON-RPC id 匹配。
- `build.rs`：链接 Security、ScreenCaptureKit 弱链接。`halo_prefpane_heal.m`：PrefPane 签名校验 + AX 超时。
- `lib.rs`/`menu.rs`：Cmd+Q 正常退出、退出时停止模块。

### 3. 剪贴板/前端
- `clipboard/platform/macos.rs` 读优先级；`clipboard/mod.rs` 单调时钟、`write_without_echo`；`paste/mod.rs`；`sensitivity/mod.rs` 规则修正；`state.rs` 先算明文 hash；`commands/clipboard.rs` 翻译/问 AI 前解密。
- 前端：`ClipItem/ClipDetail/ClipContextMenu/ClipRow/Panel/TrayPanel/PinImageWindow.tsx`、`sanitize.ts`、`useClipStore.ts`。

### 4. iCloud/同步/备份
- `history/search.rs` 去 `\0`；`history/read.rs::all()` 不再受 2000 条上限截断。
- `sync/crypto.rs` OsRng；`sync/manager.rs` 密文头 `HALO1||salt||nonce||ct`，Argon2 放 `spawn_blocking`。
- `commands/backup.rs` + `src/lib/ipc.ts` 参数结构修正、恢复图标、恢复后应用配置。
- `core/icloud.rs`（已做）：文件名/hash 校验；孤儿清理遇 `.icloud` 占位中止；重建时未成功的散件不记 seen；导出视图跳过敏感/加密条目；收件箱敏感文本不上剪贴板/通知；收件箱文件存到持久路径 `data/files/inbox_*`。
- `core/icloud.rs`（步骤 4 剩余，已完成）：`set_enabled`/`stop` 加 `WATCHER_LOCK` 且状态未变幂等返回，iCloud 不可用/建目录失败时复位 `ENABLED` 以便重试，boot/shortcuts 线程内重检 `ENABLED`；散件写入/删除/过期清理用 `VAULT_IO_LOCK` 串行化，`write_piece_to_vault` 跳过 `sensitivity::is_encrypted` 条目；`halo_icloud_on_fs_event` spawn 失败及关闭时复位 `FSEVENT_RUNNING`；`atomic_write` 唯一临时名（pid+序号+纳秒）且失败删临时文件；`pull_vault_changes_in_dir` 远端配置 UI 更新走 `run_on_main_thread`；`sync/manager.rs` 抽 `encrypt/decrypt_snapshot_bytes` 纯函数并补跨设备解密 + 旧版盐头回退单测。
- `halo_icloud_watch.m`：`IgnoreSelf`。

## 剩余工作（按顺序）

### 步骤 5（已完成，16 项全部落地）
1. `statusbar/macos/network.rs` `set_power`：对 `NSError` 先取 `localizedDescription` 再转字符串；超时杀掉 `networksetup` 子进程。
2. `statusbar/cf.rs`：`CFDictionaryCreate` 使用 `kCFTypeDictionaryKey/ValueCallBacks`。
3. `statusbar/macos/mod.rs::menu_bar_dark`：域名 `.GlobalPreferences`，`None` 时返回 `Some(false)`，修 key 泄漏。
4. `statusbar/macos/caffeinate.rs`：全局单调 `GENERATION`；分钟数上限。
5. `statusbar/tray.rs`：动画结束后强制重绘静态图标；`Instant` 用 `checked_sub`；`volume_feedback.rs` 同理。
6. `bluetooth.rs`：`saturating_sub`。`audio.rs`：`device_ids` 大小与 `AudioBufferList` 对齐。
7. `window/visual.rs`：通知注册到 NSWorkspace 通知中心。
8. `window/pin.rs`、`tray_panel.rs`：clamp 前保证 max≥min、`is_finite`、保持比例。
9. `appicon/mod.rs`、`window/panel.rs`：释放 `NSBitmapImageRep`；ObjC BOOL 类型。
10. `appindex/macos.rs`：删除覆盖 `AppleLanguages` 的代码；`isKindOfClass` 检查；`REFRESHING` RAII 复位。`sayall/macos.rs`：`initWithSuiteName:` 判空。
11. `voicecmd/mod.rs`：`looks_like_domain` 排除 `.app` 且仅用于 OpenApp；URL 保留大小写；`CopiedOnly` 结果。
12. `commands/config.rs::validate_hotkey`、`hotkey/mod.rs`：必须含主修饰键；仅 `stack_enabled` 时注册；重注册加锁。
13. `commands/system.rs::reveal_path`：`.app` 用 `-R`。
14. `commands/sayall.rs`、`commands/statusbar.rs`：阻塞调用放 `spawn_blocking`。
15. `services/notify_native.rs`：autorelease pool。
16. `config/mod.rs`：新装时持久化迁移标记。

### 步骤 6（ObjC，已完成，静态修复未编译验证，需 Mac 构建确认）
- `halo_ai_popup.m`：`axApp` 判空；分发串行队列；非 PNG 转 PNG；发送按键前确认前台 App；`popoverDidClose:` 参数；`@try/@catch`；nil UTF-8。
- `halo_screenshot.m`：sRGB 颜色取值；`NSTask` 管道死锁；SCK 回调代际检查；`@available(macOS 14)`；滚动截图取消；bitmap 判空；马赛克内存；AirDrop 竞态；UTF-16 截断；`en_US_POSIX`。
- `halo_selection_bar.m`：AX 超时；鼠标抬起复位；盲复制前确认 PID + 黑名单；`setSuppressed:` 引用计数；`HaloDispatchToAI` 前台确认。
- `halo_notch_shelf.m`：`NSTask` 死锁；缩略图线程安全；临时文件名唯一；启用/抑制状态。
- `halo_snap_island.m`：AX 超时；屏幕比较用 `NSScreenNumber`；抑制恢复。
- `halo_glass_shim.m`、`halo_vision_ocr.m`、`PowerUIPrivateAPI.m`/`halo_powerui_shim.m`：异常保护、参数校验、充电上限守卫。

### 步骤 7（已完成；prefpane 签名 --timestamp 仅 Developer ID 身份时加，ad-hoc/本地证书跳过）
`settings/mod.rs` `sound_enabled` 默认 true；`logging.rs` `halo_lib=debug`；`storage/db.rs` 先设 `busy_timeout`；`alert.rs` `NSUInteger`；`rust-version` 对齐；`entitlements.plist` 定位权限；`prefpane/build.sh` 加 `--options runtime --timestamp`；`capabilities/default.json` 删除 `ring`/`imehud`；`scripts/install-local.sh` 默认 `/Applications`；`scripts/import_icopy.py` LZFSE 缓冲区增长；README 截图热键 `⌃⌘A`；CI 加 fmt/clippy `-D warnings`。

### 步骤 8
Ubuntu 下 `sudo apt-get install -y libwebkit2gtk-4.1-dev libgtk-3-dev libayatana-appindicator3-dev librsvg2-dev libssl-dev`，然后运行 `cargo check --all-targets` 与 `cargo test`（`--manifest-path src-tauri/Cargo.toml`），前端 `npm ci && npx tsc --noEmit`。

## 步骤 8 验证结果（2026-12-28，Linux）

- 前端：`npm ci` ✅、`npx tsc --noEmit` ✅、`npm test` ✅（8 文件 132 测试）、`npm run build` ✅。
- Rust：装 rustup + GTK/WebKit 开发库后 `cargo check --all-targets`：发现并修复 3 个真编译错误
  （`is_local_deletable_image` 未导入、`UndoStack::clear` 不存在，步骤 1-3 遗留，Mac 上同样会挂）；
  剩余 39 个错误全部是 macOS 专属 crate（core-text/core-graphics/core-foundation/objc2，
  Cargo.toml 中已正确限定 macos target）被未做 cfg 门控的代码引用（glyph 绘制、panel、visual 等），
  Linux 上无法消除，**不代表 Mac 构建失败**。`cargo test` 因同一原因无法在 Linux 运行，
  新增的跨设备解密单测需在 Mac/CI 上跑。
- `cargo fmt` 全量格式化 79 文件（既有漂移 260 处），`cargo fmt --check` ✅。
- ObjC/Swift（步骤 6 及此前）：Linux 无 AppKit，全部未编译验证，需在 Mac 上构建 + 真机目测
  （重点：截图 @available 守卫、马赛克块大小、AI 分发前台确认、AX 超时、充电恢复报错文案）。
- CI 新增 fmt --check 与 clippy -D warnings：Mac CI 首次运行可能暴露既有 clippy 警告，需跟进。

### 复审补修（本轮）
- ObjC：`halo_screenshot.m` 灰度色兜底改用 `colorWithSRGBRed:0`、`@available(macOS 14.0, *)` 改为 `then` 分支并收口看门狗、马赛克直接缓存 `tiny` 缩略图省去 Retina 4× 内存、`fallbackCaptureOnScreen` 主线程取屏序号；`halo_ai_popup.m` 前台切走跳过贴图时中止发送、补全子元素 AX 超时与翻译 ABI `@autoreleasepool`；`halo_notch_shelf.m` 抑制改为引用计数 `_suppressCount`；`halo_prefpane_heal.m` 补 ad-hoc 拒载第三方 Team ID 与子元素 AX 超时。
- Rust：`icloud.rs` 补回 `extract_export_text` 敏感/密文过滤、boot `start_watcher` 加 `WATCHER_LOCK`、删/清空统一收口到 `VAULT_IO_LOCK`；`audio.rs` 改 `u64` 8 字节对齐；`network.rs` `preferred_networks` 并发排空 stdout 防管道死锁；`tray.rs` 动画结束立即重画静态帧；`alert.rs:59` 修正 `runModal` 返回 `i64`；`notify_native.rs:91` 去多余 `unsafe`；`commands/config.rs` 恢复缺主修饰键提示可达；`window/pin.rs` 最小尺寸等比放大；`qa_tests/history.rs` 适配 `files_dir()` 隔离规则。
- 前端与工程：`Panel.tsx` 补 `selectedId` 依赖；`ClipRow`/`ClipDetail`/`ClipContextMenu` 开放 HTML 贴屏与 `e.detail <= 1`；`ClipItem.tsx` 跳过加密 HTML 消毒；`useClipStore.ts` `mergeLateArrivals` 保持置顶在前；`import_icopy.py` LZFSE 设 64 MiB 上限并倍增重试；`install-local.sh`/`prefpane/build.sh` 恢复 `+x` 并统一 hardened runtime；`.github/workflows/ci.yml` 真正落地 `fmt --check`、`clippy -D warnings`、`tsc --noEmit`；删除误提交的 `src-tauri/gen/schemas/linux-schema.json`。
