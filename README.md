# Halo

macOS 上的轻量剪贴板、微信样式截图长图、划词 AI、刘海增强与 iCloud 跨设备联动工具，原生融入「系统设置 → Halo」（`~/Library/PreferencePanes/Halo.prefPane`），常驻内存约 `38 MB`，围绕六大核心能力构建：

1. **微信样式原生截图与滚动长截图**——默认 `⌃⌘A` 瞬时冻屏（macOS 14+ `ScreenCaptureKit` 内存直截 + 350ms/400ms 热键防抖 + 2.2s 超时降级 `screencapture`），支持悬停亮窗单击整窗截图、绿框 8 手柄微调、矩形 / 椭圆 / 箭头 / 画笔 / 真像素马赛克 / 行内文字 / 序号 ①②③ 标注、自动/手动**滚动长截图**、离线 Vision OCR 提字、苹果原生翻译、一键发给 Gemini 迷你对话 / Siri AI、钉到屏幕、隔空投送与发到共享相簿。
2. **划词 AI 浮条与苹果原生翻译**——任意应用选中文字后弹出紧凑暗色药丸条（AI 解读 / 翻译 / 总结 / 贴屏 / 复制）：「翻译」直接唤出 macOS 系统原生 `TranslationUIServices` 翻译气泡（自动中英互译、避开原文不压字、亚秒级响应）；「AI 解读 / 总结」直接唤出 `Gemini.app` 原生「迷你对话」小屏并自动发送，也可在系统设置切换为 `Siri AI`；Chromium/Electron 静默探测期间自动抑制剪贴板监控，绝不误录历史。
3. **剪贴板与屏幕贴图**——自动记录文本、富文本、图片与文件，支持中英文子串检索、按需离线 Vision OCR 识别与缓存、一键钉到屏幕置顶浮窗（支持双指阻尼缩放、透明切换、提字/翻译/问 AI/投送/相簿/存桌面）、`⇧⏎` 纯文本回贴、堆栈粘贴及 `⌘Z / ⇧⌘Z` 撤销重做。
4. **刘海分屏岛、文件暂存架与 iPhone 连续互通相机**——拖**窗口**到物理刘海弹出紧凑分屏岛（全屏 / 二分 / 2:1 / 三等分 / 四分屏 + 拖离自动还原原尺寸 + 宽窗口防遮挡让位）；拖**文件**到物理刘海展开临时暂存架（自动保留 24h）与一键隔空投送；点击物理刘海直接打通「最近剪贴」图片/文件，并内置 **`iPhone 拍`** 按钮原生唤起 macOS 连续互通相机（`从 iPhone 或 iPad 导入 → 拍照 / 扫描文稿 / 添加速绘`）。
5. **iCloud 散件库与苹果生态跨设备联动**——以不可变散件方式将近 30 天剪贴板与全部收藏/置顶条目、配置与 App 图标实时同步到 `iCloud 云盘/Halo/`（FSEvents 实时防抖同步；图片原图单份直存云盘，本机 `~/.halo/data/files` 零重复占用；换机或重装自动一键重建本地 SQLite 索引）；自动签出 4 个 Apple 官方签名 `.shortcut` 快捷指令（`发给 Mac (Halo)`、`取 Mac 剪贴板`、`取 Mac 最新截图`、`最新截图发共享相簿`），无需开启付费 iCloud 照片备份即可用苹果「共享相簿」与 iPhone/iPad 无缝互通。
6. **Finder 右键与状态栏控制中心**——Finder 右键新建 `.txt` / `.md`、复制路径、在终端打开；菜单栏「三区一张图」图标下拉集中呈现电池详情、PowerUI「立即充满电」、IOKit 定时防休眠、Wi-Fi 扫描、蓝牙电量、输入/输出音量与输入法切换。

技术栈为 Tauri 2（Rust 后端 + React 前端 + Objective-C/AppKit 原生桌面模块 + Swift 原生 `Halo.prefPane`），WebView 全按需懒加载，在 macOS 26+ 上启用原生液态玻璃材质（`NSGlassEffectView`），低版本自动回退到 `NSVisualEffectView`。

---

## 核心功能一览

