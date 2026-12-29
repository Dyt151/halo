// invoke 封装：类型安全的命令调用。

import { invoke as tauriInvoke } from "@tauri-apps/api/core";
import { toApiError } from "./errors";
import type {
  ClipContent,
  ClipItem,
  Config,
  ContributionEntry,
  ExportResult,
  ImportResult,
  HistoryQuery,
  HistoryStats,
  ModuleManifest,
  ModuleRecord,
  PasteOutcome,
  AxRepair,
  StackPasteAllResult,
  SyncStatus,
  Capability,
  FinderIntegrationStatus,
  SyncCredentials,
  StatusBarSnapshot,
  StatusBarGlyphPreview,
  StatusBarBatteryDetails,
  StatusBarChargeToFullState,
  StatusBarAudioLevels,
  StatusBarWifiScan,
  SayAllState,
  SystemPane,
  AudioScope,
} from "./types";

/** 同步设置入参（与 Rust `SyncSettingsInput` 对齐；密码留空表示不改）。 */
export interface SyncSettingsInput {
  enabled: boolean;
  provider: import("./types").SyncProviderKind;
  url: string;
  username: string;
  password?: string;
  encryption: boolean;
  passphrase?: string;
  remote_file: string;
  interval_secs: number;
}

/** 悬浮贴图/文字便签窗口的元数据（对应 Rust `window::PinImagePayload`）。 */
export interface PinImagePayload {
  clip_id: number;
  kind: "image" | "text";
  path: string;
  text: string | null;
  source_app: string | null;
  width: number;
  height: number;
  initial_width: number;
  initial_height: number;
}

/** 防休眠状态（对应 Rust `commands::KeepAwakeStatus`）。 */
export interface KeepAwakeStatus {
  active: boolean;
  remaining_secs: number | null;
  preset_minutes: number;
}

/** 快捷键格式/保留键校验结果（对应 Rust `HotkeyCheck`）。 */
export interface HotkeyCheck {
  ok: boolean;
  message: string | null;
}

/** 单个快捷键槽位的真实注册结果（对应 Rust `HotkeySlotResult`）。 */
export interface HotkeySlotResult {
  /** 全局槽位之一：`toggle` / `stack_paste` / `voice_cmd`。 */
  slot: string;
  accelerator: string;
  ok: boolean;
  message: string | null;
}

/** 语音指令的执行结果（对应 Rust `commands::VoiceCmdResult`）。 */
export interface VoiceCmdResult {
  outcome: { ok: boolean; kind: string; detail: string };
  /**
   * 后端执行失败时为真：指令条要留在屏幕上并显示 `detail`。
   * 语音转写经常差一个字，「没找到叫 X 的 App」比一闪而过有用。
   */
  keep_open: boolean;
}

/**
 * 命令调用外壳（唯一入口）。
 *
 * 后端失败时 reject 的是 `{ code, message, details }` 这个**对象**（`AppError` 经
 * `serde_json::to_value` 序列化后以 application/json 回传），直接 `String(e)` 会得到
 * `[object Object]`。这里统一折成 `ApiError`（`message` 可读、`toString()` 同文案），
 * 上层所有 `setError(String(e))` / `toastError(e)` 才拿得到真正的原因。
 */
async function invoke<T>(cmd: string, args?: Record<string, unknown>): Promise<T> {
  try {
    return await tauriInvoke<T>(cmd, args);
  } catch (e) {
    throw toApiError(e);
  }
}

/** 供 `lib/windows.ts` 等少量直接调命令的地方复用同一套错误归一化。 */
export const invokeCommand = invoke;

