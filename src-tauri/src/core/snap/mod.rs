//! 原生桌面增强模块：
//! - 刘海拖窗分屏岛（`native/snap/halo_snap_island.m`）
//! - 刘海文件暂存架 + 隔空投送（`native/snap/halo_notch_shelf.m`）
//! - 微信同款原生截图标注工具（`native/capture/halo_screenshot.m`）
//! - 仿 ima 划词 AI 浮条 + Siri AI / Gemini 联动（`native/capture/halo_selection_bar.m`）

use std::sync::OnceLock;
use tauri::AppHandle;

static HOST_APP: OnceLock<AppHandle> = OnceLock::new();

/// 启动时登记 `AppHandle`，供原生截图贴屏 / 划词贴屏直接唤起 Halo 贴图浮窗。
pub fn init_host(app: AppHandle) {
    let _ = HOST_APP.set(app);
    #[cfg(target_os = "macos")]
    {
        extern "C" {
            fn halo_prefpane_healer_start();
        }
        unsafe {
            halo_prefpane_healer_start();
        }
    }
}

/// 应用刘海分屏岛配置（开关 + 窗口间距）。
pub fn apply_config(enabled: bool, gap: u32) {
    #[cfg(target_os = "macos")]
    {
        extern "C" {
            fn halo_snap_island_set_enabled(enabled: bool, gap: u32);
        }
        unsafe {
            halo_snap_island_set_enabled(enabled, gap.min(24));
        }
        tracing::info!(enabled, gap = gap.min(24), "刘海分屏岛配置已同步");
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (enabled, gap);
    }
}

/// 应用刘海文件暂存架 + 隔空投送开关。
pub fn apply_notch_shelf(enabled: bool) {
    #[cfg(target_os = "macos")]
    {
        extern "C" {
            fn halo_notch_shelf_set_enabled(enabled: bool);
        }
        unsafe {
            halo_notch_shelf_set_enabled(enabled);
        }
        tracing::info!(enabled, "刘海文件暂存架配置已同步");
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = enabled;
    }
}

/// 应用划词 AI 浮条开关与目标 AI（`"siri"` / `"gemini"`）。
pub fn apply_selection_bar(enabled: bool, target: &str) {
    #[cfg(target_os = "macos")]
    {
        use std::ffi::CString;
        extern "C" {
            fn halo_selection_bar_set_enabled(
                enabled: bool,
                target_utf8: *const std::os::raw::c_char,
            );
        }
        let c_target = CString::new(target).unwrap_or_else(|_| CString::new("siri").unwrap());
        unsafe {
            halo_selection_bar_set_enabled(enabled, c_target.as_ptr());
        }
        tracing::info!(enabled, target, "划词 AI 浮条配置已同步");
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (enabled, target);
    }
}

/// 启动微信样式原生截图。
pub fn start_screenshot() {
    #[cfg(target_os = "macos")]
    {
        extern "C" {
            fn halo_screenshot_start();
        }
        tracing::info!("触发微信样式原生截图");
        unsafe {
            halo_screenshot_start();
        }
    }
}

/// 在光标附近弹出原生悬浮小窗，后台静默向 Gemini 提问。
pub fn ask_ai_popup(title: &str, prompt: &str, x: f64, y: f64) {
    #[cfg(target_os = "macos")]
    {
        use std::ffi::CString;
        extern "C" {
            fn halo_ai_popup_ask(
                title_utf8: *const std::os::raw::c_char,
                prompt_utf8: *const std::os::raw::c_char,
                x: f64,
                y: f64,
            );
        }
        let Ok(c_title) = CString::new(title) else {
            return;
        };
        let Ok(c_prompt) = CString::new(prompt) else {
            return;
        };
        unsafe {
            halo_ai_popup_ask(c_title.as_ptr(), c_prompt.as_ptr(), x, y);
        }
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (title, prompt, x, y);
    }
}