| 功能 | 解决的问题 | 入口 | 关键实现 |
| --- | --- | --- | --- |
| 微信样式截图 & 长截图 | 快捷截图标注、长页面拼接、图中提字/翻译/发相簿 | 全局快捷键（支持 `⌃⌘A` / `⌥A` / `⌘⇧A`） | `ScreenCaptureKit` 内存直截 + 实时帧拼接长图 + Vision OCR + 原生工具条 |
| 划词 AI 与苹果翻译 | 划词直译与看懂难句，不用切重客户端 | 任意应用拖选 / 双击文字 | AX 零侵入取词 + 静默探测监控抑制 + `TranslationUIServices` + Gemini 迷你对话 |
| 剪贴板 & 屏幕贴图 | 复制过的文本/图片找不回来、需要置顶对照 | 全局快捷键（默认 `Control+Option+C`） | `NSPasteboard.changeCount` + SQLite FTS5 `trigram` + 按需 Vision OCR + 无边框贴图窗 |
| 刘海分屏 & 暂存 & iPhone 拍 | 拖窗分屏、跨应用暂存/AirDrop、iPhone 直接拍图扫文档 | 拖窗口 / 拖文件到物理刘海，或点击刘海 | 只读旁路 AX 分屏岛 + 物理刘海拖放暂存 + `<NSServicesMenuRequestor>` 连续互通相机 |
| iCloud 散件库 & 手机联动 | 多设备剪贴互通、换机不丢配置/图标/历史且不占双份空间 | `iCloud 云盘/Halo/` + 系统设置快捷指令入口 | 不可变散件 + `FSEventStream` 串行队列 + 单份图片直存 + Apple 签名 `.shortcut` |
| 系统设置原生面板 | 不占独立设置窗口，原生融入苹果系统设置 | macOS 系统设置 → Halo | Swift `Halo.prefPane` + macOS 27 二次切回零重启 HID 跟随镜像（`halo_prefpane_heal.m`） |
| Finder 右键 & 状态栏 | Finder 快捷新建/开终端、菜单栏系统控制与防休眠 | Finder 右键 / 菜单栏图标 | Finder Sync 扩展 + `halo-finder://` 通道 + IOKit 防休眠 + PowerUI 私有桥 |

---

## 一、截图、长截图与共享相簿联动

- **瞬时冻屏与窗口捕捉**：优先走 `ScreenCaptureKit` 内存直截，自动识别真实应用窗口（排除程序坞、控制中心、墙纸等系统透明层），单击截取整窗或拖拽自由框选。
- **完整标注与滚动长图**：支持矩形、椭圆、箭头、画笔、真像素马赛克、行内文字、序号 ①②③ 及撤销；点击长截图按钮可手动滚动或「自动滚」实时拼接长图，鼠标移出绿框自动暂停。
- **共享相簿免备份互通**：截图工具栏、剪贴板右键、贴图悬浮条、刘海图片右键均提供「发到共享相簿」——同步更新 iCloud `最新截图.png`，优先直跑本机名为 `发到共享相簿` 的快捷指令，否则导入 Mac「照片」；手机端配合自动签出的 `最新截图发共享相簿.shortcut`，无需开付费 iCloud 照片备份即可将 Mac 截图一键发布到共享相簿。

---

## 二、刘海分屏岛、文件暂存架与 iPhone 拍

- **拖窗口到刘海**：仅在物理刘海矩形内触发（左右菜单栏不误弹），提供全屏、左右二分、主副 2:1、三等分、四分屏共 12 个落位，支持 0 / 8 / 14 间距；拖离分屏区自动按标题栏比例还原分屏前尺寸，宽窗口（如系统设置第三方页）自动与对侧分屏搭档避让不重叠。
- **拖文件与最近剪贴打通**：拖文件到刘海存入 `~/.halo/notch-shelf`（保留 24h）或拖进左侧「隔空投送」卡片直调 AirDrop；单击物理刘海即可切换「暂存 / 最近剪贴」，直接把刚截的图拖出、钉屏、OCR、翻译、问 Gemini 或发相簿。
- **一键 `iPhone 拍`**：刘海顶栏内置 `iPhone 拍` 按钮，原生调出 macOS「从 iPhone 或 iPad 导入 → 拍照 / 扫描文稿 / 添加速绘」；拍完的照片自动进入刘海暂存架 + Mac 剪贴板 + iCloud，扫描的 PDF 直接落入暂存架可拖出。

---

## 三、iCloud 散件库与 iPhone 快捷指令

开启「iCloud 散件联动」后，Halo 在 `iCloud 云盘/Halo/` 自动维护极简清爽的目录（内部机读散件目录 `vault/` 与 `最近文本.json` 通过 `NSURLIsHiddenKey` 在访达中默认隐藏，不影响同步与快捷指令读取）：

