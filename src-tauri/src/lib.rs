//! Tauri 应用入口：注册插件/命令/状态/托盘，启动核心服务。

// 说明：以下模块对 `halo_import` 命令行工具开放 pub 可见性，
// 以便迁移工具复用与 App 完全一致的历史/回复写入逻辑。
pub mod alert;
pub mod commands;
pub mod config;
pub mod core;
pub mod error;
pub mod events;
pub mod import;
pub mod lock_ext;
pub mod logging;
pub mod menu;
pub mod modules;
pub mod secrets;
pub mod state;
pub mod storage;
pub mod sync;
pub mod window;

#[cfg(test)]
mod qa_tests;

use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

static LAST_SHOT_HOTKEY_MS: AtomicU64 = AtomicU64::new(0);

use tauri::{AppHandle, Emitter, Manager};
use tauri_plugin_global_shortcut::{Shortcut, ShortcutEvent, ShortcutState};

use crate::core::clipboard::types::ClipEvent;
use crate::core::{
    resolve_action, ClipboardMonitor, ClipboardStack, HistoryService, HotkeyAction, HotkeyManager,
    PasteService, SensitivityDetector,
};
use crate::modules::{CapabilityGate, MessageBus, ModuleHost};
use crate::state::AppState;
use crate::sync::SyncManager;

/// 全局快捷键处理器：按配置分发动作（唤起面板/语音指令条/堆栈粘贴）。
fn handle_shortcut(app: &AppHandle, shortcut: &Shortcut, event: ShortcutEvent) {
    if event.state != ShortcutState::Pressed {
        return;
    }
    let state = app.state::<AppState>();
    let config = state.config.get();
    let action = resolve_action(&config, shortcut);
    // 遥控器那一下到底有没有进到 Halo，只有这一行能证明；排查时不必再靠猜。
    tracing::info!("全局快捷键触发：{action:?}");
    match action {
        Some(HotkeyAction::Toggle) => window::toggle_panel_window(app),
        Some(HotkeyAction::VoiceCmd) => window::toggle_voice_cmd(app),
        Some(HotkeyAction::StackPaste) => {
            // 快捷键不经过面板，此刻前台仍是用户正在用的 App，先记下它（评审 S4）。
            window::remember_frontmost_app();
            let _ = state.paste_stack_top();
        }
        Some(HotkeyAction::Screenshot) => {
            // macOS Carbon 全局快捷键偶发在 10~20ms 内连发多次 Pressed（键抖/系统重入），
            // 不去抖会导致第 2 次 Pressed 立刻把刚启动的截图取消掉，表现为“按快捷键没反应”。
            let now_ms = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map(|d| d.as_millis() as u64)
                .unwrap_or(0);
            let prev = LAST_SHOT_HOTKEY_MS.load(Ordering::Relaxed);
            if now_ms.saturating_sub(prev) < 350 {
                tracing::debug!(
                    delta_ms = now_ms.saturating_sub(prev),
                    "忽略 350ms 内重复截图热键事件"
                );
                return;
            }
            LAST_SHOT_HOTKEY_MS.store(now_ms, Ordering::Relaxed);
            core::snap::start_screenshot();
        }
        None => {}
    }
}

/// 托盘矩形取物理像素（窗口定位按物理值再按屏缩放换算）；逻辑坐标的
/// 罕见情况直接忽略，退回到「光标所在屏」的兜底定位。
fn tray_rect_physical(rect: &tauri::Rect) -> Option<(f64, f64, f64, f64)> {
    match (rect.position, rect.size) {
        (tauri::Position::Physical(p), tauri::Size::Physical(s)) => {
            Some((p.x as f64, p.y as f64, s.width as f64, s.height as f64))
        }
        _ => None,
    }
}

