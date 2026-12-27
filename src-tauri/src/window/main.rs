//! 主窗口与窗口材质。

use super::*;

use tauri::AppHandle;
use window_vibrancy::{apply_vibrancy, NSVisualEffectMaterial, NSVisualEffectState};

///
/// 存在 Rust 侧而不是 localStorage：两个 webview 是否共享 localStorage 在
/// WKWebView 下没有保证，而 AppState 是进程内唯一可信的共享点。
static PENDING_PAGE: std::sync::Mutex<Option<String>> = std::sync::Mutex::new(None);

/// 记录待跳转页并打开 macOS「系统设置 → Halo」（已移除独立设置窗口）。
pub fn show_main_window_with_page(app: &AppHandle, page: Option<String>) {
    if let Some(p) = page {
        if let Ok(mut slot) = PENDING_PAGE.lock() {
            *slot = Some(p);
        }
    }
    show_main_window(app);
}

/// 取出并清除待跳转页。
pub fn consume_pending_page() -> Option<String> {
    PENDING_PAGE.lock().ok()?.take()
}

/// 打开设置：统一跳到 macOS 系统设置里的 `Halo.prefPane`（仿 Wins）。
/// 若上次切走后停在 `unselected`，通过 Accessibility 无缝重挂系统设置窗口，规避 macOS 27.3 二次切回黑屏。
pub fn show_main_window(_app: &AppHandle) {
    #[cfg(target_os = "macos")]
    {
        extern "C" {
            fn halo_prefpane_open_clean();
        }
        unsafe {
            halo_prefpane_open_clean();
        }
    }
}

/// 把 App 从「隐藏」状态恢复并激活。
///
/// 纯菜单栏 App 没有 Dock 图标，窗口上屏时必须自己抢一次前台，否则用户
/// 点托盘「打开主窗口」只会在后台多出一个看不见的窗口。
#[cfg(target_os = "macos")]
pub fn activate_app() {
    use objc2::runtime::{AnyObject, Bool};
    use objc2::{class, msg_send};

    unsafe {
        let ns_app: *mut AnyObject = msg_send![class!(NSApplication), sharedApplication];
        if ns_app.is_null() {
            return;
        }
        let _: () = msg_send![ns_app, unhide: std::ptr::null_mut::<AnyObject>()];
        // activateIgnoringOtherApps: 在 macOS 14 已废弃，但仍是「从后台抢前台」
        // 唯一不需要用户额外点击的手段；新 API 需要 cooperative activation 令牌。
        let _: () = msg_send![ns_app, activateIgnoringOtherApps: Bool::YES];
    }
}

#[cfg(not(target_os = "macos"))]
pub fn activate_app() {}

/// 给窗口垫一层原生玻璃材质（macOS 26+ 优先原生液态玻璃 `NSGlassEffectView`，
/// 低版本系统自动回退到 `NSVisualEffectView`）。
///
/// 只能在主线程调用（setup 内）。
pub fn apply_material(window: &WebviewWindow, material: NSVisualEffectMaterial, radius: f64) {
    #[cfg(target_os = "macos")]
    {
        extern "C" {
            fn halo_apply_liquid_glass(
                ns_window_ptr: *mut std::ffi::c_void,
                radius: f64,
                interactive: i32,
            ) -> i32;
        }
        let interactive = matches!(material, NSVisualEffectMaterial::HudWindow) as i32;
        if let Ok(ptr) = window.ns_window() {
            if !ptr.is_null() {
                let ok = unsafe { halo_apply_liquid_glass(ptr.cast(), radius, interactive) };
                if ok == 1 {
                    tracing::info!(label = window.label(), radius, "applied macOS Liquid Glass");
                    return;
                }
            }
        }
        if let Err(e) = apply_vibrancy(
            window.clone(),
            material,
            Some(NSVisualEffectState::Active),
            Some(radius),
        ) {
            tracing::warn!("apply vibrancy failed: {e}");
        }
    }
    #[cfg(not(target_os = "macos"))]
    let _ = (window, material, radius);
}

/// 面板材质：HUD 窗口（Spotlight/音量 HUD 同款，深色下更透更暗）。
pub fn panel_material() -> NSVisualEffectMaterial {
    NSVisualEffectMaterial::HudWindow
}

/// 管理窗口材质：侧边栏（透出桌面、浅色下是磨砂白）。
pub fn window_material() -> NSVisualEffectMaterial {
    NSVisualEffectMaterial::Sidebar
}

/* ------------------------------------------------------------------ */
/* 剪贴板面板                                                          */
/* ------------------------------------------------------------------ */