- `iPhone快捷指令/`：自动通过 `/usr/bin/shortcuts sign` 签出的 4 个官方签名指令（`发给 Mac (Halo)`、`取 Mac 剪贴板`、`取 Mac 最新截图`、`最新截图发共享相簿`）。
- `最近图片/`：最近 20 张图片及 `最新截图.png`。
- `收件箱/`：iPhone 分享文字/图片/文件到 Mac 的即时接力入口（接收后自动清理）。
- `收藏夹.md`：所有置顶与收藏文本的 Markdown 汇总，手机直接预览。

内部 `vault/` 按 30 天滚动保留全部剪贴板散件（置顶与收藏永久保留）、完整配置 `config.json`、App 图标与按需 OCR 缓存；图片原图单份直存 `vault/files/`，本机 `~/.halo/data/files/` 保持 `0B`。

---

## 四、Finder 右键与状态栏控制中心

- **Finder 右键**：新建 `.txt`、新建 `.md`、复制路径、在终端中打开（桌面空白处保持系统原生右键菜单，绝不接管）。
- **状态栏控制中心**：菜单栏三区动态图标（外环电量 / 中心网络或蓝牙 / 底部音量）；下拉面板集成电池详情、PowerUI「立即充满电」、IOKit 定时/常驻防休眠、Wi-Fi 扫描、蓝牙设备电量、音频设备音量与输入法切换；收起后前端定时器彻底停止（后台 0 唤醒）。

---

## 已知限制

1. **仅 macOS 可用**：剪贴板、`⌘V` 回贴、ScreenCaptureKit 截图、Vision OCR、连续互通相机、刘海增强、Finder Sync 扩展、系统设置面板与 `core/statusbar/` 均依赖 macOS 框架；构建与运行需 macOS 13+（截图/长图建议 macOS 14+）与 Xcode Command Line Tools。
2. **部分系统能力依赖私有框架**：「立即充满电」（PowerUI）与划词即时翻译气泡（`TranslationUIServices`）依赖苹果私有框架，系统大版本升级后可能随苹果接口变动而调整（翻译气泡不可用时会自动降级至 AI 翻译）。
3. **共享相簿写入边界**：macOS 禁止第三方 App 通过 PhotoKit / AppleScript 直接静默写入「共享相簿」，需配合 Mac「照片 → 设置 → iCloud → 共享相簿」（无需开 iCloud 照片备份）或配套快捷指令使用。

---

## 构建与本机安装

前置：Rust 1.77+、Node 22+、macOS（含 Xcode Command Line Tools）。

```bash
npm install
npm run tauri dev             # 开发模式
npx tauri build --bundles app # 打包 Halo.app（自动编译前端与 Finder 扩展）
bash scripts/install-local.sh # 单副本安装到 /Applications/开源软件/Halo.app、重签扩展并安装 Halo.prefPane
```

如本机钥匙串中已配置固定签名证书（如 `Halo Local Signer`），`scripts/install-local.sh` 会优先使用该证书签名，避免重编后 macOS 辅助功能 / 录屏 / 定位权限失效。

---

## 引用与致谢

| 来源 | 许可 | Halo 用了什么 | 标注位置 |
| --- | --- | --- | --- |
| [Status Trio](https://github.com/lingyired/status-trio)（lingyired） | Apache-2.0 | 状态栏面板设计、菜单栏图标几何/配色/字体常量、PowerUI「立即充满电」桥、Wi-Fi 二级页文案 | `LICENSE-STATUS-TRIO.txt` + `NOTICE-STATUS-TRIO.txt` |
| [NotchDrop](https://github.com/Lakr233/NotchDrop)（Lakr Aream） | MIT | 刘海热区拖放、文件暂存架与系统 AirDrop 交互设计参考（Objective-C/AppKit 独立重写） | 本节 |
| [geminidock](https://github.com/hejingzhouai/geminidock) | MIT | 纯后台 AXUIElement 通信 `Gemini.app` 的思路参考（Objective-C/AppKit 独立实现） | 本节 |
| iCopy（cn.better365，闭源商业应用） | 专有 | 剪贴板交互习惯参考与迁移脚本 `scripts/import_icopy.py`，**未使用其任何代码** | 本节 |
| Wins（闭源商业应用） | 专有 | 刘海分屏岛与系统设置面板入口交互灵感，**未使用其任何代码** | 本节 |
| Apple SF Symbols / PowerUI / TranslationUIServices | Apple 条款 / 私有 API | 菜单栏与刘海图标矢量路径、PowerUI 与原生翻译气泡桥 | `NOTICE-STATUS-TRIO.txt` |

## 许可证

主许可证为 MIT（见 `LICENSE`）。状态栏派生自 Status Trio 的部分遵循 Apache-2.0（见 `LICENSE-STATUS-TRIO.txt` 与 `NOTICE-STATUS-TRIO.txt`）。