/// 把快捷键字符串格式化为 macOS 菜单可读符号（如 `"Command+Shift+A"` → `"⌘⇧A"`）。
pub fn format_hotkey_label(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    let mut out = String::new();
    for part in trimmed.split('+').map(str::trim).filter(|s| !s.is_empty()) {
        match part.to_ascii_lowercase().as_str() {
            "control" | "ctrl" => out.push('⌃'),
            "alt" | "option" => out.push('⌥'),
            "shift" => out.push('⇧'),
            "command" | "cmd" | "super" | "meta" => out.push('⌘'),
            other => out.push_str(&other.to_ascii_uppercase()),
        }
    }
    out
}

fn screenshot_menu_title(accelerator: &str) -> String {
    let sym = format_hotkey_label(accelerator);
    if sym.is_empty() {
        "截图标注".to_string()
    } else {
        format!("截图标注 ({sym})")
    }
}

/// 存储菜单栏「截图标注」菜单项句柄，配置热键变更时同步刷新展示文案。
static TRAY_SHOT_ITEM: std::sync::OnceLock<tauri::menu::MenuItem<tauri::Wry>> =
    std::sync::OnceLock::new();

pub fn refresh_tray_screenshot_label(accelerator: &str) {
    if let Some(item) = TRAY_SHOT_ITEM.get() {
        let _ = item.set_text(screenshot_menu_title(accelerator));
    }
}

/// 创建菜单栏图标：左键开合状态栏面板，右键菜单直达关于 / 设置 / 退出。
///
/// 图标不是静态资源，而是按当前系统状态现画的三区模板图（电量环 / 网络 /
/// 音量点，见 `core::statusbar::glyph`）；之后由 `statusbar::tray` 的循环重画。
fn create_tray_icon(
    app: &tauri::App,
    config: &crate::config::settings::Config,
) -> tauri::Result<()> {
    use tauri::menu::{MenuBuilder, MenuItemBuilder, PredefinedMenuItem};
    use tauri::tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent};

    let shot_item = MenuItemBuilder::with_id(
        "tray-screenshot",
        screenshot_menu_title(&config.hotkeys.screenshot),
    )
    .build(app)?;
    let _ = TRAY_SHOT_ITEM.set(shot_item.clone());
    let panel_item = MenuItemBuilder::with_id("tray-panel", "剪贴板面板").build(app)?;
    let settings = MenuItemBuilder::with_id("tray-settings", "Halo 设置…").build(app)?;
    let separator = PredefinedMenuItem::separator(app)?;
    let quit = MenuItemBuilder::with_id("tray-quit", "退出 Halo").build(app)?;
    let menu = MenuBuilder::new(app)
        .items(&[&shot_item, &panel_item, &settings, &separator, &quit])
        .build()?;

    // 建图标这一步绝不读系统状态：`IOBluetoothPreferenceGetControllerPowerState`
    // 第一次调用会 dispatch_once 初始化 CoreBluetooth 协调器，而它等的那个回调只能
    // 由主线程派。setup 正跑在 applicationDidFinishLaunching 里，主线程被自己堵死，
    // 整个进程卡在启动这一步（托盘重画线程永远起不来）。首帧交给我马上启动的
    // `tray::start` 后台循环，这里只放一张无状态的剪贴板底图。
    let options = config.statusbar.glyph_options();
    let spec = core::statusbar::glyph_spec(&core::statusbar::GlyphState::empty(), &options);
    // 这一刻状态栏按钮的 effectiveAppearance 还没稳定（实测约 100ms 后才从
    // VibrantLight 变 VibrantDark），先给系统一张模板图让它自己反色，保证首帧
    // 墨色正确；tray::start 会在延时同步读到真实明暗后换成彩色图。
    let palette = core::statusbar::glyph::Palette::template();
    let size = core::statusbar::glyph::IMAGE_SIZE as u32;
    let icon =
        tauri::image::Image::new_owned(core::statusbar::glyph::render(&spec, &palette), size, size);
    let tray = TrayIconBuilder::with_id(window::TRAY_ICON_ID)
        .icon(icon)
        .icon_as_template(true)
        .tooltip("Halo")
        .menu(&menu)
        .show_menu_on_left_click(false)
        .on_menu_event(|app, event| match event.id().as_ref() {
            "tray-screenshot" => core::snap::start_screenshot(),
            "tray-panel" => window::show_panel_window(app),
            "tray-settings" => window::show_main_window_with_page(app, Some("general".into())),
            "tray-quit" => {
                crate::core::snap::stop();
                app.exit(0);
            }
            _ => {}
        })
        .on_tray_icon_event(|tray, event| {
            // 用抬起事件：按下时窗口还没失焦，抬起时面板状态已经稳定，
            // 点图标收起的那一次不会被「先失焦、再点击」翻成重新弹出。
            let TrayIconEvent::Click {
                button: MouseButton::Left,
                button_state: MouseButtonState::Up,
                rect,
                ..
            } = event
            else {
                return;
            };
            if let Some((x, y, w, h)) = tray_rect_physical(&rect) {
                window::set_tray_icon_rect(x, y, w, h);
            }
            window::toggle_tray_panel(tray.app_handle());
        })
        .build(app)?;
    tray.set_visible(config.statusbar.enabled)?;
    // setup 正在主线程：先把菜单栏真实明暗与系统强调色读进缓存，首帧就用对墨色、
    // 面板第一次拉取也拿到正确强调色。
    core::statusbar::tray::sync_menu_bar_appearance(&tray);
    core::statusbar::cache_system_accent();
    // tray-icon 建图时会压成 18pt，这里立刻改回 26pt，别等第一帧重画才跳大。
    core::statusbar::tray::resize_status_item(&tray);
    Ok(())
}