/// 弹出 macOS 原生系统翻译气泡（自动中英互译，亚秒级响应）。
pub fn translate_native(text: &str, x: f64, y: f64) {
    #[cfg(target_os = "macos")]
    {
        use std::ffi::CString;
        use std::os::raw::c_char;
        extern "C" {
            fn halo_apple_translate_show(text_utf8: *const c_char, x: f64, y: f64) -> bool;
        }
        let Ok(c_text) = CString::new(text) else {
            return;
        };
        unsafe {
            let _ = halo_apple_translate_show(c_text.as_ptr(), x, y);
        }
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (text, x, y);
    }
}

/// 在当前鼠标位置弹出 macOS 原生系统翻译气泡（贴图/剪贴板直连用）。
pub fn translate_at_cursor(text: &str) {
    #[cfg(target_os = "macos")]
    {
        use std::ffi::CString;
        use std::os::raw::c_char;
        extern "C" {
            fn halo_apple_translate_at_cursor(text_utf8: *const c_char) -> bool;
        }
        let Ok(c_text) = CString::new(text) else {
            return;
        };
        unsafe {
            let _ = halo_apple_translate_at_cursor(c_text.as_ptr());
        }
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = text;
    }
}

/// 把本地图片连同提示词直接送进 Gemini 原生迷你对话小窗（或 Siri）。
pub fn ask_ai_image(path: &str, prompt: &str) {
    #[cfg(target_os = "macos")]
    {
        use std::ffi::CString;
        use std::os::raw::c_char;
        extern "C" {
            fn halo_ai_send_image_path(path_utf8: *const c_char, prompt_utf8: *const c_char);
        }
        let Ok(c_path) = CString::new(path) else {
            return;
        };
        let Ok(c_prompt) = CString::new(prompt) else {
            return;
        };
        unsafe {
            halo_ai_send_image_path(c_path.as_ptr(), c_prompt.as_ptr());
        }
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (path, prompt);
    }
}

/// 把本地图片发送到「共享相簿 / 照片」（优先直跑用户已建共享相簿快捷指令，否则导入 Mac 照片并同步最新截图）。
pub fn share_to_album(path: &str) {
    #[cfg(target_os = "macos")]
    {
        use std::ffi::CString;
        use std::os::raw::c_char;
        extern "C" {
            fn halo_share_to_album_file(path_utf8: *const c_char);
        }
        let Ok(c_path) = CString::new(path) else {
            return;
        };
        unsafe {
            halo_share_to_album_file(c_path.as_ptr());
        }
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = path;
    }
}

/// 直接调起系统原生 AirDrop 发送指定本地文件。
pub fn airdrop_file(path: &str) {
    #[cfg(target_os = "macos")]
    {
        use std::ffi::CString;
        use std::os::raw::c_char;
        extern "C" {
            fn halo_airdrop_file(path_utf8: *const c_char);
        }
        let Ok(c_path) = CString::new(path) else {
            return;
        };
        unsafe {
            halo_airdrop_file(c_path.as_ptr());
        }
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = path;
    }
}

/// 查询当前进程是否持有有效的 macOS 录屏权限。
pub fn screen_capture_granted() -> bool {
    #[cfg(target_os = "macos")]
    {
        extern "C" {
            fn halo_screen_capture_granted() -> bool;
        }
        unsafe { halo_screen_capture_granted() }
    }
    #[cfg(not(target_os = "macos"))]
    {
        true
    }
}

/// 请求 macOS 录屏权限（系统弹窗 / 注册当前签名的 Halo 到录屏列表）。
pub fn request_screen_capture() -> bool {
    #[cfg(target_os = "macos")]
    {
        extern "C" {
            fn halo_request_screen_capture() -> bool;
        }
        unsafe { halo_request_screen_capture() }
    }
    #[cfg(not(target_os = "macos"))]
    {
        true
    }
}