export const api = {
  listClips: (query: HistoryQuery) => invoke<ClipItem[]>("list_clips", { query }),
  getClip: (id: number) => invoke<ClipItem>("get_clip", { id }),
  pasteClip: (id: number) => invoke<PasteOutcome>("paste_clip", { id }),
  /** 强制以纯文本回贴（丢弃 HTML/富文本格式）。 */
  pasteClipPlain: (id: number) => invoke<PasteOutcome>("paste_clip_plain", { id }),
  copyClip: (id: number) => invoke<ClipContent>("copy_clip", { id }),
  /** 识别图片条目中的文字并复制到剪贴板；图片无文字时返回空串。 */
  copyClipOcr: (id: number) => invoke<string>("copy_clip_ocr", { id }),
  /** 调用 macOS 原生苹果翻译气泡翻译历史条目（图片自动 OCR 后翻译）。 */
  translateClip: (id: number) => invoke<boolean>("translate_clip", { id }),
  /** 把历史图片或文本条目送进 Gemini 迷你对话小窗解读。 */
  askAiClip: (id: number) => invoke<void>("ask_ai_clip", { id }),
  /** 通过 macOS 原生隔空投送发送历史图片或文件条目。 */
  airDropClip: (id: number) => invoke<void>("airdrop_clip", { id }),
  /** 把历史图片条目发送到共享相簿 / 照片。 */
  shareClipToAlbum: (id: number) => invoke<void>("share_clip_to_album", { id }),
  /** 把图片或文本条目贴到屏幕上（创建独立无边框置顶浮窗）。 */
  pinImageToScreen: (id: number) => invoke<string>("pin_image_to_screen", { id }),
  /** 贴图窗口读取自身对应的图片/文字元数据。 */
  getPinImage: () => invoke<PinImagePayload>("get_pin_image"),
  /** 贴图窗口围绕当前中心等比缩放。 */
  resizePinWindow: (width: number, height: number) =>
    invoke<void>("resize_pin_window", { width, height }),
  /** 关闭当前贴图窗口。 */
  closePinWindow: () => invoke<void>("close_pin_window"),
  /** 一键关闭所有贴图窗口。 */
  closeAllPins: () => invoke<number>("close_all_pins"),
  /** 复制当前贴图/文字便签内容（同时兼容历史条目与原生截图/划词贴屏）。 */
  copyPinContent: () => invoke<void>("copy_pin_content"),
  /** 识别当前图片贴图中的文字并复制到剪贴板（同时兼容历史条目与原生截图贴屏）。 */
  copyPinOcr: () => invoke<string>("copy_pin_ocr"),
  /** 调用 macOS 原生翻译气泡翻译当前贴图文字或图片 OCR 内容（返回是否识别到可译文字）。 */
  pinTranslate: () => invoke<boolean>("pin_translate"),
  /** 把当前贴图原图或文字便签一键送进 Gemini 迷你小窗解读。 */
  pinAskAi: () => invoke<void>("pin_ask_ai"),
  /** 调起 macOS 原生隔空投送发送当前贴图原图。 */
  pinAirDrop: () => invoke<void>("pin_airdrop"),
  /** 把当前贴图原图发送到共享相簿 / 照片。 */
  pinShareToAlbum: () => invoke<void>("pin_share_to_album"),
  /** 把当前图片贴图另存到桌面，返回文件名。 */
  savePinImage: () => invoke<string>("save_pin_image"),
  deleteClip: (id: number) => invoke<void>("delete_clip", { id }),
  clearClips: () => invoke<void>("clear_clips"),
  undo: () => invoke<ClipItem | null>("undo"),
  redo: () => invoke<number | null>("redo"),
  listTags: () => invoke<string[]>("list_tags"),
  pinClip: (id: number, pinned: boolean) => invoke<void>("pin_clip", { id, pinned }),
  favoriteClip: (id: number, favorite: boolean) =>
    invoke<void>("favorite_clip", { id, favorite }),
  setClipTag: (id: number, tag: string | null) =>
    invoke<void>("set_clip_tag", { id, tag }),
  historyStats: () => invoke<HistoryStats>("history_stats"),
  captureNow: () => invoke<ClipItem | null>("capture_now"),

  getConfig: () => invoke<Config>("get_config"),
  patchConfig: (patch: Record<string, unknown>) =>
    invoke<Config>("patch_config", { patch }),
  /** 跳系统设置页（`accessibility` / `login-items` 等）。 */
  openSystemSettings: (target: string) => invoke<void>("open_system_settings", { pane: target }),
  /** 校验加速键：可解析、带修饰键、且不占用系统保留组合（清单 16）。 */
  validateHotkey: (hotkey: string) => invoke<HotkeyCheck>("validate_hotkey", { hotkey }),
  /** 按当前配置重新注册全部快捷键，逐槽返回是否真的注册成功（清单 16）。 */
  applyHotkeys: () => invoke<HotkeySlotResult[]>("apply_hotkeys"),

  stackPush: (id: number) => invoke<void>("stack_push", { id }),
  stackList: () => invoke<number[]>("stack_list"),
  stackPasteFirst: () => invoke<PasteOutcome | null>("stack_paste_first"),
  stackPasteAll: () => invoke<StackPasteAllResult>("stack_paste_all"),
  stackClear: () => invoke<void>("stack_clear"),
  stackSetLock: (locked: boolean) => invoke<void>("stack_set_lock", { locked }),
  stackLocked: () => invoke<boolean>("stack_locked"),

  syncNow: () => invoke<SyncStatus>("sync_now"),
  getSyncStatus: () => invoke<SyncStatus>("get_sync_status"),
  testSync: (credentials: SyncCredentials, provider?: import("./types").SyncProviderKind) =>
    invoke<string>("test_sync", { credentials, provider }),
  syncSecretStatus: () =>
    invoke<{ has_password: boolean; has_passphrase: boolean }>("sync_secret_status"),
  setSyncSettings: (input: SyncSettingsInput) =>
    invoke<import("./types").SyncConfig>("set_sync_settings", { input }),

  // ---------- 系统能力 ----------
  /** 原生「打开文件」面板（可多选）；取消返回空数组。 */
  pickFiles: (multiple = false) => invoke<string[]>("pick_files", { multiple }),
  /** 原生「选择文件夹」面板；取消返回空数组。 */
  pickDirectory: () => invoke<string[]>("pick_directory"),
  /** 辅助功能是否已授权（回贴需要，未授权时降级为仅复制）。 */
  accessibilityStatus: () => invoke<boolean>("accessibility_status"),
  /** 系统「降低透明度」是否开启（`NSWorkspace` 读数，CSS 媒体查询的兜底）。 */
  reduceTransparency: () => invoke<boolean>("reduce_transparency"),  /** 主动请求辅助功能授权：系统弹窗并把 Halo 加进白名单（只由按钮调用）。 */
  requestAccessibility: () => invoke<boolean>("request_accessibility"),
  /** 修复辅助功能授权：清掉失效的 TCC 记录后重新登记（重置后需重新勾选）。 */
  repairAccessibility: () => invoke<AxRepair>("repair_accessibility"),
  loginItemStatus: () =>
    invoke<{ supported: boolean; enabled: boolean; requires_approval: boolean }>(
      "login_item_status",
    ),
  setLoginItem: (enabled: boolean) =>
    invoke<{ supported: boolean; enabled: boolean; requires_approval: boolean }>(
      "set_login_item",
      { enabled },
    ),
  appInfo: () =>
    invoke<{ version: string; arch: string; data_dir: string; db_path: string }>("app_info"),
  /** 由前端在收起动画播完后调用（评审 U9）。 */
  hidePanel: () => invoke<void>("hide_panel"),
  /** 退出 App（菜单栏图标已取消，退出入口在设置 → 关于）。 */
  quitApp: () => invoke<void>("quit_app"),

  // ---------- 本地备份 / 迁移 ----------
  /**
   * 导出整库为可迁移包（目录，含 backup.json + 可选 files/）。
   * `includeFiles` 默认 true：把图片一并复制进包，迁移到新机后用得上。
   */
  exportData: (destDir: string, includeFiles = true) =>
    invoke<ExportResult>("export_data", {
      input: { dest_dir: destDir, include_files: includeFiles },
    }),
  /**
   * 从导出包恢复历史（可选恢复配置）。`path` 为包目录或包内 backup.json。
   * 导入是幂等的（按 hash 去重），可重复跑补齐遗漏。
   */
  importData: (path: string, restoreConfig = false) =>
    invoke<ImportResult>("import_data", {
      input: { path, restore_config: restoreConfig },
    }),

  listModules: () => invoke<ModuleRecord[]>("list_modules"),
  installModule: (path: string) => invoke<ModuleManifest>("install_module", { path }),
  uninstallModule: (id: string) => invoke<void>("uninstall_module", { id }),
  enableModule: (id: string, grants: Capability[]) =>
    invoke<void>("enable_module", { id, grants }),
  disableModule: (id: string) => invoke<void>("disable_module", { id }),
  invokeModule: (id: string, method: string, params: unknown) =>
    invoke<unknown>("invoke_module", { id, method, params }),
  listModuleContributions: () => invoke<ContributionEntry[]>("list_module_contributions"),
  readModuleUi: (id: string) => invoke<string>("read_module_ui", { id }),

  // ---------- Finder 扩展 ----------
  finderIntegrationStatus: () =>
    invoke<FinderIntegrationStatus>("finder_integration_status"),
  setFinderExtensionEnabled: (enabled: boolean) =>
    invoke<FinderIntegrationStatus>("set_finder_extension_enabled", { enabled }),
  revealPath: (path: string) => invoke<void>("reveal_path", { path }),

  // ---------- 状态栏（菜单栏图标 ↔ 下拉面板） ----------
  /** 一次拉齐：输出/输入音量、电池、输入法、未接入能力。 */
  statusBarState: () => invoke<StatusBarSnapshot>("statusbar_state"),
  /** 菜单栏图标的实时预览（后端把同一张将要贴到菜单栏的图直接给前端）。 */
  statusBarGlyphPreview: () => invoke<StatusBarGlyphPreview>("statusbar_glyph_preview"),
  statusBarSetVolume: (scope: AudioScope, volume: number) =>
    invoke<void>("statusbar_set_volume", { scope, volume }),
  statusBarSetMute: (scope: AudioScope, muted: boolean) =>
    invoke<void>("statusbar_set_mute", { scope, muted }),
  statusBarSetDefaultDevice: (scope: AudioScope, deviceId: number) =>
    invoke<void>("statusbar_set_default_device", { scope, deviceId }),
  statusBarSelectInputSource: (id: string) =>
    invoke<void>("statusbar_select_input_source", { id }),
  /** 打开输入法自带的设置 App（微信输入法 → WeTypeSettings.app）。 */
  statusBarOpenImeSettings: (path: string) =>
    invoke<void>("statusbar_open_ime_settings", { path }),
  statusBarSetWifi: (enabled: boolean) => invoke<void>("statusbar_set_wifi", { enabled }),
  statusBarSetBluetooth: (enabled: boolean) =>
    invoke<void>("statusbar_set_bluetooth", { enabled }),
  /** 申请定位权限：授权后 macOS 才会返回 Wi-Fi 名称。正版返回三态结果。 */
  statusBarRequestLocation: () =>
    invoke<"requested" | "open_location_settings" | "not_needed">("statusbar_request_location"),
  /**
   * 定位授权的当前状态（Wi-Fi 名称读取）。
   * 取值：authorized / not_determined / denied / restricted。
   */
  statusBarLocationAccess: () =>
    invoke<"authorized" | "not_determined" | "denied" | "restricted">("statusbar_location_access"),
  /** 电池详情页读数（打开页面后每 2 秒拉一次）。 */
  statusBarBatteryDetails: () =>
    invoke<StatusBarBatteryDetails>("statusbar_battery_details"),
  /** 「立即充满电」的充电上限读数（面板可见时每 2 秒拉一次）。 */
  statusBarChargeToFullState: () =>
    invoke<StatusBarChargeToFullState>("statusbar_charge_to_full_state"),
  /** 发起立即充满：解除充电上限，充到 100%。 */
  statusBarChargeToFull: () => invoke<void>("statusbar_charge_to_full"),
  /** 取消立即充满：恢复发起前记下的充电上限，返回恢复到的档位。 */
  statusBarCancelChargeToFull: () =>
    invoke<number>("statusbar_cancel_charge_to_full"),
  /** Wi‑Fi 二级页读数：含一次全信道扫描（一秒上下），只在打开页面/点刷新时调。 */
  statusBarWifiPage: () => invoke<StatusBarWifiScan>("statusbar_wifi_page"),
  /** 面板可见时的轻量音量读数：让滑条跟随键盘/触控栏音量键。 */
  statusBarAudioLevels: () => invoke<StatusBarAudioLevels>("statusbar_audio_levels"),
  /** 音量提示音的系统总开关（`com.apple.sound.beep.feedback`，缺省即开）。 */
  statusBarVolumeFeedbackEnabled: () => invoke<boolean>("statusbar_volume_feedback_enabled"),
  /** 齿轮：打开 macOS 系统设置对应面板（不是 Halo 自己的设置）。 */
  statusBarOpenPane: (pane: SystemPane) => invoke<void>("statusbar_open_pane", { pane }),
  /** 收起面板（Esc / 执行动作后）。 */
  statusBarHide: () => invoke<void>("statusbar_hide"),
  /** 面板底部「设置…」：收起并打开主窗口的状态栏分区。 */
  statusBarOpenSettings: () => invoke<void>("statusbar_open_settings"),
  /** 前端按实际内容高度回报，窗口据此重新贴到图标下方。 */
  statusBarResize: (height: number) => invoke<void>("statusbar_resize", { height }),
  /** 读取当前防休眠状态。 */
  statusBarKeepAwakeState: () => invoke<KeepAwakeStatus>("statusbar_keep_awake_state"),
  /** 设置防休眠时长（0=关，30/60=分钟，-1=一直）。 */
  statusBarSetKeepAwake: (minutes: number) =>
    invoke<KeepAwakeStatus>("statusbar_set_keep_awake", { minutes }),

  // ---------- 无线麦 SayAll（第三方 App，Halo 只做入口） ----------
  /** 装没装、在不在跑、它自己的菜单栏图标开关。 */
  sayAllState: () => invoke<SayAllState>("sayall_state"),
  /** 进到 SayAll：没跑就启动，在跑就把它自己的窗口带到前台。 */
  sayAllOpen: () => invoke<SayAllState>("sayall_open"),
  /** 退出 SayAll；它的菜单栏图标只有在这之后才会消失（低版本没有隐藏开关）。 */
  sayAllQuit: () => invoke<SayAllState>("sayall_quit"),
  /** 改它的「菜单栏显示图标」；它只认启动时的值，在跑时这一改会重启它。 */
  sayAllSetStatusBar: (visible: boolean) =>
    invoke<SayAllState>("sayall_set_status_bar", { visible }),

  // ---------- 语音指令条（听写落在 Halo 的输入框里，解释与执行都在后端） ----------
  /** 把听写到的一句话交给后端解释并执行。 */
  voiceCmdExecute: (text: string) =>
    invoke<VoiceCmdResult>("voice_cmd_execute", { text }),
  /** 收起指令条（Esc 与点空白处走这里）。 */
  voiceCmdHide: () => invoke<void>("voice_cmd_hide"),
};