pub fn run() {
    // 改名迁移要在日志初始化之前：日志会先创建 `~/.halo/logs`，目标一存在就搬不动了。
    storage::migrate_legacy_dir();
    // 日志同时落盘（`~/.halo/logs/halo.log`）与 stderr：用 `open` 启动时
    // stderr 会被系统丢掉，没有文件就无从定位「手势没反应」这类无 UI 反馈的失败。
    logging::init();

    let _ = storage::ensure_dirs();
    // 数据库打不开属于启动致命错误：run() 不返回 Result，此处直接 panic
    // （与下方 tauri run 的 expect 同一模式，均为进程入口的不可恢复失败）。
    let conn = storage::db::open(&storage::db_path()).expect("failed to open database");
    let db = Arc::new(Mutex::new(conn));

    let config = crate::config::ConfigService::new(db.clone());
    let history = HistoryService::new(db.clone(), config.clone());
    // 启动时修掉旧版本写坏的 `content`（非法 JSON）：坏行会让查询逐行降级，
    // 用户永远看不到那条内容；能挽回的先在启动阶段改写成合法 JSON。
    let repaired = history.repair_corrupt_content();
    if repaired > 0 {
        tracing::info!("repaired {repaired} corrupt clip contents");
    }
    // 启动时修正历史脏数据（旧版本写入 size_bytes=0 的记录）：
    // 图片按磁盘文件、文本/html 按字节、files 按路径字节重算，幂等。
    match history.backfill_sizes() {
        Ok(0) => {}
        Ok(n) => tracing::info!("backfilled size_bytes for {n} clips"),
        Err(e) => tracing::warn!("backfill size_bytes failed: {e}"),
    }
    let gate = Arc::new(CapabilityGate::new());
    let bus = Arc::new(MessageBus::new());
    let modules = ModuleHost::new(
        db.clone(),
        storage::modules_dir(),
        gate.clone(),
        bus.clone(),
    );
    let sync = SyncManager::new(db.clone(), history.clone(), config.clone());
    let monitor = ClipboardMonitor::new();
    let paste = PasteService::new(history.clone(), config.clone(), monitor.clone());
    let sensitivity = SensitivityDetector::new();

    tauri::Builder::default()
        // 单实例必须最先注册：第二个实例启动时直接拉起已有实例再退出，
        // 否则两个进程会同时监控剪贴板、同时写 SQLite（评审 S8）。
        .plugin(tauri_plugin_single_instance::init(|app, _argv, _cwd| {
            crate::window::show_main_window(app);
        }))
        // 窗口位置/尺寸持久化（评审 S9）。
        // 不恢复可见性：菜单栏应用退出时面板/管理窗口可能正开着，
        // 若把 visible 一起存回来，下次启动会直接弹窗（面板还会绕过
        // show_panel_window 的定位与宿主逻辑，无法键入）。
        .plugin(
            tauri_plugin_window_state::Builder::default()
                .with_state_flags(
                    tauri_plugin_window_state::StateFlags::all()
                        & !tauri_plugin_window_state::StateFlags::VISIBLE,
                )
                // 临时贴图/便签窗口（pin-*）每次尺寸取决于当前图片/文字，绝不能套用上次 pin-1 的旧宽高
                .with_filter(|label| !label.starts_with(crate::window::PIN_WINDOW_PREFIX))
                .build(),
        )
        .plugin(
            tauri_plugin_global_shortcut::Builder::new()
                .with_handler(handle_shortcut)
                .build(),
        )
        // 原生菜单栏：App menu（关于/设置 ⌘,/退出 ⌘Q）+ 编辑菜单（⌘Z/⌘C/⌘V/⌘A）
        // + 窗口菜单（⌘M 最小化 / ⌘W 隐藏）。无菜单时 WKWebView 的编辑命令全部失效。
        .menu(menu::build)
        .on_menu_event(menu::handle_event)
        .invoke_handler(tauri::generate_handler![
            commands::list_clips,
            commands::get_clip,
            commands::open_main_window,
            commands::consume_pending_page,
            commands::paste_clip,
            commands::paste_clip_plain,
            commands::copy_clip,
            commands::copy_clip_ocr,
            commands::translate_clip,
            commands::ask_ai_clip,
            commands::airdrop_clip,
            commands::share_clip_to_album,
            commands::pin_image_to_screen,
            commands::get_pin_image,
            commands::resize_pin_window,
            commands::close_pin_window,
            commands::close_all_pins,
            commands::copy_pin_content,
            commands::copy_pin_ocr,
            commands::pin_translate,
            commands::pin_ask_ai,
            commands::pin_airdrop,
            commands::pin_share_to_album,
            commands::save_pin_image,
            commands::delete_clip,
            commands::clear_clips,
            commands::undo,
            commands::redo,
            commands::list_tags,
            commands::pin_clip,
            commands::favorite_clip,
            commands::set_clip_tag,
            commands::history_stats,
            commands::capture_now,
            commands::get_config,
            commands::patch_config,
            commands::open_system_settings,
            commands::accessibility_status,
            commands::reduce_transparency,
            commands::request_accessibility,
            commands::apply_hotkeys,
            commands::validate_hotkey,
            commands::stack_push,
            commands::stack_list,
            commands::stack_paste_first,
            commands::stack_paste_all,
            commands::stack_clear,
            commands::stack_set_lock,
            commands::stack_locked,
            commands::sync_now,
            commands::get_sync_status,
            commands::test_sync,
            commands::sync_secret_status,
            commands::set_sync_settings,
            commands::list_modules,
            commands::discover_modules,
            commands::install_module,
            commands::uninstall_module,
            commands::enable_module,
            commands::disable_module,
            commands::invoke_module,
            commands::list_module_contributions,
            commands::read_module_ui,
            commands::finder_integration_status,
            commands::set_finder_extension_enabled,
            commands::reveal_path,
            commands::pick_files,
            commands::pick_directory,
            commands::repair_accessibility,
            commands::login_item_status,
            commands::set_login_item,
            commands::app_info,
            commands::hide_panel,
            commands::quit_app,
            commands::export_data,
            commands::import_data,
            commands::statusbar_state,
            commands::statusbar_glyph_preview,
            commands::statusbar_set_volume,
            commands::statusbar_set_mute,
            commands::statusbar_set_default_device,
            commands::statusbar_select_input_source,
            commands::statusbar_open_ime_settings,
            commands::sayall_state,
            commands::sayall_open,
            commands::sayall_quit,
            commands::sayall_set_status_bar,
            commands::statusbar_set_wifi,
            commands::statusbar_set_bluetooth,
            commands::statusbar_request_location,
            commands::statusbar_location_access,
            commands::statusbar_battery_details,
            commands::statusbar_charge_to_full_state,
            commands::statusbar_charge_to_full,
            commands::statusbar_cancel_charge_to_full,
            commands::statusbar_wifi_page,
            commands::statusbar_audio_levels,
            commands::statusbar_volume_feedback_enabled,
            commands::statusbar_open_pane,
            commands::statusbar_hide,
            commands::statusbar_open_settings,
            commands::statusbar_resize,
            commands::statusbar_keep_awake_state,
            commands::statusbar_set_keep_awake,
            commands::voice_cmd_execute,
            commands::voice_cmd_hide,
        ])
        .setup(move |app| {
            // Dock 里不留图标。Info.plist 里的 LSUIElement 只对 LaunchServices 的
            // **启动判定**有效；tao 在 applicationDidFinishLaunching 里会无条件调
            // `setActivationPolicy(Regular)`（它根本不读 LSUIElement），把 policy
            // 又改回普通 App，于是 Dock 上冒出一个图标。setup 一定跑在那次回调之后，
            // 所以这里改回 Accessory 才是真正生效的那一刀。
            //
            // 代价：Accessory 下窗口不会自动成为前台 App，必须显式 activate——
            // 这件事 window::show_main_window 里的 activate_app() 已经在做了。
            #[cfg(target_os = "macos")]
            app.set_activation_policy(tauri::ActivationPolicy::Accessory);

            let app_handle = app.handle().clone();
            let hotkey = HotkeyManager::new(app_handle.clone());
            let stack = ClipboardStack::new();

            // 监控事件通道：发送端存入 AppState，配置改动（启停/轮询间隔）时
            // 需要它把新任务接上（commands::config::apply_monitor）。
            let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<ClipEvent>();

            let state = AppState {
                app: app_handle.clone(),
                config: config.clone(),
                history: history.clone(),
                monitor: monitor.clone(),
                paste: paste.clone(),
                hotkey: hotkey.clone(),
                stack: stack.clone(),
                modules: modules.clone(),
                sync: sync.clone(),
                sensitivity: sensitivity.clone(),
                gate: gate.clone(),
                bus: bus.clone(),
                monitor_tx: tx.clone(),
            };

            // 总线 → 前端事件发射器。
            {
                let emitter_app = app_handle.clone();
                state.bus.set_emitter(move |topic, data| {
                    let _ = emitter_app.emit(
                        events::MODULE_EVENT,
                        serde_json::json!({ "topic": topic, "data": data }),
                    );
                });
            }

            // 监控事件循环：捕获 → 敏感识别 → 入库 → 发布。
            {
                let loop_state = state.clone();
                tauri::async_runtime::spawn(async move {
                    while let Some(event) = rx.recv().await {
                        loop_state.process_clip_event(event);
                    }
                });
            }

            // 必须在注册快捷键之前挂载：热键回调里会 `app.state::<AppState>()`，
            // 未挂载时取 State 会直接 panic（启动阶段按一下快捷键就能崩）。
            app.manage(state);

            let cfg = config.get();
            // 回收无主本机旧图片文件（严格只扫描 `~/.halo/data/files/`，绝不动 iCloud 云盘原图）。
            // 若启用了 iCloud 散件库且当前本地索引为空，则先跳过等待 `icloud::init` 自动重建，
            // 避免空库误判把尚未迁移的本机旧图清光。
            if !cfg.icloud_sync_enabled || history.stats().map(|s| s.total).unwrap_or(0) > 0 {
                let pruned = history.prune_orphan_images();
                if pruned > 0 {
                    tracing::info!("pruned {pruned} orphan image files");
                }
            }

            monitor.apply(tx, cfg.poll_interval_ms, cfg.monitor_enabled);

            // 快捷键是剪贴板面板的主入口：注册失败必须主动把设置弹出来，
            // 否则用户按不出面板也无从发现原因（状态栏图标是另一条入口）。
            let hotkey_report = hotkey.apply_with_report(&cfg);
            let toggle_failed = hotkey_report
                .iter()
                .any(|slot| !slot.ok && slot.slot == "toggle");
            for slot in hotkey_report.iter().filter(|slot| !slot.ok) {
                tracing::warn!(
                    slot = %slot.slot,
                    accelerator = %slot.accelerator,
                    "hotkey register failed: {}",
                    slot.message.as_deref().unwrap_or("")
                );
            }
            if toggle_failed {
                window::show_main_window_with_page(&app_handle, Some("general".into()));
            }

            sync.start(cfg.sync.interval_secs);

            // 键盘音量键 / 控制中心改音量时的逐步提示音。
            crate::core::statusbar::start_volume_feedback_watcher();

            // WebView（panel / traypanel / cmdbar）已全部改为首次唤出按需懒创建，
            // 启动阶段零 WebKit 进程、零 App 索引扫描，常驻内存大幅下降。
            // 「降低透明度」变化时通知已挂载的前端换实色表面（CSS 媒体查询的兜底）。
            crate::window::watch_display_preferences(app_handle.clone());

            // 菜单栏图标：左键开合状态栏面板，右键菜单直达关于 / 设置 / 退出。
            // 图标是按系统状态现画的三区模板图，之后由重画循环持续更新。
            create_tray_icon(app, &cfg)?;
            core::statusbar::tray::start(app_handle.clone(), config.clone());

            // 输入法切换提示：订阅系统的分布式通知。setup 正在主线程，正好是
            // CoreFoundation 通知回调与 TIS 读数唯一可用的线程。
            core::statusbar::watch_input_source_changes(&app_handle);

            // Finder 右键：菜单由 Finder Sync 扩展直接放进右键菜单（不再走
            // 「服务」子菜单）。这里注册扩展并开始轮询扩展投递的动作请求。
            // 扩展未启用时轮询空转，不影响启动；主窗口仍保持静默。
            crate::core::services::start_extension_bridge(&app_handle);

            // 桌面增强：刘海分屏岛 + 刘海暂存架（含 iPhone 拍）+ 划词 AI 浮条 + 原生截图标注。
            crate::core::snap::init_host(app_handle.clone());
            crate::core::snap::apply_config(cfg.snap_island_enabled, cfg.snap_gap);
            crate::core::snap::apply_notch_shelf(cfg.notch_shelf_enabled);
            crate::core::snap::apply_selection_bar(
                cfg.selection_bar_enabled,
                &cfg.selection_ai_target,
            );

            // 把配置与运行态写入 `~/.halo/settings-bridge.json`，供「系统设置 → Halo」实时读取；
            // 同时同步最近图片/文件剪贴索引到 `~/.halo/recent-media.json`，并启动 iCloud 跨设备双向联动。
            let state_ref = app_handle.state::<AppState>();
            crate::commands::write_settings_bridge(&state_ref);
            state_ref.sync_recent_media_bridge();
            crate::core::icloud::init(state_ref.inner().clone(), cfg.icloud_sync_enabled);

            Ok(())
        })
        .on_window_event(|window, event| {
            let label = window.label();
            match event {
                // 贴图窗口真实关闭释放内存；其余常驻窗口关闭 = 隐藏到后台（traypanel 需走 hide_tray_panel 停止前端轮询）。
                tauri::WindowEvent::CloseRequested { api, .. } => {
                    if label.starts_with(crate::window::PIN_WINDOW_PREFIX) {
                        crate::window::remove_pin_payload(label);
                    } else if label == "traypanel" {
                        api.prevent_close();
                        crate::window::hide_tray_panel(window.app_handle());
                    } else {
                        api.prevent_close();
                        let _ = window.hide();
                    }
                }
                tauri::WindowEvent::Destroyed => {
                    if label.starts_with(crate::window::PIN_WINDOW_PREFIX) {
                        crate::window::remove_pin_payload(label);
                    }
                }
                // 面板失焦即收起（点击桌面/其他 App）；管理窗口保持打开。
                tauri::WindowEvent::Focused(false) if label == "panel" => {
                    window::handle_panel_focus_lost(window.app_handle());
                }
                tauri::WindowEvent::Focused(true) if label == "panel" => {
                    window::handle_panel_focus_gained();
                }
                // 状态栏面板失焦即收起（点图标 / 点外部）。
                tauri::WindowEvent::Focused(false) if label == "traypanel" => {
                    window::handle_tray_panel_focus_lost(window.app_handle());
                }
                tauri::WindowEvent::Focused(true) if label == "traypanel" => {
                    window::handle_tray_panel_focus_gained();
                }
                // 语音指令条失焦即收起（说完了按回车执行、或点外面放弃）。
                tauri::WindowEvent::Focused(false) if label == "cmdbar" => {
                    window::handle_voice_cmd_focus_lost(window.app_handle());
                }
                tauri::WindowEvent::Focused(true) if label == "cmdbar" => {
                    window::handle_voice_cmd_focus_gained();
                }
                _ => {}
            }
        })
        .build(tauri::generate_context!())
        .expect("error while building Halo")
        .run(|app, event| {
            #[cfg(target_os = "macos")]
            match event {
                // 再点一次 App（Finder / Spotlight）也是入口之一：macOS 会先发
                // reopen（对应 applicationShouldHandleReopen:），tao 自己不处理它，
                // 不接就会变成「双击了图标，什么也没发生」。这里把主窗口请到前台。
                tauri::RunEvent::Reopen { .. } => {
                    crate::window::show_main_window(app);
                }
                // Finder Sync 扩展与系统设置 Halo.prefPane 通过 `halo-finder://` 投递动作与配置。
                tauri::RunEvent::Opened { urls } => {
                    for url in urls {
                        crate::core::services::handle_url(app, url.as_str());
                    }
                }
                // 菜单栏常驻应用在没有打开任何 WebView 或最后一张贴图关闭时绝不自动退出，
                // 只有显式 app.exit(0)（code.is_some()）才退出（菜单 ⌘Q 亦改为显式 app.exit(0)）。
                tauri::RunEvent::ExitRequested { api, code, .. } if code.is_none() => {
                    api.prevent_exit();
                }
                tauri::RunEvent::Exit => {
                    if let Some(state) = app.try_state::<AppState>() {
                        state.modules.stop_all();
                    }
                    crate::core::icloud::stop();
                    crate::core::snap::stop();
                }
                _ => {}
            }
            #[cfg(not(target_os = "macos"))]
            if let tauri::RunEvent::Exit = event {
                if let Some(state) = app.try_state::<AppState>() {
                    state.modules.stop_all();
                }
            }
        });
}

#[cfg(test)]
mod tray_label_tests {
    use super::*;

    #[test]
    fn format_hotkey_label_renders_macos_symbols() {
        assert_eq!(format_hotkey_label("Command+Shift+A"), "⌘⇧A");
        assert_eq!(format_hotkey_label("Control+Command+A"), "⌃⌘A");
        assert_eq!(format_hotkey_label("Option+A"), "⌥A");
        assert_eq!(format_hotkey_label(""), "");
        assert_eq!(screenshot_menu_title("Command+Shift+A"), "截图标注 (⌘⇧A)");
        assert_eq!(screenshot_menu_title(""), "截图标注");
    }
}