/// 退出前清理全部原生监听器与浮层。
pub fn stop() {
    #[cfg(target_os = "macos")]
    {
        extern "C" {
            fn halo_snap_island_stop();
            fn halo_notch_shelf_stop();
            fn halo_screenshot_cancel();
            fn halo_selection_bar_stop();
            fn halo_ai_popup_close();
            fn halo_prefpane_healer_stop();
        }
        unsafe {
            halo_prefpane_healer_stop();
            halo_ai_popup_close();
            halo_screenshot_cancel();
            halo_selection_bar_stop();
            halo_snap_island_stop();
            halo_notch_shelf_stop();
        }
    }
}

// ── 供原生 Objective-C 回调的 C ABI 桥 ──────────────────────────────────

/// # Safety
/// 调用方必须保证非空的 `path_utf8` 为有效的以 NUL 结尾的 C 字符串。
#[cfg(target_os = "macos")]
#[no_mangle]
pub unsafe extern "C" fn halo_native_pin_image_file(
    path_utf8: *const std::os::raw::c_char,
    width: u32,
    height: u32,
) {
    if path_utf8.is_null() {
        return;
    }
    let path = unsafe { std::ffi::CStr::from_ptr(path_utf8) }
        .to_string_lossy()
        .into_owned();
    if path.is_empty() {
        return;
    }
    if let Some(app) = HOST_APP.get() {
        let app_clone = app.clone();
        let _ = app.run_on_main_thread(move || {
            if let Err(err) = crate::window::open_pin_image_window(
                &app_clone,
                0,
                path,
                width,
                height,
                Some("Halo 截图".to_string()),
            ) {
                tracing::warn!("截图贴屏失败: {err}");
            }
        });
    }
}

/// # Safety
/// 调用方必须保证非空的 `text_utf8` 为有效的以 NUL 结尾的 C 字符串。
#[cfg(target_os = "macos")]
#[no_mangle]
pub unsafe extern "C" fn halo_native_pin_text(text_utf8: *const std::os::raw::c_char) {
    if text_utf8.is_null() {
        return;
    }
    let text = unsafe { std::ffi::CStr::from_ptr(text_utf8) }
        .to_string_lossy()
        .into_owned();
    if text.is_empty() {
        return;
    }
    if let Some(app) = HOST_APP.get() {
        let app_clone = app.clone();
        let _ = app.run_on_main_thread(move || {
            if let Err(err) = crate::window::open_pin_text_window(
                &app_clone,
                0,
                text,
                Some("Halo 划词".to_string()),
            ) {
                tracing::warn!("划词贴屏失败: {err}");
            }
        });
    }
}

/// # Safety
/// 调用方必须保证非空的 `title_utf8` 与 `body_utf8` 为有效的以 NUL 结尾的 C 字符串。
#[cfg(target_os = "macos")]
#[no_mangle]
pub unsafe extern "C" fn halo_native_notify(
    title_utf8: *const std::os::raw::c_char,
    body_utf8: *const std::os::raw::c_char,
) {
    let title = if title_utf8.is_null() {
        "Halo".to_string()
    } else {
        unsafe { std::ffi::CStr::from_ptr(title_utf8) }
            .to_string_lossy()
            .into_owned()
    };
    let body = if body_utf8.is_null() {
        String::new()
    } else {
        unsafe { std::ffi::CStr::from_ptr(body_utf8) }
            .to_string_lossy()
            .into_owned()
    };
    crate::core::services::notify(&title, &body);
}

/// # Safety
/// 调用方必须保证非空的 `msg_utf8` 为有效的以 NUL 结尾的 C 字符串。
#[cfg(target_os = "macos")]
#[no_mangle]
pub unsafe extern "C" fn halo_native_log(msg_utf8: *const std::os::raw::c_char) {
    if msg_utf8.is_null() {
        return;
    }
    let msg = unsafe { std::ffi::CStr::from_ptr(msg_utf8) }.to_string_lossy();
    tracing::info!(target: "halo_native", "{msg}");
}
